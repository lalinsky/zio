const std = @import("std");
const builtin = @import("builtin");
const Loop = @import("../loop.zig").Loop;
const ProcessWait = @import("../completion.zig").ProcessWait;
const ThreadPool = @import("../thread_pool.zig").ThreadPool;
const Backend = @import("../backend.zig").Backend;
const kqueue = @import("../backends/kqueue.zig");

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

// The tests below make kqueue fail a ProcessWait registration, or answer ESRCH.

/// A child that ends with code 5 once its stdin is closed.
fn spawnWaitingChild(io: std.Io) !std.process.Child {
    return std.process.spawn(io, .{ .argv = &.{ "sh", "-c", "read line; exit 5" }, .stdin = .pipe });
}

fn release(io: std.Io, child: *std.process.Child) void {
    child.stdin.?.close(io);
    child.stdin = null;
}

/// Releases the child and waits, without reaping it, for its NOTE_EXIT.
fn releaseAndAwaitExit(io: std.Io, child: *std.process.Child) !void {
    const kq = std.c.kqueue();
    try std.testing.expect(kq >= 0);
    defer _ = std.c.close(kq);

    var events: [1]std.c.Kevent = .{.{
        .ident = @intCast(child.id.?),
        .filter = std.c.EVFILT.PROC,
        .flags = std.c.EV.ADD,
        .fflags = std.c.NOTE.EXIT,
        .data = 0,
        .udata = 0,
    }};
    try std.testing.expectEqual(0, std.c.kevent(kq, &events, 1, &events, 0, null));
    release(io, child);
    try std.testing.expectEqual(1, std.c.kevent(kq, &events, 0, &events, 1, null));
}

// Darwin's values; they differ between systems.
extern "c" fn waitid(idtype: c_int, id: c_uint, info: *std.c.siginfo_t, options: c_int) c_int;
const P_PID = 1;
const WEXITED = 0x4;
const WNOWAIT = 0x20;

/// Releases the child and waits, without reaping it, until its status can be
/// taken. NOTE_EXIT does not say that: it may come before.
fn releaseAndAwaitStatus(io: std.Io, child: *std.process.Child) !void {
    release(io, child);
    var info: std.c.siginfo_t = undefined;
    while (true) {
        const rc = waitid(P_PID, @intCast(child.id.?), &info, WEXITED | WNOWAIT);
        if (std.posix.errno(rc) == .INTR) continue;
        return std.testing.expectEqual(0, rc);
    }
}

/// Turns the registration just queued for `pid` into one the kernel refuses:
/// deleting a knote that does not exist is ENOENT.
fn refuseRegistration(loop: *Loop, pid: std.c.pid_t) !void {
    const changes = loop.backend.change_buffer.items;
    const change = &changes[changes.len - 1];
    try std.testing.expectEqual(std.c.EVFILT.PROC, change.filter);
    try std.testing.expectEqual(@as(usize, @intCast(pid)), change.ident);
    change.flags = std.c.EV.DELETE;
}

test "ProcessWait: a refused registration of a live child does not wait for it" {
    if (Backend != kqueue) return error.SkipZigTest;

    var loop: Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();

    const io = std.testing.io;
    var child = try spawnWaitingChild(io);
    defer if (child.id != null) child.kill(io);

    var wait = ProcessWait.init(child.id.?);
    loop.add(&wait.c);
    try refuseRegistration(&loop, child.id.?);
    // The child's stdin is still open, so it cannot end during this.
    try loop.run();
    try std.testing.expectError(error.Unexpected, wait.getResult());

    // It is unreaped, and can be watched again.
    var again = ProcessWait.init(child.id.?);
    loop.add(&again.c);
    release(io, &child);
    try loop.run();
    const result = try again.getResult();
    child.id = null;
    try std.testing.expectEqual(5, result.code);
}

test "ProcessWait: a refused registration of an ended child gives its status" {
    // Darwin only: `waitid` is declared with its values.
    if (Backend != kqueue or !builtin.os.tag.isDarwin()) return error.SkipZigTest;

    var loop: Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();

    const io = std.testing.io;
    var child = try spawnWaitingChild(io);
    defer if (child.id != null) child.kill(io);
    try releaseAndAwaitStatus(io, &child);

    var wait = ProcessWait.init(child.id.?);
    loop.add(&wait.c);
    try refuseRegistration(&loop, child.id.?);
    try loop.run();
    const result = try wait.getResult();
    child.id = null;
    try std.testing.expectEqual(5, result.code);
}

test "ProcessWait: a child that ended before it was watched gives its status" {
    if (Backend != kqueue) return error.SkipZigTest;

    var loop: Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();

    const io = std.testing.io;
    var child = try spawnWaitingChild(io);
    defer if (child.id != null) child.kill(io);
    try releaseAndAwaitExit(io, &child);

    var wait = ProcessWait.init(child.id.?);
    loop.add(&wait.c);
    try loop.run();
    const result = try wait.getResult();
    child.id = null;
    try std.testing.expectEqual(5, result.code);
}

test "ProcessWait: a refused registration of a process that is no child is ProcessNotFound" {
    if (Backend != kqueue) return error.SkipZigTest;

    var loop: Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();

    const parent = std.c.getppid();
    var wait = ProcessWait.init(parent);
    loop.add(&wait.c);
    try refuseRegistration(&loop, parent);
    try loop.run();
    try std.testing.expectError(error.ProcessNotFound, wait.getResult());
}

/// The event that answers a registration for `pid` the kernel refused.
fn refusal(pid: std.c.pid_t, errno: std.c.E) std.c.Kevent {
    return .{
        .ident = @intCast(pid),
        .filter = std.c.EVFILT.PROC,
        .flags = 0x4000, // EV_ERROR, which std.c lacks on some BSDs
        .fflags = 0,
        .data = @intCast(@backingInt(errno)),
        .udata = 0,
    };
}

test "ProcessWait: a registration answered with ESRCH waits for the status" {
    if (Backend != kqueue) return error.SkipZigTest;

    const io = std.testing.io;
    var child = try spawnWaitingChild(io);
    defer if (child.id != null) child.kill(io);

    // The event is made here, so that this path is taken for certain. Whether the
    // child has ended when the status is asked for is not.
    var wait = ProcessWait.init(child.id.?);
    const event = refusal(child.id.?, .SRCH);
    release(io, &child);
    _ = Backend.checkCompletion(&wait.c, &event);
    const result = try wait.getResult();
    child.id = null;
    try std.testing.expectEqual(5, result.code);
}

test "ProcessWait: a registration refused for memory is SystemResources" {
    if (Backend != kqueue) return error.SkipZigTest;

    const io = std.testing.io;
    var child = try spawnWaitingChild(io);
    defer if (child.id != null) child.kill(io);

    // The kernel cannot be made to refuse with ENOMEM, so the event is made here.
    var wait = ProcessWait.init(child.id.?);
    const event = refusal(child.id.?, .NOMEM);
    _ = Backend.checkCompletion(&wait.c, &event);
    try std.testing.expectError(error.SystemResources, wait.getResult());
}
