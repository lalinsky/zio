// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

const std = @import("std");
const builtin = @import("builtin");
const net = @import("../net.zig");
const runtime = @import("../runtime.zig");

pub const IpAddress = net.IpAddress;
pub const HostName = net.HostName;

/// A lookup returns at most twice this many addresses, plus one canonical-name
/// entry when requested. If a host has more, the preferred ones are returned.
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
    const system = if (runtime.getCurrentExecutorOrNull()) |exec| !exec.runtime.options.dns.custom_resolver else false;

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
        .system = system,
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

test {
    _ = @import("test.zig");
}
