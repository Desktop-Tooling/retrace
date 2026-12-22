/// Path rewrite rules for Retrace.
///
/// A rule maps one folder path to another, e.g. `Z:\code\github.com` -> `Z:\code\github`.
/// Matching is Windows-style: case-insensitive, `/` and `\` are equivalent, and a rule only
/// matches whole path segments, so `...\github.com-mirror` or a file named `shot_github.com.png`
/// is left alone. Everything below the renamed folder (its subtree) is rewritten too.
module retrace.paths;

import std.array : appender;
import std.string : indexOf, replace;

struct RenameRule
{
    string oldPath; /// normalized with backslashes, no trailing separator
    string newPath;
}

/// Normalize separators and strip trailing separators (except after a drive root).
string normalizePath(string p) @safe
{
    auto s = p.replace("/", "\\");
    while (s.length > 3 && s[$ - 1] == '\\')
        s = s[0 .. $ - 1];
    return s;
}

RenameRule makeRule(string oldPath, string newPath) @safe
{
    return RenameRule(normalizePath(oldPath), normalizePath(newPath));
}

private bool ieq(dchar a, dchar b) @safe nothrow @nogc
{
    if (a >= 'A' && a <= 'Z') a += 32;
    if (b >= 'A' && b <= 'Z') b += 32;
    return a == b;
}

private bool isSep(dchar c) @safe nothrow @nogc
{
    return c == '\\' || c == '/';
}

/// Length of a separator at `s[j]`: 1 for `\` or `/`, 2 for a JSON-escaped backslash (`\\\\`).
private size_t sepLen(string s, size_t j) @safe nothrow @nogc
{
    if (j >= s.length) return 0;
    if (s[j] == '/') return 1;
    if (s[j] == '\\')
        return (j + 1 < s.length && s[j + 1] == '\\') ? 2 : 1;
    return 0;
}

/// True when `c` can legally precede a drive-letter path start or follow a path end.
private bool boundaryBefore(dchar c) @safe nothrow @nogc
{
    // Path chars: letters, digits, and a few filename characters. Anything else is a boundary.
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))
        return false;
    switch (c)
    {
    case '_', '-', '.', '~', '$', ':', '\\', '/':
        return false;
    default:
        return true;
    }
}

private bool boundaryAfter(dchar c) @safe nothrow @nogc
{
    return isSep(c) || boundaryBefore(c);
}

struct RewriteResult
{
    string text;
    size_t count;
}

/// Rewrite every occurrence of any rule's old path (and its subtree) in a plain string.
/// Works for backslash paths, forward-slash paths, and `file:///z%3A/...` URIs.
RewriteResult rewriteText(string input, const(RenameRule)[] rules) @safe
{
    RewriteResult res;
    res.text = input;
    foreach (rule; rules)
    {
        auto r1 = rewriteOne(res.text, rule, false);
        res.text = r1.text;
        res.count += r1.count;
        auto r2 = rewriteOne(res.text, rule, true);
        res.text = r2.text;
        res.count += r2.count;
        auto r3 = rewriteDriveColon(res.text, rule);
        res.text = r3.text;
        res.count += r3.count;
    }
    return res;
}

/// Match `pat` against `s[i..]`, treating separators as equivalent and, for URIs,
/// `:` in the pattern as `%3A`/`%3a`. Returns matched length or 0.
private size_t matchAt(string s, size_t i, string pat, bool uri) @safe nothrow @nogc
{
    return matchAt2(s, i, pat, uri, false);
}

/// `driveColonSlash`: VS Code's `fsPath` form of a file URI, `/z:/code/...`, where the drive
/// colon is followed by a forward slash. `pat` is the plain backslash rule path.
private size_t matchAt2(string s, size_t i, string pat, bool uri, bool driveColonSlash) @safe nothrow @nogc
{
    size_t j = i;
    foreach (pc; pat)
    {
        if (j >= s.length)
            return 0;
        const sc = s[j];
        if (isSep(pc))
        {
            if (driveColonSlash)
            {
                if (sc == '/') { j++; continue; }
                return 0;
            }
            if (uri)
            {
                if (sc == '/') { j++; continue; }
                if (j + 2 < s.length && sc == '%' && s[j + 1] == '5' && (s[j + 2] == 'c' || s[j + 2] == 'C')) { j += 3; continue; }
                return 0;
            }
            const sl = sepLen(s, j);
            if (!sl)
                return 0;
            j += sl;
            continue;
        }
        if (driveColonSlash && pc == ':')
        {
            if (sc == ':') { j++; continue; }
            return 0;
        }
        if (uri && pc == ':')
        {
            if (j + 2 < s.length && sc == '%' && s[j + 1] == '3' && (s[j + 2] == 'a' || s[j + 2] == 'A')) { j += 3; continue; }
            if (sc == ':') { j++; continue; }
            return 0;
        }
        // ASCII-only compare is enough for paths we care about; non-ASCII must match exactly.
        if (pc < 128 && sc < 128)
        {
            if (!ieq(pc, sc)) return 0;
        }
        else if (pc != sc)
            return 0;
        j++;
    }
    return j - i;
}

private string uriForm(string p) @safe
{
    return p.replace("\\", "/").replace(":", "%3A");
}

private RewriteResult rewriteOne(string s, const RenameRule rule, bool uri) @safe
{
    RewriteResult res;
    auto outp = appender!string();
    const pat = uri ? uriForm(rule.oldPath) : rule.oldPath;
    const rep = uri ? uriForm(rule.newPath) : rule.newPath;
    size_t i = 0;
    while (i < s.length)
    {
        const m = matchAt(s, i, pat, uri);
        if (m > 0)
        {
            const before = i + m;
            const endOk = before >= s.length || boundaryAfter(s[before]) ||
                (uri && before + 2 < s.length && s[before] == '%' && s[before + 1] == '5');
            // The character before must be a boundary, except for URI forms where the drive
            // letter itself starts the match (preceded by "file:///" or similar).
            const startOk = i == 0 || boundaryBefore(s[i - 1]) || (uri && s[i - 1] == '/');
            if (endOk && startOk)
            {
                // Keep the separator style of the matched text for the replacement.
                // Keep the case and separator style of the unchanged prefix as it
                // appeared, and only swap the renamed tail.
                string r = rep;
                auto matched = s[i .. before];
                const oldTail = baseNameOf(rule.oldPath);
                const newTail = baseNameOf(rule.newPath);
                if (oldTail.length == newTail.length + (rule.oldPath.length - rule.newPath.length)
                    && matched.length >= oldTail.length && rule.oldPath.length - oldTail.length == rule.newPath.length - newTail.length)
                    r = matched[0 .. matched.length - tailLen(matched, oldTail)] ~ newTail;
                else if (!uri && matched.indexOf("/") >= 0 && matched.indexOf("\\") < 0)
                    r = rep.replace("\\", "/");
                outp.put(r);
                i = before;
                res.count++;
                continue;
            }
        }
        outp.put(s[i]);
        i++;
    }
    res.text = outp.data;
    return res;
}

/// VS Code stores file URIs twice: `file:///z%3A/...` and `"path": "/z:/code/..."`.
private RewriteResult rewriteDriveColon(string s, const RenameRule rule) @safe
{
    RewriteResult res;
    auto outp = appender!string();
    const pat = rule.oldPath;
    size_t i = 0;
    while (i < s.length)
    {
        const m = matchAt2(s, i, pat, false, true);
        if (m > 0)
        {
            const before = i + m;
            const endOk = before >= s.length || boundaryAfter(s[before]);
            const startOk = i == 0 || s[i - 1] == '/' || boundaryBefore(s[i - 1]);
            // Only treat it as the fsPath form when the drive colon is followed by '/'.
            const colonSlash = i + 2 < s.length && s[i + 1] == ':' && s[i + 2] == '/';
            if (endOk && startOk && colonSlash)
            {
                auto matched = s[i .. before];
                const oldTail = baseNameOf(rule.oldPath);
                const newTail = baseNameOf(rule.newPath);
                string r;
                if (rule.oldPath.length - oldTail.length == rule.newPath.length - newTail.length
                    && matched.length >= oldTail.length)
                    r = matched[0 .. matched.length - oldTail.length] ~ newTail;
                else
                    r = rule.newPath.replace("\\", "/");
                outp.put(r);
                i = before;
                res.count++;
                continue;
            }
        }
        outp.put(s[i]);
        i++;
    }
    res.text = outp.data;
    return res;
}

/// Rewrite a single full path (used for reporting before/after).
string rewritePath(string p, const(RenameRule)[] rules) @safe
{
    return rewriteText(p, rules).text;
}

private string baseNameOf(string p) @safe
{
    ptrdiff_t k = -1;
    foreach (i, c; p) if (c == '\\' || c == '/') k = cast(ptrdiff_t) i;
    return k < 0 ? p : p[k + 1 .. $];
}

/// Length of the matched tail, accounting for URI encoding of nothing in the tail.
private size_t tailLen(string matched, string tail) @safe
{
    return tail.length;
}

unittest
{
    auto rules = [makeRule(`Z:\code\github.com`, `Z:\code\github`)];
    assert(rewritePath(`Z:\code\github.com\dev-centr\x.d`, rules) == `Z:\code\github\dev-centr\x.d`);
    assert(rewritePath(`z:/CODE/GitHub.com/dev-centr`, rules) == `z:/CODE/github/dev-centr`);
    assert(rewritePath(`Z:\code\github.com`, rules) == `Z:\code\github`);
    assert(rewritePath(`Z:\code\github.com-mirror\a`, rules) == `Z:\code\github.com-mirror\a`);
    assert(rewritePath(`C:\shots\shot_github.com.png`, rules) == `C:\shots\shot_github.com.png`);
    assert(rewritePath(`Y:\code\github.com\a`, rules) == `Y:\code\github.com\a`);
    assert(rewritePath(`"Z:\code\github.com\a"`, rules) == `"Z:\code\github\a"`);
    assert(rewritePath("cd Z:\\code\\github.com && dir", rules) == "cd Z:\\code\\github && dir");
    assert(rewritePath("file:///z%3A/code/github.com/AMDphreak", rules) == "file:///z%3A/code/github/AMDphreak");
    assert(rewritePath("file:///z%3A/code/github.community/x", rules) == "file:///z%3A/code/github.community/x");
    assert(rewritePath("Z:/code/github.com/x", rules) == "Z:/code/github/x");
    // JSON-escaped backslashes (VS Code state databases, storage.json)
    assert(rewritePath(`{"key":"Z:\\code\\github.com\\dev-centr"}`, rules) == `{"key":"Z:\\code\\github\\dev-centr"}`,
        rewritePath(`{"key":"Z:\\code\\github.com\\dev-centr"}`, rules));
    assert(rewritePath(`"z:\\CODE\\GitHub.com"`, rules) == `"z:\\CODE\\github"`);
    assert(rewritePath(`"Z:\\code\\github.com-mirror"`, rules) == `"Z:\\code\\github.com-mirror"`);
    // VS Code fsPath form
    assert(rewritePath(`"path":"/z:/code/github.com/the-dev-center"`, rules) == `"path":"/z:/code/github/the-dev-center"`,
        rewritePath(`"path":"/z:/code/github.com/the-dev-center"`, rules));
    assert(rewritePath(`"/z:/code/github.community/x"`, rules) == `"/z:/code/github.community/x"`);
}
