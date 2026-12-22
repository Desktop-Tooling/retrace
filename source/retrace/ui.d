/// DUI layout for Retrace: rules, snapshot, queue, and batch progress.
module retrace.ui;

import dew;
import dui;
import retrace.engine;
import retrace.paths;
import retrace.queue;
import retrace.worker;
import std.file : exists;
import std.algorithm : canFind;
import std.format : format;
import std.conv : to;
import std.path : buildPath;
import std.datetime.stopwatch : StopWatch, AutoStart;

struct RetraceSession
{
    State!bool darkMode;
    State!string oldPath;
    State!string newPath;
    State!string snapshotDir;
    State!string pollPath;
    State!string statusMsg;
    State!bool dryRun;
    State!bool running;
    State!ulong rev;

    RenameRule[] rules;
    StoreItem[] items;
    JobQueue queue;
    StopWatch clock;
    bool clockStarted;
    long lastTickMs;
    size_t batchesRun;
    size_t skipped;
    RetraceWorker worker;
    ulong seenGeneration;
    bool workerBusy;
    string activity;

    void bump() @safe { rev = rev.value + 1; }
    void delegate() @safe onToggleTheme;
}

void initRetraceSession(ref RetraceSession s) @trusted
{
    import std.process : environment;
    s.darkMode = State!bool(true);
    s.oldPath = State!string(`Z:\code\github.com`);
    s.newPath = State!string(`Z:\code\github`);
    auto tmp = environment.get("TEMP", ".");
    auto snapEnv = environment.get("RETRACE_SNAPSHOT", "");
    s.snapshotDir = State!string(snapEnv.length ? snapEnv : buildPath(tmp, "Retrace", "snapshot"));
    s.pollPath = State!string("");
    s.statusMsg = State!string("Dry-run is on. Retrace only writes inside an offline snapshot.");
    s.dryRun = State!bool(true);
    s.running = State!bool(false);
    s.rev = State!ulong(0);
    s.queue.batchSize = 15;
    s.rules = [makeRule(s.oldPath.value, s.newPath.value)];
    s.worker = new RetraceWorker();
    s.worker.start();
    s.activity = "Idle.";
}

void bindRetraceStates(ref DuiApp app, ref RetraceSession s) @trusted
{
    app.bind(s.darkMode);
    app.bind(s.oldPath);
    app.bind(s.newPath);
    app.bind(s.snapshotDir);
    app.bind(s.pollPath);
    app.bind(s.statusMsg);
    app.bind(s.dryRun);
    app.bind(s.running);
    app.bind(s.rev);
}

private RetraceSession* gSession;

void wireRetraceActions(ref RetraceSession s) @trusted
{
    gSession = &s;
}

private void doSnapshot() @trusted
{
    auto s = gSession;
    if (s.worker.busy())
    {
        s.statusMsg = "Busy. Wait for the current step to finish.";
        s.bump();
        return;
    }
    s.worker.requestSnapshot(s.snapshotDir.value);
    s.statusMsg = "Copying snapshot in the background...";
    s.bump();
}

private void doScan() @trusted
{
    auto s = gSession;
    if (s.worker.busy())
    {
        s.statusMsg = "Busy. Wait for the current step to finish.";
        s.bump();
        return;
    }
    s.running = false;
    s.rules = [makeRule(s.oldPath.value, s.newPath.value)];
    s.worker.requestScan(s.snapshotDir.value, s.rules);
    s.statusMsg = "Scanning in the background...";
    s.bump();
}

private void doPoll() @trusted
{
    auto s = gSession;
    if (!s.pollPath.value.length) return;
    if (s.worker.busy())
    {
        s.statusMsg = "Busy. Wait for the current step to finish.";
        s.bump();
        return;
    }
    s.worker.requestPoll(s.pollPath.value);
    s.bump();
}

private void doStart() @trusted
{
    auto s = gSession;
    s.running = !s.running.value;
    if (!s.clockStarted) { s.clock = StopWatch(AutoStart.yes); s.clockStarted = true; }
    // Run the first batch right away instead of waiting a second.
    s.lastTickMs = s.clock.peek.total!"msecs" - 1000;
    if (s.running.value && s.queue.jobs.length == 0)
        s.statusMsg = "Nothing queued. Click Scan first.";
    else
        s.statusMsg = s.running.value ? "Running in the background." : "Paused.";
    s.bump();
}

/// UI-thread tick: collect finished worker results, and while running ask the worker for one
/// batch per second. Never blocks on scanning or rewriting.
void tickRetrace(ref RetraceSession s) @trusted
{
    if (s.worker is null) return;
    auto v = s.worker.view();
    if (v.generation != s.seenGeneration)
    {
        s.seenGeneration = v.generation;
        s.workerBusy = v.busy;
        if (!v.busy)
        {
            s.items = v.items;
            s.queue = v.queue;
            s.batchesRun = v.batchesRun;
            s.skipped = v.skipped;
            s.statusMsg = v.activity;
            if (s.running.value && s.queue.pendingCount() == 0)
                s.running = false;
        }
        s.activity = v.activity;
        s.bump();
    }
    if (!s.running.value || !s.clockStarted) return;
    if (v.busy) return;
    auto now = s.clock.peek.total!"msecs";
    if (now - s.lastTickMs < 1000) return;
    if (s.queue.pendingCount() == 0)
    {
        s.running = false;
        s.bump();
        return;
    }
    if (s.worker.requestBatch(s.dryRun.value))
        s.lastTickMs = now;
}

Widget statTile(string label, string value, string detail) @safe
{
    return hintSurface(
        VStack(
            Label(label, LabelStyle.caption),
            Label(value, LabelStyle.headline),
            Label(detail, LabelStyle.secondary)
        ).spacing(2).padding(12),
        SurfaceRole.card, true, 10f
    ).minWidth(150);
}

Widget buildRetraceRoot(ref RetraceSession s) @trusted
{
    auto rows = VStack().spacing(2);
    auto order = s.queue.order();
    size_t shown = 0;
    foreach (idx; order)
    {
        if (shown++ >= 40) break;
        auto j = s.queue.jobs[idx];
        rows = rows.children(
            HStack(
                Label(j.priority > 0 ? "▲" : "·", LabelStyle.caption).width(16),
                Label(j.store, LabelStyle.caption).width(210),
                Label(j.path.length ? j.path ~ "  →  " ~ j.newPath : j.location, LabelStyle.body)
            ).spacing(6)
        );
    }
    size_t doneShown = 0;
    foreach (j; s.queue.jobs)
    {
        if (j.state != JobState.done || doneShown >= 10) continue;
        doneShown++;
        rows = rows.children(
            HStack(
                Label("✓", LabelStyle.caption).width(16),
                Label(j.store, LabelStyle.caption).width(210),
                Label(j.path.length ? j.newPath : j.location, LabelStyle.secondary)
            ).spacing(6)
        );
    }

    string rulesText;
    foreach (r; s.rules) rulesText ~= r.oldPath ~ "  →  " ~ r.newPath ~ "   ";

    return VStack(
        HStack(
            Label("Retrace", LabelStyle.headline),
            Label("recent-file repair after folder renames", LabelStyle.secondary),
            Spacer(),
            ThemeToggleButton(s.darkMode.value, s.onToggleTheme)
        ).spacing(8),
        Card(
            VStack(
                Label("Rename rule", LabelStyle.headline),
                HStack(
                    Label("Old folder", LabelStyle.caption).width(80),
                    boundTextField(s.oldPath, "Z:\\code\\github.com").flexGrow(1)
                ).spacing(6),
                HStack(
                    Label("New folder", LabelStyle.caption).width(80),
                    boundTextField(s.newPath, "Z:\\code\\github").flexGrow(1)
                ).spacing(6),
                HStack(
                    Label("Snapshot", LabelStyle.caption).width(80),
                    boundTextField(s.snapshotDir, "Offline snapshot folder").flexGrow(1)
                ).spacing(6),
                HStack(
                    StyledButton("Copy snapshot", ButtonVariant.bordered, () @trusted { doSnapshot(); }),
                    StyledButton("Scan", ButtonVariant.accent, () @trusted { doScan(); }),
                    Spacer()
                ).spacing(6),
                Label(rulesText, LabelStyle.secondary)
            ).spacing(6)
        ),
        Card(
            VStack(
                HStack(
                    statTile("Queued", format("%u", s.queue.pendingCount()), "stale references"),
                    statTile("Updated", format("%u", s.queue.doneCount()), s.dryRun.value ? "dry-run" : "written to snapshot"),
                    statTile("Batch size", format("%u", s.queue.batchSize), "per background tick"),
                    statTile("Polls", format("%u", s.queue.polls), "reprioritized"),
                    Spacer()
                ).spacing(8),
                HStack(
                    StyledButton(s.dryRun.value ? "Dry-run: on" : "Dry-run: off (snapshot only)",
                        s.dryRun.value ? ButtonVariant.secondary : ButtonVariant.bordered,
                        () @trusted { auto g = gSession; g.dryRun = !g.dryRun.value; g.bump(); }),
                    StyledButton(s.running.value ? "Pause" : "Run in background", ButtonVariant.accent,
                        () @trusted { doStart(); }),
                    Label(s.workerBusy ? "● Working: " ~ s.activity
                        : s.running.value ? "● Running (one batch per second)" : "○ Idle", LabelStyle.secondary),
                    Spacer()
                ).spacing(8)
            ).spacing(8)
        ),
        HStack(
            Label("Simulate poll", LabelStyle.caption).width(90),
            boundTextField(s.pollPath, "Path an app just asked for").flexGrow(1),
            StyledButton("Prioritize", ButtonVariant.bordered, () @trusted { doPoll(); })
        ).spacing(6),
        Label(s.statusMsg.value, LabelStyle.secondary),
        ScrollView(rows).flexGrow(1).minHeight(320)
    ).spacing(8).padding(12);
}
