/// Retrace engine: locate MRU stores, find stale references, and rewrite them in batches.
///
/// Safety model: scanning may read the live profile, but writes only ever happen inside an
/// offline snapshot directory created by `snapshot`. Dry-run is the default everywhere.
module retrace.engine;

import retrace.cfb;
import retrace.jumplist;
import retrace.lnk;
import retrace.paths;
import retrace.pidl;
import retrace.queue;
import retrace.regstore;
import std.algorithm : canFind, startsWith, endsWith;
import std.array : appender, split;
import std.file;
import std.path : buildPath, baseName, dirName, extension;
import std.string : toLower, replace, indexOf;

enum StoreKind
{
    regPidl, /// OpenSavePidlMRU / LastVisitedPidlMRU binary PIDL values
    regRecentDocs, /// RecentDocs: leaf names + shortcut names (folder rename only)
    regString, /// REG_SZ MRU values: TypedPaths, RunMRU, Office File/Place MRU
    recentLnk, /// %APPDATA%\Microsoft\Windows\Recent\*.lnk
    autoJumpList,
    customJumpList,
    textHistory, /// PSReadLine, bash, nushell, python histories
    jsonRecent, /// VS Code family JSON (storage.json, workspace.json, state db values)
    sqliteDb /// VS Code family state.vscdb
}

struct StoreItem
{
    StoreKind kind;
    string store; /// display name
    string container; /// file path (snapshot) holding the data
    string location; /// value name / stream
    string path; /// stale reference
    string newPath;
}

struct SnapshotLayout
{
    string root;
    bool offline = true;
}

string localAppData() @trusted
{
    import std.process : environment;
    return environment.get("LOCALAPPDATA", "");
}

string roamingAppData() @trusted
{
    import std.process : environment;
    return environment.get("APPDATA", "");
}

string userProfile() @trusted
{
    import std.process : environment;
    return environment.get("USERPROFILE", "");
}

/// Create an offline snapshot of the current user's MRU stores under `dest`. Read-only on sources.
string[] makeSnapshot(string dest) @trusted
{
    string[] copied;
    mkdirRecurse(dest);
    version (Windows)
    {
        import std.process : execute;
        foreach (k; [["RecentDocs", `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\RecentDocs`],
                     ["ComDlg32", `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\ComDlg32`],
                     ["TypedPaths", `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\TypedPaths`],
                     ["RunMRU", `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\RunMRU`],
                     ["Office", `HKCU\Software\Microsoft\Office`]])
        {
            auto outp = buildPath(dest, "registry", k[0] ~ ".reg");
            mkdirRecurse(dirName(outp));
            auto r = execute(["reg", "export", k[1], outp, "/y"]);
            if (r.status == 0) copied ~= outp;
        }
    }
    auto recent = buildPath(roamingAppData(), "Microsoft", "Windows", "Recent");
    if (exists(recent))
    {
        auto dst = buildPath(dest, "Recent");
        mkdirRecurse(dst);
        foreach (e; dirEntries(recent, SpanMode.shallow))
        {
            auto target = buildPath(dst, baseName(e.name));
            if (e.isDir)
            {
                mkdirRecurse(target);
                foreach (f; dirEntries(e.name, SpanMode.shallow))
                    if (f.isFile)
                    {
                        copy(f.name, buildPath(target, baseName(f.name)));
                        copied ~= buildPath(target, baseName(f.name));
                    }
            }
            else if (e.isFile && e.name.toLower.endsWith(".lnk"))
            {
                copy(e.name, target);
                copied ~= target;
            }
        }
    }
    auto hdst = buildPath(dest, "histories");
    mkdirRecurse(hdst);
    auto psrl = buildPath(roamingAppData(), "Microsoft", "Windows", "PowerShell", "PSReadLine");
    if (exists(psrl))
        foreach (f; dirEntries(psrl, "*_history.txt", SpanMode.shallow))
        {
            copy(f.name, buildPath(hdst, "psreadline-" ~ baseName(f.name)));
            copied ~= buildPath(hdst, "psreadline-" ~ baseName(f.name));
        }
    foreach (pair; [[".bash_history", "bash_history"], ["nushell\\history.txt", "nushell_history.txt"]])
    {
        auto src = pair[0] == ".bash_history" ? buildPath(userProfile(), pair[0]) : buildPath(roamingAppData(), pair[0]);
        if (exists(src))
        {
            copy(src, buildPath(hdst, pair[1]));
            copied ~= buildPath(hdst, pair[1]);
        }
    }
    auto adst = buildPath(dest, "apps");
    foreach (app; ["Code", "Cursor", "Antigravity", "Windsurf", "code-d"])
    {
        auto gs = buildPath(roamingAppData(), app, "User", "globalStorage");
        if (!exists(gs)) continue;
        foreach (f; ["storage.json", "state.vscdb"])
        {
            auto src = buildPath(gs, f);
            if (exists(src))
            {
                mkdirRecurse(buildPath(adst, app));
                copy(src, buildPath(adst, app, f));
                copied ~= buildPath(adst, app, f);
            }
        }
        auto ws = buildPath(roamingAppData(), app, "User", "workspaceStorage");
        if (exists(ws))
            foreach (d; dirEntries(ws, SpanMode.shallow))
            {
                if (!d.isDir) continue;
                foreach (f; ["workspace.json", "state.vscdb"])
                {
                    auto src = buildPath(d.name, f);
                    if (exists(src))
                    {
                        auto t = buildPath(adst, app, "workspaceStorage", baseName(d.name));
                        mkdirRecurse(t);
                        copy(src, buildPath(t, f));
                        copied ~= buildPath(t, f);
                    }
                }
            }
    }
    return copied;
}

private ubyte[] readBytes(string p) @trusted
{
    return cast(ubyte[]) read(p);
}

private string utf16le(const(ubyte)[] b) @safe
{
    import std.utf : toUTF8;
    wstring w;
    size_t i = 0;
    while (i + 1 < b.length)
    {
        const c = rd16(b, i);
        if (c == 0) break;
        w ~= cast(wchar) c;
        i += 2;
    }
    return toUTF8(w);
}

/// Databases above this size are listed but not scanned or rewritten (Cursor's global
/// state.vscdb can be many GB, and scanning it would stall a background batch).
enum ulong sqliteSizeLimit = 512UL * 1024 * 1024;

/// Scan a snapshot and return every stale reference.
StoreItem[] scanSnapshot(string root, const(RenameRule)[] rules) @trusted
{
    StoreItem[] items;
    auto regDir = buildPath(root, "registry");
    if (exists(regDir))
        foreach (f; dirEntries(regDir, "*.reg", SpanMode.shallow))
            items ~= scanRegValues(parseRegFile(readBytes(f.name)), f.name, rules);

    auto recent = buildPath(root, "Recent");
    if (exists(recent))
    {
        foreach (f; dirEntries(recent, SpanMode.shallow))
        {
            if (f.isFile && f.name.toLower.endsWith(".lnk"))
            {
                auto lr = rewriteLnk(readBytes(f.name), rules);
                if (lr.changed)
                    items ~= StoreItem(StoreKind.recentLnk, "Explorer Recent folder", f.name, baseName(f.name), lr.before, lr.after);
            }
        }
        auto ad = buildPath(recent, "AutomaticDestinations");
        if (exists(ad))
            foreach (f; dirEntries(ad, "*.automaticDestinations-ms", SpanMode.shallow))
            {
                auto rr = rewriteAutomaticDestinations(readBytes(f.name), rules);
                foreach (i, b; rr.befores)
                    items ~= StoreItem(StoreKind.autoJumpList, "Jump lists (automatic)", f.name, baseName(f.name), b, rr.afters[i]);
            }
        auto cd = buildPath(recent, "CustomDestinations");
        if (exists(cd))
            foreach (f; dirEntries(cd, "*.customDestinations-ms", SpanMode.shallow))
            {
                auto rr = rewriteCustomDestinations(readBytes(f.name), rules);
                foreach (i, b; rr.befores)
                    items ~= StoreItem(StoreKind.customJumpList, "Jump lists (custom/pinned)", f.name, baseName(f.name), b, rr.afters[i]);
            }
    }
    auto hd = buildPath(root, "histories");
    if (exists(hd))
        foreach (f; dirEntries(hd, SpanMode.shallow))
        {
            if (!f.isFile) continue;
            auto txt = cast(string) readBytes(f.name);
            size_t ln = 0;
            foreach (line; splitKeep(txt))
            {
                auto rw = rewriteText(line, rules);
                if (rw.count)
                    items ~= StoreItem(StoreKind.textHistory, "CLI history", f.name, baseName(f.name) ~ ":" ~ toStr(ln), line, rw.text);
                ln++;
            }
        }
    auto apps = buildPath(root, "apps");
    if (exists(apps))
        foreach (f; dirEntries(apps, SpanMode.depth))
        {
            if (!f.isFile) continue;
            auto bn = baseName(f.name).toLower;
            if (bn.endsWith(".json"))
            {
                auto txt = cast(string) readBytes(f.name);
                auto rw = rewriteText(txt, rules);
                if (rw.count)
                    items ~= StoreItem(StoreKind.jsonRecent, "App recent lists (JSON)", f.name, baseName(f.name),
                        firstStalePath(txt, rules), firstStalePath(rw.text, rules, true));
            }
            else if (bn.endsWith(".vscdb"))
            {
                if (getSize(f.name) > sqliteSizeLimit)
                {
                    items ~= StoreItem(StoreKind.sqliteDb, "App recent lists (state.vscdb, skipped: too large)",
                        f.name, baseName(f.name), "", "");
                    continue;
                }
                auto hits = sqliteCount(f.name, rules);
                if (hits > 0)
                {
                    auto sample = sqliteSample(f.name, rules);
                    items ~= StoreItem(StoreKind.sqliteDb, "App recent lists (state.vscdb)", f.name, baseName(f.name),
                        sample, rewritePath(sample, rules));
                }
            }
        }
    return items;
}

private string toStr(size_t n) @safe
{
    import std.conv : to;
    return n.to!string;
}

private string[] splitKeep(string s) @safe
{
    import std.array : split;
    return s.replace("\r\n", "\n").split("\n");
}

StoreItem[] scanRegValues(const(RegValue)[] vals, string container, const(RenameRule)[] rules) @safe
{
    StoreItem[] items;
    foreach (v; vals)
    {
        if (v.kind != RegKind.binary || v.name == "MRUListEx") continue;
        auto kl = v.key.toLower;
        if (kl.canFind("opensavepidlmru") || kl.canFind("lastvisitedpidlmru"))
        {
            const(ubyte)[] pidl = v.data;
            string prefix;
            if (kl.canFind("lastvisitedpidlmru") && !kl.canFind("legacy"))
            {
                // UTF-16 exe name, NUL terminated, then the PIDL
                size_t z = 0;
                while (z + 1 < v.data.length && !(v.data[z] == 0 && v.data[z + 1] == 0)) z += 2;
                prefix = utf16le(v.data[0 .. z]);
                pidl = v.data[z + 2 < v.data.length ? z + 2 : v.data.length .. $];
            }
            auto rr = rewritePidl(pidl, rules);
            if (rr.changed)
            {
                auto store = kl.canFind("opensavepidlmru") ? "OpenSavePidlMRU" : "LastVisitedPidlMRU";
                items ~= StoreItem(StoreKind.regPidl, store, container, v.key ~ "|" ~ v.name, rr.before, rr.after);
            }
        }
    }
    // RecentDocs: a renamed folder shows up by its own leaf name.
    foreach (v; vals)
    {
        if (v.kind != RegKind.binary || v.name == "MRUListEx") continue;
        if (!v.key.toLower.canFind("\\recentdocs")) continue;
        auto leaf = utf16le(v.data);
        foreach (rule; rules)
        {
            auto oldLeaf = baseName(rule.oldPath);
            auto newLeaf = baseName(rule.newPath);
            if (leaf.toLower == oldLeaf.toLower && dirName(rule.oldPath).toLower != dirName(rule.newPath).toLower || leaf.toLower == oldLeaf.toLower && oldLeaf.toLower != newLeaf.toLower)
            {
                items ~= StoreItem(StoreKind.regRecentDocs, "RecentDocs", container, v.key ~ "|" ~ v.name, leaf, newLeaf);
                break;
            }
        }
    }
    // REG_SZ MRU lists: Explorer TypedPaths and RunMRU, and app MRU keys such as Office File MRU.
    foreach (v; vals)
    {
        if (v.kind != RegKind.sz) continue;
        auto kl = v.key.toLower;
        string store;
        if (kl.endsWith("\\typedpaths")) store = "TypedPaths";
        else if (kl.endsWith("\\runmru")) store = "RunMRU";
        else if (kl.canFind("mru")) store = "App MRU (" ~ baseName(v.key) ~ ")";
        else continue;
        if (v.name == "MRUList") continue;
        auto text = utf16le(v.data);
        auto rw = rewriteText(text, rules);
        if (rw.count)
            items ~= StoreItem(StoreKind.regString, store, container, v.key ~ "|" ~ v.name, text, rw.text);
    }
    return items;
}

/// A representative stale path from text, so app-level jobs can still be reprioritized by a poll.
/// Returns the rule's old path when no full path can be read out.
string firstStalePath(string text, const(RenameRule)[] rules, bool rewritten = false) @safe
{
    import std.string : toLower;
    // Compare in a normalized form: lowercase, forward slashes, JSON escapes collapsed.
    static string normText(string t)
    {
        return t.toLower.replace("\\\\", "\\").replace("\\", "/").replace("%3a", ":").replace("%2f", "/");
    }
    auto lower = normText(text);
    foreach (rule; rules)
    {
        auto n = normText(rewritten ? rule.newPath : rule.oldPath);
        auto i = lower.indexOf(n);
        if (i < 0) continue;
        size_t e = i;
        while (e < lower.length)
        {
            const c = lower[e];
            if (c == '"' || c == '\n' || c == '\r' || c == '\'' || c == '<' || c == '|' || c == ',' || c == '}')
                break;
            e++;
        }
        return lower[i .. e];
    }
    return rules.length ? normText(rewritten ? rules[0].newPath : rules[0].oldPath) : "";
}

/// One stale value from a state database, used only to label and prioritize the job.
string sqliteSample(string db, const(RenameRule)[] rules) @trusted
{
    import std.process : execute;
    foreach (rule; rules)
    {
        auto needle = baseName(rule.oldPath).replace("'", "''");
        try
        {
            auto r = execute(["sqlite3", "-readonly", db,
                "select cast(value as text) from ItemTable where instr(lower(cast(value as text)), lower('" ~ needle ~ "')) > 0 limit 1;"]);
            if (r.status == 0 && r.output.length)
            {
                auto p = firstStalePath(r.output, rules);
                if (p.length) return p;
            }
        }
        catch (Exception) {}
    }
    return rules.length ? rules[0].oldPath : "";
}

/// Count rows in a sqlite db that a rewrite would actually change (read-only).
/// A plain substring match on the old leaf name would also count unrelated text such as
/// `https://github.com/...`, so each candidate value is run through the path rewriter.
size_t sqliteCount(string db, const(RenameRule)[] rules) @trusted
{
    import std.process : execute;
    size_t total = 0;
    foreach (table; ["ItemTable", "cursorDiskKV"])
    {
        string where;
        foreach (rule; rules)
        {
            auto needle = baseName(rule.oldPath).replace("'", "''");
            if (where.length) where ~= " or ";
            where ~= "instr(lower(cast(value as text)), lower('" ~ needle ~ "')) > 0";
        }
        if (!where.length) continue;
        try
        {
            auto rows = execute(["sqlite3", "-readonly", "-separator", "\x1f", "-newline", "\x1e", db,
                "select typeof(value), hex(value) from " ~ table ~ " where " ~ where ~ ";"]);
            if (rows.status != 0) continue;
            foreach (rec; rows.output.split("\x1e"))
            {
                auto parts = rec.replace("\r", "").replace("\n", "").split("\x1f");
                if (parts.length < 2) continue;
                auto val = fromHex(parts[1]);
                string text;
                if (parts[0] == "blob" && val.length >= 4 && val[1] == 0 && val[3] == 0)
                {
                    import std.utf : toUTF8;
                    wstring w;
                    for (size_t i = 0; i + 1 < val.length; i += 2) w ~= cast(wchar) rd16(val, i);
                    text = toUTF8(w);
                }
                else
                    text = cast(string) val.idup;
                if (rewriteText(text, rules).count) total++;
            }
        }
        catch (Exception) {}
    }
    return total;
}

private string stripAscii(string s) @safe
{
    import std.string : strip;
    return s.strip;
}

struct ApplyReport
{
    size_t rewritten;
    size_t failed;
    string[] log;
}

/// Rewrite one job inside the snapshot. Never touches the live profile because every container
/// path comes from the snapshot scan.
bool applyItem(const StoreItem it, const(RenameRule)[] rules, ref ApplyReport rep) @trusted
{
    try
    {
        final switch (it.kind)
        {
        case StoreKind.regPidl:
        case StoreKind.regRecentDocs:
        case StoreKind.regString:
            auto vals = parseRegFile(readBytes(it.container));
            bool changed = false;
            foreach (ref v; vals)
            {
                if (v.key ~ "|" ~ v.name != it.location) continue;
                if (it.kind == StoreKind.regPidl)
                {
                    auto kl = v.key.toLower;
                    size_t start = 0;
                    if (kl.canFind("lastvisitedpidlmru") && !kl.canFind("legacy"))
                    {
                        size_t z = 0;
                        while (z + 1 < v.data.length && !(v.data[z] == 0 && v.data[z + 1] == 0)) z += 2;
                        start = z + 2;
                    }
                    auto rr = rewritePidl(v.data[start .. $], rules);
                    if (rr.changed) { v.data = v.data[0 .. start] ~ rr.data; changed = true; }
                }
                else if (it.kind == StoreKind.regString)
                {
                    auto rw = rewriteText(utf16le(v.data), rules);
                    if (rw.count)
                    {
                        import std.utf : toUTF16;
                        ubyte[] nd;
                        foreach (c; toUTF16(rw.text)) { ubyte[2] t; wr16(t, 0, c); nd ~= t[]; }
                        nd ~= cast(ubyte[])[0, 0];
                        v.data = nd;
                        changed = true;
                    }
                }
                else
                {
                    auto nd = rewriteRecentDocs(v.data, it.path, it.newPath);
                    if (nd.changed) { v.data = nd.data; changed = true; }
                }
            }
            if (changed) write(it.container, writeRegFile(vals));
            return changed;
        case StoreKind.recentLnk:
            auto lr = rewriteLnk(readBytes(it.container), rules);
            if (lr.changed) write(it.container, lr.data);
            return lr.changed;
        case StoreKind.autoJumpList:
            auto rr = rewriteAutomaticDestinations(readBytes(it.container), rules);
            if (rr.changed) write(it.container, rr.data);
            return rr.changed > 0;
        case StoreKind.customJumpList:
            auto rr = rewriteCustomDestinations(readBytes(it.container), rules);
            if (rr.changed) write(it.container, rr.data);
            return rr.changed > 0;
        case StoreKind.textHistory:
            auto txt = cast(string) read(it.container);
            auto rw = rewriteText(txt, rules);
            if (rw.count) write(it.container, rw.text);
            return rw.count > 0;
        case StoreKind.jsonRecent:
            auto txt = cast(string) read(it.container);
            auto rw = rewriteText(txt, rules);
            if (rw.count) write(it.container, rw.text);
            return rw.count > 0;
        case StoreKind.sqliteDb:
            if (getSize(it.container) > sqliteSizeLimit) return false;
            return sqliteRewrite(it.container, rules);
        }
    }
    catch (Exception e)
    {
        rep.failed++;
        rep.log ~= it.store ~ ": " ~ e.msg;
        return false;
    }
}

private struct RDRewrite { ubyte[] data; bool changed; }

/// RecentDocs value: UTF-16 leaf name, then the ANSI shortcut name, then more.
/// Only the leaf name and shortcut base name are renamed, and only when they equal the old leaf.
private RDRewrite rewriteRecentDocs(const(ubyte)[] b, string oldLeaf, string newLeaf) @safe
{
    import std.utf : toUTF16, toUTF8;
    RDRewrite r;
    r.data = b.dup;
    auto leaf = utf16le(b);
    if (leaf.toLower != oldLeaf.toLower) return r;
    auto nw = toUTF16(newLeaf);
    ubyte[] o;
    foreach (c; nw) { ubyte[2] t; wr16(t, 0, c); o ~= t[]; }
    o ~= cast(ubyte[])[0, 0];
    size_t z = leaf.length * 2 + 2; // assumes BMP leaf names
    o ~= b[z .. $];
    // ANSI shortcut name right after: "<leaf>.lnk"
    size_t e = z;
    while (e < b.length && b[e] != 0) e++;
    auto ansi = cast(string) b[z .. e].idup;
    if (ansi.toLower.startsWith(oldLeaf.toLower))
    {
        auto repl = newLeaf ~ ansi[oldLeaf.length .. $];
        auto rebuilt = o[0 .. nw.length * 2 + 2] ~ cast(ubyte[]) repl.dup ~ o[nw.length * 2 + 2 + ansi.length .. $];
        o = rebuilt;
    }
    r.data = o;
    r.changed = true;
    return r;
}

private string sqlQuote(string s) @safe { return "'" ~ s.replace("'", "''") ~ "'"; }

private string toHex(const(ubyte)[] b) @safe
{
    import std.format : format;
    auto o = appender!string();
    foreach (x; b) o.put(format("%02x", x));
    return o.data;
}

private ubyte[] fromHex(string h) @safe
{
    import std.string : strip;
    h = h.strip;
    ubyte[] o;
    int nib(char c) { return c <= '9' ? c - '0' : (c | 32) - 'a' + 10; }
    for (size_t i = 0; i + 1 < h.length; i += 2)
        o ~= cast(ubyte)((nib(h[i]) << 4) | nib(h[i + 1]));
    return o;
}


/// Run one SQL statement against a snapshot database copy. Large SQL text is written to a
/// temp script and executed with sqlite3's CLI dot-command so the Windows command-line
/// length limit (about 32K characters) is avoided.
private bool sqliteExecFile(string db, string sql) @trusted
{
    import std.process : execute;
    import std.file : write, remove, exists, tempDir;
    import std.path : buildPath;
    import std.conv : to;
    import core.atomic : atomicOp;
    static shared ulong seq;
    auto n = atomicOp!"+="(seq, 1) + 1;
    auto script = buildPath(tempDir(), "retrace-sql-" ~ n.to!string ~ "-" ~ db.length.to!string ~ ".sql");
    write(script, ".bail on\n" ~ sql ~ "\n");
    bool ok = false;
    try
    {
        auto u = execute(["sqlite3", db, ".read " ~ script.replace("\\", "/")]);
        ok = u.status == 0;
    }
    catch (Exception)
    {
        ok = false;
    }
    if (exists(script))
    {
        try { remove(script); } catch (Exception) {}
    }
    return ok;
}

/// Rewrite stale paths inside a VS Code family state database copy. Text and blob values are both
/// handled; UTF-16 blobs are detected by BOM-less alternating NULs.
private bool sqliteRewrite(string db, const(RenameRule)[] rules) @trusted
{
    import std.process : execute;
    bool any = false;
    foreach (table; ["ItemTable", "cursorDiskKV"])
    {
        string where;
        foreach (rule; rules)
        {
            auto needle = baseName(rule.oldPath).replace("'", "''");
            if (where.length) where ~= " or ";
            where ~= "instr(lower(cast(value as text)), lower('" ~ needle ~ "')) > 0";
        }
        auto rows = execute(["sqlite3", "-readonly", "-separator", "\x1f", "-newline", "\x1e", db,
            "select hex(key), typeof(value), hex(value) from " ~ table ~ (where.length ? " where " ~ where : "") ~ ";"]);
        if (rows.status != 0) continue;
        foreach (rec; rows.output.split("\x1e"))
        {
            auto parts = rec.replace("\r", "").replace("\n", "").split("\x1f");
            if (parts.length < 3) continue;
            auto key = cast(string) fromHex(parts[0]);
            auto val = fromHex(parts[2]);
            const isBlob = parts[1] == "blob";
            bool utf16 = false;
            if (isBlob && val.length >= 4 && val[1] == 0 && val[3] == 0) utf16 = true;
            string text;
            if (utf16)
            {
                import std.utf : toUTF8;
                wstring w;
                for (size_t i = 0; i + 1 < val.length; i += 2) w ~= cast(wchar) rd16(val, i);
                text = toUTF8(w);
            }
            else
                text = cast(string) val.idup;
            auto rw = rewriteText(text, rules);
            if (!rw.count) continue;
            ubyte[] nv;
            if (utf16)
            {
                import std.utf : toUTF16;
                foreach (c; toUTF16(rw.text)) { ubyte[2] t; wr16(t, 0, c); nv ~= t[]; }
            }
            else nv = cast(ubyte[]) rw.text.dup;
            string sql;
            if (isBlob)
                sql = "update " ~ table ~ " set value = x'" ~ toHex(nv) ~ "' where key = " ~ sqlQuote(key) ~ ";";
            else
                sql = "update " ~ table ~ " set value = cast(x'" ~ toHex(nv) ~ "' as text) where key = " ~ sqlQuote(key) ~ ";";
            if (sqliteExecFile(db, sql)) any = true;
        }
    }
    return any;
}

/// Process a queue in batches. `dryRun` (default) only marks jobs done without writing.
struct RunResult
{
    size_t batches;
    size_t processed;
    size_t rewritten;
}

RunResult runBatches(ref JobQueue q, StoreItem[] items, const(RenameRule)[] rules, bool dryRun,
    size_t maxBatches = size_t.max) @trusted
{
    RunResult rr;
    ApplyReport rep;
    bool[string] fileDone;
    while (q.pendingCount() > 0 && rr.batches < maxBatches)
    {
        auto batch = q.nextBatch();
        rr.batches++;
        foreach (idx; batch)
        {
            auto job = q.jobs[idx];
            auto it = items[q.jobs[idx].itemIndex];
            bool ok = true;
            if (!dryRun)
            {
                // File-level stores are rewritten once per container.
                if (it.kind == StoreKind.regPidl || it.kind == StoreKind.regRecentDocs
                    || it.kind == StoreKind.regString || it.kind == StoreKind.recentLnk)
                    ok = applyItem(it, rules, rep);
                else if (it.container !in fileDone)
                {
                    fileDone[it.container] = true;
                    auto whole = it;
                    ok = applyItem(whole, rules, rep);
                }
            }
            q.jobs[idx].state = ok || dryRun ? JobState.done : JobState.failed;
            rr.processed++;
            if (ok && !dryRun) rr.rewritten++;
        }
    }
    return rr;
}
