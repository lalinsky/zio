// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! Host name resolution as an event loop operation.
//!
//! `NetLookup` never reaches the I/O backend. The loop drives it with other
//! completion primitives, picking a route for the platform at compile time:
//!
//!   - `resolver`: our own resolver, on the loop's sockets. Linux with epoll or
//!     io_uring. Names it leaves to the system take the `thread_pool` route.
//!   - `thread_pool`: blocking `getaddrinfo` on the loop's thread pool.
//!   - `darwin`: libinfo's `getaddrinfo_async_start`, whose reply port is
//!     watched by a `MachPort` child completion. Needs the kqueue backend.
//!   - `windows`: `GetAddrInfoExW` with a completion routine, which hands the
//!     operation back to the loop from a system thread.
//!
//! Without a loop (`executeBlocking`) every platform calls `getaddrinfo`
//! directly.

const std = @import("std");
const builtin = @import("builtin");
const backend = @import("../backend.zig");
const completion_mod = @import("../completion.zig");
const Completion = completion_mod.Completion;
const Cancelable = completion_mod.Cancelable;
const Loop = @import("../loop.zig").Loop;
const net = @import("../../os/net.zig");

const root = @This();
const posix_impl = @import("posix.zig");
const darwin_impl = @import("darwin.zig");
const windows_impl = @import("windows.zig");
const resolver_impl = @import("resolver.zig");

pub const Route = enum { resolver, thread_pool, darwin, windows };

pub const route: Route = if (builtin.os.tag == .windows)
    .windows
else if (builtin.os.tag.isDarwin() and backend.backend == .kqueue)
    .darwin
else switch (backend.backend) {
    .linux, .epoll, .io_uring => .resolver,
    else => .thread_pool,
};

/// Whether the pieces of our own resolver work on the backend. They connect UDP
/// sockets, and touch their state without locks, so every child completion has
/// to finish on the loop it was added to. With epoll and kqueue that holds for
/// a socket only one loop ever uses, which theirs are. IOCP can do neither:
/// `ConnectEx` is for stream sockets only, and any loop of a group can dequeue
/// a completion.
pub const resolver_supported = switch (backend.backend) {
    .linux, .epoll, .io_uring, .kqueue, .poll => builtin.os.tag != .windows,
    .iocp => false,
};

/// The longest name a lookup accepts, in bytes. Longer names cannot be
/// encoded in a DNS message, so they fail with `UnknownHostName`.
pub const max_name_len = 255;

pub const NetLookup = struct {
    pub const max_name_len = root.max_name_len;

    c: Completion,
    result_private_do_not_touch: Result = undefined,
    internal: Internal = if (route == .resolver) .{ .system = .{} } else .{},

    name: []const u8,
    port: u16,
    family: ?Family,
    /// Receives the resolved addresses, each carrying `port`. Addresses that
    /// do not fit are dropped without error.
    addrs: []Address,
    /// Receives the canonical name when non-null. A canonical name that does
    /// not fit is dropped.
    canonical_name_buffer: ?[]u8,
    system: bool,

    pub const Family = enum { ipv4, ipv6 };

    /// An IPv4 or IPv6 socket address, laid out like the system's.
    pub const Address = extern union {
        any: net.sockaddr,
        in: net.sockaddr.in,
        in6: net.sockaddr.in6,
    };

    pub const Result = struct {
        /// Number of entries written to `addrs`.
        count: usize,
        /// The canonical name, a slice of `canonical_name_buffer`, if one was
        /// requested and the resolver reported one.
        canonical_name: ?[]u8,
    };

    pub const Error = error{
        UnknownHostName,
        HostLacksNetworkAddresses,
        TemporaryNameServerFailure,
        NameServerFailure,
        AddressFamilyUnsupported,
        ServiceUnavailable,
        SystemResources,
        NoThreadPool,
        Unexpected,
    } || Cancelable;

    pub const Options = struct {
        name: []const u8,
        port: u16,
        family: ?Family = null,
        addrs: []Address,
        canonical_name_buffer: ?[]u8 = null,
        /// Always use the system's resolver, `getaddrinfo` on Linux. Our own
        /// only knows the hosts file and DNS. Set this for names that come from
        /// other sources in `nsswitch.conf`, such as LDAP or containers.
        system: bool = false,
    };

    const Internal = switch (route) {
        .resolver => union(enum) {
            system: posix_impl.Internal,
            own: resolver_impl.Internal,
        },
        .thread_pool => posix_impl.Internal,
        .darwin => darwin_impl.Internal,
        .windows => windows_impl.Internal,
    };

    pub fn init(options: Options) NetLookup {
        return .{
            .c = .init(.net_lookup),
            .name = options.name,
            .port = options.port,
            .family = options.family,
            .addrs = options.addrs,
            .canonical_name_buffer = options.canonical_name_buffer,
            .system = options.system,
        };
    }

    pub fn getResult(self: *const NetLookup) Error!Result {
        return self.c.getResult(.net_lookup);
    }
};

/// Starts the lookup. Called by `Loop.add` on the loop's thread.
pub fn start(loop: *Loop, op: *NetLookup) void {
    switch (route) {
        .resolver => {
            if (op.system or resolver_impl.needsSystem(op.name)) {
                op.internal = .{ .system = .{} };
                return posix_impl.start(loop, op, &op.internal.system);
            }
            op.internal = .{ .own = undefined };
            resolver_impl.start(loop, op, &op.internal.own);
        },
        .thread_pool => posix_impl.start(loop, op, &op.internal),
        .darwin => darwin_impl.start(loop, op),
        .windows => windows_impl.start(loop, op),
    }
}

/// Cancels a running lookup. Called by the loop's cancel pass on its thread.
/// The lookup still completes through its usual path, as canceled unless it
/// finished first.
pub fn cancel(loop: *Loop, op: *NetLookup) void {
    switch (route) {
        .resolver => switch (op.internal) {
            .system => |*internal| posix_impl.cancel(loop, internal),
            .own => |*internal| resolver_impl.cancel(loop, internal),
        },
        .thread_pool => posix_impl.cancel(loop, &op.internal),
        .darwin => darwin_impl.cancel(loop, op),
        .windows => windows_impl.cancel(loop, op),
    }
}

/// Resolves synchronously on the calling thread, without a loop.
pub fn executeBlocking(c: *Completion) void {
    if (builtin.os.tag == .windows) net.ensureWSAInitialized();
    posix_impl.resolve(c.cast(NetLookup));
}

// -- Shared helpers ------------------------------------------------------------

/// Copies `name` into `buf` with a terminating zero. Null when it is too long
/// or contains a zero byte, which would cut it short.
pub fn nameZ(buf: *[max_name_len + 1]u8, name: []const u8) ?[:0]const u8 {
    if (name.len > max_name_len) return null;
    if (std.mem.findScalar(u8, name, 0) != null) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return buf[0..name.len :0];
}

/// Formats `port` as a zero-terminated decimal string in `buf`.
pub fn portZ(buf: *[6]u8, port: u16) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{d}", .{port}, 0) catch unreachable;
}

pub fn familyHint(family: ?NetLookup.Family) i32 {
    return if (family) |f| switch (f) {
        .ipv4 => net.AF.INET,
        .ipv6 => net.AF.INET6,
    } else net.AF.UNSPEC;
}

pub fn addressLen(addr: *const NetLookup.Address) net.socklen_t {
    return switch (addr.any.family) {
        net.AF.INET => @sizeOf(net.sockaddr.in),
        net.AF.INET6 => @sizeOf(net.sockaddr.in6),
        else => unreachable,
    };
}

/// Appends one resolver address to the result, skipping families other than
/// IPv4 and IPv6. Returns false once `addrs` is full.
pub fn appendAddress(op: *NetLookup, count: *usize, addr: *const net.sockaddr, len: usize) bool {
    const size: usize = switch (addr.family) {
        net.AF.INET => @sizeOf(net.sockaddr.in),
        net.AF.INET6 => @sizeOf(net.sockaddr.in6),
        else => return true,
    };
    if (len < size) return true;
    if (count.* >= op.addrs.len) return false;
    const out = &op.addrs[count.*];
    @memcpy(std.mem.asBytes(out)[0..size], @as([*]const u8, @ptrCast(addr))[0..size]);
    count.* += 1;
    return true;
}

/// Copies a canonical name into the caller's buffer, if one was requested and
/// it fits.
pub fn storeCanonicalName(op: *NetLookup, name: []const u8) ?[]u8 {
    const buf = op.canonical_name_buffer orelse return null;
    if (name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

/// Maps a `getaddrinfo` status, as libc and libinfo report it.
pub fn eaiToError(status: i32) NetLookup.Error {
    const err: std.c.EAI = @fromBackingInt(@intCast(status));
    return switch (err) {
        .ADDRFAMILY => error.AddressFamilyUnsupported,
        .AGAIN => error.TemporaryNameServerFailure,
        .FAIL => error.NameServerFailure,
        .FAMILY => error.AddressFamilyUnsupported,
        .MEMORY => error.SystemResources,
        .NODATA => error.HostLacksNetworkAddresses,
        .NONAME => error.UnknownHostName,
        .SERVICE => error.ServiceUnavailable,
        .SYSTEM => error.SystemResources,
        else => error.Unexpected,
    };
}
