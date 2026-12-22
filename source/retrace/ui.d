/// DUI layout for Retrace: rules, snapshot, queue, and batch progress.
module retrace.ui;

import dew;
import dui;
import retrace.engine;
import retrace.paths;
import retrace.queue;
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
    try
    {
        auto n = makeSnapshot(s.snapshotDir.value);
        s.statusMsg = format("Snapshot copied %u store files (sources read-only).", n);
    }
    catch (Exception e) s.statusMsg = "Snapshot failed: " ~ e.msg;
    s.bump();
}

private void doScan() @trusted
{
    auto s = gSession;
    if (!exists(s.snapshotDir.value))
    {
        s.statusMsg = "No snapshot yet. Click Copy snapshot first.";
        s.bump();
        return;
    }
    s.rules = [makeRule(s.oldPath.value, s.newPath.value)];
    s.items = scanSnapshot(s.snapshotDir.value, s.rules);
    s.queue = JobQueue.init;
    s.queue.batchSize = 15;
    size_t skipped = 0;
    foreach (k, it; s.items)
    {
        if (it.store.canFind("skipped")) { skipped++; continue; }
        s.queue.add(it.store, it.container ~ "#" ~ it.location ~ "#" ~ it.path ~ "#" ~ to!string(k), it.path, it.newPath, k);
    }
    s.batchesRun = 0;
    s.statusMsg = format("Found %u stale reference(s). Queued in batches of %u.%s", s.items.length - skipped, s.queue.batchSize,
        skipped ? format(" Skipped %u database(s) over 512 MB.", skipped) : "");
    s.bump();
}

private void doPoll() @trusted
{
    auto s = gSession;
    if (!s.pollPath.value.length) return;
    auto n = prioritize(s.queue, s.pollPath.value);
    s.statusMsg = format("Poll moved %u job(s) and their subtree to the front.", n);
    s.bump();
}

private void doStart() @trusted
{
    auto s = gSession;
    s.running = !s.running.value;
    if (!s.clockStarted) { s.clock = StopWatch(AutoStart.yes); s.clockStarted = true; }
    s.lastTickMs = s.clock.peek.total!"msecs";
    s.bump();
}

/// Background schedule: one batch of 10-20 per second while running.
void tickRetrace(ref RetraceSession s) @trusted
{
    if (!s.running.value || !s.clockStarted) return;
    auto now = s.clock.peek.total!"msecs";
    if (now - s.lastTickMs < 1000) return;
    s.lastTickMs = now;
    if (s.queue.pendingCount() == 0)
    {
        s.running = false;
        s.statusMsg = "Queue finished.";
        s.bump();
        return;
    }
    auto r = runBatches(s.queue, s.items, s.rules, s.dryRun.value, 1);
    s.batchesRun += r.batches;
    s.statusMsg = format("%s batch %u: done %u, pending %u.", s.dryRun.value ? "Dry-run" : "Applied",
        s.batchesRun, s.queue.doneCount(), s.queue.pendingCount());
    s.bump();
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
                    MetricStatCard("Queued", format("%u", s.queue.pendingCount()), "stale references"),
                    MetricStatCard("Updated", format("%u", s.queue.doneCount()), s.dryRun.value ? "dry-run" : "written to snapshot"),
                    MetricStatCard("Batch size", format("%u", s.queue.batchSize), "per background tick"),
                    MetricStatCard("Polls", format("%u", s.queue.polls), "reprioritized"),
                    Spacer()
                ).spacing(8),
                HStack(
                    StyledButton(s.dryRun.value ? "Dry-run: on" : "Dry-run: off (snapshot only)",
                        s.dryRun.value ? ButtonVariant.secondary : ButtonVariant.bordered,
                        () @trusted { auto g = gSession; g.dryRun = !g.dryRun.value; g.bump(); }),
                    StyledButton(s.running.value ? "Pause" : "Run in background", ButtonVariant.accent,
                        () @trusted { doStart(); }),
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
