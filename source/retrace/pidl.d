/// Shell item ID list (PIDL) decoding and in-place-safe rewriting for Retrace.
///
/// OpenSavePidlMRU and LastVisitedPidlMRU store PIDLs. A file-system PIDL is a root item
/// (usually a known folder such as "This PC"), a drive item (`0x2f`, `Z:\`), then one file-entry item
/// (`0x31` file, `0x32` folder, plus Unicode variants `0x34`-`0x36`) per path component. Each file entry
/// holds an ANSI (or UTF-16) primary name, then extension blocks; the `0xBEEF0004` block holds the
/// UTF-16 long name. When a renamed component changes length, the item size, the extension block
/// size, the offset of the extension block stored in the item's last two bytes, and (for ANSI
/// primary names) the alignment padding are all rebuilt.
module retrace.pidl;

import retrace.paths;
import std.array : appender;
import std.string : toLower, replace;

struct PidlItem
{
    ubyte[] data; /// raw item bytes, including the 2-byte size
}

struct ParsedPidl
{
    PidlItem[] items;
    ubyte[] trailer; /// terminating 00 00 plus anything after it
    bool wellFormed = true;
}

ushort rd16(const(ubyte)[] b, size_t o) @safe nothrow @nogc
{
    return cast(ushort)(b[o] | (b[o + 1] << 8));
}

void wr16(ubyte[] b, size_t o, ushort v) @safe nothrow @nogc
{
    b[o] = cast(ubyte)(v & 0xff);
    b[o + 1] = cast(ubyte)(v >> 8);
}

ParsedPidl parsePidl(const(ubyte)[] b) @safe
{
    ParsedPidl p;
    size_t off = 0;
    while (off + 2 <= b.length)
    {
        const cb = rd16(b, off);
        if (cb == 0)
        {
            p.trailer = b[off .. $].dup;
            return p;
        }
        if (cb < 3 || off + cb > b.length)
        {
            p.wellFormed = false;
            p.trailer = b[off .. $].dup;
            return p;
        }
        p.items ~= PidlItem(b[off .. off + cb].dup);
        off += cb;
    }
    p.trailer = b[off .. $].dup;
    return p;
}

ubyte[] buildPidl(const ParsedPidl p) @safe
{
    auto o = appender!(ubyte[])();
    foreach (it; p.items)
        o.put(it.data);
    if (p.trailer.length == 0)
        o.put(cast(ubyte[])[0, 0]);
    else
        o.put(p.trailer);
    return o.data;
}

private string utf16leToString(const(ubyte)[] b) @safe
{
    import std.utf : toUTF8;
    wstring w;
    for (size_t i = 0; i + 1 < b.length; i += 2)
        w ~= cast(wchar) rd16(b, i);
    return toUTF8(w);
}

private ubyte[] stringToUtf16le(string s) @safe
{
    import std.utf : toUTF16;
    auto w = toUTF16(s);
    auto o = new ubyte[w.length * 2];
    foreach (i, c; w)
        wr16(o, i * 2, c);
    return o;
}

private string ansiToString(const(ubyte)[] b) @trusted
{
    version (Windows)
    {
        import core.sys.windows.windows : MultiByteToWideChar, CP_ACP;
        if (b.length == 0) return "";
        auto w = new wchar[b.length * 2 + 2];
        const n = MultiByteToWideChar(CP_ACP, 0, cast(const(char)*) b.ptr, cast(int) b.length, w.ptr, cast(int) w.length);
        import std.utf : toUTF8;
        return toUTF8(w[0 .. n < 0 ? 0 : n]);
    }
    else
        return cast(string) b.idup;
}

private ubyte[] stringToAnsi(string s) @trusted
{
    version (Windows)
    {
        import core.sys.windows.windows : WideCharToMultiByte, CP_ACP;
        import std.utf : toUTF16;
        auto w = toUTF16(s);
        if (w.length == 0) return null;
        auto buf = new char[w.length * 3 + 4];
        const n = WideCharToMultiByte(CP_ACP, 0, w.ptr, cast(int) w.length, buf.ptr, cast(int) buf.length, null, null);
        return (cast(ubyte[]) buf[0 .. n < 0 ? 0 : n]).dup;
    }
    else
        return (cast(ubyte[]) s.dup);
}

/// Decoded view of one file-entry item.
struct FileEntry
{
    bool isFileEntry;
    bool unicodePrimary;
    size_t primaryStart;
    size_t primaryEnd; /// index just past the terminator
    string primaryName;
    size_t extOffset; /// 0 if none
    // long name inside the 0xBEEF0004 block
    bool hasLongName;
    size_t longStart;
    size_t longEnd; /// past terminator
    string longName;
}

private bool isFileEntryClass(ubyte c) @safe nothrow @nogc
{
    return (c & 0x70) == 0x30;
}

FileEntry decodeFileEntry(const(ubyte)[] it) @safe
{
    FileEntry f;
    if (it.length < 16 || !isFileEntryClass(it[2]))
        return f;
    f.isFileEntry = true;
    f.unicodePrimary = (it[2] & 0x04) != 0;
    f.primaryStart = 14;
    size_t e = 14;
    if (f.unicodePrimary)
    {
        while (e + 1 < it.length && !(it[e] == 0 && it[e + 1] == 0))
            e += 2;
        f.primaryName = utf16leToString(it[14 .. e]);
        e += 2;
    }
    else
    {
        while (e < it.length && it[e] != 0)
            e++;
        f.primaryName = ansiToString(it[14 .. e]);
        e += 1;
    }
    f.primaryEnd = e;
    if (it.length < 2)
        return f;
    const extOff = rd16(it, it.length - 2);
    if (extOff == 0 || extOff >= it.length - 2 || extOff < e)
        return f;
    f.extOffset = extOff;
    size_t q = extOff;
    while (q + 8 <= it.length - 2)
    {
        const esz = rd16(it, q);
        if (esz < 8 || q + esz > it.length)
            break;
        const sig = cast(uint) rd16(it, q + 4) | (cast(uint) rd16(it, q + 6) << 16);
        if (sig == 0xBEEF0004 && esz >= 48)
        {
            size_t s = q + 46;
            size_t t = s;
            while (t + 1 < q + esz && !(it[t] == 0 && it[t + 1] == 0))
                t += 2;
            f.hasLongName = true;
            f.longStart = s;
            f.longEnd = t + 2;
            f.longName = utf16leToString(it[s .. t]);
        }
        q += esz;
    }
    return f;
}

/// Best display name of an item: long name when present, else primary name, else drive.
string itemName(const(ubyte)[] it) @safe
{
    if (it.length < 3)
        return "";
    if (it[2] == 0x2f && it.length >= 6)
    {
        size_t e = 3;
        while (e < it.length && it[e] != 0) e++;
        return cast(string) it[3 .. e].idup;
    }
    auto f = decodeFileEntry(it);
    if (!f.isFileEntry)
        return "";
    return f.hasLongName && f.longName.length ? f.longName : f.primaryName;
}

/// Reconstruct the file-system path a PIDL points at. `known` is false when the root is not a
/// plain "This PC"/desktop chain we can resolve to a drive path.
struct ResolvedPath
{
    string path;
    bool known;
    size_t[] itemOfSegment; /// item index for each path segment after the drive
}

private bool iequal(string a, string b) @safe
{
    return a.toLower == b.toLower;
}

ResolvedPath resolvePidlPath(const ParsedPidl p) @safe
{
    ResolvedPath r;
    string cur;
    bool haveDrive = false;
    foreach (i, it; p.items)
    {
        if (it.data.length < 3) continue;
        const c = it.data[2];
        if (c == 0x2f)
        {
            cur = itemName(it.data);
            haveDrive = true;
            continue;
        }
        auto f = decodeFileEntry(it.data);
        if (f.isFileEntry && haveDrive)
        {
            auto n = f.hasLongName && f.longName.length ? f.longName : f.primaryName;
            if (cur.length && cur[$ - 1] != '\\')
                cur ~= '\\';
            cur ~= n;
            r.itemOfSegment ~= i;
            continue;
        }
        if (c == 0x74 && haveDrive)
        {
            // CFSF delegate item: wraps a normal file entry after a 4-byte header + "CFSF".
            return r; // stop; path so far
        }
    }
    r.path = cur;
    r.known = haveDrive;
    return r;
}

struct PidlRewrite
{
    ubyte[] data;
    bool changed;
    string before;
    string after;
    bool resolved;
}

/// Rename one file-entry component inside an item. Returns new item bytes.
private ubyte[] renameComponent(const(ubyte)[] it, string newName) @safe
{
    auto f = decodeFileEntry(it);
    if (!f.isFileEntry)
        return it.dup;

    // Decide whether the primary name mirrors the long name (then it must be renamed too).
    const primaryMirrors = !f.hasLongName || iequal(f.primaryName, f.longName);

    auto o = appender!(ubyte[])();
    // header up to primary name
    o.put(it[0 .. f.primaryStart]);
    if (primaryMirrors)
    {
        if (f.unicodePrimary)
        {
            o.put(stringToUtf16le(newName));
            o.put(cast(ubyte[])[0, 0]);
        }
        else
        {
            o.put(stringToAnsi(newName));
            o.put(cast(ubyte) 0);
        }
    }
    else
        o.put(it[f.primaryStart .. f.primaryEnd]);

    if (f.extOffset == 0)
    {
        // No extension blocks: keep the rest verbatim (rare).
        o.put(it[f.primaryEnd .. $]);
        auto d = o.data;
        wr16(d, 0, cast(ushort) d.length);
        return d;
    }

    // alignment padding between primary name and extension blocks (ANSI names pad to even offsets)
    const oldPad = f.extOffset - f.primaryEnd;
    auto head = o.data;
    size_t pad = 0;
    if (!f.unicodePrimary && (head.length % 2) != ((f.extOffset) % 2))
        pad = 1;
    else if (oldPad > 1)
        pad = oldPad;
    foreach (_; 0 .. pad)
        o.put(cast(ubyte) 0);
    const newExtOffset = o.data.length;

    // extension blocks
    const itemEnd = it.length - 2;
    size_t q = f.extOffset;
    while (q + 4 <= itemEnd)
    {
        const esz = rd16(it, q);
        if (esz < 4 || q + esz > it.length)
            break;
        const sig = esz >= 8 ? (cast(uint) rd16(it, q + 4) | (cast(uint) rd16(it, q + 6) << 16)) : 0;
        if (sig == 0xBEEF0004 && f.hasLongName && f.longStart >= q && f.longEnd <= q + esz)
        {
            auto blk = appender!(ubyte[])();
            blk.put(it[q .. f.longStart]);
            blk.put(stringToUtf16le(newName));
            blk.put(cast(ubyte[])[0, 0]);
            blk.put(it[f.longEnd .. q + esz]);
            auto bd = blk.data;
            // The last block's size includes the item's trailing extension offset (2 bytes).
            wr16(bd, 0, cast(ushort) bd.length);
            o.put(bd);
        }
        else
            o.put(it[q .. q + esz]);
        q += esz;
    }
    if (q < it.length)
        o.put(it[q .. $]); // trailing offset field and anything left
    auto d = o.data;
    wr16(d, 0, cast(ushort) d.length);
    wr16(d, d.length - 2, cast(ushort) newExtOffset);
    return d;
}

/// Apply rename rules to a PIDL. Only acts when the path resolves to a drive path.
PidlRewrite rewritePidl(const(ubyte)[] b, const(RenameRule)[] rules) @safe
{
    PidlRewrite res;
    res.data = b.dup;
    auto p = parsePidl(b);
    if (!p.wellFormed)
        return res;
    auto rp = resolvePidlPath(p);
    res.resolved = rp.known;
    res.before = rp.path;
    if (!rp.known || rp.path.length == 0)
        return res;
    auto rw = rewriteText(rp.path, rules);
    res.after = rp.path;
    if (rw.count == 0)
        return res;
    res.after = rw.text;

    // Compare segment by segment and rename the items whose component changed.
    auto oldSegs = splitSegs(rp.path);
    auto newSegs = splitSegs(rw.text);
    if (oldSegs.length != newSegs.length)
        return res; // rules that add or remove segments are not supported inside PIDLs
    foreach (k; 1 .. oldSegs.length)
    {
        if (oldSegs[k] == newSegs[k])
            continue;
        if (k - 1 >= rp.itemOfSegment.length)
            break;
        const idx = rp.itemOfSegment[k - 1];
        p.items[idx].data = renameComponent(p.items[idx].data, newSegs[k]);
        res.changed = true;
    }
    if (res.changed)
        res.data = buildPidl(p);
    return res;
}

private string[] splitSegs(string p) @safe
{
    import std.array : split;
    import std.algorithm : filter, map;
    import std.array : array;
    return p.replace("/", "\\").split("\\").filter!(s => s.length > 0).array;
}

unittest
{
    // github.com item from a real OpenSavePidlMRU value (folder "github.com").
    immutable ubyte[] item = [
        0x60, 0x00, 0x31, 0x00, 0x00, 0x00, 0x00, 0x00, 0x86, 0x5d, 0xa9, 0x1e, 0x10, 0x00,
        0x67, 0x69, 0x74, 0x68, 0x75, 0x62, 0x2e, 0x63, 0x6f, 0x6d, 0x00, 0x00,
        0x46, 0x00, 0x09, 0x00, 0x04, 0x00, 0xef, 0xbe, 0x0c, 0x5d, 0x76, 0x76, 0x86, 0x5d, 0xa9, 0x1e,
        0x2e, 0x00, 0x00, 0x00, 0x1d, 0x8d, 0x07, 0x00, 0x00, 0x00, 0x00, 0x50, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x52, 0xa7, 0x6f, 0x00,
        0x67, 0x00, 0x69, 0x00, 0x74, 0x00, 0x68, 0x00, 0x75, 0x00, 0x62, 0x00, 0x2e, 0x00, 0x63, 0x00, 0x6f, 0x00, 0x6d, 0x00,
        0x00, 0x00, 0x1a, 0x00
    ];
    assert(item.length == 0x60);
    auto f = decodeFileEntry(item);
    assert(f.isFileEntry && f.primaryName == "github.com" && f.longName == "github.com", f.primaryName ~ "|" ~ f.longName);
    auto n = renameComponent(item, "github");
    auto g = decodeFileEntry(n);
    assert(g.primaryName == "github" && g.longName == "github", g.primaryName ~ "|" ~ g.longName);
    assert(rd16(n, 0) == n.length);
    assert(rd16(n, n.length - 2) == g.extOffset);
    // round trip back to original
    auto back = renameComponent(n, "github.com");
    assert(back == item, "round trip");

    // Full PIDL: root + drive + code + github.com + dev-centr
    ubyte[] pidl;
    pidl ~= cast(ubyte[])[0x14, 0x00, 0x1f, 0x50, 0xe0, 0x4f, 0xd0, 0x20, 0xea, 0x3a, 0x69, 0x10, 0xa2, 0xd8, 0x08, 0x00, 0x2b, 0x30, 0x30, 0x9d];
    pidl ~= cast(ubyte[])[0x19, 0x00, 0x2f, 0x5a, 0x3a, 0x5c, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    pidl ~= item;
    pidl ~= cast(ubyte[])[0, 0];
    auto p = parsePidl(pidl);
    assert(p.wellFormed && p.items.length == 3);
    auto rp = resolvePidlPath(p);
    assert(rp.known && rp.path == `Z:\github.com`, rp.path);
    auto rr = rewritePidl(pidl, [makeRule(`Z:\github.com`, `Z:\github`)]);
    assert(rr.changed && rr.after == `Z:\github`);
    auto rp2 = resolvePidlPath(parsePidl(rr.data));
    assert(rp2.path == `Z:\github`, rp2.path);
    auto rr2 = rewritePidl(pidl, [makeRule(`Z:\other`, `Z:\x`)]);
    assert(!rr2.changed);
}
