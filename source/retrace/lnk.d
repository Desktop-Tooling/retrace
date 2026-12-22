/// Windows shell link (.lnk) parsing and path rewriting for Retrace.
///
/// A .lnk stores its target three ways: the IDList (a PIDL), the LinkInfo block (local base
/// path, ANSI and/or Unicode, plus a common path suffix), and optional relative-path / working-dir
/// strings. Retrace rewrites all of them so Explorer's Recent folder, jump lists, and pinned
/// shortcuts agree on the new path.
module retrace.lnk;

import retrace.paths;
import retrace.pidl : rd16, wr16, rewritePidl;
import std.array : appender;

private immutable ubyte[16] lnkClsid = [0x01, 0x14, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46];

enum : uint
{
    HasLinkTargetIDList = 0x01,
    HasLinkInfo = 0x02,
    HasName = 0x04,
    HasRelativePath = 0x08,
    HasWorkingDir = 0x10,
    HasArguments = 0x20,
    HasIconLocation = 0x40,
    IsUnicode = 0x80,
}

uint rd32(const(ubyte)[] b, size_t o) @safe nothrow @nogc
{
    return cast(uint) rd16(b, o) | (cast(uint) rd16(b, o + 2) << 16);
}

void wr32(ubyte[] b, size_t o, uint v) @safe nothrow @nogc
{
    wr16(b, o, cast(ushort)(v & 0xffff));
    wr16(b, o + 2, cast(ushort)(v >> 16));
}

bool isLnk(const(ubyte)[] b) @safe nothrow @nogc
{
    return b.length >= 76 && rd32(b, 0) == 0x4c && b[4 .. 20] == lnkClsid[];
}

private string utf16z(const(ubyte)[] b, size_t o, size_t limit) @safe
{
    import std.utf : toUTF8;
    wstring w;
    size_t i = o;
    while (i + 1 < limit && !(b[i] == 0 && b[i + 1] == 0))
    {
        w ~= cast(wchar) rd16(b, i);
        i += 2;
    }
    return toUTF8(w);
}

private string ansiz(const(ubyte)[] b, size_t o, size_t limit) @safe
{
    size_t e = o;
    while (e < limit && b[e] != 0) e++;
    // LinkInfo ANSI strings use the system code page; paths we rewrite are ASCII.
    return cast(string) b[o .. e].idup;
}

private ubyte[] toUtf16z(string s) @safe
{
    import std.utf : toUTF16;
    auto w = toUTF16(s);
    auto o = new ubyte[w.length * 2 + 2];
    foreach (i, c; w)
        wr16(o, i * 2, c);
    return o;
}

struct LnkInfo
{
    bool valid;
    uint flags;
    string localBasePath;
    string commonPathSuffix;
    string relativePath;
    string workingDir;
    string arguments;
    string idListPath; /// filled by caller if needed
}

/// Target path as Explorer would show it: LinkInfo local base path + suffix, else relative path.
string lnkTarget(const LnkInfo i) @safe
{
    if (i.localBasePath.length)
    {
        string s = i.localBasePath;
        if (i.commonPathSuffix.length)
        {
            if (s.length && s[$ - 1] != '\\') s ~= '\\';
            s ~= i.commonPathSuffix;
        }
        return s;
    }
    return i.relativePath;
}

private struct LinkInfoView
{
    size_t start;
    size_t size;
    size_t headerSize;
    uint flags;
}

LnkInfo parseLnk(const(ubyte)[] b) @safe
{
    LnkInfo r;
    if (!isLnk(b)) return r;
    r.valid = true;
    r.flags = rd32(b, 20);
    size_t off = 76;
    if (r.flags & HasLinkTargetIDList)
    {
        if (off + 2 > b.length) return r;
        off += 2 + rd16(b, off);
    }
    if ((r.flags & HasLinkInfo) && off + 4 <= b.length)
    {
        const sz = rd32(b, off);
        if (sz >= 0x1c && off + sz <= b.length)
        {
            auto li = b[off .. off + sz];
            const hdr = rd32(li, 4);
            const lif = rd32(li, 8);
            if (lif & 1)
            {
                const lbp = rd32(li, 16);
                bool gotUni = false;
                if (hdr >= 0x24 && li.length >= 0x24)
                {
                    const lbpu = rd32(li, 28);
                    if (lbpu > 0 && lbpu < li.length)
                    {
                        r.localBasePath = utf16z(li, lbpu, li.length);
                        gotUni = true;
                    }
                }
                if (!gotUni && lbp < li.length)
                    r.localBasePath = ansiz(li, lbp, li.length);
                const cps = rd32(li, 20);
                if (cps < li.length)
                    r.commonPathSuffix = ansiz(li, cps, li.length);
                if (hdr >= 0x24 && li.length >= 0x24)
                {
                    const cpsu = rd32(li, 32);
                    if (cpsu > 0 && cpsu < li.length)
                        r.commonPathSuffix = utf16z(li, cpsu, li.length);
                }
            }
            off += sz;
        }
    }
    string[5] strs;
    foreach (i, bit; [HasName, HasRelativePath, HasWorkingDir, HasArguments, HasIconLocation])
    {
        if (!(r.flags & bit)) continue;
        if (off + 2 > b.length) break;
        const cnt = rd16(b, off);
        if (r.flags & IsUnicode)
        {
            if (off + 2 + cnt * 2 > b.length) break;
            import std.utf : toUTF8;
            wstring w;
            foreach (k; 0 .. cnt) w ~= cast(wchar) rd16(b, off + 2 + k * 2);
            strs[i] = toUTF8(w);
            off += 2 + cnt * 2;
        }
        else
        {
            if (off + 2 + cnt > b.length) break;
            strs[i] = cast(string) b[off + 2 .. off + 2 + cnt].idup;
            off += 2 + cnt;
        }
    }
    r.relativePath = strs[1];
    r.workingDir = strs[2];
    r.arguments = strs[3];
    return r;
}

struct LnkRewrite
{
    ubyte[] data;
    bool changed;
    string before;
    string after;
    string[] notes;
}

/// Rewrite a .lnk. Returns the new bytes (same as input when nothing changed).
LnkRewrite rewriteLnk(const(ubyte)[] b, const(RenameRule)[] rules) @safe
{
    LnkRewrite res;
    res.data = b.dup;
    auto info = parseLnk(b);
    if (!info.valid) { res.notes ~= "not a shell link"; return res; }
    res.before = lnkTarget(info);

    const flags = rd32(b, 20);
    auto o = appender!(ubyte[])();
    o.put(b[0 .. 76]);
    size_t off = 76;

    // IDList
    if (flags & HasLinkTargetIDList)
    {
        const idl = rd16(b, off);
        auto idBytes = b[off + 2 .. off + 2 + idl];
        // The IDList stored in a .lnk includes its terminating 00 00.
        auto pr = rewritePidl(idBytes, rules);
        if (pr.changed)
        {
            auto nb = pr.data;
            ubyte[2] l;
            wr16(l, 0, cast(ushort) nb.length);
            o.put(l[]);
            o.put(nb);
            res.changed = true;
        }
        else
            o.put(b[off .. off + 2 + idl]);
        off += 2 + idl;
    }

    // LinkInfo
    if ((flags & HasLinkInfo) && off + 4 <= b.length)
    {
        const sz = rd32(b, off);
        auto li = b[off .. off + sz];
        auto nli = rewriteLinkInfo(li, rules);
        if (nli != li) res.changed = true;
        o.put(nli);
        off += sz;
    }

    // StringData: name, relative path, working dir, arguments, icon location
    foreach (i, bit; [HasName, HasRelativePath, HasWorkingDir, HasArguments, HasIconLocation])
    {
        if (!(flags & bit)) continue;
        const cnt = rd16(b, off);
        const bytes = (flags & IsUnicode) ? cnt * 2 : cnt;
        auto raw = b[off + 2 .. off + 2 + bytes];
        string s;
        if (flags & IsUnicode)
        {
            import std.utf : toUTF8;
            wstring w;
            foreach (k; 0 .. cnt) w ~= cast(wchar) rd16(raw, k * 2);
            s = toUTF8(w);
        }
        else
            s = cast(string) raw.idup;
        auto rw = rewriteText(s, rules);
        if (rw.count && i != 0) // never rewrite the description ("name")
        {
            res.changed = true;
            if (flags & IsUnicode)
            {
                import std.utf : toUTF16;
                auto w = toUTF16(rw.text);
                ubyte[2] l;
                wr16(l, 0, cast(ushort) w.length);
                o.put(l[]);
                foreach (c; w) { ubyte[2] t; wr16(t, 0, c); o.put(t[]); }
            }
            else
            {
                ubyte[2] l;
                wr16(l, 0, cast(ushort) rw.text.length);
                o.put(l[]);
                o.put(cast(const(ubyte)[]) rw.text);
            }
        }
        else
            o.put(b[off .. off + 2 + bytes]);
        off += 2 + bytes;
    }
    o.put(b[off .. $]); // ExtraData
    if (res.changed)
        res.data = o.data;
    res.after = lnkTarget(parseLnk(res.data));
    return res;
}

/// Rebuild a LinkInfo block with rewritten paths. Offsets are recomputed from scratch.
private ubyte[] rewriteLinkInfo(const(ubyte)[] li, const(RenameRule)[] rules) @safe
{
    if (li.length < 0x1c) return li.dup;
    const hdr = rd32(li, 4);
    const lif = rd32(li, 8);
    if (!(lif & 1)) return li.dup; // volume on remote share only; network paths unsupported
    const volOff = rd32(li, 12);
    const lbpOff = rd32(li, 16);
    const cpsOff = rd32(li, 0x18);
    uint lbpuOff = 0, cpsuOff = 0;
    if (hdr >= 0x24 && li.length >= 0x24)
    {
        lbpuOff = rd32(li, 28);
        cpsuOff = rd32(li, 32);
    }

    string local = lbpOff < li.length ? ansiz(li, lbpOff, li.length) : "";
    string suffix = cpsOff < li.length ? ansiz(li, cpsOff, li.length) : "";
    string localU = (lbpuOff && lbpuOff < li.length) ? utf16z(li, lbpuOff, li.length) : "";
    string suffixU = (cpsuOff && cpsuOff < li.length) ? utf16z(li, cpsuOff, li.length) : "";

    auto r1 = rewriteText(local, rules);
    auto r2 = rewriteText(suffix, rules);
    auto r3 = rewriteText(localU, rules);
    auto r4 = rewriteText(suffixU, rules);
    if (r1.count + r2.count + r3.count + r4.count == 0)
        return li.dup;

    // VolumeID block is copied verbatim.
    size_t volEnd = volOff;
    if (volOff < li.length)
        volEnd = volOff + rd32(li, volOff);
    auto vol = (volOff < li.length && volEnd <= li.length) ? li[volOff .. volEnd] : null;

    const headerLen = hdr >= 0x24 ? 0x24 : 0x1c;
    auto o = appender!(ubyte[])();
    o.put(li[0 .. headerLen]);
    const newVolOff = headerLen;
    o.put(vol);
    const newLbp = o.data.length;
    o.put(cast(const(ubyte)[]) r1.text);
    o.put(cast(ubyte) 0);
    // CommonNetworkRelativeLink if present (flag bit 2): copy verbatim.
    const uint cnrlOff = rd32(li, 0x14);
    uint newCnrl = 0;
    if ((lif & 2) && cnrlOff && cnrlOff < li.length)
    {
        const csz = rd32(li, cnrlOff);
        if (cnrlOff + csz <= li.length)
        {
            newCnrl = cast(uint) o.data.length;
            o.put(li[cnrlOff .. cnrlOff + csz]);
        }
    }
    const newCps = o.data.length;
    o.put(cast(const(ubyte)[]) r2.text);
    o.put(cast(ubyte) 0);
    uint newLbpu = 0, newCpsu = 0;
    if (headerLen >= 0x24)
    {
        if (lbpuOff)
        {
            newLbpu = cast(uint) o.data.length;
            o.put(toUtf16z(r3.text));
        }
        if (cpsuOff)
        {
            newCpsu = cast(uint) o.data.length;
            o.put(toUtf16z(r4.text));
        }
    }
    auto d = o.data;
    wr32(d, 0, cast(uint) d.length);
    wr32(d, 12, cast(uint) newVolOff);
    wr32(d, 16, cast(uint) newLbp);
    wr32(d, 0x14, newCnrl);
    wr32(d, 0x18, cast(uint) newCps);
    if (headerLen >= 0x24)
    {
        wr32(d, 28, newLbpu);
        wr32(d, 32, newCpsu);
    }
    return d;
}
