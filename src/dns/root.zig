// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

const std = @import("std");
const builtin = @import("builtin");
const net = @import("../net.zig");
const runtime = @import("../runtime.zig");

pub const IpAddress = net.IpAddress;
pub const HostName = net.HostName;

/// Maximum addresses the built-in resolver keeps per address family in one
/// lookup. Records beyond this are silently dropped; results are never
/// truncated below this limit by the resolver itself, only by the caller's
/// buffer. A dual-stack lookup can thus return up to `2 * max_addrs_per_family`
/// addresses (plus one canonical-name entry when requested).
pub const max_addrs_per_family = 64;

pub const LookupOptions = struct {
    name: []const u8,
    port: u16,
    family: ?IpAddress.Family = null,
    canonical_name_buffer: ?*[HostName.max_len]u8 = null,
};

pub const LookupResult = union(enum) {
    address: IpAddress,
    canonical_name: HostName,
};

pub const LookupError = error{
    HostLacksNetworkAddresses,
    TemporaryNameServerFailure,
    NameServerFailure,
    AddressFamilyUnsupported,
    OutOfMemory,
    UnknownHostName,
    ServiceUnavailable,
    Unexpected,
    ProcessFdQuotaExceeded,
    SystemResources,
    Canceled,
    RuntimeShutdown,
    NoThreadPool,
};

/// Extended error set used internally by Resolver/NoResolver. Includes
/// UseSystemResolver, which signals the dispatch wrapper to fall back to the
/// platform getaddrinfo rather than propagating an error to the caller.
pub const ResolverError = LookupError || error{UseSystemResolver};

const ev = @import("../ev/root.zig");
const waitForIo = @import("../common.zig").waitForIo;

/// Resolves a hostname, filling `storage` with up to `storage.len` results and
/// returning the number of entries written. Addresses that do not fit are
/// dropped without error — a full buffer may therefore mean the answer was
/// truncated.
pub fn lookup(
    storage: []LookupResult,
    options: LookupOptions,
) LookupError!usize {
    if (options.family) |required_family| {
        if (IpAddress.parseIp(options.name, 0)) |addr| {
            if (addr.getFamily() != required_family) return error.AddressFamilyUnsupported;
        } else |_| {}
    }
    if (runtime.getCurrentExecutorOrNull()) |exec| {
        if (exec.runtime.resolver) |*resolver| {
            if (resolver.lookup(storage, options)) |n| {
                return n;
            } else |err| switch (err) {
                error.UseSystemResolver => {},
                else => |e| return e,
            }
        }
    }
    return systemLookup(storage, options);
}

/// Resolves through the platform resolver, as an `ev.NetLookup`. At most
/// `2 * max_addrs_per_family` addresses are returned.
fn systemLookup(storage: []LookupResult, options: LookupOptions) LookupError!usize {
    // A requested canonical name goes first, so keep a slot for it.
    const cname_slot: usize = @intFromBool(options.canonical_name_buffer != null and storage.len > 0);
    var addrs: [2 * max_addrs_per_family]ev.NetLookup.Address = undefined;
    const addr_count = @min(storage.len - cname_slot, addrs.len);

    var op = ev.NetLookup.init(.{
        .name = options.name,
        .port = options.port,
        .family = if (options.family) |f| switch (f) {
            .ipv4 => .ipv4,
            .ipv6 => .ipv6,
        } else null,
        .addrs = addrs[0..addr_count],
        .canonical_name_buffer = if (options.canonical_name_buffer) |buf| buf else null,
        .system = true,
    });
    try waitForIo(&op.c);
    const result = try op.getResult();

    var i: usize = 0;
    if (cname_slot == 1) {
        if (result.canonical_name) |name| {
            storage[i] = .{ .canonical_name = .{ .bytes = name } };
            i += 1;
        }
    }
    for (addrs[0..result.count]) |*addr| {
        storage[i] = .{ .address = IpAddress.initPosix(&addr.any, @sizeOf(ev.NetLookup.Address)) };
        i += 1;
    }
    return i;
}

pub const Resolver = if (builtin.os.tag != .windows)
    @import("resolver/root.zig").Resolver
else
    @import("resolver/noop.zig").NoResolver;

test {
    _ = @import("test.zig");
}
