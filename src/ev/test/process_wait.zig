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

test "ProcessWait: a registration answered with ESRCH does not wait for a status" {
    // Darwin only: `waitid` is declared with its values.
    if (Backend != kqueue or !builtin.os.tag.isDarwin()) return error.SkipZigTest;

    const io = std.testing.io;
    var child = try spawnWaitingChild(io);
    defer if (child.id != null) child.kill(io);

    // The events are made here: the child's stdin is open, so it has no status.
    var wait = ProcessWait.init(child.id.?);
    const event = refusal(child.id.?, .SRCH);
    try std.testing.expectEqual(.requeue, Backend.checkCompletion(&wait.c, &event));
    try std.testing.expect(!wait.c.has_result);

    try releaseAndAwaitStatus(io, &child);
    try std.testing.expectEqual(.completed, Backend.checkCompletion(&wait.c, &event));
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

// Darwin's libc, and its request to take a controlling terminal.
const TIOCSCTTY = 0x20007461;
extern "c" fn openpty(master: *std.c.fd_t, slave: *std.c.fd_t, name: ?[*]u8, termios: ?*const anyopaque, winsize: ?*const anyopaque) c_int;

/// A child that has begun to end and cannot finish: the leader of a session
/// whose terminal holds output nobody has read. XNU makes such a leader wait in
/// its exit until the output is read, after it can no longer be watched.
const EndingChild = struct {
    pid: std.c.pid_t,
    master: std.c.fd_t,
    slave: std.c.fd_t,
    reaped: bool = false,

    const output: [100]u8 = @splat('x');
    const code = 7;

    fn spawn() !EndingChild {
        var master: std.c.fd_t = undefined;
        var slave: std.c.fd_t = undefined;
        try std.testing.expectEqual(0, openpty(&master, &slave, null, null, null));
        // Until deinit() owns the descriptors.
        var owned = false;
        errdefer if (!owned) {
            _ = std.c.close(master);
            _ = std.c.close(slave);
        };
        // The leader's end sends SIGHUP to its terminal's process group; a
        // helper in that group says here that it got it.
        var hung_up: [2]std.c.fd_t = undefined;
        try std.testing.expectEqual(0, std.c.pipe(&hung_up));
        defer _ = std.c.close(hung_up[0]);

        const pid = std.c.fork();
        if (pid == 0) lead(master, slave, hung_up);
        _ = std.c.close(hung_up[1]);
        try std.testing.expect(pid > 0);
        var self: EndingChild = .{ .pid = pid, .master = master, .slave = slave };
        owned = true;

        // The byte comes from the leader's own exit, past the point where the
        // kernel still accepts a watch. End of file: the setup failed.
        var byte: [1]u8 = undefined;
        while (true) {
            const n = std.c.read(hung_up[0], &byte, 1);
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            if (n == 1) return self;
            self.deinit();
            return error.ChildSetupFailed;
        }
    }

    /// The forked leader. Only async-signal-safe calls.
    fn lead(master: std.c.fd_t, slave: std.c.fd_t, hung_up: [2]std.c.fd_t) noreturn {
        _ = std.c.close(master);
        _ = std.c.close(hung_up[0]);
        if (std.c.setsid() < 0) std.c._exit(100);
        if (std.c.ioctl(slave, TIOCSCTTY, @as(c_int, 0)) != 0) std.c._exit(101);
        // Blocked before the fork: pending for the helper however early it comes.
        var set = std.posix.sigemptyset();
        std.posix.sigaddset(&set, .HUP);
        if (std.c.sigprocmask(std.c.SIG.BLOCK, &set, null) != 0) std.c._exit(102);
        const helper = std.c.fork();
        if (helper < 0) std.c._exit(103);
        if (helper == 0) {
            var signal: c_int = 0;
            if (std.c.sigwait(&set, &signal) != 0) std.c._exit(104);
            _ = std.c.write(hung_up[1], "h", 1);
            std.c._exit(0);
        }
        _ = std.c.close(hung_up[1]);
        if (std.c.write(slave, &output, output.len) != output.len) std.c._exit(105);
        std.c._exit(code);
    }

    /// Reads the output, which lets the child finish its end.
    fn readOutput(self: *EndingChild) !void {
        var buffer: [output.len]u8 = undefined;
        var len: usize = 0;
        while (len < output.len) {
            const n = std.c.read(self.master, buffer[len..].ptr, output.len - len);
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            try std.testing.expect(n > 0);
            len += @intCast(n);
        }
    }

    /// Waits, without reaping it, until the status of the child can be taken.
    fn awaitStatus(self: *EndingChild) !void {
        var info: std.c.siginfo_t = undefined;
        while (true) {
            const rc = waitid(P_PID, @intCast(self.pid), &info, WEXITED | WNOWAIT);
            if (std.posix.errno(rc) == .INTR) continue;
            return std.testing.expectEqual(0, rc);
        }
    }

    fn deinit(self: *EndingChild) void {
        // Closing the master discards unread output, so the child can end.
        _ = std.c.close(self.master);
        _ = std.c.close(self.slave);
        if (self.reaped) return;
        var status: c_int = 0;
        while (std.posix.errno(std.c.waitpid(self.pid, &status, 0)) == .INTR) {}
    }
};

test "ProcessWait: a watch of a child that is still ending does not block the loop" {
    if (Backend != kqueue or !builtin.os.tag.isDarwin()) return error.SkipZigTest;

    var child = try EndingChild.spawn();
    defer child.deinit();

    var loop: Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();

    var wait = ProcessWait.init(child.pid);
    loop.add(&wait.c);
    // The child cannot end before this thread reads its output.
    try loop.poll(.zero);
    try std.testing.expect(!wait.c.has_result);
    try std.testing.expect(wait.internal.ending);

    try child.readOutput();
    try loop.run();
    const result = try wait.getResult();
    child.reaped = true;
    try std.testing.expectEqual(EndingChild.code, result.code);
}

test "ProcessWait: a canceled watch of an ending child leaves it to be watched again" {
    if (Backend != kqueue or !builtin.os.tag.isDarwin()) return error.SkipZigTest;

    var child = try EndingChild.spawn();
    defer child.deinit();

    var loop: Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();

    var wait = ProcessWait.init(child.pid);
    loop.add(&wait.c);
    try loop.poll(.zero);
    try std.testing.expect(wait.internal.ending);
    loop.cancel(&wait.c);
    try loop.run();
    try std.testing.expectError(error.Canceled, wait.getResult());

    var again = ProcessWait.init(child.pid);
    loop.add(&again.c);
    try loop.poll(.zero);
    try std.testing.expect(again.internal.ending);
    try child.readOutput();
    try loop.run();
    const result = try again.getResult();
    child.reaped = true;
    try std.testing.expectEqual(EndingChild.code, result.code);
}

test "ProcessWait: two watches of one ending child get one status" {
    if (Backend != kqueue or !builtin.os.tag.isDarwin()) return error.SkipZigTest;

    var child = try EndingChild.spawn();
    defer child.deinit();

    var loop: Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();

    var first = ProcessWait.init(child.pid);
    var second = ProcessWait.init(child.pid);
    loop.add(&first.c);
    loop.add(&second.c);
    try loop.poll(.zero);
    try std.testing.expect(first.internal.ending);
    try std.testing.expect(second.internal.ending);

    try child.readOutput();
    try loop.run();
    const result = try first.getResult();
    child.reaped = true;
    try std.testing.expectEqual(EndingChild.code, result.code);
    try std.testing.expectError(error.ProcessNotFound, second.getResult());
}

test "ProcessWait: SIGCHLD completes only the ending child that has a status" {
    if (Backend != kqueue or !builtin.os.tag.isDarwin()) return error.SkipZigTest;

    var held = try EndingChild.spawn();
    defer held.deinit();
    var read = try EndingChild.spawn();
    defer read.deinit();

    var loop: Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();

    var held_wait = ProcessWait.init(held.pid);
    var read_wait = ProcessWait.init(read.pid);
    loop.add(&held_wait.c);
    loop.add(&read_wait.c);
    try loop.poll(.zero);
    try std.testing.expect(held_wait.internal.ending);
    try std.testing.expect(read_wait.internal.ending);

    try read.readOutput();
    while (!read_wait.c.has_result) try loop.poll(.max);
    _ = try read_wait.getResult();
    read.reaped = true;
    try std.testing.expect(!held_wait.c.has_result);

    try held.readOutput();
    try loop.run();
    _ = try held_wait.getResult();
    held.reaped = true;
}

test "ProcessWait: ending children that ended together all complete" {
    if (Backend != kqueue or !builtin.os.tag.isDarwin()) return error.SkipZigTest;

    var children: [3]EndingChild = undefined;
    var spawned: usize = 0;
    defer for (children[0..spawned]) |*child| child.deinit();
    for (&children) |*child| {
        child.* = try EndingChild.spawn();
        spawned += 1;
    }

    var loop: Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();

    var waits: [3]ProcessWait = undefined;
    for (&waits, &children) |*wait, *child| {
        wait.* = ProcessWait.init(child.pid);
        loop.add(&wait.c);
    }
    try loop.poll(.zero);
    for (&waits) |*wait| try std.testing.expect(wait.internal.ending);

    // Their SIGCHLDs may reach the loop as one event.
    for (&children) |*child| try child.readOutput();
    for (&children) |*child| try child.awaitStatus();
    try loop.run();
    for (&waits, &children) |*wait, *child| {
        const result = try wait.getResult();
        child.reaped = true;
        try std.testing.expectEqual(EndingChild.code, result.code);
    }
}

test "ProcessWait: an ending child under an ignored SIGCHLD is ProcessNotFound" {
    if (Backend != kqueue or !builtin.os.tag.isDarwin()) return error.SkipZigTest;

    // The disposition is the process's: put it back.
    const ignore: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.CHLD, &ignore, &previous);
    defer std.posix.sigaction(.CHLD, &previous, null);

    var child = try EndingChild.spawn();
    defer child.deinit();

    var loop: Loop = undefined;
    try loop.init(.{});
    defer loop.deinit();

    // No status will ever come, so the wait ends while the child is held.
    var wait = ProcessWait.init(child.pid);
    loop.add(&wait.c);
    try loop.run();
    try std.testing.expectError(error.ProcessNotFound, wait.getResult());
}
