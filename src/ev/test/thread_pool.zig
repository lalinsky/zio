const std = @import("std");
const builtin = @import("builtin");
const ev = @import("../root.zig");
const os_thread = @import("../../os/thread.zig");
const ResetEvent = os_thread.ResetEvent;
const os_time = @import("../../os/time.zig");
const Duration = @import("../../time.zig").Duration;
const syscall_cancel = @import("../../os/syscall_cancel.zig");

test "ev.ThreadPool: one task" {
    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{
        .min_threads = 1,
        .max_threads = 1,
    });
    defer thread_pool.deinit();

    var loop: ev.Loop = undefined;
    try loop.init(.{
        .thread_pool = &thread_pool,
    });
    defer loop.deinit();
    // Stop the pool before the loop is torn down: completion
    // callbacks wake the loop, so the loop must outlive the pool's workers.
    defer thread_pool.stop();

    const TestFn = struct {
        called: usize = 0,
        pub fn main(work: *ev.Work) void {
            var self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.called += 1;
        }
    };

    var test_fn: TestFn = .{};
    var work = ev.Work.init(&TestFn.main, @ptrCast(&test_fn));

    loop.add(&work.c);

    try loop.run();

    try std.testing.expectEqual(.dead, work.c.loadState().phase);
    try std.testing.expectEqual(1, test_fn.called);
}

test "ev.ThreadPool: reserved work runs even when the pool is saturated" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{
        .min_threads = 0,
        .max_threads = 1,
    });
    defer thread_pool.deinit();
    defer thread_pool.stop();

    // A job that occupies the pool's single worker until the test releases it.
    const Blocker = struct {
        started: ResetEvent,
        gate: ResetEvent,
        pub fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.started.set();
            self.gate.wait();
        }
    };

    // A job that records that it ran and signals completion. With max_threads == 1
    // fully occupied, this can only make progress if reserve_thread grows the pool.
    const Reserved = struct {
        ran: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        done: ResetEvent,
        pub fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.ran.store(true, .release);
            self.done.set();
        }
    };

    var blocker: Blocker = .{ .started = .init(), .gate = .init() };
    defer blocker.started.deinit();
    defer blocker.gate.deinit();
    var blocker_work = ev.Work.init(&Blocker.main, @ptrCast(&blocker));
    thread_pool.submit(&blocker_work);

    // Ensure the worker is inside the blocker (the pool is now saturated) before
    // submitting the reserved job.
    blocker.started.wait();

    var reserved: Reserved = .{ .done = .init() };
    defer reserved.done.deinit();
    var reserved_work = ev.Work.init(&Reserved.main, @ptrCast(&reserved));
    reserved_work.reserve_thread = true;
    thread_pool.submit(&reserved_work);

    // Without the reservation this would deadlock (queued behind the blocker);
    // with it, a second worker is spawned to run it.
    reserved.done.wait();
    try std.testing.expect(reserved.ran.load(.acquire));

    // Release the blocker so the pool can shut down cleanly.
    blocker.gate.set();
}

test "ev.ThreadPool: reserved work is taken ahead of older regular work" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{
        .min_threads = 0,
        .max_threads = 1,
    });
    defer thread_pool.deinit();
    defer thread_pool.stop();

    // Both regular jobs wait on the gate: the first occupies the only worker,
    // the second waits in the queue. Only the reserved job opens the gate.
    const Waiter = struct {
        started: ResetEvent,
        done: ResetEvent,
        gate: *ResetEvent,
        pub fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.started.set();
            self.gate.wait();
            self.done.set();
        }
    };
    const Opener = struct {
        gate: *ResetEvent,
        pub fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.gate.set();
        }
    };

    var gate = ResetEvent.init();
    defer gate.deinit();

    var first: Waiter = .{ .started = .init(), .done = .init(), .gate = &gate };
    defer first.started.deinit();
    defer first.done.deinit();
    var first_work = ev.Work.init(&Waiter.main, @ptrCast(&first));
    thread_pool.submit(&first_work);
    first.started.wait();

    var queued: Waiter = .{ .started = .init(), .done = .init(), .gate = &gate };
    defer queued.started.deinit();
    defer queued.done.deinit();
    var queued_work = ev.Work.init(&Waiter.main, @ptrCast(&queued));
    thread_pool.submit(&queued_work);

    // The reservation spawns a second worker. If that worker took the queue
    // head it would run `queued`, which waits on the gate, and nothing would
    // ever open it.
    var opener: Opener = .{ .gate = &gate };
    var opener_work = ev.Work.init(&Opener.main, @ptrCast(&opener));
    opener_work.reserve_thread = true;
    thread_pool.submit(&opener_work);

    first.done.wait();
    queued.done.wait();
}

test "ev.ThreadPool: reserved work reuses an idle worker instead of spawning" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{
        .min_threads = 2,
        .max_threads = 10,
    });
    defer thread_pool.deinit();
    defer thread_pool.stop();

    // Wait until both min-threads have parked, so there is idle capacity for the
    // reservation to reuse.
    var spins: usize = 0;
    while (thread_pool.idle_threads.load(.monotonic) < 2) {
        spins += 1;
        if (spins > 100_000_000) return error.TimedOut;
        os_thread.yield();
    }
    try std.testing.expectEqual(@as(usize, 2), thread_pool.running_threads.load(.monotonic));

    // A reserved job that parks so we can observe the worker count while it runs.
    const Job = struct {
        started: ResetEvent,
        gate: ResetEvent,
        pub fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.started.set();
            self.gate.wait();
        }
    };

    var job: Job = .{ .started = .init(), .gate = .init() };
    defer job.started.deinit();
    defer job.gate.deinit();
    var work = ev.Work.init(&Job.main, @ptrCast(&job));
    work.reserve_thread = true;
    thread_pool.submit(&work);

    // The reserved job runs on one of the two idle workers; because idle capacity
    // already covers the reservation, no new thread is spawned.
    job.started.wait();
    try std.testing.expectEqual(@as(usize, 2), thread_pool.running_threads.load(.monotonic));

    job.gate.set();
}

test "ev.ThreadPool: regular work still scales when reserved work occupies max_threads" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{
        .min_threads = 0,
        .max_threads = 1,
    });
    defer thread_pool.deinit();
    defer thread_pool.stop();

    // A reserved job occupies the pool's single regular-budget worker.
    const Reserved = struct {
        started: ResetEvent,
        gate: ResetEvent,
        pub fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.started.set();
            self.gate.wait();
        }
    };
    var reserved: Reserved = .{ .started = .init(), .gate = .init() };
    defer reserved.started.deinit();
    defer reserved.gate.deinit();
    var reserved_work = ev.Work.init(&Reserved.main, @ptrCast(&reserved));
    reserved_work.reserve_thread = true;
    thread_pool.submit(&reserved_work);
    reserved.started.wait(); // now occupying the single max_threads slot

    // Regular work must still run: max_threads is the budget for regular work and
    // reserved work is additive, so the pool spawns a second worker for it. Without
    // counting reserved-occupied workers separately, this would starve behind the
    // blocked reserved job.
    const Regular = struct {
        ran: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        done: ResetEvent,
        pub fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.ran.store(true, .release);
            self.done.set();
        }
    };
    var regular: Regular = .{ .done = .init() };
    defer regular.done.deinit();
    var regular_work = ev.Work.init(&Regular.main, @ptrCast(&regular));
    thread_pool.submit(&regular_work);

    regular.done.wait();
    try std.testing.expect(regular.ran.load(.acquire));

    reserved.gate.set();
}

/// A job that signals it started, then blocks until the shared gate opens.
const GatedJob = struct {
    started: ResetEvent,
    gate: *ResetEvent,
    work: ev.Work,

    fn init(self: *GatedJob, gate: *ResetEvent) void {
        self.* = .{ .started = .init(), .gate = gate, .work = undefined };
        self.work = ev.Work.init(&main, @ptrCast(self));
    }

    fn deinit(self: *GatedJob) void {
        self.started.deinit();
    }

    fn main(work: *ev.Work) void {
        const self: *GatedJob = @ptrCast(@alignCast(work.userdata));
        self.started.set();
        self.gate.wait();
    }
};

test "ev.ThreadPool: work does not queue behind a blocked worker" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{
        .min_threads = 0,
        .max_threads = 4,
    });
    defer thread_pool.deinit();
    defer thread_pool.stop();

    var gate = ResetEvent.init();
    defer gate.deinit();
    defer gate.set();

    // Like a console read on Windows, which blocks until the user types a line.
    var blocker: GatedJob = undefined;
    blocker.init(&gate);
    defer blocker.deinit();
    thread_pool.submit(&blocker.work);
    blocker.started.wait();

    var second: GatedJob = undefined;
    second.init(&gate);
    defer second.deinit();
    thread_pool.submit(&second.work);
    second.started.wait();
}

test "ev.ThreadPool: concurrent blocking work gets a worker each" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{
        .min_threads = 0,
        .max_threads = 10,
    });
    defer thread_pool.deinit();
    defer thread_pool.stop();

    var gate = ResetEvent.init();
    defer gate.deinit();
    defer gate.set();

    var jobs: [10]GatedJob = undefined;
    for (&jobs) |*job| job.init(&gate);
    defer for (&jobs) |*job| job.deinit();

    for (&jobs) |*job| thread_pool.submit(&job.work);
    for (&jobs) |*job| job.started.wait();
}

test "ev.ThreadPool: an idle worker is counted for one queued job only" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{
        .min_threads = 1,
        .max_threads = 4,
    });
    defer thread_pool.deinit();
    defer thread_pool.stop();

    var spins: usize = 0;
    while (thread_pool.idle_threads.load(.monotonic) < 1) {
        spins += 1;
        if (spins > 100_000_000) return error.TimedOut;
        os_thread.yield();
    }

    var gate = ResetEvent.init();
    defer gate.deinit();
    defer gate.set();

    // Both are submitted before the parked worker wakes, so both submits see it
    // as idle. Only the first may count on it; the second needs a new worker.
    var first: GatedJob = undefined;
    first.init(&gate);
    defer first.deinit();
    var second: GatedJob = undefined;
    second.init(&gate);
    defer second.deinit();
    thread_pool.submit(&first.work);
    thread_pool.submit(&second.work);

    first.started.wait();
    second.started.wait();
}

/// Signals when it has started, then waits `delay` before recording that it
/// finished.
const SlowJob = struct {
    started: ResetEvent,
    finished: std.atomic.Value(bool) = .init(false),
    delay: Duration,
    work: ev.Work,

    fn init(self: *SlowJob, delay: Duration) void {
        self.* = .{ .started = .init(), .delay = delay, .work = undefined };
        self.work = ev.Work.init(&main, @ptrCast(self));
    }

    fn deinit(self: *SlowJob) void {
        self.started.deinit();
    }

    fn main(work: *ev.Work) void {
        const self: *SlowJob = @ptrCast(@alignCast(work.userdata));
        self.started.set();
        os_time.sleep(self.delay);
        self.finished.store(true, .release);
    }
};

fn waitForNoWorkers(thread_pool: *ev.ThreadPool) !void {
    var waited_ms: usize = 0;
    while (thread_pool.running_threads.load(.monotonic) > 0) {
        if (waited_ms > 5_000) return error.TimedOut;
        os_time.sleep(.fromMilliseconds(1));
        waited_ms += 1;
    }
    // Workers release their count under `queue_mutex`, so taking it here makes
    // everything they did before that visible, including their writes to jobs
    // the caller is about to reuse.
    thread_pool.queue_mutex.lock();
    thread_pool.queue_mutex.unlock();
}

test "ev.ThreadPool: stop waits for a busy worker to exit" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{
        .min_threads = 0,
        .max_threads = 1,
    });
    defer thread_pool.deinit();

    var job: SlowJob = undefined;
    job.init(.fromMilliseconds(50));
    defer job.deinit();
    thread_pool.submit(&job.work);
    job.started.wait();

    thread_pool.stop();
    try std.testing.expect(job.finished.load(.acquire));
    try std.testing.expectEqual(0, thread_pool.running_threads.load(.monotonic));
}

test "ev.ThreadPool: a retired worker leaves no stack behind" {
    if (builtin.single_threaded or builtin.os.tag != .linux) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{
        .min_threads = 0,
        .max_threads = 1,
        .idle_timeout_ms = 1,
    });
    defer thread_pool.deinit();

    // Each burst spawns a worker, which retires once idle. A worker thread that
    // is neither joined nor detached keeps its whole stack mapped after it
    // exits, so leaked workers show up as address-space growth.
    var gate = ResetEvent.init();
    defer gate.deinit();
    gate.set();

    var baseline_kib: u64 = 0;
    for (0..10) |burst| {
        var job: GatedJob = undefined;
        job.init(&gate);
        defer job.deinit();
        thread_pool.submit(&job.work);
        job.started.wait();
        try waitForNoWorkers(&thread_pool);
        if (burst == 0) baseline_kib = try vmSizeKiB();
    }

    // A worker releases its count just before its thread exits, so a stack can
    // still be mapped for a moment after the last burst. Leaked stacks never
    // go away, so give the exiting threads a bounded time to finish.
    const stack_kib = std.Thread.SpawnConfig.default_stack_size / 1024;
    var waited_ms: usize = 0;
    while (try vmSizeKiB() -| baseline_kib >= 3 * stack_kib) {
        if (waited_ms > 1_000) return error.TestUnexpectedResult;
        os_time.sleep(.fromMilliseconds(10));
        waited_ms += 10;
    }
}

fn vmSizeKiB() !u64 {
    const linux = std.os.linux;
    var buf: [4096]u8 = undefined;
    const rc = linux.open("/proc/self/status", .{}, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    const n = linux.read(fd, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return error.Unexpected;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        const key = "VmSize:";
        if (!std.mem.startsWith(u8, line, key)) continue;
        // The value is followed by its unit: "VmSize:    94076 kB".
        var fields = std.mem.tokenizeAny(u8, line[key.len..], " \t");
        return std.fmt.parseInt(u64, fields.next() orelse return error.Unexpected, 10);
    }
    return error.Unexpected;
}

test "ev.ThreadPool: loop deinit releases canceled work still on the resend list" {
    if (!syscall_cancel.uses_signal) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{ .min_threads = 1, .max_threads = 1 });
    defer thread_pool.deinit();

    var loop: ev.Loop = undefined;
    try loop.init(.{ .thread_pool = &thread_pool });
    var loop_alive = true;
    defer if (loop_alive) loop.deinit();
    defer thread_pool.stop();

    // Blocks in a cancelable read on an empty pipe until canceled.
    const Blocker = struct {
        fd: std.c.fd_t,
        ready: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        released: usize = 0,

        fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            const sc = syscall_cancel.Syscall.begin() catch return;
            defer sc.finish();
            self.ready.store(true, .release);
            var buf: [1]u8 = undefined;
            while (std.posix.errno(std.c.read(self.fd, &buf, buf.len)) == .INTR) {
                sc.checkCancel() catch return;
            }
        }

        fn completed(ctx: ?*anyopaque, _: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.done.store(true, .release);
        }

        fn release(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.released += 1;
        }
    };

    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(0, std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    var blocker: Blocker = .{ .fd = fds[0] };
    var token: syscall_cancel.Token = .{};
    var work = ev.Work.init(&Blocker.main, @ptrCast(&blocker));
    work.cancel_token = &token;
    work.completion_fn = Blocker.completed;
    work.completion_context = &blocker;
    work.resend_release = Blocker.release;

    thread_pool.submit(&work);
    while (!blocker.ready.load(.acquire)) os_thread.yield();

    // Request the cancel on the token first, so cancelWork sends no signal and
    // the worker is still blocked when cancelWork checks it. A woken worker
    // could otherwise acknowledge in between, and the work would be released
    // at once instead of going on the resend list.
    _ = token.cancel();
    loop.cancelWork(&work);

    // Let the worker acknowledge without ticking the loop, so no sweep takes
    // the work off the list. Re-signal in case the first signal was lost.
    while (!blocker.done.load(.acquire)) {
        _ = token.signal();
        os_thread.yield();
    }
    try std.testing.expectEqual(0, blocker.released);

    thread_pool.stop();
    loop.deinit();
    loop_alive = false;
    try std.testing.expectEqual(1, blocker.released);
}

test "ev.ThreadPool: work can be added again after it ran" {
    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{ .min_threads = 1, .max_threads = 1 });
    defer thread_pool.deinit();

    var loop: ev.Loop = undefined;
    try loop.init(.{ .thread_pool = &thread_pool });
    defer loop.deinit();
    defer thread_pool.stop();

    const Counter = struct {
        called: usize = 0,
        pub fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.called += 1;
        }
    };

    var counter: Counter = .{};
    var work = ev.Work.init(&Counter.main, @ptrCast(&counter));

    for (1..3) |round| {
        loop.add(&work.c);
        try loop.run();
        try std.testing.expectEqual(.dead, work.c.loadState().phase);
        try work.getResult();
        try std.testing.expectEqual(round, counter.called);
    }
}

test "ev.ThreadPool: work canceled while queued runs when added again" {
    if (builtin.single_threaded) return error.SkipZigTest;

    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{ .min_threads = 1, .max_threads = 1 });
    defer thread_pool.deinit();

    var loop: ev.Loop = undefined;
    try loop.init(.{ .thread_pool = &thread_pool });
    defer loop.deinit();
    defer thread_pool.stop();

    // Occupies the pool's single worker so the next job stays queued.
    const Blocker = struct {
        started: ResetEvent,
        gate: ResetEvent,
        pub fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.started.set();
            self.gate.wait();
        }
    };

    const Counter = struct {
        called: usize = 0,
        pub fn main(work: *ev.Work) void {
            const self: *@This() = @ptrCast(@alignCast(work.userdata));
            self.called += 1;
        }
    };

    var blocker: Blocker = .{ .started = .init(), .gate = .init() };
    defer blocker.started.deinit();
    defer blocker.gate.deinit();
    var blocker_work = ev.Work.init(&Blocker.main, @ptrCast(&blocker));

    var counter: Counter = .{};
    var work = ev.Work.init(&Counter.main, @ptrCast(&counter));

    loop.add(&blocker_work.c);
    blocker.started.wait();
    loop.add(&work.c);
    loop.cancel(&work.c);
    blocker.gate.set();
    try loop.run();

    try std.testing.expectError(error.Canceled, work.getResult());
    try std.testing.expectEqual(0, counter.called);

    // The previous run's cancellation must not stop this one from running.
    loop.add(&work.c);
    try loop.run();
    try work.getResult();
    try std.testing.expectEqual(1, counter.called);
}
