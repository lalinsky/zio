//! `NetLookup` through our own resolver, against a DNS server on a thread.

const std = @import("std");
const ev = @import("../root.zig");
const net = @import("../../os/net.zig");
const time = @import("../../time.zig");
const message = @import("../dns/message.zig");
const config = @import("../dns/config.zig");
const address_order = @import("../dns/address_order.zig");
const Hosts = @import("../../dns/resolver/hosts.zig").Hosts;
const ResolvConf = @import("../../dns/resolver/resolvconf.zig").ResolvConf;

const Address = ev.NetLookup.Address;
const TestReply = message.TestReply;

/// Answers by the name that is asked for, over UDP and TCP on one port.
const Server = struct {
    udp: net.fd_t,
    listener: net.fd_t,
    address: Address,
    thread: std.Thread,
    /// How many TCP connections to close without a reply.
    refuse_tcp: usize = 0,
    /// Queries over UDP and TCP. Read them after `stop`.
    udp_queries: usize = 0,
    tcp_queries: usize = 0,

    fn start(self: *Server) !void {
        self.* = .{ .udp = undefined, .listener = undefined, .address = undefined, .thread = undefined };
        // The UDP port the system picks may be taken for TCP.
        for (0..20) |_| {
            self.bind() catch |err| switch (err) {
                error.AddressInUse => continue,
                else => return err,
            };
            break;
        } else return error.AddressInUse;
        self.thread = try .spawn(.{}, run, .{self});
    }

    /// Binds both sockets to one port.
    fn bind(self: *Server) !void {
        self.address = .{ .in = .{
            .family = net.AF.INET,
            .port = 0,
            .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
            .zero = @splat(0),
        } };
        var len: net.socklen_t = @sizeOf(net.sockaddr.in);
        self.udp = try net.socket(.ipv4, .dgram, .ip, .{ .nonblocking = false });
        errdefer net.close(self.udp);
        try net.bind(self.udp, &self.address.any, len);
        try net.getsockname(self.udp, &self.address.any, &len);
        self.listener = try net.socket(.ipv4, .stream, .ip, .{ .nonblocking = false });
        errdefer net.close(self.listener);
        try net.bind(self.listener, &self.address.any, len);
        try net.listen(self.listener, 4);
    }

    /// An empty datagram ends the thread.
    fn stop(self: *Server) void {
        const iov = [_]net.iovec_const{net.iovecConstFromSlice("")};
        _ = net.sendto(self.udp, &iov, .{}, &self.address.any, @sizeOf(net.sockaddr.in)) catch |err| {
            std.debug.panic("failed to stop the test server: {}", .{err});
        };
        self.thread.join();
        net.close(self.udp);
        net.close(self.listener);
    }

    fn run(self: *Server) void {
        self.serve() catch |err| std.debug.panic("test server failed: {}", .{err});
    }

    fn serve(self: *Server) !void {
        while (true) {
            var fds = [_]net.pollfd{
                .{ .fd = self.udp, .events = net.POLL.IN, .revents = 0 },
                .{ .fd = self.listener, .events = net.POLL.IN, .revents = 0 },
            };
            _ = try net.poll(&fds, -1);
            if (fds[0].revents != 0 and !try self.serveUdp()) return;
            if (fds[1].revents != 0) try self.serveTcp();
        }
    }

    fn serveUdp(self: *Server) !bool {
        var buf: [message.max_udp_size]u8 = undefined;
        var iov = [_]net.iovec{net.iovecFromSlice(&buf)};
        var peer: Address = undefined;
        var peer_len: net.socklen_t = @sizeOf(Address);
        const len = try net.recvfrom(self.udp, &iov, .{}, &peer.any, &peer_len);
        if (len == 0) return false;
        self.udp_queries += 1;
        const reply = answer(buf[0..len], if (self.udp_queries == 1) .first_udp else .udp) orelse return true;
        const out = [_]net.iovec_const{net.iovecConstFromSlice(reply.bytes())};
        _ = try net.sendto(self.udp, &out, .{}, &peer.any, peer_len);
        return true;
    }

    fn serveTcp(self: *Server) !void {
        const conn = try net.accept(self.listener, null, null, .{ .nonblocking = false });
        defer net.close(conn);
        var buf: [512]u8 = undefined;
        var iov = [_]net.iovec{net.iovecFromSlice(&buf)};
        const len = net.recv(conn, &iov, .{}) catch return; // canceled lookup
        if (len == 0) return;
        self.tcp_queries += 1;
        if (self.refuse_tcp > 0) {
            self.refuse_tcp -= 1;
            return;
        }
        const reply = answer(buf[2..len], .tcp).?;
        var prefix: [2]u8 = undefined;
        std.mem.writeInt(u16, &prefix, @intCast(reply.len), .big);
        const out = [_]net.iovec_const{ net.iovecConstFromSlice(&prefix), net.iovecConstFromSlice(reply.bytes()) };
        _ = net.send(conn, &out, .{}) catch return; // canceled lookup
    }

    fn answer(query: []const u8, how: enum { first_udp, udp, tcp }) ?TestReply {
        var buf: [256]u8 = undefined;
        const name = message.decodeName(query, message.header_len, &buf) catch unreachable;
        const is_a = query[query.len - 14] == 1; // the low byte of QTYPE
        const is = struct {
            fn is(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.is;

        if (is(name, "silent.test")) return null;
        if (is(name, "half.test") and !is_a) return null;
        if (is(name, "servfail.test")) return .init(query, .{ .rcode = .serv_fail });
        if (is(name, "refused.test")) return .init(query, .{ .rcode = .refused });
        if (how == .first_udp) {
            if (is(name, "missing.test")) return .init(query, .{ .rcode = .serv_fail });
            if (is(name, "v4.test")) return .init(query, .{ .recursion = false });
        }
        const cut_tcp = is(name, "bigger.test") and how == .tcp;
        const truncated = std.mem.startsWith(u8, name, "big") and is_a and (how != .tcp or cut_tcp);
        const known = [_][]const u8{ "both.test", "v4.test", "half.test", "big.test", "bigger.test", "host.b.test", "bad.test" };
        for (known) |k| {
            if (is(name, k)) break;
        } else return .init(query, .{ .rcode = .nx_domain });

        var reply: TestReply = .init(query, .{ .truncated = truncated });
        if (truncated and !cut_tcp) return reply;
        if (is(name, "bad.test")) {
            reply.add(if (is_a) 1 else 28, "bad");
        } else if (is_a) {
            const count: u8 = if (is(name, "big.test")) 70 else 2;
            for (0..count) |i| reply.add(1, &.{ 10, 0, 0, @intCast(i + 1) });
        } else if (is(name, "both.test")) {
            for (0..2) |i| reply.add(28, &(.{ 0x20, 0x01 } ++ @as([13]u8, @splat(0)) ++ .{@as(u8, @intCast(i + 1))}));
        }
        return reply;
    }
};

const Fixture = struct {
    server: Server,
    thread_pool: ev.ThreadPool,
    loop: ev.Loop,
    addrs: [100]Address,
    cname: [256]u8,
    op: ev.NetLookup,

    const Options = struct {
        /// Goes after the name server lines, of which there are two.
        conf: []const u8 = "options timeout:1 attempts:1\n",
        dead_first: bool = false,
        /// Shorter than the file format can express.
        timeout: ?time.Duration = null,
    };

    fn init(self: *Fixture, options: Options) !void {
        try self.server.start();
        try self.thread_pool.init(.{ .min_threads = 1, .max_threads = 2 });
        try self.loop.init(.{ .thread_pool = &self.thread_pool, .allocator = std.testing.allocator });

        var buf: [256]u8 = undefined;
        const conf_text = try std.fmt.bufPrint(&buf, "nameserver 127.0.0.1\nnameserver 127.0.0.1\n{s}", .{options.conf});
        const conf = try config.parse(ResolvConf, self.loop.allocator, conf_text);
        for (conf.value.servers) |*server| server.setPort(std.mem.bigToNative(u16, self.server.address.in.port));
        // Nothing listens on port 1.
        if (options.dead_first) conf.value.servers[0].setPort(1);
        if (options.timeout) |timeout| conf.value.timeout = timeout;
        const files = &self.loop.dns_config;
        files.resolv_conf.install(conf, null);
        files.hosts.install(try config.parse(Hosts, self.loop.allocator, "10.1.1.1 main.test alias.test\n::1 v4.test\n"), null);
        files.next_check = .{ .value = std.math.maxInt(time.TimeInt) };
    }

    fn deinit(self: *Fixture) void {
        self.thread_pool.stop();
        self.loop.deinit();
        self.thread_pool.deinit();
    }

    fn begin(self: *Fixture, name: []const u8, family: ?ev.NetLookup.Family) void {
        self.op = .init(.{
            .name = name,
            .port = 80,
            .family = family,
            .addrs = &self.addrs,
            .canonical_name_buffer = &self.cname,
        });
        self.loop.add(&self.op.c);
    }

    fn lookup(self: *Fixture, name: []const u8, family: ?ev.NetLookup.Family) !ev.NetLookup.Result {
        self.begin(name, family);
        try self.loop.run();
        return self.op.getResult();
    }

    fn expect(self: *Fixture, name: []const u8, family: ?ev.NetLookup.Family, canonical: []const u8, families: []const u8) !void {
        const result = try self.lookup(name, family);
        try std.testing.expectEqualStrings(canonical, result.canonical_name.?);
        try std.testing.expectEqual(families.len, result.count);
        // The order depends on the routes this machine has.
        var ip4_count: usize = 0;
        for (self.addrs[0..result.count]) |addr| {
            if (addr.any.family == net.AF.INET) ip4_count += 1;
            try std.testing.expectEqual(80, std.mem.bigToNative(u16, addr.in.port));
        }
        try std.testing.expectEqual(std.mem.countScalar(u8, families, '4'), ip4_count);
    }
};

test "NetLookup resolver: names that need no server" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.expect("10.0.0.1", null, "10.0.0.1", "4");
    try f.expect("::1", .ipv6, "::1", "6");
    try std.testing.expectError(error.AddressFamilyUnsupported, f.lookup("::1", .ipv4));
    try f.expect("alias.test", null, "main.test", "4");
    try f.expect("ALIAS.test.", null, "main.test", "4");
    try f.expect("localhost", null, "localhost", "64");
    try f.expect("a.LOCALHOST.", .ipv4, "localhost", "4");
    for ([_][]const u8{ "", ".", "a..b", "nul\x00.test", "a b", "127.1", "a.onion" }) |name| {
        try std.testing.expectError(error.UnknownHostName, f.lookup(name, null));
    }
    f.server.stop();
    try std.testing.expectEqual(0, f.server.udp_queries);
}

test "NetLookup resolver: addresses of either family" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.expect("both.test", null, "both.test", "6464");
    try f.expect("both.test", .ipv4, "both.test", "44");
    try f.expect("both.test", .ipv6, "both.test", "66");
    // The hosts file has only an IPv6 address for this one.
    try f.expect("v4.test.", .ipv4, "v4.test", "44");
    try f.expect("v4.test", null, "v4.test", "6");
    f.server.stop();
    try std.testing.expectEqual(2 + 1 + 1 + 1, f.server.udp_queries);
}

test "NetLookup resolver: search domains" {
    var f: Fixture = undefined;
    try f.init(.{ .conf = "search a.test b.test\n" });
    defer f.deinit();
    try f.expect("host", .ipv4, "host.b.test", "44");
    try std.testing.expectError(error.UnknownHostName, f.lookup("host.", .ipv4));
    try std.testing.expectError(error.UnknownHostName, f.lookup("missing", .ipv4));
    f.server.stop();
    try std.testing.expectEqual(2 + 1 + 3, f.server.udp_queries);
}

test "NetLookup resolver: server errors are retried, then reported" {
    var f: Fixture = undefined;
    try f.init(.{ .conf = "options attempts:2\n" });
    defer f.deinit();
    try std.testing.expectError(error.TemporaryNameServerFailure, f.lookup("servfail.test", .ipv4));
    try std.testing.expectError(error.NameServerFailure, f.lookup("refused.test", .ipv4));
    try std.testing.expectError(error.NameServerFailure, f.lookup("bad.test", .ipv4));
    f.server.stop();
    try std.testing.expectEqual(3 * 4, f.server.udp_queries);
}

test "NetLookup resolver: a failure does not matter once another server answers" {
    // The first server answers with a failure, a referral, or not at all.
    {
        var f: Fixture = undefined;
        try f.init(.{});
        defer f.deinit();
        try std.testing.expectError(error.UnknownHostName, f.lookup("missing.test", .ipv4));
        f.server.stop();
        try std.testing.expectEqual(2, f.server.udp_queries);
    }
    {
        var f: Fixture = undefined;
        try f.init(.{});
        defer f.deinit();
        try f.expect("v4.test", .ipv4, "v4.test", "44");
        f.server.stop();
        try std.testing.expectEqual(2, f.server.udp_queries);
    }
    {
        var f: Fixture = undefined;
        try f.init(.{ .dead_first = true });
        defer f.deinit();
        try std.testing.expectError(error.UnknownHostName, f.lookup("host.b.test", .ipv6));
        f.server.stop();
    }
}

test "NetLookup resolver: servers take turns with rotate" {
    var f: Fixture = undefined;
    try f.init(.{ .conf = "options rotate attempts:1\n", .dead_first = true });
    defer f.deinit();
    for (0..4) |_| try f.expect("both.test", .ipv4, "both.test", "44");
    try std.testing.expectEqual(4, f.loop.dns_config.rotation);
    f.server.stop();
}

test "NetLookup resolver: the system option and its cancellation" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    for ([_]bool{ false, true }) |canceled| {
        f.op = .init(.{ .name = "127.0.0.1", .port = 80, .addrs = &f.addrs, .system = true });
        f.loop.add(&f.op.c);
        if (canceled) f.loop.cancel(&f.op.c);
        try f.loop.run();
        if (f.op.getResult()) |result| {
            try std.testing.expectEqual(1, result.count);
        } else |err| {
            // The pool may have been faster than the cancel.
            try std.testing.expect(canceled and err == error.Canceled);
        }
    }
    f.server.stop();
}

test "NetLookup resolver: a server that is down is skipped" {
    var f: Fixture = undefined;
    try f.init(.{ .dead_first = true });
    defer f.deinit();
    try f.expect("both.test", null, "both.test", "6464");
    f.server.stop();
}

test "NetLookup resolver: servers that do not answer" {
    var f: Fixture = undefined;
    try f.init(.{ .timeout = .fromMilliseconds(250) });
    defer f.deinit();
    // One family is enough.
    try f.expect("half.test", null, "half.test", "44");
    try std.testing.expectError(error.TemporaryNameServerFailure, f.lookup("silent.test", .ipv4));
    f.server.stop();
    // The family that was answered is not asked for again.
    try std.testing.expectEqual(3 + 2, f.server.udp_queries);
}

test "NetLookup resolver: truncated replies are fetched over TCP" {
    for ([_]usize{ 0, 1 }) |refuse_tcp| {
        var f: Fixture = undefined;
        try f.init(.{});
        defer f.deinit();
        f.server.refuse_tcp = refuse_tcp;
        const result = try f.lookup("big.test", null);
        try std.testing.expectEqual(70, result.count);
        f.server.stop();
        try std.testing.expectEqual(1 + refuse_tcp, f.server.tcp_queries);
        try std.testing.expectEqual(2 + refuse_tcp, f.server.udp_queries);
    }
}

test "NetLookup resolver: a reply truncated over TCP too is used" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.expect("bigger.test", .ipv4, "bigger.test", "44");
    f.server.stop();
    try std.testing.expectEqual(1, f.server.tcp_queries);
}

test "NetLookup resolver: the preferred addresses come first" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const all = try f.lookup("both.test", null);
    var candidates: [4]address_order.Candidate = undefined;
    for (&candidates, f.addrs[0..all.count]) |*candidate, addr| candidate.* = .init(addr);
    var routes: address_order.Routes = .{};
    address_order.sort(&routes, .zero, &candidates);
    for (&candidates, f.addrs[0..all.count]) |*candidate, *addr| {
        try std.testing.expectEqual(addr.any.family, candidate.addr.any.family);
    }

    // A small buffer gets the best ones.
    const best = f.addrs[0].any.family;
    f.op = .init(.{ .name = "both.test", .port = 80, .addrs = f.addrs[0..1] });
    f.loop.add(&f.op.c);
    try f.loop.run();
    try std.testing.expectEqual(1, (try f.op.getResult()).count);
    try std.testing.expectEqual(best, f.addrs[0].any.family);
    f.server.stop();
}

test "NetLookup resolver: answers beyond the buffer are dropped" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    f.op = .init(.{ .name = "both.test", .port = 80, .addrs = f.addrs[0..3] });
    f.loop.add(&f.op.c);
    try f.loop.run();
    try std.testing.expectEqual(3, (try f.op.getResult()).count);
    f.op = .init(.{ .name = "both.test", .port = 80, .addrs = &.{} });
    f.loop.add(&f.op.c);
    try f.loop.run();
    try std.testing.expectEqual(0, (try f.op.getResult()).count);
    f.server.stop();
}

test "NetLookup resolver: canceled at every point" {
    for ([_][]const u8{ "host", "big.test" }) |name| {
        var polls: usize = 0;
        while (true) : (polls += 1) {
            var f: Fixture = undefined;
            try f.init(.{ .conf = "search a.test b.test\n" });
            defer f.deinit();
            f.begin(name, null);
            for (0..polls) |_| {
                if (f.op.c.loadState().phase == .running) try f.loop.poll(.max);
            }
            // From here on a cancel is too late, even before the callback.
            const finished = f.op.c.loadState().phase != .running;
            if (!finished) f.loop.cancel(&f.op.c);
            try f.loop.run();
            f.server.stop();
            if (finished) {
                try std.testing.expect((try f.op.getResult()).count > 0);
                break;
            }
            try std.testing.expectError(error.Canceled, f.op.getResult());
        }
        try std.testing.expect(polls > 3);
    }
}

test "NetLookup resolver: many lookups at once" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var ops: [32]ev.NetLookup = undefined;
    var addrs: [32][4]Address = undefined;
    for (&ops, &addrs) |*op, *a| {
        op.* = .init(.{ .name = "both.test", .port = 80, .addrs = a });
        f.loop.add(&op.c);
    }
    try f.loop.run();
    for (&ops) |*op| try std.testing.expectEqual(4, (try op.getResult()).count);
    f.server.stop();
}

test "NetLookup resolver: the first lookup loads the files" {
    var thread_pool: ev.ThreadPool = undefined;
    try thread_pool.init(.{ .min_threads = 1, .max_threads = 2 });
    defer thread_pool.deinit();
    var loop: ev.Loop = undefined;
    try loop.init(.{ .thread_pool = &thread_pool, .allocator = std.testing.allocator });
    defer loop.deinit();
    defer thread_pool.stop();

    var addrs: [4]Address = undefined;
    var op: ev.NetLookup = .init(.{ .name = "localhost", .port = 80, .addrs = &addrs });
    loop.add(&op.c);
    try loop.run();
    try std.testing.expect((try op.getResult()).count > 0);
    try std.testing.expect(!loop.dns_config.claimCheck(loop.now()));
}
