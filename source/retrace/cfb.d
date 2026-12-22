/// Compound File Binary (OLE structured storage) reader/writer for automatic jump lists
/// (`*.automaticDestinations-ms`). Reads every stream, and writes a fresh compact file that keeps
/// each stream's name and tree order. Streams smaller than 4096 bytes live in the mini stream.
module retrace.cfb;

import retrace.pidl : rd16, wr16;
import retrace.lnk : rd32, wr32;

private enum uint FREE = 0xFFFFFFFF;
private enum uint ENDC = 0xFFFFFFFE;
private enum uint FATSECT = 0xFFFFFFFD;
private enum uint DIFSECT = 0xFFFFFFFC;
private enum size_t SSZ = 512;
private enum size_t MSZ = 64;
private enum uint CUTOFF = 4096;

struct CfbEntry
{
    string name;
    ubyte type; /// 1 storage, 2 stream, 5 root
    uint left, right, child;
    ubyte[] data;
    uint start;
    ulong size;
    ubyte[128] raw;
}

class CfbFile
{
    CfbEntry[] entries;

    private const(ubyte)[] d;
    private uint[] fat;
    private uint[] minifat;
    private ubyte[] ministream;
    private size_t ssz;
    private uint cutoff;

    this(const(ubyte)[] data)
    {
        d = data;
        parse();
    }

    private const(ubyte)[] sector(uint s) const
    {
        const off = 512 + cast(size_t) s * ssz;
        if (off + ssz > d.length) return null;
        return d[off .. off + ssz];
    }

    private uint[] chain(uint s, const(uint)[] table) const
    {
        uint[] out_;
        bool[uint] seen;
        while (s != ENDC && s != FREE && s < table.length && s !in seen)
        {
            seen[s] = true;
            out_ ~= s;
            s = table[s];
        }
        return out_;
    }

    private ubyte[] fatBytes(uint start, ulong size) const
    {
        ubyte[] o;
        foreach (s; chain(start, fat))
            o ~= sector(s);
        if (o.length > size) o = o[0 .. cast(size_t) size];
        return o;
    }

    private void parse()
    {
        if (d.length < 512 || d[0 .. 8] != cast(const(ubyte)[])[0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1])
            throw new Exception("not a compound file");
        ssz = 1 << rd16(d, 30);
        const nfat = rd32(d, 44);
        const dirstart = rd32(d, 48);
        cutoff = rd32(d, 56);
        const minifatstart = rd32(d, 60);
        uint difstart = rd32(d, 68);
        const ndif = rd32(d, 72);
        uint[] difat;
        foreach (i; 0 .. 109)
            difat ~= rd32(d, 76 + i * 4);
        uint s = difstart;
        foreach (_; 0 .. ndif)
        {
            if (s == ENDC || s == FREE) break;
            auto sec = sector(s);
            if (sec.length == 0) break;
            foreach (i; 0 .. ssz / 4 - 1)
                difat ~= rd32(sec, i * 4);
            s = rd32(sec, ssz - 4);
        }
        size_t cnt = 0;
        foreach (fs; difat)
        {
            if (fs == FREE || fs == ENDC) continue;
            if (cnt >= nfat) break;
            cnt++;
            auto sec = sector(fs);
            foreach (i; 0 .. ssz / 4)
                fat ~= rd32(sec, i * 4);
        }
        foreach (ms; chain(minifatstart, fat))
        {
            auto sec = sector(ms);
            foreach (i; 0 .. ssz / 4)
                minifat ~= rd32(sec, i * 4);
        }
        auto dir = fatBytes(dirstart, ulong.max);
        foreach (i; 0 .. dir.length / 128)
        {
            auto e = dir[i * 128 .. i * 128 + 128];
            CfbEntry ce;
            ce.raw = e[0 .. 128];
            const nl = rd16(e, 64);
            import std.utf : toUTF8;
            wstring w;
            for (size_t k = 0; k + 1 < (nl >= 2 ? nl - 2 : 0); k += 2)
                w ~= cast(wchar) rd16(e, k);
            ce.name = toUTF8(w);
            ce.type = e[66];
            ce.left = rd32(e, 68);
            ce.right = rd32(e, 72);
            ce.child = rd32(e, 76);
            ce.start = rd32(e, 116);
            ce.size = rd32(e, 120) | (cast(ulong) rd32(e, 124) << 32);
            entries ~= ce;
        }
        if (entries.length == 0) throw new Exception("empty compound file");
        ministream = fatBytes(entries[0].start, entries[0].size);
        foreach (ref e; entries)
        {
            if (e.type != 2) continue;
            if (e.size < cutoff)
            {
                ubyte[] o;
                foreach (m; chain(e.start, minifat))
                {
                    const off = cast(size_t) m * MSZ;
                    if (off + MSZ <= ministream.length)
                        o ~= ministream[off .. off + MSZ];
                }
                e.data = o.length > e.size ? o[0 .. cast(size_t) e.size] : o;
            }
            else
                e.data = fatBytes(e.start, e.size);
        }
    }

    CfbEntry* find(string name)
    {
        foreach (ref e; entries)
            if (e.type == 2 && e.name == name) return &e;
        return null;
    }
}

private void putName(ubyte[] e, string name)
{
    import std.utf : toUTF16;
    auto w = toUTF16(name);
    foreach (i, c; w)
        wr16(e, i * 2, c);
    wr16(e, 64, cast(ushort)((w.length + 1) * 2));
}

/// Serialize entries (entry 0 is root) into a compact compound file.
ubyte[] writeCfb(const(CfbEntry)[] entries)
{
    // Lay out mini stream and regular streams.
    ubyte[] mini;
    uint[] minifat;
    struct Place { uint start; }
    uint[] streamStart = new uint[entries.length];
    ulong[] streamSize = new ulong[entries.length];
    ubyte[] big;
    uint bigSectors = 0; // counted later
    struct BigStream { size_t idx; ubyte[] data; }
    BigStream[] bigs;
    foreach (i, e; entries)
    {
        streamStart[i] = ENDC;
        if (e.type != 2) continue;
        streamSize[i] = e.data.length;
        if (e.data.length == 0) continue;
        if (e.data.length < CUTOFF)
        {
            const first = cast(uint)(mini.length / MSZ);
            streamStart[i] = first;
            auto data = e.data.dup;
            while (data.length % MSZ) data ~= 0;
            const n = data.length / MSZ;
            foreach (k; 0 .. n)
                minifat ~= (k + 1 < n) ? cast(uint)(first + k + 1) : ENDC;
            mini ~= data;
        }
        else
            bigs ~= BigStream(i, e.data.dup);
    }
    while (mini.length % SSZ) mini ~= 0;
    while (minifat.length % (SSZ / 4)) minifat ~= FREE;

    // Sector plan: [directory][minifat][ministream][big streams][fat][difat]
    const dirBytes = entries.length * 128;
    const dirSectors = (dirBytes + SSZ - 1) / SSZ;
    const minifatSectors = minifat.length * 4 / SSZ;
    const miniSectors = mini.length / SSZ;

    uint next = 0;
    const dirStart = next; next += cast(uint) dirSectors;
    const minifatStart = minifatSectors ? next : ENDC; next += cast(uint) minifatSectors;
    const miniStart = miniSectors ? next : ENDC; next += cast(uint) miniSectors;
    foreach (b; bigs)
    {
        streamStart[b.idx] = next;
        auto len = b.data.length;
        next += cast(uint)((len + SSZ - 1) / SSZ);
    }
    const dataSectors = next;

    // FAT size: solve iteratively
    size_t fatSectors = 1, difSectors = 0;
    while (true)
    {
        const total = dataSectors + fatSectors + difSectors;
        const needFat = (total + SSZ / 4 - 1) / (SSZ / 4);
        size_t needDif = 0;
        if (needFat > 109)
            needDif = (needFat - 109 + (SSZ / 4 - 2)) / (SSZ / 4 - 1);
        if (needFat == fatSectors && needDif == difSectors) break;
        fatSectors = needFat;
        difSectors = needDif;
    }
    const fatStart = dataSectors;
    const difStart = difSectors ? fatStart + cast(uint) fatSectors : ENDC;

    uint[] fat;
    void chainRange(uint start, size_t n)
    {
        foreach (k; 0 .. n)
            fat ~= (k + 1 < n) ? cast(uint)(start + k + 1) : ENDC;
    }
    chainRange(dirStart, dirSectors);
    if (minifatSectors) chainRange(minifatStart, minifatSectors);
    if (miniSectors) chainRange(miniStart, miniSectors);
    foreach (b; bigs)
        chainRange(streamStart[b.idx], (b.data.length + SSZ - 1) / SSZ);
    foreach (_; 0 .. fatSectors) fat ~= FATSECT;
    foreach (_; 0 .. difSectors) fat ~= DIFSECT;
    while (fat.length % (SSZ / 4)) fat ~= FREE;

    // Directory
    ubyte[] dir;
    foreach (i, e; entries)
    {
        ubyte[] r = e.raw[].dup;
        if (e.type == 5)
        {
            wr32(r, 116, miniSectors ? miniStart : ENDC);
            wr32(r, 120, cast(uint) (miniSectors ? countMiniBytes(entries) : 0));
            wr32(r, 124, 0);
        }
        else if (e.type == 2)
        {
            wr32(r, 116, e.data.length ? streamStart[i] : ENDC);
            wr32(r, 120, cast(uint)(e.data.length & 0xffffffff));
            wr32(r, 124, cast(uint)(cast(ulong) e.data.length >> 32));
        }
        dir ~= r;
    }
    while (dir.length % SSZ)
    {
        // unused directory entries are zeroed with FREE links
        ubyte[128] z;
        wr32(z, 68, FREE); wr32(z, 72, FREE); wr32(z, 76, FREE);
        dir ~= z[];
    }

    ubyte[] out_ = new ubyte[512];
    out_[0 .. 8] = [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1];
    wr16(out_, 24, 0x003e);
    wr16(out_, 26, 3);
    wr16(out_, 28, 0xfffe);
    wr16(out_, 30, 9);
    wr16(out_, 32, 6);
    wr32(out_, 44, cast(uint) fatSectors);
    wr32(out_, 48, dirStart);
    wr32(out_, 56, CUTOFF);
    wr32(out_, 60, minifatStart);
    wr32(out_, 64, cast(uint) minifatSectors);
    wr32(out_, 68, difStart);
    wr32(out_, 72, cast(uint) difSectors);
    foreach (i; 0 .. 109)
    {
        uint v = FREE;
        if (i < fatSectors) v = fatStart + cast(uint) i;
        wr32(out_, 76 + i * 4, v);
    }
    out_ ~= dir;
    foreach (x; minifat) { ubyte[4] t; wr32(t, 0, x); out_ ~= t[]; }
    out_ ~= mini;
    foreach (b; bigs)
    {
        auto data = b.data.dup;
        while (data.length % SSZ) data ~= 0;
        out_ ~= data;
    }
    foreach (x; fat) { ubyte[4] t; wr32(t, 0, x); out_ ~= t[]; }
    if (difSectors)
    {
        uint[] difFatSectors;
        foreach (i; 109 .. fatSectors) difFatSectors ~= fatStart + cast(uint) i;
        size_t p = 0;
        foreach (ds; 0 .. difSectors)
        {
            foreach (k; 0 .. SSZ / 4 - 1)
            {
                ubyte[4] t;
                wr32(t, 0, p < difFatSectors.length ? difFatSectors[p] : FREE);
                p++;
                out_ ~= t[];
            }
            ubyte[4] t;
            wr32(t, 0, ds + 1 < difSectors ? difStart + cast(uint) ds + 1 : ENDC);
            out_ ~= t[];
        }
    }
    return out_;
}

private size_t countMiniBytes(const(CfbEntry)[] entries)
{
    size_t n = 0;
    foreach (e; entries)
        if (e.type == 2 && e.data.length && e.data.length < CUTOFF)
        {
            auto l = e.data.length;
            while (l % MSZ) l++;
            n += l;
        }
    return n;
}
