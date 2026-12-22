/// Jump lists and DestList handling for Retrace.
module retrace.jumplist;

import retrace.cfb;
import retrace.lnk;
import retrace.paths;
import retrace.pidl : rd16, wr16, rewritePidl;
import std.array : appender;

/// Length in bytes of the shell link stored at the start of `b`, or 0 if it is not a link.
size_t lnkLength(const(ubyte)[] b) @safe
{
    if (!isLnk(b)) return 0;
    const flags = rd32(b, 20);
    size_t off = 76;
    if (flags & HasLinkTargetIDList)
    {
        if (off + 2 > b.length) return 0;
        off += 2 + rd16(b, off);
    }
    if (flags & HasLinkInfo)
    {
        if (off + 4 > b.length) return 0;
        off += rd32(b, off);
    }
    foreach (bit; [HasName, HasRelativePath, HasWorkingDir, HasArguments, HasIconLocation])
    {
        if (!(flags & bit)) continue;
        if (off + 2 > b.length) return 0;
        const cnt = rd16(b, off);
        off += 2 + ((flags & IsUnicode) ? cnt * 2 : cnt);
    }
    // ExtraData blocks: size (4) + signature (4) ... ends with size < 4
    while (off + 4 <= b.length)
    {
        const sz = rd32(b, off);
        if (sz < 4) { off += 4; break; }
        off += sz;
    }
    return off <= b.length ? off : b.length;
}

struct StoreRewrite
{
    ubyte[] data;
    size_t changed;
    string[] befores;
    string[] afters;
}

/// Rewrite every embedded shell link in a customDestinations-ms file.
StoreRewrite rewriteCustomDestinations(const(ubyte)[] b, const(RenameRule)[] rules) @safe
{
    StoreRewrite r;
    auto o = appender!(ubyte[])();
    size_t i = 0;
    size_t copied = 0;
    while (i + 76 <= b.length)
    {
        if (isLnk(b[i .. $]))
        {
            const len = lnkLength(b[i .. $]);
            if (len >= 76)
            {
                o.put(b[copied .. i]);
                auto lr = rewriteLnk(b[i .. i + len], rules);
                if (lr.changed)
                {
                    r.changed++;
                    r.befores ~= lr.before;
                    r.afters ~= lr.after;
                }
                o.put(lr.data);
                i += len;
                copied = i;
                continue;
            }
        }
        i++;
    }
    o.put(b[copied .. $]);
    r.data = o.data;
    return r;
}

/// DestList stream (automaticDestinations). Entries carry a UTF-16 path with a character count.
/// Header is 32 bytes; version 1 entries have 114 bytes of fixed data before the count, later
/// versions add 4 bytes (v2+) and 8 more (v4+).
StoreRewrite rewriteDestList(const(ubyte)[] b, const(RenameRule)[] rules) @safe
{
    StoreRewrite r;
    r.data = b.dup;
    if (b.length < 32) return r;
    const ver = rd32(b, 0);
    size_t fixedLen = 114;
    if (ver >= 2) fixedLen += 4;
    if (ver >= 4) fixedLen += 8;
    auto o = appender!(ubyte[])();
    o.put(b[0 .. 32]);
    size_t off = 32;
    bool changedAny = false;
    while (off + fixedLen + 2 <= b.length)
    {
        const nchars = rd16(b, off + fixedLen);
        const pstart = off + fixedLen + 2;
        const pend = pstart + nchars * 2;
        if (pend > b.length) break;
        import std.utf : toUTF8;
        wstring w;
        foreach (k; 0 .. nchars) w ~= cast(wchar) rd16(b, pstart + k * 2);
        auto path = toUTF8(w);
        auto rw = rewriteText(path, rules);
        o.put(b[off .. off + fixedLen]);
        if (rw.count)
        {
            import std.utf : toUTF16;
            auto nw = toUTF16(rw.text);
            ubyte[2] t;
            wr16(t, 0, cast(ushort) nw.length);
            o.put(t[]);
            foreach (c; nw) { ubyte[2] u; wr16(u, 0, c); o.put(u[]); }
            r.changed++;
            r.befores ~= path;
            r.afters ~= rw.text;
            changedAny = true;
        }
        else
            o.put(b[off + fixedLen .. pend]);
        // v? entries may be followed by extra bytes? Assume tightly packed; pinned data is not trailing.
        off = pend;
    }
    if (off < b.length)
        o.put(b[off .. $]);
    if (changedAny)
        r.data = o.data;
    return r;
}

/// Rewrite an automaticDestinations-ms compound file.
StoreRewrite rewriteAutomaticDestinations(const(ubyte)[] b, const(RenameRule)[] rules) @trusted
{
    StoreRewrite r;
    r.data = b.dup;
    CfbFile cfb;
    try cfb = new CfbFile(b);
    catch (Exception) { return r; }
    bool changed = false;
    foreach (ref e; cfb.entries)
    {
        if (e.type != 2) continue;
        if (e.name == "DestList")
        {
            auto dr = rewriteDestList(e.data, rules);
            if (dr.changed)
            {
                e.data = dr.data;
                r.changed += dr.changed;
                r.befores ~= dr.befores;
                r.afters ~= dr.afters;
                changed = true;
            }
            continue;
        }
        if (!isLnk(e.data)) continue;
        auto lr = rewriteLnk(e.data, rules);
        if (lr.changed)
        {
            e.data = lr.data;
            r.changed++;
            r.befores ~= lr.before;
            r.afters ~= lr.after;
            changed = true;
        }
    }
    if (changed)
        r.data = writeCfb(cfb.entries);
    return r;
}
