// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! Asks one DNS server a few questions over UDP and collects the replies.
//!
//! All the questions go out at once on one socket. The exchange ends when
//! every one of them has a reply, or on the timeout or the first socket error.
//! Which server to ask next, and what the replies mean, is up to the caller.
//!
//! This is a building block of `NetLookup`, not a loop operation of its own.
//! It runs on the thread of the loop it was started on. `on_done` is called
//! exactly once, after a cancel as well, when nothing is running anymore and
//! the socket is closed. It is the last thing the exchange does, so it may
//! free the exchange or start it again.

const std = @import("std");
const builtin = @import("builtin");
const completion_mod = @import("../completion.zig");
const Completion = completion_mod.Completion;
const NetOpen = completion_mod.NetOpen;
const NetConnect = completion_mod.NetConnect;
const NetSendMmsg = completion_mod.NetSendMmsg;
const NetRecv = completion_mod.NetRecv;
const NetClose = completion_mod.NetClose;
const Timer = completion_mod.Timer;
const Loop = @import("../loop.zig").Loop;
const ReadBuf = @import("../buf.zig").ReadBuf;
const net = @import("../../os/net.zig");
const os_time = @import("../../os/time.zig");
const Duration = @import("../../time.zig").Duration;
const Stopwatch = @import("../../time.zig").Stopwatch;
const Timeout = @import("../../time.zig").Timeout;
const message = @import("message.zig");
const dns = @import("root.zig");
const Address = dns.NetLookup.Address;

const UdpExchange = @This();

pub const max_questions = 2;

pub const Question = struct {
    query: message.Query,
    reply_buf: [message.max_udp_size]u8 = undefined,
    /// Points into `reply_buf`, so a question with a reply must not be moved.
    /// It is not asked again.
    reply: ?message.Reply = null,
};

pub const Outcome = enum {
    /// Every question has a reply. The other outcomes may leave some with one.
    answered,
    timeout,
    /// The server cannot be reached.
    failed,
    /// Canceled at any time before `on_done`, even if it was over by then.
    canceled,
};

pub const Options = struct {
    /// Must outlive the exchange.
    server: *const Address,
    /// Each with its own query id. At least one must be without a reply.
    questions: []Question,
    timeout: Duration,
    userdata: ?*anyopaque,
    on_done: *const fn (loop: *Loop, exchange: *UdpExchange) void,
};

options: Options,
/// Set once the exchange is over. Can still change during the cleanup.
outcome: ?Outcome,
handle: @FieldType(NetClose, "handle"),
stage: Stage,

/// What is running: a single operation, or the whole transfer.
const Stage = union(enum) {
    open: NetOpen,
    connect: NetConnect,
    transfer: Transfer,
    close: NetClose,
};

const Transfer = struct {
    send: NetSendMmsg,
    recv: NetRecv,
    timer: Timer,
    /// How many of the three have not finished for good.
    running: usize,

    slots: [max_questions]NetSendMmsg.Slot,
    recv_iov: [1]net.iovec,
    /// One byte over what we ask for, to tell when a datagram was cut short.
    recv_buf: [message.max_udp_size + 1]u8,
};

/// Starts the exchange. `getOutcome` is valid from `on_done`.
pub fn start(self: *UdpExchange, loop: *Loop, options: Options) void {
    if (dns.route != .resolver) @compileError("our own DNS resolver is not used on this platform");
    std.debug.assert(options.questions.len <= max_questions);
    self.options = options;
    std.debug.assert(!self.allAnswered());
    self.outcome = null;
    self.stage = .{ .open = .init(
        .fromPosix(options.server.any.family),
        .dgram,
        .ip,
        .{ .nonblocking = true },
    ) };
    self.addChild(loop, &self.stage.open.c, onOpened);
}

/// Ends the exchange early. Must not be called after `on_done`.
pub fn cancel(self: *UdpExchange, loop: *Loop) void {
    const cleaning_up = self.outcome != null;
    self.outcome = .canceled;
    if (cleaning_up) return;
    switch (self.stage) {
        .open => |*open| loop.cancel(&open.c),
        .connect => |*connect| loop.cancel(&connect.c),
        .transfer => self.stopTransfer(loop),
        .close => unreachable, // only entered with an outcome
    }
}

pub fn getOutcome(self: *const UdpExchange) Outcome {
    return self.outcome.?;
}

fn addChild(self: *UdpExchange, loop: *Loop, child: *Completion, callback: *const Completion.CallbackFn) void {
    child.userdata = self;
    child.callback = callback;
    loop.addInternal(child);
}

fn fromChild(loop: *Loop, child: *Completion) *UdpExchange {
    std.debug.assert(child.getLoop() == loop);
    return @ptrCast(@alignCast(child.userdata.?));
}

fn onOpened(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    self.handle = self.stage.open.getResult() catch {
        // There is no socket to close.
        if (self.outcome == null) self.outcome = .failed;
        return self.options.on_done(loop, self);
    };
    if (self.outcome != null) return self.close(loop);

    // Has the kernel drop datagrams from anyone else, and report a server
    // that is not listening right away.
    const server = self.options.server;
    self.stage = .{ .connect = .init(self.handle, &server.any, dns.addressLen(server)) };
    self.addChild(loop, &self.stage.connect.c, onConnected);
}

fn onConnected(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    self.stage.connect.getResult() catch {
        if (self.outcome == null) self.outcome = .failed;
    };
    if (self.outcome != null) return self.close(loop);

    self.stage = .{ .transfer = undefined };
    const transfer = &self.stage.transfer;
    var count: usize = 0;
    for (self.options.questions) |*question| {
        if (question.reply != null) continue;
        transfer.slots[count] = .{ .data = question.query.datagram() };
        count += 1;
    }
    transfer.send = .init(self.handle, transfer.slots[0..count], .{});
    transfer.recv = .init(self.handle, .fromSlice(&transfer.recv_buf, &transfer.recv_iov), .{});
    const timeout: Timeout = .{ .duration = self.options.timeout };
    transfer.timer = .init(timeout);
    transfer.timer.c.userdata = self;
    transfer.timer.c.callback = onTimeout;
    transfer.running = 3;
    self.addChild(loop, &transfer.send.c, onSent);
    self.addChild(loop, &transfer.recv.c, onReceived);
    // Unlike `add`, counts from now and not from the loop's last poll.
    loop.setTimer(&transfer.timer, timeout);
}

fn onSent(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    const transfer = &self.stage.transfer;
    const sent = transfer.send.getResult() catch {
        self.endTransfer(loop, .failed);
        return self.childDone(loop);
    };
    const rest = transfer.send.slots[sent..];
    if (self.outcome != null or rest.len == 0) return self.childDone(loop);

    transfer.send = .init(self.handle, rest, .{});
    self.addChild(loop, &transfer.send.c, onSent);
}

fn onReceived(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    const transfer = &self.stage.transfer;
    const len = transfer.recv.getResult() catch {
        self.endTransfer(loop, .failed);
        return self.childDone(loop);
    };
    self.takeReply(transfer.recv_buf[0..len]);
    if (self.allAnswered()) self.endTransfer(loop, .answered);
    if (self.outcome != null) return self.childDone(loop);

    transfer.recv = .init(self.handle, .fromSlice(&transfer.recv_buf, &transfer.recv_iov), .{});
    self.addChild(loop, &transfer.recv.c, onReceived);
}

fn onTimeout(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    // Fails only when canceled, which is after the outcome was decided.
    if (self.stage.transfer.timer.getResult()) |_| {
        self.endTransfer(loop, .timeout);
    } else |_| {}
    self.childDone(loop);
}

/// Hands a datagram to the question it answers. Anything else is ignored.
fn takeReply(self: *UdpExchange, datagram: []const u8) void {
    for (self.options.questions) |*question| {
        if (question.reply != null) continue;
        var reply = message.Reply.parse(datagram, &question.query) orelse continue;
        const kept = question.reply_buf[0..@min(datagram.len, message.max_udp_size)];
        @memcpy(kept, datagram[0..kept.len]);
        reply.msg = kept;
        // The server ignored our limit, and the end of its reply is lost.
        if (kept.len < datagram.len) reply.truncated = true;
        question.reply = reply;
        return;
    }
}

fn allAnswered(self: *const UdpExchange) bool {
    for (self.options.questions) |*question| {
        if (question.reply == null) return false;
    }
    return true;
}

/// Decides the outcome, unless it was already, and stops what still runs.
fn endTransfer(self: *UdpExchange, loop: *Loop, outcome: Outcome) void {
    if (self.outcome != null) return;
    self.outcome = outcome;
    self.stopTransfer(loop);
}

fn stopTransfer(self: *UdpExchange, loop: *Loop) void {
    const transfer = &self.stage.transfer;
    // Has no effect on those that have finished.
    loop.cancel(&transfer.send.c);
    loop.cancel(&transfer.recv.c);
    loop.cancel(&transfer.timer.c);
}

fn childDone(self: *UdpExchange, loop: *Loop) void {
    const transfer = &self.stage.transfer;
    transfer.running -= 1;
    if (transfer.running > 0) return;
    // The last reply may have been received together with the timeout. The
    // caller must not ask again with nothing left to ask.
    if (self.outcome != .canceled and self.allAnswered()) self.outcome = .answered;
    self.close(loop);
}

fn close(self: *UdpExchange, loop: *Loop) void {
    self.stage = .{ .close = .init(self.handle) };
    self.addChild(loop, &self.stage.close.c, onClosed);
}

fn onClosed(loop: *Loop, child: *Completion) void {
    const self = fromChild(loop, child);
    self.options.on_done(loop, self);
}

// -- Tests ---------------------------------------------------------------------

const NetRecvFrom = completion_mod.NetRecvFrom;
const TestReply = message.TestReply;

/// Owns an exchange, and a server on the same loop that acts once it has
/// received `question_count` queries.
const Fixture = struct {
    loop: Loop,
    behavior: Behavior,
    exchange: UdpExchange,
    questions: [2]Question,
    question_count: usize,
    done_count: usize,
    /// How many times `onDone` starts the exchange again.
    restarts: usize,

    server: net.fd_t,
    address: Address,
    recv: NetRecvFrom,
    recv_buf: [message.max_udp_size]u8,
    recv_iov: [1]net.iovec,
    peer: Address,
    peer_len: net.socklen_t,
    replies: [2]TestReply,
    received: usize,

    const late_by: Duration = .fromMilliseconds(300);
    const Behavior = enum { answer, answer_swapped, answer_late, junk_first, answer_one, oversized, cancel };

    fn init(self: *Fixture, behavior: Behavior) !void {
        try self.loop.init(.{});
        errdefer self.loop.deinit();
        self.behavior = behavior;
        self.question_count = 2;
        self.done_count = 0;
        self.restarts = 0;
        self.received = 0;

        self.server = try net.socket(.ipv4, .dgram, .ip, .{ .nonblocking = true });
        errdefer net.close(self.server);
        self.address = .{ .in = .{
            .family = net.AF.INET,
            .port = 0,
            .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
            .zero = @splat(0),
        } };
        var len: net.socklen_t = @sizeOf(net.sockaddr.in);
        try net.bind(self.server, &self.address.any, len);
        try net.getsockname(self.server, &self.address.any, &len);

        self.questions = .{ .{ .query = undefined }, .{ .query = undefined } };
        try self.questions[0].query.init(1, "example.com", .a);
        try self.questions[1].query.init(2, "example.com", .aaaa);
    }

    fn deinit(self: *Fixture) void {
        self.loop.deinit();
        net.close(self.server);
    }

    fn startExchange(self: *Fixture, timeout: Duration) void {
        self.exchange.start(&self.loop, .{
            .server = &self.address,
            .questions = self.questions[0..self.question_count],
            .timeout = timeout,
            .userdata = self,
            .on_done = onDone,
        });
    }

    fn run(self: *Fixture, timeout: Duration) !Outcome {
        self.receive();
        self.startExchange(timeout);
        try self.loop.run();
        try std.testing.expectEqual(1, self.done_count);
        return self.exchange.getOutcome();
    }

    fn onDone(loop: *Loop, exchange: *UdpExchange) void {
        const self: *Fixture = @ptrCast(@alignCast(exchange.options.userdata.?));
        self.done_count += 1;
        if (self.received < self.question_count) loop.cancel(&self.recv.c);
        if (self.restarts > 0) {
            self.restarts -= 1;
            self.received = 0;
            for (&self.questions) |*question| question.reply = null;
            self.receive();
            self.startExchange(.fromSeconds(10));
        }
    }

    fn receive(self: *Fixture) void {
        self.peer_len = @sizeOf(Address);
        self.recv = .init(self.server, .fromSlice(&self.recv_buf, &self.recv_iov), .{}, &self.peer.any, &self.peer_len);
        self.recv.c.userdata = self;
        self.recv.c.callback = onQuery;
        self.loop.addInternal(&self.recv.c);
    }

    fn onQuery(loop: *Loop, child: *Completion) void {
        const self: *Fixture = @ptrCast(@alignCast(child.userdata.?));
        const len = self.recv.getResult() catch return;
        self.replies[self.received] = .init(self.recv_buf[0..len], .{});
        self.received += 1;
        if (self.received < self.question_count) return self.receive();

        switch (self.behavior) {
            .answer => for (self.replies[0..self.question_count]) |*reply| self.send(reply.bytes()),
            .answer_late => {
                self.send(self.replies[0].bytes());
                os_time.sleep(late_by);
            },
            .answer_swapped => {
                self.send(self.replies[1].bytes());
                self.send(self.replies[0].bytes());
            },
            .junk_first => {
                self.send("");
                self.send("junk");
                var wrong_id = self.replies[0];
                wrong_id.buf[0] ^= 0xff;
                self.send(wrong_id.bytes());
                for (&self.replies) |*reply| self.send(reply.bytes());
            },
            .answer_one => self.send(self.replies[0].bytes()),
            .oversized => {
                var data: [message.max_udp_size + 100]u8 = @splat(0);
                const reply = self.replies[0].bytes();
                @memcpy(data[0..reply.len], reply);
                self.send(&data);
            },
            .cancel => {
                self.exchange.cancel(loop);
                self.exchange.cancel(loop);
            },
        }
    }

    fn send(self: *Fixture, data: []const u8) void {
        const iov = [_]net.iovec_const{net.iovecConstFromSlice(data)};
        const sent = net.sendto(self.server, &iov, .{}, &self.peer.any, self.peer_len) catch |err| {
            std.debug.panic("test server failed to reply: {}", .{err});
        };
        std.debug.assert(sent == data.len);
    }
};

test "UdpExchange: every question is answered" {
    for ([_]Fixture.Behavior{ .answer, .answer_swapped, .junk_first }) |behavior| {
        var f: Fixture = undefined;
        try f.init(behavior);
        defer f.deinit();

        try std.testing.expectEqual(.answered, try f.run(.fromSeconds(10)));
        try std.testing.expectEqual(.a, f.questions[0].reply.?.qtype);
        try std.testing.expectEqual(.aaaa, f.questions[1].reply.?.qtype);
    }
}

test "UdpExchange: a timeout keeps the replies that came" {
    var f: Fixture = undefined;
    try f.init(.answer_one);
    defer f.deinit();

    try std.testing.expectEqual(.timeout, try f.run(.fromMilliseconds(200)));
    const answered = @as(usize, @intFromBool(f.questions[0].reply != null)) + @intFromBool(f.questions[1].reply != null);
    try std.testing.expectEqual(1, answered);
}

test "UdpExchange: only the open questions are asked, and it can be started again" {
    var f: Fixture = undefined;
    try f.init(.answer);
    defer f.deinit();
    try std.testing.expectEqual(.answered, try f.run(.fromSeconds(10)));

    f.questions[1].reply = null;
    f.received = 0;
    f.done_count = 0;
    // The server waits for a second query, which must not come.
    try std.testing.expectEqual(.timeout, try f.run(.fromMilliseconds(200)));
    try std.testing.expectEqual(1, f.received);
}

test "UdpExchange: a reply that is waiting when the timeout passes counts" {
    var f: Fixture = undefined;
    try f.init(.answer_late);
    defer f.deinit();
    f.question_count = 1;
    try std.testing.expectEqual(.answered, try f.run(.fromMilliseconds(200)));
}

test "UdpExchange: a reply over the size limit is truncated" {
    var f: Fixture = undefined;
    try f.init(.oversized);
    defer f.deinit();
    f.question_count = 1;
    try std.testing.expectEqual(.answered, try f.run(.fromSeconds(10)));
    try std.testing.expect(f.questions[0].reply.?.truncated);
    try std.testing.expectEqual(message.max_udp_size, f.questions[0].reply.?.msg.len);
}

test "UdpExchange: started again from on_done" {
    var f: Fixture = undefined;
    try f.init(.answer);
    defer f.deinit();
    f.restarts = 2;
    f.receive();
    f.startExchange(.fromSeconds(10));
    try f.loop.run();
    try std.testing.expectEqual(3, f.done_count);
    try std.testing.expectEqual(.answered, f.exchange.getOutcome());
}

test "UdpExchange: canceled at every point" {
    var polls: usize = 0;
    while (true) : (polls += 1) {
        var f: Fixture = undefined;
        try f.init(.answer);
        defer f.deinit();
        f.receive();
        f.startExchange(.fromSeconds(10));
        for (0..polls) |_| {
            if (f.done_count == 0) try f.loop.poll(.max);
        }
        if (f.done_count > 0) break;
        f.exchange.cancel(&f.loop);
        try f.loop.run();
        try std.testing.expectEqual(1, f.done_count);
        try std.testing.expectEqual(.canceled, f.exchange.getOutcome());
    }
    try std.testing.expect(polls > 1);
}

test "UdpExchange: canceled while waiting for replies" {
    var f: Fixture = undefined;
    try f.init(.cancel);
    defer f.deinit();
    try std.testing.expectEqual(.canceled, try f.run(.fromSeconds(10)));
}

test "UdpExchange: canceled right after the start" {
    var f: Fixture = undefined;
    try f.init(.answer);
    defer f.deinit();

    f.receive();
    f.startExchange(.fromSeconds(10));
    f.exchange.cancel(&f.loop);
    try f.loop.run();
    try std.testing.expectEqual(1, f.done_count);
    try std.testing.expectEqual(.canceled, f.exchange.getOutcome());
    try std.testing.expectEqual(0, f.received);
}

test "UdpExchange: a server that is not listening fails without the timeout" {
    // Only Linux is certain to report the refusal on loopback.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var f: Fixture = undefined;
    try f.init(.answer);
    defer f.deinit();

    // Point the exchange at a port that was just given up.
    const unused = try net.socket(.ipv4, .dgram, .ip, .{ .nonblocking = true });
    var address = f.address;
    address.in.port = 0;
    var len: net.socklen_t = @sizeOf(net.sockaddr.in);
    {
        defer net.close(unused);
        try net.bind(unused, &address.any, len);
        try net.getsockname(unused, &address.any, &len);
    }
    f.address = address;

    var stopwatch = Stopwatch.start();
    try std.testing.expectEqual(.failed, try f.run(.fromSeconds(30)));
    try std.testing.expect(stopwatch.read().toSeconds() < 10);
}
