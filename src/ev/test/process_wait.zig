const std = @import("std");
const builtin = @import("builtin");
const Loop = @import("../loop.zig").Loop;
const ProcessWait = @import("../completion.zig").ProcessWait;
const ThreadPool = @import("../thread_pool.zig").ThreadPool;
const Timer = @import("../completion.zig").Timer;
const backend = @import("../backend.zig").backend;

const argv_exit0: []const []const u8 = if (builtin.os.tag == .windows)
    &.{ "cmd.exe", "/c", "exit 0" }
else
    &.{ "sh", "-c", "exit 0" };

const argv_exit1: []const []const u8 = if (builtin.os.tag == .windows)
    &.{ "cmd.exe", "/c", "exit 1" }
else
    &.{ "sh", "-c", "exit 1" };

const argv_kill_self: []const []const u8 = if (builtin.os.tag == .windows)
    &.{}
else
    &.{ "sh", "-c", "kill -KILL $$" };

test "ProcessWait: wait for child process exit code 0" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tp: ThreadPool = undefined;
    try tp.init(.{ .min_threads = 1 });
    defer tp.deinit();

    var loop: Loop = undefined;
    try loop.init(.{ .thread_pool = &tp });
    defer loop.deinit();
    // Stop the pool before the loop is torn down: completion
    // callbacks wake the loop, so the loop must outlive the pool's workers.
    defer tp.stop();

    const io = std.testing.io;
    var child = try std.process.spawn(io, .{ .argv = argv_exit0 });
    defer if (child.id != null) child.kill(io);

    var wait = ProcessWait.init(child.id.?);
    loop.add(&wait.c);
    try loop.run();

    const result = try wait.getResult();
    child.id = null;
    try std.testing.expectEqual(0, result.code);
    try std.testing.expectEqual(null, result.signal);
}

test "ProcessWait: wait for child process exit code 1" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tp: ThreadPool = undefined;
    try tp.init(.{ .min_threads = 1 });
    defer tp.deinit();

    var loop: Loop = undefined;
    try loop.init(.{ .thread_pool = &tp });
    defer loop.deinit();
    // Stop the pool before the loop is torn down: completion
    // callbacks wake the loop, so the loop must outlive the pool's workers.
    defer tp.stop();

    const io = std.testing.io;
    var child = try std.process.spawn(io, .{ .argv = argv_exit1 });
    defer if (child.id != null) child.kill(io);

    var wait = ProcessWait.init(child.id.?);
    loop.add(&wait.c);
    try loop.run();

    const result = try wait.getResult();
    child.id = null;
    try std.testing.expectEqual(1, result.code);
    try std.testing.expectEqual(null, result.signal);
}

test "ProcessWait: wait for child process killed by signal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tp: ThreadPool = undefined;
    try tp.init(.{ .min_threads = 1 });
    defer tp.deinit();

    var loop: Loop = undefined;
    try loop.init(.{ .thread_pool = &tp });
    defer loop.deinit();
    // Stop the pool before the loop is torn down: completion
    // callbacks wake the loop, so the loop must outlive the pool's workers.
    defer tp.stop();

    const io = std.testing.io;
    var child = try std.process.spawn(io, .{ .argv = argv_kill_self });
    defer if (child.id != null) child.kill(io);

    var wait = ProcessWait.init(child.id.?);
    loop.add(&wait.c);
    try loop.run();

    const result = try wait.getResult();
    child.id = null;
    try std.testing.expectEqual(@as(u8, @backingInt(std.posix.SIG.KILL)), result.signal);
}

test "ProcessWait: cancel a wait, then wait again for the same process" {
    // The readiness backends only: canceling a process wait fails with
    // Unexpected on io_uring (#989), and the poll backend reaps the child
    // anyway (#990).
    if (backend != .kqueue and backend != .epoll) return error.SkipZigTest;

    var tp: ThreadPool = undefined;
    try tp.init(.{ .min_threads = 1 });
    defer tp.deinit();

    var loop: Loop = undefined;
    try loop.init(.{ .thread_pool = &tp });
    defer loop.deinit();
    defer tp.stop();

    const io = std.testing.io;
    // Long enough to outlive the canceled wait, short enough to wait out: it
    // is not killed, since a kill takes up to the sleep's length on NetBSD.
    var child = try std.process.spawn(io, .{ .argv = &.{ "sh", "-c", "sleep 1" } });
    defer if (child.id != null) child.kill(io);

    // The first wait's registration is dropped by the cancel; the second one
    // registers the still running process again and sees it end.
    var first = ProcessWait.init(child.id.?);
    loop.add(&first.c);
    loop.cancel(&first.c);
    try loop.run();
    try std.testing.expectError(error.Canceled, first.getResult());

    var second = ProcessWait.init(child.id.?);
    loop.add(&second.c);
    try loop.run();

    const result = try second.getResult();
    child.id = null;
    try std.testing.expectEqual(0, result.code);
    try std.testing.expectEqual(null, result.signal);
}

test "ProcessWait: more refused registrations than the event list holds all fail" {
    if (backend != .kqueue) return error.SkipZigTest;

    var loop: Loop = undefined;
    try loop.init(.{ .allocator = std.testing.allocator, .queue_size = 4 });
    defer loop.deinit();

    // No process has these ids, so the kernel refuses each registration. Each
    // refusal is reported to its own wait, none is left to a later poll.
    var waits: [9]ProcessWait = undefined;
    for (&waits, 0..) |*wait, i| {
        wait.* = .init(std.math.maxInt(i32) - @as(i32, @intCast(i)));
        loop.add(&wait.c);
    }
    try loop.run();
    for (&waits) |*wait| {
        try std.testing.expectError(error.ProcessNotFound, wait.getResult());
    }

    // The loop still makes progress.
    var timer: Timer = .init(.{ .duration = .fromMilliseconds(1) });
    loop.add(&timer.c);
    try loop.run();
    try timer.getResult();
}
