/// Registry access for Retrace: live HKCU reads, `.reg` export parsing (offline copies), and
/// writes that only ever go to an explicitly chosen offline target.
module retrace.regstore;

import retrace.pidl : rd16, wr16;
import std.array : appender, split;
import std.string : strip, toLower, startsWith, replace;

enum RegKind
{
    binary,
    dword,
    sz,
    other
}

struct RegValue
{
    string key; /// full key path, e.g. HKEY_CURRENT_USER\Software\...
    string name;
    RegKind kind;
    ubyte[] data; /// raw bytes (UTF-16LE for sz)
    uint dword;
    string typeTag; /// original hex(...) tag for odd types
}

private string utf16leToString(const(ubyte)[] b) @safe
{
    import std.utf : toUTF8;
    wstring w;
    for (size_t i = 0; i + 1 < b.length; i += 2)
    {
        const c = rd16(b, i);
        if (c == 0) break;
        w ~= cast(wchar) c;
    }
    return toUTF8(w);
}

string regText(const(ubyte)[] data) @trusted
{
    version (Windows)
    {
        import core.sys.windows.windows;
        auto b = cast(const(ubyte)[]) data;
        bool utf16 = b.length >= 2 && ((b[0] == 0xff && b[1] == 0xfe));
        if (utf16)
            return utf16leToString(b[2 .. $] ~ cast(ubyte[])[0, 0]);
        if (b.length >= 3 && b[0] == 0xef && b[1] == 0xbb && b[2] == 0xbf)
            return cast(string) b[3 .. $].idup;
        // assume UTF-8 if valid, else ACP
        import std.utf : validate, UTFException;
        try { auto s = cast(string) b.idup; validate(s); return s; }
        catch (UTFException) {}
        auto w = new wchar[b.length * 2 + 2];
        const n = MultiByteToWideChar(CP_ACP, 0, cast(const(char)*) b.ptr, cast(int) b.length, w.ptr, cast(int) w.length);
        import std.utf : toUTF8;
        return toUTF8(w[0 .. n]);
    }
    else
        return cast(string) data.idup;
}

private bool quotesBalanced(string t) @safe nothrow @nogc
{
    size_t q = 0;
    for (size_t i = 0; i < t.length; i++)
    {
        if (t[i] == '\\') { i++; continue; }
        if (t[i] == '"') q++;
    }
    return q % 2 == 0;
}

/// Parse a `reg export` file (UTF-16LE or UTF-8).
RegValue[] parseRegFile(const(ubyte)[] bytes) @trusted
{
    auto text = regText(bytes).replace("\r\n", "\n");
    // join continuation lines
    text = text.replace("\\\n", "");
    RegValue[] out_;
    string key;
    // REG_SZ values that contain line breaks are exported across several physical lines and end
    // with a line that is just the closing quote. Join those into one logical line.
    string[] logical;
    {
        auto phys = splitLines(text);
        for (size_t k = 0; k < phys.length; k++)
        {
            auto l = phys[k];
            auto t = l.strip;
            if (t.length && (t[0] == '"' || t[0] == '@') && !quotesBalanced(t))
            {
                while (k + 1 < phys.length)
                {
                    k++;
                    l ~= "\n" ~ phys[k];
                    if (phys[k].strip == "\"") break;
                }
            }
            logical ~= l;
        }
    }
    foreach (lineRaw; logical)
    {
        auto line = lineRaw.strip;
        if (line.length == 0 || line.startsWith("Windows Registry Editor") || line.startsWith("REGEDIT4"))
            continue;
        if (line[0] == '[')
        {
            key = line[1 .. $];
            if (key.length && key[$ - 1] == ']') key = key[0 .. $ - 1];
            if (key.startsWith("-")) key = key[1 .. $];
            continue;
        }
        // name=value
        string name;
        string val;
        if (line[0] == '"')
        {
            size_t i = 1;
            auto nb = appender!string();
            while (i < line.length)
            {
                if (line[i] == '\\' && i + 1 < line.length) { nb.put(line[i + 1]); i += 2; continue; }
                if (line[i] == '"') break;
                nb.put(line[i]);
                i++;
            }
            name = nb.data;
            if (i + 1 > line.length) continue;
            auto rest = line[i + 1 .. $].strip;
            if (!rest.startsWith("=")) continue;
            val = rest[1 .. $];
        }
        else if (line[0] == '@')
        {
            name = "";
            auto rest = line[1 .. $].strip;
            if (!rest.startsWith("=")) continue;
            val = rest[1 .. $];
        }
        else continue;

        RegValue v;
        v.key = key;
        v.name = name;
        if (val.startsWith("hex"))
        {
            auto colon = indexOfByte(val, ':');
            auto tag = colon >= 0 ? val[0 .. colon] : val;
            v.typeTag = tag;
            if (tag == "hex") v.kind = RegKind.binary;
            else v.kind = RegKind.other;
            if (colon >= 0)
                v.data = parseHexList(val[colon + 1 .. $]);
            if (tag == "hex(4)" && v.data.length == 4)
            {
                v.kind = RegKind.dword;
                v.dword = cast(uint) rd16(v.data, 0) | (cast(uint) rd16(v.data, 2) << 16);
            }
        }
        else if (val.startsWith("dword:"))
        {
            v.kind = RegKind.dword;
            v.dword = parseHex(val[6 .. $]);
        }
        else if (val.length && val[0] == '"')
        {
            v.kind = RegKind.sz;
            auto sb = appender!string();
            size_t i = 1;
            while (i < val.length)
            {
                if (val[i] == '\\' && i + 1 < val.length) { sb.put(val[i + 1]); i += 2; continue; }
                if (val[i] == '"') break;
                sb.put(val[i]);
                i++;
            }
            import std.utf : toUTF16;
            foreach (c; toUTF16(sb.data)) { ubyte[2] t; wr16(t, 0, c); v.data ~= t[]; }
            v.data ~= cast(ubyte[])[0, 0];
        }
        else
        {
            v.kind = RegKind.other;
        }
        out_ ~= v;
    }
    return out_;
}

private ptrdiff_t indexOfByte(string s, char c) @safe nothrow @nogc
{
    foreach (i, ch; s) if (ch == c) return i;
    return -1;
}

private string[] splitLines(string s) @safe
{
    import std.array : split;
    return s.split("\n");
}

private uint parseHex(string s) @safe
{
    uint v = 0;
    foreach (c; s.strip)
    {
        v <<= 4;
        if (c >= '0' && c <= '9') v |= c - '0';
        else if (c >= 'a' && c <= 'f') v |= c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') v |= c - 'A' + 10;
    }
    return v;
}

private ubyte[] parseHexList(string s) @safe
{
    ubyte[] o;
    foreach (part; s.split(","))
    {
        import std.array : replace;
        auto p = part.replace(" ", "").replace("\t", "").replace("\r", "").strip;
        if (p.length == 0) continue;
        o ~= cast(ubyte) parseHex(p);
    }
    return o;
}

private string hexList(const(ubyte)[] b) @safe
{
    import std.format : format;
    auto o = appender!string();
    foreach (i, x; b)
    {
        if (i) o.put(",");
        o.put(format("%02x", x));
    }
    return o.data;
}

private string quoteName(string n) @safe
{
    return "\"" ~ n.replace("\\", "\\\\").replace("\"", "\\\"") ~ "\"";
}

/// Serialize values back to a UTF-16LE .reg file with BOM (same format `reg export` writes).
ubyte[] writeRegFile(const(RegValue)[] vals) @safe
{
    import std.format : format;
    import std.utf : toUTF16;
    string[] keys;
    bool[string] seen;
    foreach (v; vals)
        if (v.key !in seen) { seen[v.key] = true; keys ~= v.key; }
    auto o = appender!string();
    o.put("Windows Registry Editor Version 5.00\r\n");
    foreach (k; keys)
    {
        o.put("\r\n[" ~ k ~ "]\r\n");
        foreach (v; vals)
        {
            if (v.key != k) continue;
            string line = (v.name.length ? quoteName(v.name) : "@") ~ "=";
            final switch (v.kind)
            {
            case RegKind.binary:
            case RegKind.other:
                line ~= (v.kind == RegKind.binary ? "hex:" : v.typeTag ~ ":") ~ hexList(v.data);
                break;
            case RegKind.dword:
                line ~= format("dword:%08x", v.dword);
                break;
            case RegKind.sz:
                auto s = utf16leToString(v.data);
                line ~= "\"" ~ s.replace("\\", "\\\\").replace("\"", "\\\"") ~ "\"";
                break;
            }
            // wrap long lines at ~76 chars like reg.exe does
            if (line.length > 76)
            {
                size_t pos = 0;
                bool first = true;
                while (pos < line.length)
                {
                    const take = first ? 76 : 74;
                    auto chunk = line[pos .. pos + take > line.length ? line.length : pos + take];
                    pos += chunk.length;
                    if (!first) o.put("  ");
                    o.put(chunk);
                    if (pos < line.length) o.put("\\");
                    o.put("\r\n");
                    first = false;
                }
            }
            else
                o.put(line ~ "\r\n");
        }
    }
    auto w = toUTF16(o.data);
    ubyte[] bytes = [0xff, 0xfe];
    foreach (c; w) { ubyte[2] t; wr16(t, 0, c); bytes ~= t[]; }
    return bytes;
}

version (Windows)
{
    import core.sys.windows.windows;
    import core.sys.windows.winreg;

    /// Read-only enumeration of a live HKCU key tree. Never writes.
    RegValue[] readLiveKey(string subKey, bool recursive = true) @trusted
    {
        import std.utf : toUTF16z, toUTF8;
        RegValue[] out_;
        HKEY h;
        if (RegOpenKeyExW(HKEY_CURRENT_USER, toUTF16z(subKey), 0, KEY_READ, &h) != ERROR_SUCCESS)
            return out_;
        scope (exit) RegCloseKey(h);
        const full = `HKEY_CURRENT_USER\` ~ subKey;
        DWORD index = 0;
        while (true)
        {
            wchar[16384] nameBuf;
            DWORD nameLen = cast(DWORD) nameBuf.length;
            DWORD type;
            ubyte[] data = new ubyte[65536];
            DWORD dataLen = cast(DWORD) data.length;
            auto rc = RegEnumValueW(h, index, nameBuf.ptr, &nameLen, null, &type, data.ptr, &dataLen);
            if (rc == ERROR_MORE_DATA)
            {
                data = new ubyte[dataLen + 16];
                dataLen = cast(DWORD) data.length;
                nameLen = cast(DWORD) nameBuf.length;
                rc = RegEnumValueW(h, index, nameBuf.ptr, &nameLen, null, &type, data.ptr, &dataLen);
            }
            if (rc != ERROR_SUCCESS) break;
            index++;
            RegValue v;
            v.key = full;
            v.name = toUTF8(nameBuf[0 .. nameLen]);
            v.data = data[0 .. dataLen].dup;
            switch (type)
            {
            case REG_BINARY: v.kind = RegKind.binary; break;
            case REG_DWORD:
                v.kind = RegKind.dword;
                if (dataLen >= 4) v.dword = cast(uint) rd16(v.data, 0) | (cast(uint) rd16(v.data, 2) << 16);
                break;
            case REG_SZ: case REG_EXPAND_SZ: v.kind = RegKind.sz; break;
            default: v.kind = RegKind.other; break;
            }
            out_ ~= v;
        }
        if (recursive)
        {
            DWORD ki = 0;
            while (true)
            {
                wchar[512] kb;
                DWORD kl = cast(DWORD) kb.length;
                if (RegEnumKeyExW(h, ki, kb.ptr, &kl, null, null, null, null) != ERROR_SUCCESS) break;
                ki++;
                out_ ~= readLiveKey(subKey ~ "\\" ~ toUTF8(kb[0 .. kl]), true);
            }
        }
        return out_;
    }
}

unittest
{
    RegValue a;
    a.key = `HKEY_CURRENT_USER\Software\Test`;
    a.name = "0";
    a.kind = RegKind.binary;
    foreach (i; 0 .. 200) a.data ~= cast(ubyte) i;
    RegValue b;
    b.key = a.key;
    b.name = "MRUListEx";
    b.kind = RegKind.binary;
    b.data = [1, 0, 0, 0, 0xff, 0xff, 0xff, 0xff];
    auto bytes = writeRegFile([a, b]);
    auto back = parseRegFile(bytes);
    assert(back.length == 2);
    assert(back[0].data == a.data && back[1].data == b.data);
    assert(back[0].key == a.key && back[1].name == "MRUListEx");
}
