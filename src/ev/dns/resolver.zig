// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! Our own resolver: runs a `NetLookup` with the loop's sockets and timers.
//!
//! This decides what to do next and leaves the work to `ConfigLoad`,
//! `UdpExchange` and `TcpExchange`, one of which runs at any time:
//!
//!     start ──► ConfigLoad, if due ──► hosts file, localhost
//!                                           │
//!       ┌─────────────── next name ◄────────┤
//!       ▼                    ▲              ▼
//!     UdpExchange ──► TcpExchange, if ──► conclude ──► finish
//!       ▲             truncated             │
//!       └────────────── next server ◄───────┘
//!
//! There is no state of its own to cancel. The piece that runs is canceled,
//! and reports that when it is done.

const std = @import("std");
const Loop = @import("../loop.zig").Loop;
const net = @import("../../os/net.zig");
const posix = @import("../../os/posix.zig");
const file = @import("../file.zig");
const zio_net = @import("../../net.zig");
const message = @import("message.zig");
const config = @import("config.zig");
const address_order = @import("address_order.zig");
const Hosts = @import("../../dns/resolver/hosts.zig").Hosts;
const NameIterator = @import("names.zig").NameIterator;
const isForDns = @import("names.zig").isForDns;
const max_text_len = @import("names.zig").max_len;
const UdpExchange = @import("UdpExchange.zig");
const TcpExchange = @import("TcpExchange.zig");
const dns = @import("root.zig");
const NetLookup = dns.NetLookup;
const Address = NetLookup.Address;

/// How many of the configured servers are used. The limit of libc.
const max_servers = 3;

pub const Internal = struct {
    op: *NetLookup,
    snapshot: ?config.Snapshot,

    names: NameIterator,
    name_buf: [max_text_len]u8,
    /// Reported when no name has addresses.
    err: NetLookup.Error,
    /// The last failure of a server asked about the current name. Does not
    /// matter once another server settles the questions.
    server_err: NetLookup.Error,

    /// What is asked about the current name. A question is settled once it has
    /// a reply that is not truncated.
    questions: [UdpExchange.max_questions]UdpExchange.Question,
    /// Memory of replies received over TCP.
    tcp_replies: [UdpExchange.max_questions]?[]const u8,
    question_count: usize,

    /// Servers asked about the current name so far, counting repeats.
    tries: usize,
    /// Which server is asked first.
    first_server: usize,

    stage: Stage,

    const Stage = union(enum) {
        load: config.ConfigLoad,
        udp: UdpExchange,
        tcp: struct { exchange: TcpExchange, question: usize },
    };

    fn activeQuestions(self: *Internal) []UdpExchange.Question {
        return self.questions[0..self.question_count];
    }
};

/// Whether the name is one that only the system's resolver can deal with:
/// multicast DNS names, and addresses with a zone.
pub fn needsSystem(name: []const u8) bool {
    const bare = if (std.mem.endsWith(u8, name, ".")) name[0 .. name.len - 1] else name;
    return std.ascii.endsWithIgnoreCase(bare, ".local") or std.mem.findScalar(u8, name, '%') != null;
}

pub fn start(loop: *Loop, op: *NetLookup, self: *Internal) void {
    self.op = op;
    self.snapshot = null;
    self.question_count = 0;
    self.tcp_replies = @splat(null);
    self.err = error.UnknownHostName;

    if (op.name.len == 0 or op.name.len > dns.max_name_len or std.mem.findScalar(u8, op.name, 0) != null) {
        return finish(loop, self, error.UnknownHostName);
    }
    if (zio_net.IpAddress.parseIp(op.name, op.port)) |addr| {
        return finish(loop, self, literal(op, addr));
    } else |_| {}

    const files = &loop.dns_config;
    if (!files.claimCheck(loop.now())) return lookupHosts(loop, self);

    if (loop.thread_pool == null and !file.readsNatively(loop)) return finish(loop, self, error.NoThreadPool);
    self.stage = .{ .load = undefined };
    self.stage.load.start(loop, .{ .userdata = self, .on_done = onLoaded, .config = files });
}

pub fn cancel(loop: *Loop, self: *Internal) void {
    switch (self.stage) {
        .load => |*load| load.cancel(loop),
        .udp => |*udp| udp.cancel(loop),
        .tcp => |*tcp| tcp.exchange.cancel(loop),
    }
}

/// Completes the lookup. The operation may be gone when this returns.
fn finish(loop: *Loop, self: *Internal, result: NetLookup.Error!NetLookup.Result) void {
    const op = self.op;
    dropReplies(loop, self);
    if (self.snapshot) |snapshot| snapshot.release();
    if (result) |r| op.c.setResult(.net_lookup, r) else |err| op.c.setError(err);
    loop.state.markCompleted(&op.c);
}

/// Collects the addresses of a host, all of them, so that the caller gets the
/// best ones even if not everything fits its buffer.
const Answer = struct {
    op: *NetLookup,
    allocator: std.mem.Allocator,
    candidates: std.ArrayList(address_order.Candidate) = .empty,

    fn deinit(self: *Answer) void {
        self.candidates.deinit(self.allocator);
    }

    /// Leaves out addresses of a family that was not asked for.
    fn add(self: *Answer, addr: zio_net.IpAddress) error{SystemResources}!void {
        if (!wantsFamily(self.op, addr.getFamily())) return;
        const out: *const Address = @ptrCast(&addr);
        self.candidates.append(self.allocator, .{ .addr = out.* }) catch return error.SystemResources;
    }

    fn isEmpty(self: *const Answer) bool {
        return self.candidates.items.len == 0;
    }

    /// Hands the addresses to the caller, in the order to try them.
    fn result(self: *Answer, canonical_name: []const u8) NetLookup.Result {
        address_order.sort(self.candidates.items);
        var count: usize = 0;
        for (self.candidates.items) |*candidate| {
            if (!dns.appendAddress(self.op, &count, &candidate.addr.any, dns.addressLen(&candidate.addr))) break;
        }
        return .{ .count = count, .canonical_name = dns.storeCanonicalName(self.op, canonical_name) };
    }
};

fn wantsFamily(op: *const NetLookup, family: zio_net.IpAddress.Family) bool {
    const wanted = op.family orelse return true;
    return switch (family) {
        .ipv4 => wanted == .ipv4,
        .ipv6 => wanted == .ipv6,
    };
}

fn literal(op: *NetLookup, addr: zio_net.IpAddress) NetLookup.Error!NetLookup.Result {
    if (!wantsFamily(op, addr.getFamily())) return error.AddressFamilyUnsupported;
    const out: *const Address = @ptrCast(&addr);
    var count: usize = 0;
    _ = dns.appendAddress(op, &count, &out.any, dns.addressLen(out));
    return .{ .count = count, .canonical_name = dns.storeCanonicalName(op, op.name) };
}

fn onLoaded(loop: *Loop, load: *config.ConfigLoad) void {
    const self: *Internal = @ptrCast(@alignCast(load.options.userdata.?));
    switch (load.getOutcome()) {
        .ready => lookupHosts(loop, self),
        .failed => finish(loop, self, error.SystemResources),
        .canceled => finish(loop, self, error.Canceled),
    }
}

fn lookupHosts(loop: *Loop, self: *Internal) void {
    const op = self.op;
    const snapshot = loop.dns_config.snapshot();
    self.snapshot = snapshot;

    if (localAnswer(op, loop.allocator, &snapshot.hosts.value)) |local| {
        if (local) |result| return finish(loop, self, result);
    } else |err| return finish(loop, self, err);

    if (!isForDns(op.name)) return finish(loop, self, error.UnknownHostName);
    const conf = &snapshot.resolv_conf.value;
    self.names = .init(op.name, conf.search, conf.ndots);
    self.first_server = if (conf.rotate) loop.dns_config.nextRotation() else 0;
    askNextName(loop, self);
}

/// The answer to names that no server has to be asked about.
fn localAnswer(op: *NetLookup, allocator: std.mem.Allocator, hosts: *const Hosts) error{SystemResources}!?NetLookup.Result {
    var answer: Answer = .{ .op = op, .allocator = allocator };
    defer answer.deinit();

    const bare = if (std.mem.endsWith(u8, op.name, ".")) op.name[0 .. op.name.len - 1] else op.name;
    if (hosts.lookupByName(bare)) |entry| {
        for (entry.addrs) |entry_addr| {
            var addr = entry_addr;
            addr.setPort(op.port);
            try answer.add(addr);
        }
        if (!answer.isEmpty()) return answer.result(entry.canonical_name orelse bare);
    }
    if (isLocalhost(op.name)) {
        try answer.add(.initIp6(@as([15]u8, @splat(0)) ++ .{1}, op.port, 0, 0));
        try answer.add(.initIp4(.{ 127, 0, 0, 1 }, op.port));
        return answer.result("localhost");
    }
    return null;
}

/// Whether the name is `localhost` or below it (RFC 6761).
fn isLocalhost(name: []const u8) bool {
    const bare = if (std.mem.endsWith(u8, name, ".")) name[0 .. name.len - 1] else name;
    return std.ascii.eqlIgnoreCase(bare, "localhost") or std.ascii.endsWithIgnoreCase(bare, ".localhost");
}

fn askNextName(loop: *Loop, self: *Internal) void {
    dropReplies(loop, self);
    while (self.names.next(&self.name_buf)) |name| {
        if (!isForDns(name)) continue;
        prepareQuestions(self, name) catch |err| switch (err) {
            error.InvalidName => continue,
            error.Unexpected => |e| return finish(loop, self, e),
        };
        self.tries = 0;
        return askServer(loop, self);
    }
    finish(loop, self, self.err);
}

fn prepareQuestions(self: *Internal, name: []const u8) error{ InvalidName, Unexpected }!void {
    var ids: [2]u16 = undefined;
    posix.getrandom(std.mem.asBytes(&ids)) catch return error.Unexpected;
    if (ids[0] == ids[1]) ids[1] +%= 1;

    self.question_count = 0;
    for ([_]message.QType{ .aaaa, .a }, ids) |qtype, id| {
        if (!wantsFamily(self.op, if (qtype == .a) .ipv4 else .ipv6)) continue;
        const question = &self.questions[self.question_count];
        question.reply = null;
        try question.query.init(id, name, qtype);
        self.question_count += 1;
    }
}

fn dropReplies(loop: *Loop, self: *Internal) void {
    for (&self.tcp_replies) |*slot| {
        if (slot.*) |data| loop.allocator.free(data);
        slot.* = null;
    }
}

fn usedServers(self: *Internal) []const zio_net.IpAddress {
    const servers = self.snapshot.?.resolv_conf.value.servers;
    return servers[0..@min(servers.len, max_servers)];
}

/// The server for the current try.
fn currentServer(self: *Internal) *const Address {
    const servers = usedServers(self);
    return @ptrCast(&servers[(self.first_server + self.tries) % servers.len]);
}

/// Asks the current server what is not settled yet, or gives up on the name
/// after the last one.
fn askServer(loop: *Loop, self: *Internal) void {
    const conf = &self.snapshot.?.resolv_conf.value;
    if (self.tries == usedServers(self).len * conf.attempts) return conclude(loop, self);
    self.stage = .{ .udp = undefined };
    self.stage.udp.start(loop, .{
        .server = currentServer(self),
        .questions = self.activeQuestions(),
        .timeout = conf.timeout,
        .userdata = self,
        .on_done = onUdpDone,
    });
}

fn onUdpDone(loop: *Loop, exchange: *UdpExchange) void {
    const self: *Internal = @ptrCast(@alignCast(exchange.options.userdata.?));
    if (exchange.getOutcome() == .canceled) return finish(loop, self, error.Canceled);
    for (self.activeQuestions()) |*question| {
        if (question.reply == null) self.server_err = error.TemporaryNameServerFailure else checkReply(self, question);
    }
    proceed(loop, self);
}

fn onTcpDone(loop: *Loop, exchange: *TcpExchange) void {
    const self: *Internal = @ptrCast(@alignCast(exchange.options.userdata.?));
    const index = self.stage.tcp.question;
    const question = &self.questions[index];
    // On a failure the truncated reply is no use either, so the next server is
    // asked from the beginning.
    question.reply = null;
    switch (exchange.getOutcome()) {
        .canceled => return finish(loop, self, error.Canceled),
        .answered => {
            self.tcp_replies[index] = exchange.reply.msg;
            question.reply = exchange.reply;
            // There is nowhere to get more from, so make do with what is there.
            question.reply.?.truncated = false;
            checkReply(self, question);
            if (question.reply == null) dropReply(loop, self, index);
        },
        .timeout, .failed => self.server_err = error.TemporaryNameServerFailure,
    }
    proceed(loop, self);
}

fn dropReply(loop: *Loop, self: *Internal, index: usize) void {
    loop.allocator.free(self.tcp_replies[index].?);
    self.tcp_replies[index] = null;
}

/// Removes a reply that does not settle its question.
fn checkReply(self: *Internal, question: *UdpExchange.Question) void {
    const reply = &question.reply.?;
    switch (reply.rcode) {
        .no_error => {
            if (reply.truncated or (!reply.referral and isWellFormed(reply))) return;
            self.server_err = error.NameServerFailure;
        },
        .nx_domain => return,
        .serv_fail => self.server_err = error.TemporaryNameServerFailure,
        else => self.server_err = error.NameServerFailure,
    }
    question.reply = null;
}

fn isWellFormed(reply: *const message.Reply) bool {
    var it = reply.addresses();
    while (it.next() catch return false) |_| {}
    return true;
}

fn proceed(loop: *Loop, self: *Internal) void {
    var settled = true;
    for (self.activeQuestions(), 0..) |*question, i| {
        const reply = &(question.reply orelse {
            settled = false;
            continue;
        });
        if (!reply.truncated or reply.rcode == .nx_domain) continue;

        self.stage = .{ .tcp = .{ .exchange = undefined, .question = i } };
        return self.stage.tcp.exchange.start(loop, .{
            .server = currentServer(self),
            .query = &question.query,
            .timeout = self.snapshot.?.resolv_conf.value.timeout,
            .userdata = self,
            .on_done = onTcpDone,
        });
    }
    if (settled) return conclude(loop, self);
    self.tries += 1;
    askServer(loop, self);
}

/// Ends the lookup if the current name has addresses, even if one family has
/// no reply. Otherwise goes on with the next name.
fn conclude(loop: *Loop, self: *Internal) void {
    for (self.activeQuestions()) |*question| {
        if (question.reply == null) self.err = self.server_err;
    }
    if (dnsAnswer(self, loop.allocator)) |answer| {
        if (answer) |result| return finish(loop, self, result);
    } else |err| return finish(loop, self, err);
    askNextName(loop, self);
}

/// The addresses in the replies about the current name. Null if there are none.
fn dnsAnswer(self: *Internal, allocator: std.mem.Allocator) error{SystemResources}!?NetLookup.Result {
    var answer: Answer = .{ .op = self.op, .allocator = allocator };
    defer answer.deinit();
    var name_buf: [max_text_len]u8 = undefined;
    var canonical_name: []const u8 = undefined;

    for (self.activeQuestions()) |*question| {
        const reply = &(question.reply orelse continue);
        if (reply.rcode != .no_error) continue;
        var it = reply.addresses();
        // Only replies that `isWellFormed` settle a question.
        while (it.next() catch unreachable) |record| {
            if (answer.isEmpty()) canonical_name = canonicalName(self, reply.msg, record.name_pos, &name_buf);
            try answer.add(switch (reply.qtype) {
                .a => .initIp4(record.data[0..4].*, self.op.port),
                .aaaa => .initIp6(record.data[0..16].*, self.op.port, 0, 0),
            });
        }
    }
    return if (answer.isEmpty()) null else answer.result(canonical_name);
}

/// The name that owns the address, unless the server sent something that is
/// not a host name.
fn canonicalName(self: *Internal, msg: []const u8, name_pos: usize, buf: *[max_text_len]u8) []const u8 {
    const name = message.decodeName(msg, name_pos, buf) catch return self.op.name;
    zio_net.HostName.validate(name) catch return self.op.name;
    return name;
}
