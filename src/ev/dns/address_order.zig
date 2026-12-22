// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! Puts the addresses of a host in the order to try them (RFC 6724, section 6).
//!
//! What decides is mostly the address we would connect from: destinations
//! without a route go last, and the rest by how well the two fit together. IPv6
//! goes before IPv4 when both are equally good.
//!
//! Like Go's resolver, this leaves out the rules that need more than the plain
//! addresses (3, 4 and 7), and applies rule 9 to IPv6 only. For IPv4 it would
//! undo the load balancing done by the order of DNS replies.

const std = @import("std");
const net = @import("../../os/net.zig");
const Duration = @import("../../time.zig").Duration;
const Timestamp = @import("../../time.zig").Timestamp;
const dns = @import("root.zig");
const Address = dns.NetLookup.Address;

/// How long the kernel's answers are used. After a change of routes the order
/// is off for that long, but the addresses are not.
const max_age: Duration = .fromSeconds(5);

pub const Candidate = struct {
    dest: Traits,
    source: ?Traits = null,
    addr: Address,

    pub fn init(addr: Address) Candidate {
        return .{ .addr = addr, .dest = .init(toIp6(&addr)) };
    }
};

/// Addresses that are taken to share a route, so that one stands for all.
const Group = enum {
    ip4_public,
    ip4_loopback,
    ip6_public,
    ip6_loopback,

    /// Null for those that are always looked at one by one: the unusual ones,
    /// and private ones, where a VPN may lead to one network but not another.
    fn of(dest: *const Traits) ?Group {
        const ip = &dest.ip;
        if (isIp4(ip.*)) {
            if (ip[12] == 127) return .ip4_loopback;
            if (dest.scope != scope_global) return null;
            const private = ip[12] == 10 or
                (ip[12] == 172 and ip[13] & 0xf0 == 16) or
                (ip[12] == 192 and ip[13] == 168) or
                (ip[12] == 100 and ip[13] & 0xc0 == 64); // carrier NAT, also used by overlay networks
            return if (private) null else .ip4_public;
        }
        if (dest.policy.label == 0) return .ip6_loopback;
        if (dest.scope != scope_global) return null;
        return if (dest.policy.label == 1) .ip6_public else null;
    }
};

/// What the kernel said about each group. Kept by the loop, because asking for
/// every address would double the cost of a lookup.
pub const Routes = struct {
    known: std.EnumArray(Group, ?Route) = .initFill(null),

    const Route = struct { source: ?Traits, expires: Timestamp };

    fn sourceFor(self: *Routes, now: Timestamp, candidate: *const Candidate) ?Traits {
        const group = Group.of(&candidate.dest) orelse return findSource(&candidate.addr);
        const slot = self.known.getPtr(group);
        if (slot.*) |route| {
            if (now.value < route.expires.value) return route.source;
        }
        const source = findSource(&candidate.addr);
        slot.* = .{ .source = source, .expires = now.addDuration(max_age) };
        return source;
    }
};

/// Sorts by preference. Candidates that are equally good keep their order.
pub fn sort(routes: *Routes, now: Timestamp, candidates: []Candidate) void {
    if (allEqual(candidates)) return;
    for (candidates) |*candidate| candidate.source = routes.sourceFor(now, candidate);
    sortWithSources(candidates);
}

/// Whether no source can make a difference. For IPv6, rule 9 always might.
fn allEqual(candidates: []const Candidate) bool {
    if (candidates.len < 2) return true;
    const group = Group.of(&candidates[0].dest) orelse return false;
    for (candidates) |*candidate| {
        if (!isIp4(candidate.dest.ip) or Group.of(&candidate.dest) != group) return false;
    }
    return true;
}

fn sortWithSources(candidates: []Candidate) void {
    std.mem.sort(Candidate, candidates, {}, struct {
        fn lessThan(_: void, a: Candidate, b: Candidate) bool {
            return isBefore(&a, &b);
        }
    }.lessThan);
}

/// The local address that connections to `addr` would come from. Null if it
/// cannot be reached. Asks the kernel, which sends nothing.
fn findSource(addr: *const Address) ?Traits {
    const fd = net.socket(.fromPosix(addr.any.family), .dgram, .ip, .{ .nonblocking = true }) catch return null;
    defer net.close(fd);
    // Lookups may have no port, and the BSDs do not connect to port 0. Any other
    // port will do.
    var dest = addr.*;
    switch (dest.any.family) {
        net.AF.INET => dest.in.port = std.mem.nativeToBig(u16, 9),
        net.AF.INET6 => dest.in6.port = std.mem.nativeToBig(u16, 9),
        else => unreachable,
    }
    net.connect(fd, &dest.any, dns.addressLen(&dest)) catch return null;
    var source: Address = undefined;
    var len: net.socklen_t = @sizeOf(Address);
    net.getsockname(fd, &source.any, &len) catch return null;
    return .init(toIp6(&source));
}

fn isBefore(a: *const Candidate, b: *const Candidate) bool {
    // Rule 1: avoid unusable destinations.
    const source_a = a.source orelse return false;
    const source_b = b.source orelse return true;
    const dest_a = &a.dest;
    const dest_b = &b.dest;

    // Rule 2: prefer matching scope.
    const scope_a = dest_a.scope == source_a.scope;
    const scope_b = dest_b.scope == source_b.scope;
    if (scope_a != scope_b) return scope_a;

    // Rule 5: prefer matching label.
    const label_a = dest_a.policy.label == source_a.policy.label;
    const label_b = dest_b.policy.label == source_b.policy.label;
    if (label_a != label_b) return label_a;

    // Rule 6: prefer higher precedence.
    if (dest_a.policy.precedence != dest_b.policy.precedence) {
        return dest_a.policy.precedence > dest_b.policy.precedence;
    }

    // Rule 8: prefer smaller scope.
    if (dest_a.scope != dest_b.scope) return dest_a.scope < dest_b.scope;

    // Rule 9: use longest matching prefix.
    if (!isIp4(dest_a.ip) and !isIp4(dest_b.ip)) {
        return commonPrefixLen(source_a.ip, dest_a.ip) > commonPrefixLen(source_b.ip, dest_b.ip);
    }
    return false;
}

/// What the rules look at in an address.
const Traits = struct {
    ip: [16]u8,
    /// Section 3.1. Smaller numbers are closer.
    scope: u4,
    policy: *const Policy,

    fn init(ip: [16]u8) Traits {
        return .{ .ip = ip, .scope = scopeOf(ip), .policy = .of(ip) };
    }
};

const ip4_prefix = @as([10]u8, @splat(0)) ++ .{ 0xff, 0xff };

fn isIp4(ip: [16]u8) bool {
    return std.mem.startsWith(u8, &ip, &ip4_prefix);
}

/// IPv4 addresses are treated in their IPv4-mapped form.
fn toIp6(addr: *const Address) [16]u8 {
    return switch (addr.any.family) {
        net.AF.INET => ip4_prefix ++ @as([4]u8, @bitCast(addr.in.addr)),
        net.AF.INET6 => addr.in6.addr,
        else => unreachable,
    };
}

const scope_link_local = 0x2;
const scope_site_local = 0x5;
const scope_global = 0xe;

fn scopeOf(ip: [16]u8) u4 {
    if (isIp4(ip)) {
        const loopback = ip[12] == 127;
        const link_local = ip[12] == 169 and ip[13] == 254;
        return if (loopback or link_local) scope_link_local else scope_global;
    }
    if (ip[0] == 0xff) return @truncate(ip[1]); // multicast
    if (std.mem.eql(u8, &ip, &loopback6)) return scope_link_local;
    if (ip[0] == 0xfe) switch (ip[1] & 0xc0) {
        0x80 => return scope_link_local,
        0xc0 => return scope_site_local,
        else => {},
    };
    return scope_global;
}

const loopback6 = @as([15]u8, @splat(0)) ++ .{1};

/// An entry of the default policy table (section 2.1).
const Policy = struct {
    prefix: []const u8,
    prefix_len: u8,
    precedence: u8,
    label: u8,

    /// Longest prefix first.
    const table = [_]Policy{
        .{ .prefix = &loopback6, .prefix_len = 128, .precedence = 50, .label = 0 },
        .{ .prefix = &ip4_prefix, .prefix_len = 96, .precedence = 35, .label = 4 },
        .{ .prefix = &@as([12]u8, @splat(0)), .prefix_len = 96, .precedence = 1, .label = 3 },
        .{ .prefix = &.{ 0x20, 0x01, 0, 0 }, .prefix_len = 32, .precedence = 5, .label = 5 }, // Teredo
        .{ .prefix = &.{ 0x20, 0x02 }, .prefix_len = 16, .precedence = 30, .label = 2 }, // 6to4
        .{ .prefix = &.{ 0x3f, 0xfe }, .prefix_len = 16, .precedence = 1, .label = 12 },
        .{ .prefix = &.{ 0xfe, 0xc0 }, .prefix_len = 10, .precedence = 1, .label = 11 },
        .{ .prefix = &.{0xfc}, .prefix_len = 7, .precedence = 3, .label = 13 },
        .{ .prefix = &.{}, .prefix_len = 0, .precedence = 40, .label = 1 },
    };

    fn of(ip: [16]u8) *const Policy {
        for (&table) |*policy| {
            if (commonBits(policy.prefix, ip[0..policy.prefix.len]) >= policy.prefix_len) return policy;
        }
        unreachable; // the last one matches everything
    }
};

/// Only counts the network part, the first 64 bits (section 2.2).
fn commonPrefixLen(a: [16]u8, b: [16]u8) usize {
    return commonBits(a[0..8], b[0..8]);
}

fn commonBits(a: []const u8, b: []const u8) usize {
    for (a, b, 0..) |x, y, i| {
        if (x != y) return i * 8 + @clz(x ^ y);
    }
    return a.len * 8;
}

// -- Tests ---------------------------------------------------------------------

const zio_net = @import("../../net.zig");

fn testAddress(text: []const u8) !Address {
    const addr = try zio_net.IpAddress.parseIp(text, 0);
    return @as(*const Address, @ptrCast(&addr)).*;
}

/// `pairs` are destinations in the expected order, each with its source.
fn expectOrder(pairs: []const [2][]const u8, any_start: bool) !void {
    var candidates: [8]Candidate = undefined;
    for ([_]bool{ false, true }) |reversed| {
        if (reversed and !any_start) continue;
        for (pairs, 0..) |pair, i| {
            const slot = &candidates[if (reversed) pairs.len - 1 - i else i];
            slot.* = .init(try testAddress(pair[0]));
            if (pair[1].len > 0) slot.source = .init(toIp6(&try testAddress(pair[1])));
        }
        sortWithSources(candidates[0..pairs.len]);
        for (pairs, candidates[0..pairs.len]) |pair, candidate| {
            try std.testing.expectEqual(toIp6(&try testAddress(pair[0])), toIp6(&candidate.addr));
        }
    }
}

test "address order: RFC 6724 rules" {
    // The examples of section 10.2 that the implemented rules decide.
    try expectOrder(&.{ .{ "2001:db8:1::1", "2001:db8:1::2" }, .{ "198.51.100.121", "169.254.13.78" } }, true);
    try expectOrder(&.{ .{ "198.51.100.121", "198.51.100.117" }, .{ "2001:db8:1::1", "fe80::1" } }, true);
    try expectOrder(&.{ .{ "2001:db8:1::1", "2001:db8:1::2" }, .{ "10.1.2.3", "10.1.2.4" } }, true);
    try expectOrder(&.{ .{ "fe80::1", "fe80::2" }, .{ "2001:db8:1::1", "2001:db8:1::2" } }, true);
    try expectOrder(&.{ .{ "2001:db8:1::1", "2001:db8:1::2" }, .{ "2001:db8:3ffe::1", "2001:db8:3f44::2" } }, true);
    try expectOrder(&.{ .{ "2002:c633:6401::1", "2002:c633:6401::2" }, .{ "2001:db8:1::1", "2002:c633:6401::2" } }, true);
    // No route.
    try expectOrder(&.{ .{ "10.1.2.3", "10.1.2.4" }, .{ "2001:db8:1::1", "" } }, true);
    // IPv4 before a private IPv6 network.
    try expectOrder(&.{ .{ "10.1.2.3", "10.1.2.4" }, .{ "fd00::1", "fd00::2" } }, true);
}

test "address order: IPv4 addresses keep the order of the reply" {
    try expectOrder(&.{
        .{ "54.83.193.112", "10.2.3.4" },
        .{ "184.72.238.214", "10.2.3.4" },
        .{ "23.23.172.185", "10.2.3.4" },
        .{ "10.2.3.5", "10.2.3.4" },
    }, false);
    try expectOrder(&.{ .{ "2001:db8::1", "" }, .{ "10.0.0.2", "" }, .{ "10.0.0.1", "" } }, false);
}

test "address order: scopes and policies" {
    const cases = [_]struct { []const u8, u4, u8 }{
        .{ "127.0.0.1", scope_link_local, 4 },
        .{ "169.254.1.2", scope_link_local, 4 },
        .{ "8.8.8.8", scope_global, 4 },
        .{ "::1", scope_link_local, 0 },
        .{ "::2", scope_global, 3 },
        .{ "fe80::1", scope_link_local, 1 },
        .{ "febf::1", scope_link_local, 1 },
        .{ "fec0::1", scope_site_local, 11 },
        .{ "ff05::1", scope_site_local, 1 },
        .{ "fd00::1", scope_global, 13 },
        .{ "2001::1", scope_global, 5 },
        .{ "2001:db8::1", scope_global, 1 },
        .{ "2002::ab12", scope_global, 2 },
        .{ "3ffe::1", scope_global, 12 },
    };
    for (cases) |case| {
        const traits: Traits = .init(toIp6(&try testAddress(case[0])));
        try std.testing.expectEqual(case[1], traits.scope);
        try std.testing.expectEqual(case[2], traits.policy.label);
    }
}

test "address order: common prefix" {
    try std.testing.expectEqual(64, commonPrefixLen(toIp6(&try testAddress("fe80::1")), toIp6(&try testAddress("fe80::2"))));
    try std.testing.expectEqual(15, commonPrefixLen(toIp6(&try testAddress("fe81::1")), toIp6(&try testAddress("fe80::2"))));
}

test "address order: groups" {
    const cases = [_]struct { []const u8, ?Group }{
        .{ "93.184.216.34", .ip4_public },
        .{ "172.15.0.1", .ip4_public },
        .{ "10.0.0.1", null },
        .{ "172.31.0.1", null },
        .{ "192.168.1.1", null },
        .{ "100.64.0.1", null },
        .{ "127.0.0.2", .ip4_loopback },
        .{ "169.254.0.1", null },
        .{ "2606:2800::1", .ip6_public },
        .{ "fd00::1", null },
        .{ "::1", .ip6_loopback },
        .{ "fe80::1", null },
        .{ "2002::1", null },
    };
    for (cases) |case| {
        const candidate: Candidate = .init(try testAddress(case[0]));
        try std.testing.expectEqual(case[1], Group.of(&candidate.dest));
    }
}

test "address order: routes are asked for once per group, until they expire" {
    var routes: Routes = .{};
    var now: Timestamp = .fromSeconds(100);
    // Made up, to tell it from an answer of the kernel.
    const source: Traits = .init(toIp6(&try testAddress("192.0.2.1")));
    routes.known.set(.ip4_loopback, .{ .source = source, .expires = .fromSeconds(105) });
    const loopback: Candidate = .init(try testAddress("127.0.0.1"));
    try std.testing.expectEqual(source.ip, routes.sourceFor(now, &loopback).?.ip);
    now = .fromSeconds(105);
    try std.testing.expectEqual(loopback.dest.ip, routes.sourceFor(now, &loopback).?.ip);
    try std.testing.expectEqual(110, routes.known.get(.ip4_loopback).?.expires.toSeconds());
}

test "address order: IPv4 addresses of one group need no routes" {
    var routes: Routes = .{};
    var candidates = [_]Candidate{ .init(try testAddress("93.184.0.2")), .init(try testAddress("93.184.0.1")) };
    sort(&routes, .zero, &candidates);
    try std.testing.expectEqual(null, routes.known.get(.ip4_public));
    try std.testing.expectEqual(toIp6(&try testAddress("93.184.0.2")), candidates[0].dest.ip);
}
