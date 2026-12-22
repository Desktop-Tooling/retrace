/// Retrace: repair stale MRU / recent-file references after folders are renamed.
module app;

import retrace.engine;
import retrace.paths;
import std.conv : to;
import retrace.queue;
import std.file : exists, mkdirRecurse, write, readText;
import std.path : buildPath;
import std.stdio : writeln, stderr;
import std.string : strip, toLower, replace, indexOf;
import std.algorithm : canFind;
import tgc.gcobj;

private immutable string embeddedHelpKdl = import("help.kdl");
enum APP_VERSION = "0.1.0";

version (Windows)
{
    import core.sys.windows.windows : AttachConsole, ATTACH_PARENT_PROCESS,
        GetStdHandle, GetFileType, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE,
        STD_ERROR_HANDLE, FILE_TYPE_UNKNOWN;
    import core.stdc.stdio : freopen, stdout, stderrC = stderr, stdinC = stdin;

    private void attachParentConsoleIfPresent() @trusted nothrow
    {
        if (AttachConsole(ATTACH_PARENT_PROCESS))
        {
            if (GetFileType(GetStdHandle(STD_OUTPUT_HANDLE)) == FILE_TYPE_UNKNOWN)
                freopen("CONOUT$", "w", stdout);
            if (GetFileType(GetStdHandle(STD_ERROR_HANDLE)) == FILE_TYPE_UNKNOWN)
                freopen("CONOUT$", "w", stderrC);
            if (GetFileType(GetStdHandle(STD_INPUT_HANDLE)) == FILE_TYPE_UNKNOWN)
                freopen("CONIN$", "r", stdinC);
        }
    }
}

string defaultStateDir() @trusted
{
    auto l = localAppData();
    return buildPath(l.length ? l : ".", "Retrace");
}

/// Rules file: one "old => new" per line, # comments.
RenameRule[] loadRules(string path) @trusted
{
    RenameRule[] rules;
    if (!exists(path)) return rules;
    foreach (line; splitLines(readText(path)))
    {
        auto l = line.strip;
        if (!l.length || l[0] == '#') continue;
        auto i = l.indexOf("=>");
        if (i < 0) continue;
        rules ~= makeRule(l[0 .. i].strip, l[i + 2 .. $].strip);
    }
    return rules;
}

void saveRules(string path, const(RenameRule)[] rules) @trusted
{
    import std.array : join;
    string[] lines = ["# Retrace rename rules: <old folder> => <new folder>"];
    foreach (r; rules) lines ~= r.oldPath ~ " => " ~ r.newPath;
    mkdirRecurse(defaultStateDir());
    write(path, lines.join("\r\n") ~ "\r\n");
}

private string[] splitLines(string s) @safe
{
    import std.array : split;
    return s.replace("\r\n", "\n").split("\n");
}

void printItems(StoreItem[] items)
{
    import std.format : format;
    size_t[string] perStore;
    foreach (it; items) perStore[it.store]++;
    foreach (k, v; perStore)
        writeln(format("  %-34s %5u", k, v));
    writeln(format("  %-34s %5u", "total", items.length));
}

int main(string[] args)
{
    version (RetraceWindowed)
    {
        if (args.length <= 1 || args[1] == "gui" || args[1] == "--gui")
        {
            import retrace.host : runWindowedApp;
            return runWindowedApp();
        }
        version (Windows) attachParentConsoleIfPresent();
    }
    else
    {
        if (args.length <= 1 || args[1] == "gui" || args[1] == "--gui")
        {
            writeln("Retrace GUI needs the windowed build: dub build -c windowed");
            return 0;
        }
    }

    import prohelp.config : InterceptConfig;
    import prohelp.intercept : interceptHelp;
    auto helpCfg = InterceptConfig.fromContent(embeddedHelpKdl, "help.kdl");
    auto helpResult = interceptHelp(args, helpCfg);
    if (helpResult.consumed)
        return helpResult.exitCode;

    const cmd = args[1].strip.toLower;
    if (cmd == "version" || cmd == "--version")
    {
        writeln("retrace " ~ APP_VERSION);
        return 0;
    }

    string snapshot;
    string rulesFile = buildPath(defaultStateDir(), "rules.txt");
    RenameRule[] cliRules;
    bool apply = false;
    size_t batch = 15;
    size_t maxBatches = size_t.max;
    string poll;
    for (size_t i = 2; i < args.length; i++)
    {
        auto a = args[i];
        if (a == "--snapshot" && i + 1 < args.length) snapshot = args[++i];
        else if (a == "--rules" && i + 1 < args.length) rulesFile = args[++i];
        else if (a == "--map" && i + 2 < args.length) { cliRules ~= makeRule(args[i + 1], args[i + 2]); i += 2; }
        else if (a == "--apply") apply = true;
        else if (a == "--dry-run") apply = false;
        else if (a == "--batch" && i + 1 < args.length) { import std.conv : to; batch = args[++i].to!size_t; }
        else if (a == "--max-batches" && i + 1 < args.length) { import std.conv : to; maxBatches = args[++i].to!size_t; }
        else if (a == "--poll" && i + 1 < args.length) poll = args[++i];
    }
    auto rules = cliRules.length ? cliRules : loadRules(rulesFile);

    if (cmd == "snapshot")
    {
        if (!snapshot.length) { stderr.writeln("snapshot needs --snapshot <dir>"); return 2; }
        auto copied = makeSnapshot(snapshot);
        writeln("Copied ", copied.length, " store files into ", snapshot, " (sources opened read-only).");
        return 0;
    }

    if (cmd == "add-rule")
    {
        if (cliRules.length == 0) { stderr.writeln("add-rule needs --map <old> <new>"); return 2; }
        auto existing = loadRules(rulesFile);
        existing ~= cliRules;
        saveRules(rulesFile, existing);
        writeln("Saved ", existing.length, " rule(s) to ", rulesFile);
        return 0;
    }

    if (cmd == "scan" || cmd == "run" || cmd == "daemon" || cmd == "prioritize")
    {
        if (!snapshot.length)
        {
            stderr.writeln("Retrace works on an offline snapshot. Run retrace snapshot --snapshot <dir> first, then pass --snapshot <dir>.");
            return 2;
        }
        if (rules.length == 0)
        {
            stderr.writeln("No rename rules. Pass --map <old> <new> or create ", rulesFile);
            return 2;
        }
        auto items = scanSnapshot(snapshot, rules);
        if (cmd == "scan")
        {
            writeln("Scan (read-only):");
            printItems(items);
            foreach (it; items[0 .. items.length > 12 ? 12 : items.length])
                if (it.path.length) writeln("    ", it.store, ": ", it.path, "  ->  ", it.newPath);
            return 0;
        }
        JobQueue q;
        q.batchSize = batch < 1 ? 1 : batch;
        foreach (k, it; items)
        {
            if (it.store.canFind("skipped"))
            {
                writeln("Skipping ", it.container, " (", it.store, ")");
                continue;
            }
            q.add(it.store, it.container ~ "#" ~ it.location ~ "#" ~ it.path ~ "#" ~ to!string(k), it.path, it.newPath, k);
        }
        if (poll.length)
        {
            auto n = prioritize(q, poll);
            writeln("Poll of ", poll, " reprioritized ", n, " job(s) and their subtree.");
        }
        if (cmd == "prioritize")
            return 0;
        writeln(apply ? "Applying to snapshot " ~ snapshot : "Dry-run (default): no files are written.");
        if (cmd == "daemon")
        {
            import core.thread : Thread;
            import core.time : seconds;
            size_t tick = 0;
            while (q.pendingCount() > 0)
            {
                runBatches(q, items, rules, !apply, 1);
                tick++;
                writeln("tick ", tick, ": done ", q.doneCount(), ", pending ", q.pendingCount());
                if (q.pendingCount() > 0) Thread.sleep(seconds(1));
            }
            writeln("daemon finished: ", q.doneCount(), " job(s).");
            return 0;
        }
        auto r = runBatches(q, items, rules, !apply, maxBatches);
        writeln("batches ", r.batches, ", processed ", r.processed, ", rewritten ", r.rewritten,
            ", pending ", q.pendingCount());
        return 0;
    }

    stderr.writeln("Unknown command. Try retrace --help.");
    return 2;
}
