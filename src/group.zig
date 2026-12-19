// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

const std = @import("std");
const builtin = @import("builtin");
const log = @import("common.zig").log;
const common = @import("common.zig");
const Waiter = common.Waiter;
const meta = @import("meta.zig");
const Runtime = @import("runtime.zig").Runtime;
const getCurrentExecutor = @import("runtime.zig").getCurrentExecutor;
const beginShield = @import("runtime.zig").beginShield;
const endShield = @import("runtime.zig").endShield;
const sleep = @import("runtime.zig").sleep;
const JoinHandle = @import("runtime.zig").JoinHandle;
const Placement = @import("runtime.zig").Placement;
const WaitQueue = @import("utils/wait_queue.zig").WaitQueue;
const Awaitable = @import("awaitable.zig").Awaitable;
const spawnTask = @import("task.zig").spawnTask;
const spawnBlockingTask_mod = @import("blocking_task.zig");
const spawnBlockingTask = spawnBlockingTask_mod.spawnBlockingTask;
const Futex = @import("sync/Futex.zig");

pub const Group = struct {
    inner: std.Io.Group = .init,

    pub const init: Group = .{};

    /// Reinterpret a `*std.Io.Group` as `*Group`. The two share layout via
    /// `IoGroup`, so a pointer cast is sufficient.
    pub fn fromStd(g: *std.Io.Group) *Group {
        return @ptrCast(@alignCast(g));
    }

    // Interpret inner.token as WaitQueue head
    //   null (0)  = sentinel0 = idle/done
    //   1         = sentinel1 = closing (reject new spawns)
    //   pointer   = has tasks

    // Interpret inner.state's lower u32 as combined counter+flags
    // Layout: [8 bits flags (high)][24 bits counter (low)]
    // This allows futex to observe both counter and flags simultaneously,
    // enabling features like fail_fast to wake waiters immediately.
    // 24-bit counter supports up to 16,777,215 concurrent tasks.
    const counter_mask: u32 = 0x00FFFFFF;
    const flags_shift: u5 = 24;

    // Flag bits in upper 8 bits
    const canceled_bit: u32 = 1 << 24;
    const failed_bit: u32 = 1 << 25;
    const fail_fast_bit: u32 = 1 << 26;
    const closed_bit: u32 = 1 << 27;

    fn getTasks(self: *Group) *WaitQueue(GroupNode) {
        return @ptrCast(&self.inner.token);
    }

    fn getState(self: *Group) *u32 {
        // Cast usize* to u32* - identity on 32-bit, gets lower u32 on 64-bit little-endian
        return @ptrCast(@alignCast(&self.inner.state));
    }

    /// Set the failed flag. If fail_fast is set, also closes the group.
    /// TODO: Wake waiters immediately when this bit transitions from unset to set.
    /// Currently waiters only wake when counter reaches zero.
    pub fn setFailed(self: *Group) void {
        const state_ptr = self.getState();
        var state = @atomicLoad(u32, state_ptr, .acquire);
        while (true) {
            var new_state = state | failed_bit;
            if (state & fail_fast_bit != 0) new_state |= closed_bit;
            if (new_state == state) return;
            state = @cmpxchgWeak(u32, state_ptr, state, new_state, .acq_rel, .acquire) orelse return;
        }
    }

    /// Check if the failed flag is set.
    pub fn hasFailed(self: *Group) bool {
        return (@atomicLoad(u32, self.getState(), .acquire) & failed_bit) != 0;
    }

    /// Set the canceled flag. If fail_fast is set, also closes the group.
    /// TODO: Wake waiters immediately when this bit transitions from unset to set.
    /// Currently waiters only wake when counter reaches zero.
    pub fn setCanceled(self: *Group) void {
        const state_ptr = self.getState();
        var state = @atomicLoad(u32, state_ptr, .acquire);
        while (true) {
            var new_state = state | canceled_bit;
            if (state & fail_fast_bit != 0) new_state |= closed_bit;
            if (new_state == state) return;
            state = @cmpxchgWeak(u32, state_ptr, state, new_state, .acq_rel, .acquire) orelse return;
        }
    }

    /// Check if the canceled flag is set.
    pub fn isCanceled(self: *Group) bool {
        return (@atomicLoad(u32, self.getState(), .acquire) & canceled_bit) != 0;
    }

    /// Set the fail_fast flag. If the group has already failed or been canceled, also closes the group.
    /// TODO: Implement early wake on first error/cancel when fail_fast is set.
    /// The unified counter+flags state makes this feasible - setFailed/setCanceled
    /// just need to check fail_fast and wake waiters when the bit transitions.
    pub fn setFailFast(self: *Group) void {
        const state_ptr = self.getState();
        var state = @atomicLoad(u32, state_ptr, .acquire);
        while (true) {
            var new_state = state | fail_fast_bit;
            if (state & (failed_bit | canceled_bit) != 0) new_state |= closed_bit;
            if (new_state == state) return;
            state = @cmpxchgWeak(u32, state_ptr, state, new_state, .acq_rel, .acquire) orelse return;
        }
    }

    /// Check if the fail_fast flag is set.
    pub fn isFailFast(self: *Group) bool {
        return (@atomicLoad(u32, self.getState(), .acquire) & fail_fast_bit) != 0;
    }

    fn isClosed(self: *Group) bool {
        return (@atomicLoad(u32, self.getState(), .acquire) & closed_bit) != 0;
    }

    pub fn spawn(self: *Group, func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) !void {
        return self.spawnInto(.auto, func, args);
    }

    /// Spawn a task in the group on the executor chosen by `placement`.
    pub fn spawnInto(self: *Group, placement: Placement, func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) !void {
        const rt = getCurrentExecutor().runtime;
        const Args = @TypeOf(args);
        const ReturnType = @typeInfo(@TypeOf(func)).@"fn".return_type.?;
        const Context = struct { group: *Group, args: Args };
        const Wrapper = struct {
            fn start(ctx: *const anyopaque) void {
                const context: *const Context = @ptrCast(@alignCast(ctx));
                const group = context.group;
                if (@typeInfo(ReturnType) == .error_union) {
                    @call(.auto, func, context.args) catch |err| {
                        if (err == error.Canceled) {
                            group.setCanceled();
                        } else {
                            log.err("Group task failed with error: {}", .{err});
                            group.setFailed();
                        }
                    };
                } else {
                    _ = @call(.auto, func, context.args);
                }
            }
        };

        const context: Context = .{ .group = self, .args = args };
        return groupSpawnTask(self, rt, std.mem.asBytes(&context), .fromByteUnits(@alignOf(Context)), &Wrapper.start, placement);
    }

    pub fn spawnBlocking(self: *Group, func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) !void {
        const rt = getCurrentExecutor().runtime;
        const Args = @TypeOf(args);
        const ReturnType = @typeInfo(@TypeOf(func)).@"fn".return_type.?;
        const Context = struct { group: *Group, args: Args };
        const Wrapper = struct {
            fn start(ctx: *const anyopaque) void {
                const context: *const Context = @ptrCast(@alignCast(ctx));
                const group = context.group;
                if (@typeInfo(ReturnType) == .error_union) {
                    @call(.auto, func, context.args) catch |err| {
                        if (err == error.Canceled) {
                            group.setCanceled();
                        } else {
                            log.err("Group blocking task failed with error: {}", .{err});
                            group.setFailed();
                        }
                    };
                } else {
                    _ = @call(.auto, func, context.args);
                }
            }
        };

        const context: Context = .{ .group = self, .args = args };
        return groupSpawnBlockingTask(self, rt, std.mem.asBytes(&context), .fromByteUnits(@alignOf(Context)), &Wrapper.start, .{});
    }

    /// Wait for every task currently in the group to finish.
    ///
    /// The group stays usable: it can be spawned into again afterwards, and
    /// waited on again, which matches `std.Io.Threaded` and the `select`-based
    /// wait. Tasks spawned while this is running are waited for too, though the
    /// caller has to make sure such a spawn happens before the group drains,
    /// otherwise the wait can return without having seen it.
    ///
    /// Neither this nor `cancel` closes a group permanently: `cancel` clears the
    /// flag again on its way out, so a canceled group is reusable too. Only a
    /// failure or cancelation with `fail_fast` set leaves a group closed.
    pub fn wait(group: *Group) Cancelable!void {
        errdefer group.cancel();

        // Wait for all tasks to complete
        const state_ptr = group.getState();
        while (true) {
            const state = @atomicLoad(u32, state_ptr, .acquire);
            const counter = state & counter_mask;
            if (counter == 0) break;
            try Futex.wait(state_ptr, state);
        }

        // All tasks completed - verify list is empty
        // Tasks remove themselves in onGroupTaskComplete
        std.debug.assert(!group.getTasks().hasWaiters());
    }

    pub fn cancel(group: *Group) void {
        beginShield();
        defer endShield();

        group.setCanceled();

        // Pop all tasks to cancel them while setting the "canceled" flag.
        // Note: the group typically lives on the caller's stack so cancel()/release()
        // don't free `self`, but we still break on is_last for consistency.
        while (group.getTasks().popAndSetFlag()) |result| {
            const awaitable: *Awaitable = @fieldParentPtr("group_node", result.node);
            awaitable.cancel();
            awaitable.release();
            if (result.is_last) break;
        }

        // Wait for all tasks to complete
        const state_ptr = group.getState();
        while (true) {
            const state = @atomicLoad(u32, state_ptr, .acquire);
            const counter = state & counter_mask;
            if (counter == 0) break;
            Futex.wait(state_ptr, state) catch unreachable;
        }

        // Clear the canceled flag for reuse
        group.getTasks().clearFlag();
    }

    // Future protocol implementation for use with select() / wait().
    //
    // Waits until the group naturally drains to zero pending tasks. Unlike
    // `wait()`, this does NOT close the group and does not participate in
    // fail_fast — it purely observes the task counter reaching zero, so it can
    // be raced against other futures without changing the group's behavior.
    //
    // Registration parks on the same futex address that `unregisterGroupTask`
    // wakes when the counter hits zero, so no per-group waiter storage is needed.

    pub const Result = void;

    pub const WaitContext = struct {
        fw: Futex.FutexWaiter = .{},
        registered: bool = false,
        /// A wake was dispatched for a dequeued registration but never
        /// reported to the caller (the arm's claim lost before it could be):
        /// asyncCancelWait must keep reporting it as an in-flight signal so
        /// the caller's cleanup outwaits it.
        pending_signal: bool = false,
    };

    pub fn getResult(self: *Group, ctx: *WaitContext) void {
        _ = self;
        _ = ctx;
    }

    pub fn asyncWait(self: *Group, waiter: *Waiter, ctx: *WaitContext) common.AsyncWaitState {
        const state_ptr = self.getState();

        // Unhook any previous registration so a re-poll never
        // double-registers; one that is already gone was dequeued and
        // signaled by a completion without a claim. The signal stays owed
        // (pending_signal) until a return value reports it to the caller.
        const had_signal = ctx.pending_signal or (ctx.registered and !Futex.cancelWait(&ctx.fw));
        ctx.registered = false;
        ctx.pending_signal = had_signal;

        // Fast path: no pending tasks means the group is already "complete".
        if (@atomicLoad(u32, state_ptr, .acquire) & counter_mask == 0) {
            return switch (waiter.tryClaim()) {
                .won => blk: {
                    ctx.pending_signal = false;
                    break :blk if (had_signal) .ready_signaled else .ready;
                },
                .busy => unreachable,
                .lost => .decided,
            };
        }

        // Park on the completion futex address.
        Futex.prepareWait(state_ptr, &ctx.fw, waiter);
        ctx.registered = true;

        // Double-check: the last task may have completed (and issued its wake)
        // between the fast-path check and our registration above.
        if (@atomicLoad(u32, state_ptr, .acquire) & counter_mask == 0) {
            // We removed ourselves before any wake -> already complete.
            if (Futex.cancelWait(&ctx.fw)) {
                ctx.registered = false;
                return switch (waiter.tryClaim()) {
                    .won => blk: {
                        ctx.pending_signal = false;
                        break :blk if (had_signal) .ready_signaled else .ready;
                    },
                    .busy => unreachable,
                    .lost => .decided,
                };
            }
            // A concurrent completion already dequeued us; the wake (and its
            // claim attempt) is in-flight.
        }

        ctx.pending_signal = false;
        return if (had_signal) .requeued else .queued;
    }

    pub fn asyncCancelWait(self: *Group, waiter: *Waiter, ctx: *WaitContext) bool {
        _ = self;
        _ = waiter;
        if (ctx.pending_signal) return false;
        if (!ctx.registered) return true;
        return Futex.cancelWait(&ctx.fw);
    }
};

/// Spawn a task in the group with raw context bytes and start function.
/// Used by Group.spawn and std.Io vtable implementations.
pub fn groupSpawnTask(
    group: *Group,
    rt: *Runtime,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
    placement: Placement,
) !void {
    _ = try spawnTask(rt, 0, .@"1", context, context_alignment, .{ .group = start }, group, placement);
}

/// Spawn a blocking task in the group with raw context bytes and start function.
/// Used by Group.spawnBlocking and std.Io vtable implementations.
pub fn groupSpawnBlockingTask(
    group: *Group,
    rt: *Runtime,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
    options: spawnBlockingTask_mod.SpawnOptions,
) !void {
    _ = try spawnBlockingTask(rt, 0, .@"1", context, context_alignment, .{ .group = start }, group, options);
}

/// Register an awaitable with a group.
/// Increments counter, sets group_node.group, and adds to task list.
/// Returns error.Closed if group is closed.
pub fn registerGroupTask(group: *Group, awaitable: *Awaitable) Closeable!void {
    if (group.isClosed()) return error.Closed;
    const prev_state = @atomicRmw(u32, group.getState(), .Add, 1, .acq_rel);
    const prev_counter = prev_state & Group.counter_mask;
    std.debug.assert(prev_counter < Group.counter_mask); // Check for overflow
    awaitable.group_node.group = group;
    // Push unless canceled (flag set means group was canceled)
    if (!group.getTasks().pushUnlessFlag(&awaitable.group_node)) {
        const state_ptr = group.getState();
        const state_before_sub = @atomicRmw(u32, state_ptr, .Sub, 1, .acq_rel);
        if (state_before_sub & Group.counter_mask == 1) {
            Futex.wake(state_ptr, std.math.maxInt(u32));
        }
        return error.Closed;
    }
}

/// Unregister an awaitable from a group.
/// Removes from task list, releases ref, decrements counter, and wakes waiters if last task.
pub fn unregisterGroupTask(group: *Group, awaitable: *Awaitable) void {
    // Only release if we successfully removed it (cancel might have popped it first)
    if (group.getTasks().remove(&awaitable.group_node)) {
        awaitable.release();
    }

    const state_ptr = group.getState();
    const prev_state = @atomicRmw(u32, state_ptr, .Sub, 1, .acq_rel);
    const prev_counter = prev_state & Group.counter_mask;
    if (prev_counter == 1) {
        Futex.wake(state_ptr, std.math.maxInt(u32));
    }
}

pub const GroupNode = struct {
    group: ?*Group = null,

    next: ?*GroupNode = null,
    prev: ?*GroupNode = null,
    in_list: if (std.debug.runtime_safety) bool else void = if (std.debug.runtime_safety) false else {},

    userdata: usize = undefined,
};

const Cancelable = @import("common.zig").Cancelable;
const Closeable = @import("common.zig").Closeable;

fn testFn(arg: usize) usize {
    return arg + 1;
}

test "Group: spawn" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(testFn, .{0});

    try group.wait();
}

test "Group: wait for multiple tasks" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const completed = struct {
        var value: usize = 0;

        fn task() void {
            _ = @atomicRmw(usize, &value, .Add, 1, .monotonic);
        }
    };

    completed.value = 0;

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(completed.task, .{});
    try group.spawn(completed.task, .{});
    try group.spawn(completed.task, .{});

    try group.wait();

    try std.testing.expectEqual(3, completed.value);
}

test "Group: cancellation while waiting" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const counts = struct {
        var started: usize = 0;
        var canceled: usize = 0;

        fn slowTask() void {
            _ = @atomicRmw(usize, &started, .Add, 1, .monotonic);
            sleep(.fromMilliseconds(1000)) catch {
                _ = @atomicRmw(usize, &canceled, .Add, 1, .monotonic);
            };
        }
    };

    const cancellerTask = struct {
        fn call(runtime: *Runtime, group_handle: *JoinHandle(anyerror!void)) !void {
            // Wait a bit for tasks to start
            try runtime.sleep(.fromMilliseconds(10));
            // Cancel the group waiter
            group_handle.awaitable.?.cancel();
        }
    }.call;

    const groupTask = struct {
        fn call() anyerror!void {
            var group: Group = .init;
            defer group.cancel();

            // Spawn multiple slow tasks
            try group.spawn(counts.slowTask, .{});
            try group.spawn(counts.slowTask, .{});
            try group.spawn(counts.slowTask, .{});

            // This wait should be interrupted by cancellation
            group.wait() catch {};
        }
    }.call;

    counts.started = 0;
    counts.canceled = 0;

    // Spawn the group task
    var group_handle = try rt.spawn(groupTask, .{});

    // Spawn a task that will cancel the group task
    var canceller = try rt.spawn(cancellerTask, .{ rt, &group_handle });
    defer canceller.cancel();

    // Wait for group task to complete (should be canceled)
    try group_handle.join();

    // All tasks should have been canceled
    try std.testing.expectEqual(3, counts.started);
    try std.testing.expectEqual(3, counts.canceled);
}

test "Group: failed task does not close group" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const T = struct {
        var counter: usize = 0;

        fn task(i: usize) !void {
            if (i % 2 == 0) {
                _ = @atomicRmw(usize, &counter, .Add, 1, .monotonic);
            } else {
                return error.OddNumber;
            }
        }
    };

    T.counter = 0;

    var group: Group = .init;
    defer group.cancel();

    const n = 10;
    for (0..n) |i| {
        try group.spawn(T.task, .{i});
        try sleep(.fromMilliseconds(1));
    }

    try group.wait();

    try std.testing.expectEqual(n / 2, T.counter);
}

test "Group: select on group completion - group wins" {
    const select = @import("select.zig").select;

    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const quick = struct {
        fn call() void {
            sleep(.fromMilliseconds(10)) catch {};
        }
    }.call;

    const slow = struct {
        fn call() i32 {
            sleep(.fromMilliseconds(1000)) catch {};
            return 42;
        }
    }.call;

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(quick, .{});
    try group.spawn(quick, .{});

    var slow_handle = try rt.spawn(slow, .{});
    defer slow_handle.cancel();

    // The group's quick tasks drain long before the slow handle completes.
    const result = try select(.{ .group = &group, .slow = &slow_handle });
    switch (result) {
        .group => {},
        .slow => return error.TestUnexpectedResult,
    }

    // select() must not have closed the group: it is still usable.
    try group.spawn(quick, .{});
    try group.wait();
}

test "Group: select on group completion - other future wins" {
    const select = @import("select.zig").select;

    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const slow = struct {
        fn call() void {
            sleep(.fromMilliseconds(1000)) catch {};
        }
    }.call;

    const quick = struct {
        fn call() i32 {
            sleep(.fromMilliseconds(10)) catch {};
            return 7;
        }
    }.call;

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(slow, .{});

    var quick_handle = try rt.spawn(quick, .{});
    defer quick_handle.cancel();

    const result = try select(.{ .group = &group, .quick = &quick_handle });
    switch (result) {
        .group => return error.TestUnexpectedResult,
        .quick => |v| try std.testing.expectEqual(7, v),
    }
}

test "Group: select on already-drained group - fast path" {
    const select = @import("select.zig").select;

    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const slow = struct {
        fn call() i32 {
            sleep(.fromMilliseconds(1000)) catch {};
            return 3;
        }
    }.call;

    // Empty group: counter is already zero, so select must pick it immediately.
    var group: Group = .init;
    defer group.cancel();

    var slow_handle = try rt.spawn(slow, .{});
    defer slow_handle.cancel();

    const result = try select(.{ .group = &group, .slow = &slow_handle });
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(result)).group, std.meta.activeTag(result));
}

test "Group: wait() future protocol drains without closing" {
    const waitFuture = @import("select.zig").wait;

    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const quick = struct {
        fn call() void {
            sleep(.fromMilliseconds(10)) catch {};
        }
    }.call;

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(quick, .{});
    try group.spawn(quick, .{});

    // Single-future wait() over the group completes when tasks drain.
    _ = try waitFuture(&group);

    // Not closed: can spawn again and drain a second time.
    try group.spawn(quick, .{});
    _ = try waitFuture(&group);
}

test "Group: failed spawnBlocking frees the task exactly once" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var group: Group = .init;
    defer group.cancel();

    // Make registerBlockingTask fail after the task has already been pushed
    // into the group, which is the state a spawn racing with shutdown ends up
    // in. The group's cleanup and spawnBlockingTask's errdefer must not both
    // free the task; testing.allocator catches a double free.
    rt.shutting_down.store(true, .release);

    const bigWork = struct {
        fn call(_: [3000]u8) void {}
    }.call;

    try std.testing.expectError(error.RuntimeShutdown, group.spawnBlocking(bigWork, .{@as([3000]u8, @splat(0))}));
}

test "Group: a failed spawn leaves a task popped by a concurrent cancel alive until the cancel releases it" {
    const AnyTask = @import("task.zig").AnyTask;
    const AnyBlockingTask = @import("blocking_task.zig").AnyBlockingTask;
    const releaseUnstartedTask = @import("task.zig").releaseUnstartedTask;
    const getPlacementExecutor = @import("runtime.zig").getPlacementExecutor;

    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const S = struct {
        fn start(_: *const anyopaque) void {}
    };

    for (0..2) |kind| {
        var group: Group = .init;

        // What spawnTask and spawnBlockingTask do up to queuing the task:
        // create it, take the group's reference and add it to the group.
        const awaitable: *Awaitable = if (kind == 0)
            &(try AnyTask.create(try getPlacementExecutor(rt, .auto), 0, .@"1", &.{}, .@"1", .{ .group = &S.start })).awaitable
        else
            &(try AnyBlockingTask.create(rt, 0, .@"1", &.{}, .@"1", .{ .group = &S.start })).awaitable;
        awaitable.ref_count.incr();
        try registerGroupTask(&group, awaitable);

        // A Group.cancel on another executor pops the task and now owns the
        // group's reference, but has not canceled or released it yet.
        const popped = group.getTasks().popAndSetFlag().?;
        try std.testing.expect(popped.is_last);

        // Queuing fails (RuntimeShutdown): the spawner's cleanup must not
        // free the task the cancel still holds.
        releaseUnstartedTask(awaitable, &group);

        // The cancel goes on, and its release is the one that frees the task.
        const canceled: *Awaitable = @fieldParentPtr("group_node", popped.node);
        canceled.cancel();
        canceled.release();

        group.getTasks().clearFlag();
        try std.testing.expectEqual(0, group.getState().* & Group.counter_mask);
    }
}

test "Group: reusable after wait" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var counter: usize = 0;
    const bump = struct {
        fn call(c: *usize) void {
            sleep(.fromMilliseconds(1)) catch {};
            c.* += 1;
        }
    }.call;

    var group: Group = .init;
    defer group.cancel();

    // wait() used to close the group, which turned every later spawn into
    // error.Closed (and, through the std.Io vtable, into silently running the
    // work synchronously).
    try group.spawn(bump, .{&counter});
    try group.spawn(bump, .{&counter});
    try group.wait();
    try std.testing.expectEqual(2, counter);

    try group.spawn(bump, .{&counter});
    try group.wait();
    try std.testing.expectEqual(3, counter);
}

test "Group: spawning while waiting" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var counter: usize = 0;
    const spawner = struct {
        fn bump(c: *usize) void {
            c.* += 1;
        }

        fn call(group: *Group, c: *usize) void {
            // Spawned into the group that our caller is waiting on. The wait
            // must cover this task too, so the count is 2 when it returns.
            sleep(.fromMilliseconds(1)) catch {};
            group.spawn(bump, .{c}) catch {};
            c.* += 1;
        }
    };

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(spawner.call, .{ &group, &counter });
    try group.wait();
    try std.testing.expectEqual(2, counter);
}

test "Group: setFailFast closes already failed or canceled group" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    {
        var group: Group = .init;
        defer group.cancel();

        group.setFailed();
        try std.testing.expect(!group.isClosed());

        group.setFailFast();
        try std.testing.expect(group.isClosed());
        try std.testing.expectError(error.Closed, group.spawn(testFn, .{0}));
    }

    {
        var group: Group = .init;
        defer group.cancel();

        group.cancel();
        try std.testing.expect(!group.isClosed());

        group.setFailFast();
        try std.testing.expect(group.isClosed());
        try std.testing.expectError(error.Closed, group.spawn(testFn, .{0}));
    }
}
