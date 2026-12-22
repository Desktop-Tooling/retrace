/// Batch scheduler for Retrace.
///
/// Stale references are queued as jobs. A background pass processes `batchSize` jobs (10-20 by
/// default) per tick, then sleeps until the next tick, until everything is done. When an MRU entry
/// is polled (the user or an app looks at it), that job and every job in its subtree jump to the
/// front of the queue.
module retrace.queue;

import retrace.paths;
import std.algorithm : sort;
import std.string : toLower, replace;

enum JobState
{
    pending,
    done,
    skipped,
    failed
}

struct Job
{
    string id;
    string store; /// e.g. "OpenSavePidlMRU", "Recent folder", "PSReadLine"
    string location; /// value name, file path, stream name
    string path; /// the referenced path before rewrite
    string newPath;
    int priority; /// higher runs first
    ulong seq; /// discovery order
    size_t itemIndex; /// index into the engine's StoreItem list
    JobState state;
    string note;
}

struct JobQueue
{
    Job[] jobs;
    ulong nextSeq;
    size_t batchSize = 15;
    ulong polls;

    void add(string store, string location, string path, string newPath, size_t itemIndex = 0)
    {
        Job j;
        j.id = store ~ "|" ~ location;
        foreach (e; jobs)
            if (e.id == j.id) return;
        j.store = store;
        j.location = location;
        j.path = path;
        j.newPath = newPath;
        j.seq = nextSeq++;
        j.itemIndex = itemIndex;
        jobs ~= j;
    }

    size_t pendingCount() const
    {
        size_t n = 0;
        foreach (j; jobs) if (j.state == JobState.pending) n++;
        return n;
    }

    size_t doneCount() const
    {
        size_t n = 0;
        foreach (j; jobs) if (j.state == JobState.done) n++;
        return n;
    }

    /// Indices of pending jobs in processing order.
    size_t[] order() const
    {
        size_t[] idx;
        foreach (i, j; jobs) if (j.state == JobState.pending) idx ~= i;
        auto js = jobs;
        idx.sort!((a, b) => js[a].priority != js[b].priority ? js[a].priority > js[b].priority : js[a].seq < js[b].seq);
        return idx;
    }

    /// Next batch, at most batchSize jobs.
    size_t[] nextBatch() const
    {
        auto o = order();
        if (o.length > batchSize) o = o[0 .. batchSize];
        return o;
    }
}

private string norm(string p) @safe
{
    return normalizePath(p).toLower;
}

/// True when `child` is `parent` or lies below it.
bool isSameOrUnder(string child, string parent) @safe
{
    auto c = norm(child);
    auto p = norm(parent);
    if (p.length == 0) return false;
    if (c == p) return true;
    return c.length > p.length && c[0 .. p.length] == p && c[p.length] == '\\';
}

/// Reprioritize the polled path and its subtree. Returns how many jobs were bumped.
size_t prioritize(ref JobQueue q, string polledPath) @safe
{
    q.polls++;
    size_t n = 0;
    int top = 0;
    foreach (j; q.jobs) if (j.priority > top) top = j.priority;
    foreach (ref j; q.jobs)
    {
        if (j.state != JobState.pending) continue;
        // Match on either the stale path or the rewritten path, since a poll may come from
        // either name while a rename is in flight.
        if (isSameOrUnder(j.path, polledPath) || isSameOrUnder(j.newPath, polledPath)
            || isSameOrUnder(polledPath, j.path) && false)
        {
            j.priority = top + 1;
            n++;
        }
    }
    return n;
}

unittest
{
    JobQueue q;
    q.batchSize = 2;
    q.add("a", "1", `Z:\code\github.com\x\1`, "");
    q.add("a", "2", `Z:\code\github.com\y\2`, "");
    q.add("a", "3", `Z:\code\github.com\x\3`, "");
    assert(q.nextBatch() == [0, 1]);
    auto n = prioritize(q, `Z:\code\github.com\x`);
    assert(n == 2);
    assert(q.nextBatch() == [0, 2]);
    q.jobs[0].state = JobState.done;
    assert(q.nextBatch() == [2, 1]);
    assert(q.pendingCount() == 2);
}
