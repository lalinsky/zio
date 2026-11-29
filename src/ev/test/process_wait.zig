const std = @import("std");
const builtin = @import("builtin");
const Loop = @import("../loop.zig").Loop;
const ProcessWait = @import("../completion.zig").ProcessWait;
const ThreadPool = @import("../thread_pool.zig").ThreadPool;
const Backend = @import("../backend.zig").Backend;
const kqueue = @import("../backends/kqueue.zig");
const runtime = @import("../../runtime.zig");
const process = @import("../../process.zig");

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

const KillState = struct {
    returned: bool = false,
};

/// Runs once `childKill` has parked, before the loop polls: has the kernel refuse
/// the registration, then lets the child end once `childKill` either returned or
/// waits on a pool worker. A wait on the loop's thread would keep this from
/// running.
fn refuseThenRelease(pid: std.c.pid_t, stdin: std.c.fd_t, state: *KillState, ignore_sigchld: bool) !void {
    // Also on failure, so that the child ends.
    defer _ = std.c.close(stdin);

    const loop = &runtime.getCurrentExecutor().loop;
    try std.testing.expectEqual(0, loop.state.pool_inflight);
    try refuseRegistration(loop, pid);
    while (!state.returned and loop.state.pool_inflight == 0) try runtime.yield();
    try std.testing.expect(!state.returned);

    if (ignore_sigchld) {
        const ignore: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.CHLD, &ignore, null);
    }
}

/// A child for `childKill`: SIGTERM does not end it, the end of its stdin does.
/// The caller owns `stdin`, which `childKill` therefore does not close.
const KillTarget = struct {
    child: std.process.Child,
    stdin: std.c.fd_t,

    fn spawn(io: std.Io) !KillTarget {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "sh", "-c", "trap '' TERM; echo ready; read line; exit 5" },
            .stdin = .pipe,
            .stdout = .pipe,
        });
        const stdin = child.stdin.?.handle;
        child.stdin = null;
        var target: KillTarget = .{ .child = child, .stdin = stdin };
        errdefer target.discard();
        var buffer: [16]u8 = undefined;
        var reader = target.child.stdout.?.reader(io, &buffer);
        try std.testing.expectEqualStrings("ready", try reader.interface.takeDelimiterExclusive('\n'));
        return target;
    }

    /// For a test that failed before `childKill`: ends and reaps the child.
    fn discard(self: *KillTarget) void {
        _ = std.c.close(self.stdin);
        var status: c_int = 0;
        _ = std.c.waitpid(self.child.id.?, &status, 0);
        _ = std.c.close(self.child.stdout.?.handle);
    }
};

fn expectKillReapsRefusedChild(ignore_sigchld: bool) !void {
    const rt = try runtime.Runtime.init(std.testing.allocator, .{ .executors = .exact(1) });
    defer rt.deinit();
    const io = rt.io();

    // The disposition is the process's: put it back.
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.CHLD, null, &previous);
    defer std.posix.sigaction(.CHLD, &previous, null);

    var target = try KillTarget.spawn(io);
    const pid = target.child.id.?;

    var state: KillState = .{};
    // The helper closes the child's stdin from here on.
    var helper = rt.spawn(refuseThenRelease, .{ pid, target.stdin, &state, ignore_sigchld }) catch |err| {
        target.discard();
        return err;
    };
    defer helper.cancel();

    process.childKill(&target.child);
    state.returned = true;

    // Asked before the helper is joined: childKill itself must have reaped.
    var status: c_int = 0;
    const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
    const errno = std.posix.errno(rc);
    // The helper has closed the child's stdin once joined, so this ends.
    const helped = helper.join();
    if (rc == 0) _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(-1, rc);
    try std.testing.expectEqual(.CHILD, errno);
    try helped;
}

test "childKill: a child whose watch was refused is reaped without blocking the loop" {
    if (Backend != kqueue) return error.SkipZigTest;
    try expectKillReapsRefusedChild(false);
}

test "childKill: a refused watch under a SIGCHLD ignored meanwhile still returns" {
    if (Backend != kqueue) return error.SkipZigTest;
    try expectKillReapsRefusedChild(true);
}

/// Has the kernel refuse the registration `childKill` queued before it parked.
/// On failure closes `stdin` and sets it to -1: the child ends, and so does the
/// kill that would otherwise watch it for ever.
fn refuseOnly(pid: std.c.pid_t, stdin: *std.c.fd_t) !void {
    errdefer {
        _ = std.c.close(stdin.*);
        stdin.* = -1;
    }
    try refuseRegistration(&runtime.getCurrentExecutor().loop, pid);
}

test "childKill: without pool workers a refused watch does not wait on the loop's thread" {
    if (Backend != kqueue) return error.SkipZigTest;

    const rt = try runtime.Runtime.init(std.testing.allocator, .{
        .executors = .exact(1),
        .thread_pool = .{ .max_threads = 0 },
    });
    defer rt.deinit();
    const io = rt.io();

    var target = try KillTarget.spawn(io);
    const pid = target.child.id.?;

    var helper = rt.spawn(refuseOnly, .{ pid, &target.stdin }) catch |err| {
        target.discard();
        return err;
    };
    defer helper.cancel();
    // The child cannot end during this: its stdin is open.
    process.childKill(&target.child);

    var status: c_int = 0;
    const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
    // Lets the child end, and reaps it.
    const helped = helper.join();
    if (target.stdin != -1) _ = std.c.close(target.stdin);
    if (rc == 0) _ = std.c.waitpid(pid, &status, 0);
    try helped;
    // childKill returned with the child alive.
    try std.testing.expectEqual(0, rc);
}
