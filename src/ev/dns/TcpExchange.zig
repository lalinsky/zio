// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! Asks one DNS server one question over TCP, for a reply too large for UDP.
//!
//! The socket operations run one after another, next to a single timer that
//! covers the whole exchange. Which server to ask next, and what the reply
//! means, is up to the caller.
//!
//! This is a building block of `NetLookup`, not a loop operation of its own.
//! It runs on the thread of the loop it was started on. `on_done` is called
//! exactly once, after a cancel as well, when nothing is running anymore and
//! the socket is closed. It is the last thing the exchange does, so it may
//! free the exchange or start it again.

const std = @import("std");
const completion_mod = @import("../completion.zig");
const Completion = completion_mod.Completion;
const NetOpen = completion_mod.NetOpen;
const NetConnect = completion_mod.NetConnect;
const NetSend = completion_mod.NetSend;
const NetRecv = completion_mod.NetRecv;
const NetClose = completion_mod.NetClose;
const Timer = completion_mod.Timer;
const Loop = @import("../loop.zig").Loop;
const net = @import("../../os/net.zig");
const os_time = @import("../../os/time.zig");
const Duration = @import("../../time.zig").Duration;
const Timeout = @import("../../time.zig").Timeout;
const message = @import("message.zig");
const dns = @import("root.zig");
const Address = dns.NetLookup.Address;

const TcpExchange = @This();

pub const Outcome = enum {
    /// `reply` is set.
    answered,
    timeout,
    /// The server cannot be reached, or did not send a complete reply.
    failed,
    /// Canceled at any time before `on_done`, even if it was over by then.
    canceled,
};

pub const Options = struct {
    /// Must outlive the exchange.
    server: *const Address,
    /// Must outlive the exchange.
    query: *const message.Query,
    timeout: Duration,
    userdata: ?*anyopaque,
    on_done: *const fn (loop: *Loop, exchange: *TcpExchange) void,
};

options: Options,
/// Set once the exchange is over. Can still change during the cleanup.
outcome: ?Outcome,
/// Valid from `on_done` if the outcome is `answered`. The caller must free
/// `reply.msg` with the loop's allocator.
reply: message.Reply,

handle: @FieldType(NetClose, "handle"),
step: Step,
step_running: bool,
timer: Timer,
timer_running: bool,

/// Bytes sent of the query, or received of what is being read.
transferred: usize,
len_buf: [2]u8,
/// The reply, once its length is known.
data: ?[]u8,
send_iov: [1]net.iovec_const,
recv_iov: [1]net.iovec,

const Step = union(enum) {
    open: NetOpen,
    connect: NetConnect,
    send: NetSend,
    recv: NetRecv,
    close: NetClose,
};

/// Starts the exchange. `getOutcome` is valid from `on_done`.
pub fn start(self: *TcpExchange, loop: *Loop, options: Options) void {
    if (!dns.resolver_supported) @compileError("the DNS resolver does not support this backend");
    self.options = options;
    self.outcome = null;
    self.transferred = 0;
    self.data = null;

    const timeout: Timeout = .{ .duration = options.timeout };
    self.timer = .init(timeout);
    self.timer.c.userdata = self;
    self.timer.c.callback = onTimeout;
    self.timer_running = true;
    // Unlike `add`, counts from now and not from the loop's last poll.
    loop.setTimer(&self.timer, timeout);

    self.step = .{ .open = .init(
        .fromPosix(options.server.any.family),
        .stream,
        .ip,
        .{ .nonblocking = true },
    ) };
    self.step_running = true;
    self.addChild(loop, &self.step.open.c, onOpened);
}

/// Ends the exchange early. Must not be called after `on_done`.
pub fn cancel(self: *TcpExchange, loop: *Loop) void {
    const cleaning_up = self.outcome != null;
    self.outcome = .canceled;
    if (!cleaning_up) self.stop(loop);
}

pub fn getOutcome(self: *const TcpExchange) Outcome {
    return self.outcome.?;
}

fn addChild(self: *TcpExchange, loop: *Loop, child: *Completion, callback: *const Completion.CallbackFn) void {
    child.userdata = self;
    child.callback = callback;
    loop.addInternal(child);
}

fn fromChild(loop: *Loop, child: *Completion) *TcpExchange {
    std.debug.assert(child.getLoop() == loop);
    return @ptrCast(@alignCast(child.userdata.?));
}

fn onOpened(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    self.handle = self.step.open.getResult() catch {
        self.end(loop, .failed);
        // There is no socket to close.
        return self.stepsDone(loop);
    };
    if (self.outcome != null) return self.close(loop);

    const server = self.options.server;
    self.step = .{ .connect = .init(self.handle, &server.any, dns.addressLen(server)) };
    self.addChild(loop, &self.step.connect.c, onConnected);
}

fn onConnected(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    self.step.connect.getResult() catch self.end(loop, .failed);
    if (self.outcome != null) return self.close(loop);
    self.sendRest(loop);
}

fn sendRest(self: *TcpExchange, loop: *Loop) void {
    const rest = self.options.query.stream()[self.transferred..];
    self.step = .{ .send = .init(self.handle, .fromSlice(rest, &self.send_iov), .{}) };
    self.addChild(loop, &self.step.send.c, onSent);
}

fn onSent(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    if (self.step.send.getResult()) |sent| {
        self.transferred += sent;
    } else |_| {
        self.end(loop, .failed);
    }
    if (self.outcome != null) return self.close(loop);
    if (self.transferred < self.options.query.stream().len) return self.sendRest(loop);

    self.transferred = 0;
    self.receiveRest(loop);
}

/// What is being read: the length, then the reply.
fn target(self: *TcpExchange) []u8 {
    return self.data orelse &self.len_buf;
}

fn receiveRest(self: *TcpExchange, loop: *Loop) void {
    const rest = self.target()[self.transferred..];
    self.step = .{ .recv = .init(self.handle, .fromSlice(rest, &self.recv_iov), .{}) };
    self.addChild(loop, &self.step.recv.c, onReceived);
}

fn onReceived(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    // Zero is the end of the stream.
    const received = self.step.recv.getResult() catch 0;
    if (received == 0) self.end(loop, .failed);
    if (self.outcome != null) return self.close(loop);

    self.transferred += received;
    if (self.transferred == self.target().len) {
        if (self.data) |data| self.takeReply(loop, data) else self.allocateReply(loop);
    }
    if (self.outcome != null) return self.close(loop);
    self.receiveRest(loop);
}

fn allocateReply(self: *TcpExchange, loop: *Loop) void {
    const len = std.mem.readInt(u16, &self.len_buf, .big);
    if (len < message.header_len) return self.end(loop, .failed);
    self.data = loop.allocator.alloc(u8, len) catch return self.end(loop, .failed);
    self.transferred = 0;
}

fn takeReply(self: *TcpExchange, loop: *Loop, data: []const u8) void {
    const reply = message.Reply.parse(data, self.options.query) orelse return self.end(loop, .failed);
    // There is nowhere left to get the rest from.
    if (reply.truncated) return self.end(loop, .failed);
    self.reply = reply;
    self.end(loop, .answered);
}

fn onTimeout(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    self.timer_running = false;
    // Fails only when canceled, which is after the outcome was decided.
    if (self.timer.getResult()) |_| self.end(loop, .timeout) else |_| {}
    self.checkDone(loop);
}

/// Decides the outcome, unless it was already, and stops what still runs.
fn end(self: *TcpExchange, loop: *Loop, outcome: Outcome) void {
    if (self.outcome != null) return;
    self.outcome = outcome;
    self.stop(loop);
}

/// Has no effect on a step or timer that has finished. A stopped step still
/// calls back, and that closes the socket.
fn stop(self: *TcpExchange, loop: *Loop) void {
    loop.cancel(&self.timer.c);
    switch (self.step) {
        .close => unreachable, // only entered with an outcome
        inline else => |*op| loop.cancel(&op.c),
    }
}

fn close(self: *TcpExchange, loop: *Loop) void {
    self.step = .{ .close = .init(self.handle) };
    self.addChild(loop, &self.step.close.c, onClosed);
}

fn onClosed(loop: *Loop, child: *Completion) void {
    fromChild(loop, child).stepsDone(loop);
}

fn stepsDone(self: *TcpExchange, loop: *Loop) void {
    self.step_running = false;
    self.checkDone(loop);
}

fn checkDone(self: *TcpExchange, loop: *Loop) void {
    if (self.step_running or self.timer_running) return;
    if (self.outcome != .answered) {
        if (self.data) |data| loop.allocator.free(data);
    }
    self.options.on_done(loop, self);
}

// -- Tests ---------------------------------------------------------------------

const NetAccept = completion_mod.NetAccept;
const TestReply = message.TestReply;

/// Owns an exchange, and a server on the same loop that takes one connection,
/// reads the query, sends `out`, and waits for the client to hang up.
const Fixture = struct {
    loop: Loop,
    behavior: Behavior,
    query: message.Query,
    exchange: TcpExchange,
    done_count: usize,
    /// Where `onDone` starts the exchange once more.
    retry_address: ?Address,

    listener: net.fd_t,
    address: Address,
    accept: NetAccept,
    conn: net.fd_t,
    op: union { recv: NetRecv, send: NetSend, close: NetClose },
    in_buf: [512]u8,
    in_len: usize,
    in_iov: [1]net.iovec,
    out_buf: [65537]u8,
    out: []const u8,
    out_iov: [1]net.iovec_const,

    const Behavior = enum {
        answer,
        /// One byte at a time.
        answer_slowly,
        answer_large,
        hang_up,
        hang_up_halfway,
        stop_halfway,
        wrong_question,
        truncated,
        short_length,
    };
    const short_timeout: Duration = .fromMilliseconds(200);

    fn init(self: *Fixture, behavior: Behavior) !void {
        try self.loop.init(.{ .allocator = std.testing.allocator });
        errdefer self.loop.deinit();
        self.behavior = behavior;
        self.done_count = 0;
        self.retry_address = null;
        self.in_len = 0;
        try self.query.init(1, "example.com", .a);

        self.listener = try net.socket(.ipv4, .stream, .ip, .{ .nonblocking = true });
        errdefer net.close(self.listener);
        self.address = .{ .in = .{
            .family = net.AF.INET,
            .port = 0,
            .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
            .zero = @splat(0),
        } };
        var len: net.socklen_t = @sizeOf(net.sockaddr.in);
        try net.bind(self.listener, &self.address.any, len);
        try net.getsockname(self.listener, &self.address.any, &len);
        try net.listen(self.listener, 1);
    }

    fn deinit(self: *Fixture) void {
        self.loop.deinit();
        net.close(self.listener);
    }

    fn begin(self: *Fixture, timeout: Duration) void {
        self.accept = .init(self.listener, null, null);
        self.addServerOp(&self.accept.c, onAccepted);
        self.startExchange(timeout);
    }

    fn startExchange(self: *Fixture, timeout: Duration) void {
        self.exchange.start(&self.loop, .{
            .server = &self.address,
            .query = &self.query,
            .timeout = timeout,
            .userdata = self,
            .on_done = onDone,
        });
    }

    fn run(self: *Fixture, timeout: Duration) !Outcome {
        self.begin(timeout);
        try self.loop.run();
        try std.testing.expectEqual(1, self.done_count);
        return self.exchange.getOutcome();
    }

    fn onDone(loop: *Loop, exchange: *TcpExchange) void {
        const self: *Fixture = @ptrCast(@alignCast(exchange.options.userdata.?));
        self.done_count += 1;
        if (self.retry_address) |address| {
            self.retry_address = null;
            self.address = address;
            return self.startExchange(.fromSeconds(10));
        }
        loop.cancel(&self.accept.c);
    }

    fn freeReply(self: *Fixture) void {
        self.loop.allocator.free(self.exchange.reply.msg);
    }

    fn addServerOp(self: *Fixture, c: *Completion, callback: *const Completion.CallbackFn) void {
        c.userdata = self;
        c.callback = callback;
        self.loop.addInternal(c);
    }

    fn fromOp(c: *Completion) *Fixture {
        return @ptrCast(@alignCast(c.userdata.?));
    }

    fn onAccepted(_: *Loop, c: *Completion) void {
        const self = fromOp(c);
        self.conn = self.accept.getResult() catch return;
        self.receive();
    }

    fn receive(self: *Fixture) void {
        self.op = .{ .recv = .init(self.conn, .fromSlice(self.in_buf[self.in_len..], &self.in_iov), .{}) };
        self.addServerOp(&self.op.recv.c, onServerReceived);
    }

    fn onServerReceived(_: *Loop, c: *Completion) void {
        const self = fromOp(c);
        const len = self.op.recv.getResult() catch 0;
        if (len == 0) return self.hangUp();
        self.in_len += len;
        if (self.in_len < self.query.stream().len) return self.receive();

        std.debug.assert(std.mem.eql(u8, self.in_buf[0..self.in_len], self.query.stream()));
        if (self.behavior == .hang_up) return self.hangUp();
        self.prepare();
        self.sendNext();
    }

    fn prepare(self: *Fixture) void {
        var reply: TestReply = .init(self.query.datagram(), .{ .truncated = self.behavior == .truncated });
        reply.add(1, &.{ 10, 0, 0, 1 });
        if (self.behavior == .wrong_question) reply.buf[message.header_len + 1] = 'x';

        @memset(&self.out_buf, 0);
        @memcpy(self.out_buf[2..][0..reply.len], reply.bytes());
        const len: usize = switch (self.behavior) {
            .answer_large => 65535,
            .short_length => message.header_len - 1,
            else => reply.len,
        };
        std.mem.writeInt(u16, self.out_buf[0..2], @intCast(len), .big);
        const sent_len = switch (self.behavior) {
            .stop_halfway, .hang_up_halfway => len / 2,
            else => len,
        };
        self.out = self.out_buf[0 .. 2 + sent_len];
    }

    fn sendNext(self: *Fixture) void {
        const len = if (self.behavior == .answer_slowly) 1 else self.out.len;
        self.op = .{ .send = .init(self.conn, .fromSlice(self.out[0..len], &self.out_iov), .{}) };
        self.addServerOp(&self.op.send.c, onServerSent);
    }

    fn onServerSent(_: *Loop, c: *Completion) void {
        const self = fromOp(c);
        const len = self.op.send.getResult() catch return self.hangUp();
        self.out = self.out[len..];
        if (self.out.len > 0) return self.sendNext();
        if (self.behavior == .hang_up_halfway) return self.hangUp();
        self.receive();
    }

    fn hangUp(self: *Fixture) void {
        self.op = .{ .close = .init(self.conn) };
        self.addServerOp(&self.op.close.c, onHungUp);
    }

    fn onHungUp(_: *Loop, _: *Completion) void {}
};

test "TcpExchange: answered" {
    for ([_]Fixture.Behavior{ .answer, .answer_slowly, .answer_large }) |behavior| {
        var f: Fixture = undefined;
        try f.init(behavior);
        defer f.deinit();
        try std.testing.expectEqual(.answered, try f.run(.fromSeconds(10)));
        defer f.freeReply();

        const reply = &f.exchange.reply;
        if (behavior == .answer_large) try std.testing.expectEqual(65535, reply.msg.len);
        var it = reply.addresses();
        try std.testing.expectEqualSlices(u8, &.{ 10, 0, 0, 1 }, (try it.next()).?.data);
    }
}

test "TcpExchange: the timeout counts from the start, however long ago the loop polled" {
    var f: Fixture = undefined;
    try f.init(.answer);
    defer f.deinit();
    os_time.sleep(.fromMilliseconds(600));
    try std.testing.expectEqual(.answered, try f.run(.fromMilliseconds(500)));
    f.freeReply();
}

test "TcpExchange: no memory for the reply is a failure" {
    var f: Fixture = undefined;
    try f.init(.answer);
    defer f.deinit();
    const allocator = f.loop.allocator;
    f.loop.allocator = std.testing.failing_allocator;
    defer f.loop.allocator = allocator;
    try std.testing.expectEqual(.failed, try f.run(.fromSeconds(10)));
}

test "TcpExchange: an incomplete or wrong reply is a failure" {
    for ([_]Fixture.Behavior{ .hang_up, .hang_up_halfway, .wrong_question, .truncated, .short_length }) |behavior| {
        var f: Fixture = undefined;
        try f.init(behavior);
        defer f.deinit();
        try std.testing.expectEqual(.failed, try f.run(.fromSeconds(10)));
    }
}

test "TcpExchange: timeout in the middle of the reply" {
    var f: Fixture = undefined;
    try f.init(.stop_halfway);
    defer f.deinit();
    try std.testing.expectEqual(.timeout, try f.run(Fixture.short_timeout));
}

test "TcpExchange: canceled at every point" {
    for ([_]Fixture.Behavior{ .answer, .answer_slowly }) |behavior| {
        var polls: usize = 0;
        while (true) : (polls += 1) {
            var f: Fixture = undefined;
            try f.init(behavior);
            defer f.deinit();
            f.begin(.fromSeconds(10));
            for (0..polls) |_| {
                if (f.done_count == 0) try f.loop.poll(.max);
            }
            const finished = f.done_count > 0;
            if (!finished) {
                f.exchange.cancel(&f.loop);
                f.exchange.cancel(&f.loop);
            }
            try f.loop.run();
            try std.testing.expectEqual(1, f.done_count);
            if (finished) {
                try std.testing.expectEqual(.answered, f.exchange.getOutcome());
                f.freeReply();
                break;
            }
            try std.testing.expectEqual(.canceled, f.exchange.getOutcome());
        }
        try std.testing.expect(polls > 3);
    }
}

/// An address that was just given up, so nothing listens there.
fn unusedAddress() !Address {
    const fd = try net.socket(.ipv4, .stream, .ip, .{ .nonblocking = true });
    defer net.close(fd);
    var address: Address = .{ .in = .{
        .family = net.AF.INET,
        .port = 0,
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
        .zero = @splat(0),
    } };
    var len: net.socklen_t = @sizeOf(net.sockaddr.in);
    try net.bind(fd, &address.any, len);
    try net.getsockname(fd, &address.any, &len);
    return address;
}

test "TcpExchange: a server that is not listening is a failure" {
    var f: Fixture = undefined;
    try f.init(.answer);
    defer f.deinit();
    f.address = try unusedAddress();
    try std.testing.expectEqual(.failed, try f.run(.fromSeconds(30)));
}

test "TcpExchange: started again from on_done" {
    var f: Fixture = undefined;
    try f.init(.answer);
    defer f.deinit();
    f.retry_address = f.address;
    f.address = try unusedAddress();
    f.begin(.fromSeconds(30));
    try f.loop.run();
    try std.testing.expectEqual(2, f.done_count);
    try std.testing.expectEqual(.answered, f.exchange.getOutcome());
    f.freeReply();
}
