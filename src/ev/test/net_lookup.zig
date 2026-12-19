const std = @import("std");
const builtin = @import("builtin");
const ev = @import("../root.zig");
const net = @import("../../os/net.zig");

const Address = ev.NetLookup.Address;

fn expectLoopback4(addr: Address, port: u16) !void {
    try std.testing.expectEqual(net.AF.INET, addr.any.family);
    try std.testing.expectEqual(port, std.mem.bigToNative(u16, addr.in.port));
    const bytes: [4]u8 = @bitCast(addr.in.addr);
    try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, bytes);
}

const LoopFixture = struct {
    thread_pool: ev.ThreadPool,
    loop: ev.Loop,

    fn init(self: *LoopFixture) !void {
        try self.thread_pool.init(.{ .min_threads = 1, .max_threads = 2 });
        errdefer self.thread_pool.deinit();
        try self.loop.init(.{ .thread_pool = &self.thread_pool });
    }

    fn deinit(self: *LoopFixture) void {
        // Completion callbacks wake the loop, so stop the workers first.
        self.thread_pool.stop();
        self.loop.deinit();
        self.thread_pool.deinit();
    }
};

test "NetLookup: numeric address" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    var addrs: [4]Address = undefined;
    var op = ev.NetLookup.init(.{ .name = "127.0.0.1", .port = 8080, .family = .ipv4, .addrs = &addrs });
    f.loop.add(&op.c);
    try f.loop.run();

    const result = try op.getResult();
    try std.testing.expectEqual(1, result.count);
    try std.testing.expectEqual(null, result.canonical_name);
    try expectLoopback4(addrs[0], 8080);
}

test "NetLookup: localhost with a canonical name" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    var addrs: [8]Address = undefined;
    var cname: [256]u8 = undefined;
    var op = ev.NetLookup.init(.{
        .name = "localhost",
        .port = 80,
        .family = .ipv4,
        .addrs = &addrs,
        .canonical_name_buffer = &cname,
    });
    f.loop.add(&op.c);
    try f.loop.run();

    const result = try op.getResult();
    try std.testing.expect(result.count >= 1);
    try expectLoopback4(addrs[0], 80);
    try std.testing.expect(result.canonical_name != null);
}

test "NetLookup: answers beyond the buffer are dropped" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    var op = ev.NetLookup.init(.{ .name = "127.0.0.1", .port = 80, .addrs = &.{} });
    f.loop.add(&op.c);
    try f.loop.run();

    try std.testing.expectEqual(0, (try op.getResult()).count);
}

test "NetLookup: a name that cannot be passed on is an unknown host" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    const too_long: [ev.NetLookup.max_name_len + 1]u8 = @splat('a');
    const names = [_][]const u8{ "local\x00host", &too_long };
    for (names) |name| {
        var addrs: [4]Address = undefined;
        var op = ev.NetLookup.init(.{ .name = name, .port = 80, .addrs = &addrs });
        f.loop.add(&op.c);
        try f.loop.run();
        try std.testing.expectError(error.UnknownHostName, op.getResult());
    }
}

test "NetLookup: canceled before it starts" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    var addrs: [4]Address = undefined;
    var op = ev.NetLookup.init(.{ .name = "localhost", .port = 80, .addrs = &addrs });
    f.loop.cancel(&op.c);
    f.loop.add(&op.c);
    try f.loop.run();
    try std.testing.expectError(error.Canceled, op.getResult());
}

test "NetLookup: without a loop" {
    var addrs: [4]Address = undefined;
    var op = ev.NetLookup.init(.{ .name = "127.0.0.1", .port = 443, .family = .ipv4, .addrs = &addrs });
    ev.executeBlocking(&op.c);

    const result = try op.getResult();
    try std.testing.expectEqual(1, result.count);
    try expectLoopback4(addrs[0], 443);
}
