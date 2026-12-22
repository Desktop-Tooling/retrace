/// Background worker for the Retrace window.
///
/// Scanning a snapshot and applying a batch can take seconds (and much longer if a store is
/// large), so the window never does that work on the UI thread. One worker thread owns the
/// scan results, the queue and the batch processing. It shares them with the UI thread through
/// a tgc region that both threads join, because tgc heaps are thread-local and a block on one
/// thread's private heap is not kept alive by references held on another thread.
module retrace.worker;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import retrace.engine;
import retrace.paths;
import retrace.queue;
import std.algorithm : canFind;
import std.conv : to;
import std.file : exists;
import std.format : format;
import tgc.region : Region;

enum JobKind
{
    none,
    snapshot,
    scan,
    batch,
    poll
}

/// Everything the UI shows, copied out under the lock.
struct WorkerView
{
    bool busy;
    bool running;
    string activity; /// what the worker is doing, or last result
    StoreItem[] items;
    JobQueue queue;
    size_t batchesRun;
    size_t skipped;
    ulong generation;
}

final class Mailbox
{
    Mutex mtx;
    Condition cv;
    JobKind pending = JobKind.none;
    string snapshot;
    RenameRule[] rules;
    bool dryRun = true;
    string pollPath;
    bool stop;

    bool busy;
    string activity = "Idle.";
    StoreItem[] items;
    JobQueue queue;
    size_t batchesRun;
    size_t skipped;
    ulong generation;

    this()
    {
        mtx = new Mutex();
        cv = new Condition(mtx);
        queue.batchSize = 15;
    }
}

final class RetraceWorker
{
    Region region;
    Mailbox box;
    Thread thread;

    void start()
    {
        region = Region.create();
        region.attach();
        {
            auto scope_ = region.enter();
            box = new Mailbox();
        }
        auto self = this;
        thread = new Thread(() { self.loop(); });
        thread.isDaemon = true;
        thread.start();
    }

    private void submit(JobKind kind, string snapshot, const(RenameRule)[] rules, bool dryRun, string pollPath = "")
    {
        synchronized (box.mtx)
        {
            if (box.busy || box.pending != JobKind.none)
                return;
            box.pending = kind;
            // Request strings are read by the worker, so copy them into the shared region.
            {
                auto inRegion = region.enter();
                box.snapshot = snapshot.idup;
                if (kind == JobKind.scan)
                    box.rules = rules.dup;
                box.pollPath = pollPath.idup;
            }
            box.dryRun = dryRun;
            box.busy = true;
            box.activity = kind == JobKind.snapshot ? "Copying snapshot (sources read-only)..."
                : kind == JobKind.scan ? "Scanning snapshot..."
                : kind == JobKind.batch ? "Processing a batch..."
                : "Reprioritizing...";
            box.generation++;
            box.cv.notify();
        }
    }

    void requestSnapshot(string snapshot)
    {
        submit(JobKind.snapshot, snapshot, null, true);
    }

    void requestScan(string snapshot, const(RenameRule)[] rules)
    {
        submit(JobKind.scan, snapshot, rules, true);
    }

    /// Ask for one batch. Returns false when the worker is busy.
    bool requestBatch(bool dryRun)
    {
        synchronized (box.mtx)
        {
            if (box.busy || box.pending != JobKind.none)
                return false;
        }
        submit(JobKind.batch, "", null, dryRun);
        return true;
    }

    void requestPoll(string path)
    {
        submit(JobKind.poll, "", null, true, path);
    }

    bool busy()
    {
        synchronized (box.mtx)
            return box.busy;
    }

    WorkerView view()
    {
        WorkerView v;
        synchronized (box.mtx)
        {
            v.busy = box.busy;
            v.activity = box.activity;
            v.items = box.items.dup;
            v.queue = box.queue;
            v.queue.jobs = box.queue.jobs.dup;
            v.batchesRun = box.batchesRun;
            v.skipped = box.skipped;
            v.generation = box.generation;
        }
        return v;
    }

    private void loop()
    {
        // All allocations on this thread go to the shared region.
        region.useAsDefault();
        while (true)
        {
            JobKind kind;
            string snapshot;
            RenameRule[] rules;
            bool dryRun;
            string pollPath;
            synchronized (box.mtx)
            {
                while (box.pending == JobKind.none && !box.stop)
                    box.cv.wait();
                if (box.stop)
                    return;
                kind = box.pending;
                box.pending = JobKind.none;
                snapshot = box.snapshot;
                rules = box.rules;
                dryRun = box.dryRun;
                pollPath = box.pollPath;
            }
            string activity;
            try
            {
                final switch (kind)
                {
                case JobKind.none:
                    break;
                case JobKind.snapshot:
                    auto copied = makeSnapshot(snapshot);
                    activity = format("Snapshot copied %u store files (sources read-only).", copied.length);
                    break;
                case JobKind.scan:
                    if (!exists(snapshot))
                    {
                        activity = "No snapshot yet. Click Copy snapshot first.";
                        break;
                    }
                    auto items = scanSnapshot(snapshot, rules);
                    JobQueue q;
                    q.batchSize = 15;
                    size_t skipped = 0;
                    foreach (k, it; items)
                    {
                        if (it.store.canFind("skipped")) { skipped++; continue; }
                        q.add(it.store, it.container ~ "#" ~ it.location ~ "#" ~ it.path ~ "#" ~ to!string(k),
                            it.path, it.newPath, k);
                    }
                    synchronized (box.mtx)
                    {
                        box.items = items;
                        box.queue = q;
                        box.batchesRun = 0;
                        box.skipped = skipped;
                    }
                    activity = format("Found %u stale reference(s). Queued in batches of %u.%s",
                        q.jobs.length, q.batchSize,
                        skipped ? format(" Skipped %u database(s) over 512 MB.", skipped) : "");
                    break;
                case JobKind.batch:
                    StoreItem[] items;
                    JobQueue q;
                    synchronized (box.mtx)
                    {
                        items = box.items;
                        q = box.queue;
                    }
                    if (q.pendingCount() == 0)
                    {
                        activity = "Queue finished.";
                        break;
                    }
                    auto r = runBatches(q, items, rules, dryRun, 1);
                    synchronized (box.mtx)
                    {
                        box.queue = q;
                        box.batchesRun += r.batches;
                        activity = format("%s batch %u: done %u, pending %u.", dryRun ? "Dry-run" : "Applied",
                            box.batchesRun, q.doneCount(), q.pendingCount());
                        if (q.pendingCount() == 0)
                            activity ~= " Queue finished.";
                    }
                    break;
                case JobKind.poll:
                    size_t n;
                    synchronized (box.mtx)
                    {
                        n = prioritize(box.queue, pollPath);
                    }
                    activity = format("Poll moved %u job(s) and their subtree to the front.", n);
                    break;
                }
            }
            catch (Exception e)
            {
                activity = "Failed: " ~ e.msg;
            }
            synchronized (box.mtx)
            {
                box.activity = activity;
                box.busy = false;
                box.generation++;
            }
        }
    }
}
