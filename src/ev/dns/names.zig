// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! The names to ask servers for when looking up a host name. No I/O.

const std = @import("std");

/// The longest name DNS can encode, as text without the root dot.
pub const max_len = 253;

/// Whether servers may be asked about the name. Leaves out what cannot be a
/// host name, what looks like an address, and Tor's `.onion` (RFC 7686).
pub fn isForDns(name: []const u8) bool {
    var numeric = true;
    for (name) |c| switch (c) {
        '0'...'9', '.' => {},
        'a'...'z', 'A'...'Z', '-', '_' => numeric = false,
        else => return false,
    };
    const bare = if (std.mem.endsWith(u8, name, ".")) name[0 .. name.len - 1] else name;
    return !numeric and !std.ascii.endsWithIgnoreCase(bare, ".onion");
}

/// Goes through the names a host name may stand for: the name as it is, and
/// with each search domain appended. A name with at least `ndots` dots is
/// tried as it is first, any other last. A trailing dot turns the search off.
pub const NameIterator = struct {
    name: []const u8,
    search: []const []const u8,
    as_is_first: bool,
    step: usize = 0,

    /// `name` and `search` must outlive the iterator.
    pub fn init(name: []const u8, search: []const []const u8, ndots: usize) NameIterator {
        if (std.mem.endsWith(u8, name, ".")) {
            return .{ .name = name[0 .. name.len - 1], .search = &.{}, .as_is_first = true };
        }
        return .{
            .name = name,
            .search = search,
            .as_is_first = std.mem.countScalar(u8, name, '.') >= ndots,
        };
    }

    /// Returns the next name, without the root dot. It may point into `buf`.
    /// Names too long for DNS are left out.
    pub fn next(self: *NameIterator, buf: *[max_len]u8) ?[]const u8 {
        while (self.step <= self.search.len) {
            const step = self.step;
            self.step += 1;

            const as_is_step = if (self.as_is_first) 0 else self.search.len;
            if (step == as_is_step) {
                if (self.name.len > max_len) continue;
                return self.name;
            }
            const domain = self.search[if (self.as_is_first) step - 1 else step];
            const bare = if (std.mem.endsWith(u8, domain, ".")) domain[0 .. domain.len - 1] else domain;
            if (bare.len == 0) continue; // the root: the name as it is
            return std.fmt.bufPrint(buf, "{s}.{s}", .{ self.name, bare }) catch continue;
        }
        return null;
    }
};

fn expectNames(expected: []const []const u8, name: []const u8, search: []const []const u8, ndots: usize) !void {
    var it: NameIterator = .init(name, search, ndots);
    var buf: [max_len]u8 = undefined;
    for (expected) |e| try std.testing.expectEqualStrings(e, it.next(&buf) orelse return error.MissingName);
    try std.testing.expectEqual(null, it.next(&buf));
}

test "isForDns" {
    for ([_][]const u8{ "a", "a.b.", "1a.2", "_srv.x-y.test", "onion", "xonion." }) |name| {
        try std.testing.expect(isForDns(name));
    }
    for ([_][]const u8{ "", ".", "127.1", "10.0.0.1.", "a b", "a/b", "\xc3\xa1.test", "a.onion", "a.ONION." }) |name| {
        try std.testing.expect(!isForDns(name));
    }
}

test "NameIterator" {
    const search: []const []const u8 = &.{ "a.test.", "b.test" };
    try expectNames(&.{ "host.a.test", "host.b.test", "host" }, "host", search, 1);
    try expectNames(&.{ "www.host", "www.host.a.test", "www.host.b.test" }, "www.host", search, 1);
    try expectNames(&.{ "www.host.a.test", "www.host.b.test", "www.host" }, "www.host", search, 5);
    try expectNames(&.{ "host", "host.a.test", "host.b.test" }, "host", search, 0);
    try expectNames(&.{"host"}, "host.", search, 1);
    try expectNames(&.{"host"}, "host", &.{}, 1);
    try expectNames(&.{ "host.a.test", "host" }, "host", &.{ ".", "a.test" }, 1);
}

test "NameIterator: names too long for DNS are left out" {
    const long: [250]u8 = @splat('a');
    try expectNames(&.{ long ++ ".b", &long }, &long, &.{ "too.long", "b" }, 1);
    try expectNames(&.{}, &@as([254]u8, @splat('a')), &.{}, 1);
}
