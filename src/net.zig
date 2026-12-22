// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

const std = @import("std");
const builtin = @import("builtin");
const zio_options = @import("options.zig").options;
const ev = @import("ev/root.zig");
const os = @import("os/root.zig");
const runtime_mod = @import("runtime.zig");
const Runtime = runtime_mod.Runtime;
const getCurrentTask = runtime_mod.getCurrentTask;
const Channel = @import("sync/channel.zig").Channel;
const Group = @import("group.zig").Group;

const common = @import("common.zig");
const compat = @import("compat.zig");
const waitForIo = common.waitForIo;
const waitForIoUncancelable = common.waitForIoUncancelable;
const timedWaitForIo = common.timedWaitForIo;
const Timeout = @import("time.zig").Timeout;
const Duration = @import("time.zig").Duration;
const Timestamp = @import("time.zig").Timestamp;
const fillBuf = @import("utils/writer.zig").fillBuf;

const Handle = ev.Backend.NetHandle;

pub const max_vecs = 16;

pub const has_unix_sockets = switch (builtin.os.tag) {
    .windows => builtin.os.version_range.windows.isAtLeast(.win10_rs4) orelse false,
    .wasi => false,
    else => true,
};

pub const default_kernel_backlog = 128;

fn stdIoHandleToZio(h: std.Io.net.Socket.Handle) Handle {
    return if (@typeInfo(Handle) == .pointer) @ptrCast(h) else h;
}

fn stdIoFileHandleToZio(h: std.Io.File.Handle) os.fs.fd_t {
    return if (@typeInfo(os.fs.fd_t) == .pointer) @ptrCast(h) else h;
}

pub fn readBuf(handle: Handle, buf: ev.ReadBuf, timeout: Timeout) (ev.NetRecv.Error || common.Timeoutable)!usize {
    var op = ev.NetRecv.init(handle, buf, .{});
    try timedWaitForIo(&op.c, timeout);
    return try op.getResult();
}

pub fn writeBuf(handle: Handle, buf: ev.WriteBuf, timeout: Timeout) (ev.NetSend.Error || common.Timeoutable)!usize {
    var op = ev.NetSend.init(handle, buf, .{});
    try timedWaitForIo(&op.c, timeout);
    return try op.getResult();
}

pub fn writeSplatHeader(handle: Handle, header: []const u8, data: []const []const u8, splat: usize, timeout: Timeout) (ev.NetSend.Error || common.Timeoutable)!usize {
    var splat_buf: [64]u8 = undefined;
    var slices: [max_vecs][]const u8 = undefined;
    const buf_len = fillBuf(&slices, header, data, splat, &splat_buf);

    var storage: [max_vecs]os.iovec_const = undefined;
    return writeBuf(handle, .fromSlices(slices[0..buf_len], &storage), timeout);
}

/// A validated hostname or numeric IP address.
/// Hostnames follow RFC 1123:
/// * Has length less than or equal to `max_len`.
/// * Labels are 1-63 characters, separated by dots.
/// * Labels start and end with alphanumeric characters.
/// * Labels can contain alphanumeric characters and hyphens.
/// Numeric IPv4 and IPv6 addresses are also accepted.
pub const HostName = struct {
    /// Externally managed memory. Already checked to be valid.
    bytes: []const u8,

    /// Size of a buffer that holds any host name, canonical names included.
    /// Taken from the standard library so the `canonical_name_buffer` types in
    /// `LookupOptions` stay identical to `std.Io.net.HostName`'s and cannot
    /// drift apart as Zig changes the value (see #725). It is always at least
    /// `max_encodable_len`, and on Zig 0.16 one byte more.
    pub const max_len = std.Io.net.HostName.max_len;

    /// The longest host name the DNS wire format can carry, in text form. A
    /// name is capped at 255 octets on the wire, where every label carries a
    /// one-octet length prefix and the root label is a single zero octet
    /// (RFC 1035, Section 3.1). That leaves 254 characters with the trailing
    /// dot standing in for the root label, or 253 without it.
    const max_encodable_len = 254;
    const max_encodable_len_without_root = max_encodable_len - 1;

    pub const ValidateError = error{
        NameTooLong,
        InvalidHostName,
    };

    /// Validates a hostname according to RFC 1123, or a numeric IP address.
    pub fn validate(bytes: []const u8) ValidateError!void {
        if (bytes.len == 0) return error.InvalidHostName;
        if (IpAddress.parseIp(bytes, 0)) |_| return else |_| {}
        if (bytes[0] == '.') return error.InvalidHostName;

        // Ignore the trailing dot of an FQDN when measuring and validating
        // labels. In a packet it is the zero-length root label, so it costs an
        // octet either way and the limit below already accounts for it.
        const end = if (bytes[bytes.len - 1] == '.') end: {
            if (bytes.len == 1) return error.InvalidHostName;
            break :end bytes.len - 1;
        } else bytes.len;

        // Measured without the trailing dot, so that a name is judged by what
        // it costs on the wire rather than by how it happens to be spelled.
        if (end > max_encodable_len_without_root) return error.NameTooLong;

        // Hostnames are divided into dot-separated "labels", which:
        // - Start with a letter or digit
        // - Can contain letters, digits, or hyphens
        // - Must end with a letter or digit
        // - Have a minimum of 1 character and a maximum of 63
        var label_start: usize = 0;
        var label_len: usize = 0;
        for (bytes[0..end], 0..) |c, i| {
            switch (c) {
                '.' => {
                    if (label_len == 0 or label_len > 63) return error.InvalidHostName;
                    if (!std.ascii.isAlphanumeric(bytes[label_start])) return error.InvalidHostName;
                    if (!std.ascii.isAlphanumeric(bytes[i - 1])) return error.InvalidHostName;

                    label_start = i + 1;
                    label_len = 0;
                },
                '-' => {
                    label_len += 1;
                },
                else => {
                    if (!std.ascii.isAlphanumeric(c)) return error.InvalidHostName;
                    label_len += 1;
                },
            }
        }

        // Validate the final label
        if (label_len == 0 or label_len > 63) return error.InvalidHostName;
        if (!std.ascii.isAlphanumeric(bytes[label_start])) return error.InvalidHostName;
        if (!std.ascii.isAlphanumeric(bytes[end - 1])) return error.InvalidHostName;
    }

    pub fn init(bytes: []const u8) ValidateError!HostName {
        try validate(bytes);
        return .{ .bytes = bytes };
    }

    /// Domain names are case-insensitive (RFC 5890, Section 2.3.2.4)
    pub fn eql(a: HostName, b: HostName) bool {
        return std.ascii.eqlIgnoreCase(a.bytes, b.bytes);
    }

    pub const LookupOptions = struct {
        /// Port number for the returned addresses.
        port: u16,
        /// Filter by address family. `null` means either.
        family: ?IpAddress.Family = null,
        /// If non-null, the canonical name will be copied into this buffer.
        canonical_name_buffer: ?*[max_len]u8 = null,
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

    /// A lookup returns at most twice this many addresses, plus one canonical-name
    /// entry when requested. If a host has more, the preferred ones are returned.
    pub const max_addrs_per_family = 64;

    /// Resolves the hostname to IP addresses.
    /// Fills `storage` with up to `storage.len` results.
    /// Returns the number of entries written. Addresses that do not fit are
    /// dropped without error — a full buffer may mean the answer was truncated.
    pub fn lookup(
        self: HostName,
        storage: []LookupResult,
        options: LookupOptions,
    ) LookupError!usize {
        if (options.family) |required_family| {
            if (IpAddress.parseIp(self.bytes, 0)) |addr| {
                if (addr.getFamily() != required_family) return error.AddressFamilyUnsupported;
            } else |_| {}
        }
        const system = if (runtime_mod.getCurrentExecutorOrNull()) |exec| !exec.runtime.options.dns.custom_resolver else false;

        // A requested canonical name goes first, so keep a slot for it.
        const cname_slot: usize = @intFromBool(options.canonical_name_buffer != null and storage.len > 0);
        var addrs: [2 * max_addrs_per_family]ev.NetLookup.Address = undefined;
        const addr_count = @min(storage.len - cname_slot, addrs.len);

        var op = ev.NetLookup.init(.{
            .name = self.bytes,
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

    /// Resolves the hostname and connects to the first successful address.
    pub fn connect(self: HostName, port: u16, options: IpAddress.ConnectOptions) !Stream {
        var storage: [32]LookupResult = undefined;
        const family: ?IpAddress.Family = if (options.local_address) |local| local.getFamily() else null;
        const count = try self.lookup(&storage, .{ .port = port, .family = family });

        var last_err: ?anyerror = null;
        for (storage[0..count]) |entry| {
            switch (entry) {
                .address => |addr| {
                    return addr.connect(options) catch |err| {
                        last_err = err;
                        continue;
                    };
                },
                .canonical_name => {},
            }
        }
        if (last_err) |err| return err;
        return error.UnknownHostName;
    }
};

pub const ShutdownHow = os.net.ShutdownHow;

/// Get the socket address length for a given sockaddr.
/// Determines the appropriate length based on the address family.
fn getSockAddrLen(addr: *const os.net.sockaddr) os.net.socklen_t {
    return switch (addr.family) {
        os.net.AF.INET => @sizeOf(os.net.sockaddr.in),
        os.net.AF.INET6 => @sizeOf(os.net.sockaddr.in6),
        os.net.AF.UNIX => if (has_unix_sockets) getUnixSockAddrLen(@ptrCast(addr)) else unreachable,
        else => unreachable,
    };
}

/// Compute the address length to pass to bind()/connect() for a Unix socket.
///
/// The kernel derives the socket name from this length, so it must cover
/// exactly the meaningful bytes. Using the full struct size folds the trailing
/// zero padding into the name. For pathname sockets that's harmless (the kernel
/// stops at the NUL terminator), but abstract sockets (Linux) — whose name
/// starts with a NUL byte and is matched verbatim — would gain a tail of NUL
/// bytes, which breaks interoperability with every other peer.
///
/// We follow the same convention as Go and the Linux unix(7) man page:
///   - pathname socket: offsetof(path) + strlen(path) + 1  (NUL terminated)
///   - abstract socket: offsetof(path) + name length       (no terminator)
///
/// `UnixAddress` doesn't store the original name length, so for abstract
/// sockets we recover it by trimming the trailing NUL padding that init() left
/// behind. This can't represent an abstract name that intentionally ends in NUL
/// bytes, but such names don't occur in practice.
fn getUnixSockAddrLen(un: *const os.net.sockaddr.un) os.net.socklen_t {
    const path_off = @offsetOf(os.net.sockaddr.un, "path");
    // The abstract namespace is Linux-only: only there does a leading NUL select
    // an abstract (or unnamed/autobind) name whose length must exclude the
    // trailing NUL padding. Everywhere else a name is always a pathname.
    if (builtin.os.tag == .linux and un.path[0] == 0) {
        var len = un.path.len;
        while (len > 0 and un.path[len - 1] == 0) len -= 1;
        return @intCast(path_off + len);
    }
    // Pathname socket: NUL-terminated string; the terminator is part of the length.
    return @intCast(path_off + std.mem.sliceTo(&un.path, 0).len + 1);
}

pub const IpAddress = extern union {
    any: os.net.sockaddr,
    in: os.net.sockaddr.in,
    in6: os.net.sockaddr.in6,

    pub const Family = enum { ipv4, ipv6 };

    pub fn getFamily(self: IpAddress) Family {
        return switch (self.any.family) {
            os.net.AF.INET => .ipv4,
            os.net.AF.INET6 => .ipv6,
            else => unreachable,
        };
    }

    pub fn initIp4(addr: [4]u8, port: u16) IpAddress {
        return .{ .in = .{
            .family = os.net.AF.INET,
            .port = std.mem.nativeToBig(u16, port),
            .addr = @as(*align(1) const u32, @ptrCast(&addr)).*,
        } };
    }

    pub fn unspecified(port: u16) IpAddress {
        return initIp4([4]u8{ 0, 0, 0, 0 }, port);
    }

    pub fn fromStd(addr: std.net.Address) IpAddress {
        switch (addr.any.family) {
            os.net.AF.INET => return .{ .in = addr.in.sa },
            os.net.AF.INET6 => return .{ .in6 = addr.in6.sa },
            else => unreachable,
        }
    }

    pub fn initPosix(addr: *const os.net.sockaddr, len: os.net.socklen_t) IpAddress {
        return switch (addr.family) {
            os.net.AF.INET => blk: {
                std.debug.assert(len >= @sizeOf(os.net.sockaddr.in));
                var result: IpAddress = .{ .in = undefined };
                @memcpy(std.mem.asBytes(&result.in), @as([*]const u8, @ptrCast(addr))[0..@sizeOf(os.net.sockaddr.in)]);
                break :blk result;
            },
            os.net.AF.INET6 => blk: {
                std.debug.assert(len >= @sizeOf(os.net.sockaddr.in6));
                var result: IpAddress = .{ .in6 = undefined };
                @memcpy(std.mem.asBytes(&result.in6), @as([*]const u8, @ptrCast(addr))[0..@sizeOf(os.net.sockaddr.in6)]);
                break :blk result;
            },
            else => unreachable,
        };
    }

    pub fn initIp6(addr: [16]u8, port: u16, flowinfo: u32, scope_id: u32) IpAddress {
        return .{ .in6 = .{
            .family = os.net.AF.INET6,
            .port = std.mem.nativeToBig(u16, port),
            .flowinfo = flowinfo,
            .addr = addr,
            .scope_id = scope_id,
        } };
    }

    pub fn parseIp4(buf: []const u8, port: u16) !IpAddress {
        return initIp4(try parseIp4Bytes(buf), port);
    }

    /// Dotted-decimal only: four octets, no signs, no leading zeros.
    fn parseIp4Bytes(buf: []const u8) ![4]u8 {
        var addr: [4]u8 = undefined;
        var octets = std.mem.splitScalar(u8, buf, '.');
        var i: usize = 0;
        while (octets.next()) |octet| : (i += 1) {
            if (i >= 4) return error.InvalidIpAddress;
            if (octet.len == 0 or octet.len > 3 or (octet.len > 1 and octet[0] == '0')) return error.InvalidIpAddress;
            var value: u16 = 0;
            for (octet) |c| {
                if (!std.ascii.isDigit(c)) return error.InvalidIpAddress;
                value = value * 10 + (c - '0');
            }
            if (value > 255) return error.InvalidIpAddress;
            addr[i] = @intCast(value);
        }
        if (i != 4) return error.InvalidIpAddress;
        return addr;
    }

    /// RFC 4291 text form: eight groups of 1-4 hex digits, one `::` for one or
    /// more zero groups, and an optional dotted IPv4 address as the last 32 bits.
    pub fn parseIp6(buf: []const u8, port: u16) !IpAddress {
        var groups: [8]u16 = @splat(0);
        var count: usize = 0;
        var gap: ?usize = null;
        var rest = buf;
        if (std.mem.startsWith(u8, rest, "::")) {
            gap = 0;
            rest = rest[2..];
        }
        while (rest.len > 0) {
            const end = std.mem.findScalar(u8, rest, ':') orelse rest.len;
            const part = rest[0..end];
            if (std.mem.findScalar(u8, part, '.') != null) {
                if (end != rest.len or count > 6) return error.InvalidIpAddress;
                const ip4 = try parseIp4Bytes(part);
                groups[count] = @as(u16, ip4[0]) << 8 | ip4[1];
                groups[count + 1] = @as(u16, ip4[2]) << 8 | ip4[3];
                count += 2;
                break;
            }
            if (part.len == 0 or part.len > 4 or count == 8) return error.InvalidIpAddress;
            var value: u16 = 0;
            for (part) |c| {
                value = value << 4 | (std.fmt.charToDigit(c, 16) catch return error.InvalidIpAddress);
            }
            groups[count] = value;
            count += 1;
            rest = rest[end..];
            if (rest.len == 0) break;
            rest = rest[1..];
            if (rest.len == 0) return error.InvalidIpAddress; // trailing ':'
            if (rest[0] == ':') {
                if (gap != null) return error.InvalidIpAddress;
                gap = count;
                rest = rest[1..];
            }
        }
        if (gap) |g| {
            if (count == 8) return error.InvalidIpAddress;
            const tail = count - g;
            @memmove(groups[8 - tail ..], groups[g..count]);
            @memset(groups[g .. 8 - tail], 0);
        } else if (count != 8) {
            return error.InvalidIpAddress;
        }

        var addr: [16]u8 = undefined;
        for (groups, 0..) |group, i| {
            std.mem.writeInt(u16, addr[i * 2 ..][0..2], group, .big);
        }
        return initIp6(addr, port, 0, 0);
    }

    pub fn parseIp(name: []const u8, port: u16) !IpAddress {
        // Try IPv4 first
        return parseIp4(name, port) catch {
            // Try IPv6
            return parseIp6(name, port);
        };
    }

    pub fn parseIpAndPort(name: []const u8) !IpAddress {
        // For IPv6: [addr]:port
        if (std.mem.startsWith(u8, name, "[")) {
            const end = std.mem.findScalar(u8, name, ']') orelse return error.InvalidFormat;
            if (end + 1 >= name.len or name[end + 1] != ':') return error.InvalidFormat;
            return parseIp6(name[1..end], try parsePort(name[end + 2 ..]));
        }
        // For IPv4: addr:port
        const colon = std.mem.lastIndexOf(u8, name, ":") orelse return error.InvalidFormat;
        return parseIp4(name[0..colon], try parsePort(name[colon + 1 ..]));
    }

    /// Decimal digits only; std.fmt.parseInt would also take a sign and underscores.
    fn parsePort(text: []const u8) !u16 {
        for (text) |c| {
            if (!std.ascii.isDigit(c)) return error.InvalidCharacter;
        }
        return std.fmt.parseInt(u16, text, 10);
    }

    /// Returns the port in native endian.
    /// Asserts that the address is ip4 or ip6.
    pub fn getPort(self: IpAddress) u16 {
        return switch (self.any.family) {
            os.net.AF.INET => std.mem.bigToNative(u16, self.in.port),
            os.net.AF.INET6 => std.mem.bigToNative(u16, self.in6.port),
            else => unreachable,
        };
    }

    /// `port` is native-endian.
    /// Asserts that the address is ip4 or ip6.
    pub fn setPort(self: *IpAddress, port: u16) void {
        switch (self.any.family) {
            os.net.AF.INET => self.in.port = std.mem.nativeToBig(u16, port),
            os.net.AF.INET6 => self.in6.port = std.mem.nativeToBig(u16, port),
            else => unreachable,
        }
    }

    pub fn format(self: IpAddress, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.any.family) {
            os.net.AF.INET => {
                const bytes: *const [4]u8 = @ptrCast(&self.in.addr);
                try w.print("{d}.{d}.{d}.{d}:{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3], self.getPort() });
            },
            os.net.AF.INET6 => {
                const port = self.getPort();
                const addr = self.in6.addr;

                // Check for IPv4-mapped IPv6 addresses (::ffff:x.x.x.x)
                if (std.mem.eql(u8, addr[0..12], &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff })) {
                    try w.print("[::ffff:{d}.{d}.{d}.{d}]:{d}", .{
                        addr[12],
                        addr[13],
                        addr[14],
                        addr[15],
                        port,
                    });
                    return;
                }

                // Convert to native endian for compression detection
                const big_endian_parts: *align(1) const [8]u16 = @ptrCast(&addr);
                var native_endian_parts: [8]u16 = undefined;
                for (big_endian_parts, 0..) |part, i| {
                    native_endian_parts[i] = std.mem.bigToNative(u16, part);
                }

                // Find the longest zero run
                var longest_start: usize = 8;
                var longest_len: usize = 0;
                var current_start: usize = 0;
                var current_len: usize = 0;

                for (native_endian_parts, 0..) |part, i| {
                    if (part == 0) {
                        if (current_len == 0) {
                            current_start = i;
                        }
                        current_len += 1;
                        if (current_len > longest_len) {
                            longest_start = current_start;
                            longest_len = current_len;
                        }
                    } else {
                        current_len = 0;
                    }
                }

                // Only compress if the longest zero run is 2 or more
                if (longest_len < 2) {
                    longest_start = 8;
                    longest_len = 0;
                }

                try w.writeAll("[");
                var i: usize = 0;
                var abbrv = false;
                while (i < native_endian_parts.len) : (i += 1) {
                    if (i == longest_start) {
                        // Emit "::" for the longest zero run
                        if (!abbrv) {
                            try w.writeAll(if (i == 0) "::" else ":");
                            abbrv = true;
                        }
                        i += longest_len - 1; // Skip the compressed range
                        continue;
                    }
                    if (abbrv) {
                        abbrv = false;
                    }
                    try w.print("{x}", .{native_endian_parts[i]});
                    if (i != native_endian_parts.len - 1) {
                        try w.writeAll(":");
                    }
                }
                try w.print("]:{d}", .{port});
            },
            else => unreachable,
        }
    }

    /// Returns true if the IP address is a private address according to
    /// RFC 1918 (IPv4) or RFC 4193 (IPv6).
    /// IPv4: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16
    /// IPv6: fc00::/7
    pub fn isPrivate(self: IpAddress) bool {
        return switch (self.any.family) {
            os.net.AF.INET => blk: {
                const bytes: *const [4]u8 = @ptrCast(&self.in.addr);
                break :blk bytes[0] == 10 or
                    (bytes[0] == 172 and (bytes[1] & 0xf0) == 16) or
                    (bytes[0] == 192 and bytes[1] == 168);
            },
            os.net.AF.INET6 => blk: {
                const addr = self.in6.addr;
                // fc00::/7 check: first byte should be 0xfc or 0xfd
                break :blk (addr[0] & 0xfe) == 0xfc;
            },
            else => unreachable,
        };
    }

    /// Returns true if the IP is a loopback address.
    /// IPv4: 127.0.0.0/8
    /// IPv6: ::1
    pub fn isLoopback(self: IpAddress) bool {
        return switch (self.any.family) {
            os.net.AF.INET => blk: {
                const bytes: *const [4]u8 = @ptrCast(&self.in.addr);
                break :blk bytes[0] == 127;
            },
            os.net.AF.INET6 => blk: {
                const addr = self.in6.addr;
                // ::1 check - compare all 16 bytes
                const loopback = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
                break :blk std.mem.eql(u8, &addr, &loopback);
            },
            else => unreachable,
        };
    }

    /// Returns true if the IP is a link-local unicast address.
    /// IPv4: 169.254.0.0/16
    /// IPv6: fe80::/10
    pub fn isLinkLocalUnicast(self: IpAddress) bool {
        return switch (self.any.family) {
            os.net.AF.INET => blk: {
                const bytes: *const [4]u8 = @ptrCast(&self.in.addr);
                break :blk bytes[0] == 169 and bytes[1] == 254;
            },
            os.net.AF.INET6 => blk: {
                const addr = self.in6.addr;
                // fe80::/10 check
                break :blk addr[0] == 0xfe and (addr[1] & 0xc0) == 0x80;
            },
            else => unreachable,
        };
    }

    /// Returns true if the IP is an unspecified address.
    /// IPv4: 0.0.0.0
    /// IPv6: ::
    pub fn isUnspecified(self: IpAddress) bool {
        return switch (self.any.family) {
            os.net.AF.INET => self.in.addr == 0,
            os.net.AF.INET6 => blk: {
                const addr = self.in6.addr;
                const zeros: [16]u8 = @splat(0);
                break :blk std.mem.eql(u8, &addr, &zeros);
            },
            else => unreachable,
        };
    }

    /// Returns true if the IP is a multicast address.
    /// IPv4: 224.0.0.0/4
    /// IPv6: ff00::/8
    pub fn isMulticast(self: IpAddress) bool {
        return switch (self.any.family) {
            os.net.AF.INET => blk: {
                const bytes: *const [4]u8 = @ptrCast(&self.in.addr);
                break :blk (bytes[0] & 0xf0) == 224;
            },
            os.net.AF.INET6 => self.in6.addr[0] == 0xff,
            else => unreachable,
        };
    }

    /// Returns true if the IP is a broadcast address.
    /// IPv4: 255.255.255.255
    /// IPv6: (no broadcast concept, always returns false)
    pub fn isBroadcast(self: IpAddress) bool {
        return switch (self.any.family) {
            os.net.AF.INET => self.in.addr == 0xFFFFFFFF,
            os.net.AF.INET6 => false,
            else => unreachable,
        };
    }

    /// Returns true if the IP is a global unicast address.
    /// Per RFC 4291 (IPv6) and following Go's net.IP semantics, this is
    /// the complement of loopback, link-local, multicast, unspecified, and broadcast.
    /// Note: Private addresses (RFC 1918, RFC 4193) ARE included as global unicast.
    pub fn isGlobalUnicast(self: IpAddress) bool {
        return !self.isLoopback() and
            !self.isLinkLocalUnicast() and
            !self.isMulticast() and
            !self.isUnspecified() and
            !self.isBroadcast();
    }

    pub const ListenOptions = struct {
        kernel_backlog: u31 = default_kernel_backlog,
        reuse_address: bool = false,
        reuse_port: bool = false,
    };

    pub const BindOptions = struct {
        reuse_address: bool = false,
        reuse_port: bool = false,
    };

    pub const ConnectOptions = struct {
        timeout: Timeout = .none,
        /// Local address to bind the socket to before connecting. A port of 0
        /// selects only the source IP and lets the system pick the port. The
        /// family must match the remote address.
        local_address: ?IpAddress = null,
    };

    pub fn bind(self: IpAddress, options: BindOptions) !Socket {
        var socket = try Socket.open(.dgram, .fromPosix(self.any.family), .ip);
        errdefer socket.close();

        if (options.reuse_address) {
            try socket.setReuseAddress(true);
        }
        if (options.reuse_port) {
            try socket.setReusePort(true);
        }

        try socket.bind(.{ .ip = self });

        return socket;
    }

    pub fn listen(self: IpAddress, options: ListenOptions) !Server {
        var socket = try Socket.open(.stream, .fromPosix(self.any.family), .ip);
        errdefer socket.close();

        if (options.reuse_address) {
            try socket.setReuseAddress(true);
        }
        if (options.reuse_port) {
            try socket.setReusePort(true);
        }

        try socket.bind(.{ .ip = self });
        // Accepted sockets inherit TCP_NODELAY from the listener.
        socket.setNoDelay(true) catch {};
        try socket.listen(options.kernel_backlog);

        return .{ .socket = socket };
    }

    pub fn connect(self: IpAddress, options: ConnectOptions) !Stream {
        var socket = try Socket.open(.stream, .fromPosix(self.any.family), .ip);
        errdefer socket.close();

        if (options.local_address) |local| {
            if (local.any.family != self.any.family) return error.AddressFamilyUnsupported;
            // With port 0, Linux would otherwise reserve a port at bind time
            // without knowing the destination, so every connection from this IP
            // would need a distinct port. This defers the choice to connect.
            // Where the option is missing (kernels before 4.2, QEMU user mode),
            // the bind still works, only with the port picked early.
            if (builtin.os.tag == .linux and local.getPort() == 0) {
                const value: c_int = 1;
                os.net.setsockopt(socket.handle, os.net.IPPROTO.IP, std.os.linux.IP.BIND_ADDRESS_NO_PORT, std.mem.asBytes(&value)) catch |err| switch (err) {
                    error.OptionNotSupported => {},
                    else => |e| return e,
                };
            }
            try socket.bind(.{ .ip = local });
        }

        try socket.connect(.{ .ip = self }, .{ .timeout = options.timeout });
        socket.setNoDelay(true) catch {};
        return .{ .socket = socket };
    }
};

pub const UnixAddress = extern union {
    any: os.net.sockaddr,
    un: if (has_unix_sockets) os.net.sockaddr.un else void,

    // Derive the limit from the platform's actual sun_path size, reserving one
    // byte for the NUL terminator that pathname sockets and format() rely on.
    pub const max_len = if (has_unix_sockets)
        @typeInfo(@FieldType(os.net.sockaddr.un, "path")).array.len - 1
    else
        0;

    pub fn init(path: []const u8) !UnixAddress {
        if (!has_unix_sockets) unreachable;
        if (path.len > max_len) return error.NameTooLong;
        var un: os.net.sockaddr.un = .{ .family = os.net.AF.UNIX, .path = @splat(0) };
        @memcpy(un.path[0..path.len], path);
        return .{ .un = un };
    }

    pub const ListenOptions = struct {
        kernel_backlog: u31 = default_kernel_backlog,
    };

    pub const BindOptions = struct {
        reuse_address: bool = false,
    };

    pub const ConnectOptions = struct {
        timeout: Timeout = .none,
    };

    pub fn format(self: UnixAddress, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (!has_unix_sockets) unreachable;
        switch (self.any.family) {
            os.net.AF.UNIX => {
                // Abstract sockets (Linux) start with a NUL byte, so sliceTo()
                // would stop immediately and print nothing. Render the leading
                // NUL as '@' (the ss(8)/Go convention) and emit the rest of the
                // name, which has no terminator — see getUnixSockAddrLen().
                if (builtin.os.tag == .linux and self.un.path[0] == 0) {
                    var len = self.un.path.len;
                    while (len > 0 and self.un.path[len - 1] == 0) len -= 1;
                    try w.writeByte('@');
                    if (len > 1) try w.writeAll(self.un.path[1..len]);
                } else {
                    try w.writeAll(std.mem.sliceTo(&self.un.path, 0));
                }
            },
            else => unreachable,
        }
    }

    pub fn bind(self: UnixAddress, options: BindOptions) !Socket {
        if (!has_unix_sockets) unreachable;

        var socket = try Socket.open(.dgram, .unix, .ip);
        errdefer socket.close();

        if (options.reuse_address) {
            try socket.setReuseAddress(true);
        }

        try socket.bind(.{ .unix = self });

        return socket;
    }

    pub fn listen(self: UnixAddress, options: ListenOptions) !Server {
        if (!has_unix_sockets) unreachable;

        var socket = try Socket.open(.stream, .unix, .ip);
        errdefer socket.close();

        try socket.bind(.{ .unix = self });
        try socket.listen(options.kernel_backlog);

        return .{ .socket = socket };
    }

    pub fn connect(self: UnixAddress, options: ConnectOptions) !Stream {
        if (!has_unix_sockets) unreachable;

        var socket = try Socket.open(.stream, .unix, .ip);
        errdefer socket.close();

        try socket.connect(.{ .unix = self }, .{ .timeout = options.timeout });
        return .{ .socket = socket };
    }
};

pub const Address = extern union {
    any: os.net.sockaddr,
    ip: IpAddress,
    unix: UnixAddress,

    pub const Type = enum { ip, unix };
    pub const Family = enum { ipv4, ipv6, unix };

    pub fn getType(self: Address) Type {
        return switch (self.any.family) {
            os.net.AF.INET, os.net.AF.INET6 => .ip,
            os.net.AF.UNIX => .unix,
            else => unreachable,
        };
    }

    pub fn getFamily(self: Address) Family {
        return switch (self.any.family) {
            os.net.AF.INET => .ipv4,
            os.net.AF.INET6 => .ipv6,
            os.net.AF.UNIX => .unix,
            else => unreachable,
        };
    }

    /// Convert to std.net.Address
    pub fn toStd(self: *const Address) std.net.Address {
        return switch (self.any.family) {
            os.net.AF.INET => .{ .in = .{ .sa = self.ip.in } },
            os.net.AF.INET6 => .{ .in6 = .{ .sa = self.ip.in6 } },
            os.net.AF.UNIX => if (has_unix_sockets) .{ .un = self.unix.un } else unreachable,
            else => unreachable,
        };
    }

    /// Convert from std.net.Address
    pub fn fromStd(addr: std.net.Address) Address {
        return switch (addr.any.family) {
            os.net.AF.INET => .{ .ip = .{ .in = addr.in.sa } },
            os.net.AF.INET6 => .{ .ip = .{ .in6 = addr.in6.sa } },
            os.net.AF.UNIX => if (has_unix_sockets) .{ .unix = .{ .un = addr.un } } else unreachable,
            else => unreachable,
        };
    }

    /// Build an Address from a raw OS sockaddr and the length the kernel
    /// reported, as returned by accept(), recvfrom(), recvmsg(), etc. This is
    /// the single path for turning kernel-provided address bytes into an
    /// Address.
    ///
    /// For Unix sockets it zero-fills the name buffer and copies only the bytes
    /// the kernel actually wrote, so the trailing padding is always well-defined
    /// and later format()/getSockAddrLen() never read uninitialized memory. A
    /// length too short to even hold the address family means the kernel didn't
    /// provide an address (e.g. recvmsg on a connected socket); report that as
    /// an unspecified address rather than reading garbage.
    pub fn fromPosix(addr: *const os.net.sockaddr, len: os.net.socklen_t) Address {
        if (len < @sizeOf(@FieldType(os.net.sockaddr, "family"))) return .{ .ip = .unspecified(0) };
        switch (addr.family) {
            os.net.AF.INET => {
                if (len < @sizeOf(os.net.sockaddr.in)) return .{ .ip = .unspecified(0) };
                return .{ .ip = .initPosix(addr, len) };
            },
            os.net.AF.INET6 => {
                if (len < @sizeOf(os.net.sockaddr.in6)) return .{ .ip = .unspecified(0) };
                return .{ .ip = .initPosix(addr, len) };
            },
            os.net.AF.UNIX => {
                if (!has_unix_sockets) unreachable;
                const path_off = @offsetOf(os.net.sockaddr.un, "path");
                var result: Address = .{ .unix = .{ .un = .{ .family = os.net.AF.UNIX, .path = @splat(0) } } };
                const total: usize = @intCast(len);
                const name_len = if (total > path_off) @min(total - path_off, result.unix.un.path.len) else 0;
                const src: *align(1) const os.net.sockaddr.un = @ptrCast(addr);
                @memcpy(result.unix.un.path[0..name_len], src.path[0..name_len]);
                return result;
            },
            else => unreachable,
        }
    }

    pub const ConnectOptions = struct {
        timeout: Timeout = .none,
    };

    pub fn format(self: Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.getType()) {
            .ip => return self.ip.format(w),
            .unix => return self.unix.format(w),
        }
    }

    pub fn connect(self: Address, options: ConnectOptions) !Stream {
        switch (self.getType()) {
            .ip => return self.ip.connect(.{ .timeout = options.timeout }),
            .unix => return self.unix.connect(.{ .timeout = options.timeout }),
        }
    }

    /// Parse an IP address string with a separate port parameter.
    /// Supports both IPv4 and IPv6 addresses.
    /// Examples: parseIp("127.0.0.1", 8080), parseIp("::1", 8080)
    pub fn parseIp(ip: []const u8, port: u16) !Address {
        return .{ .ip = try .parseIp(ip, port) };
    }

    /// Parse an IP address with port from a single string.
    /// IPv4 format: "127.0.0.1:8080"
    /// IPv6 format: "[::1]:8080"
    pub fn parseIpAndHost(addr: []const u8) !Address {
        return .{ .ip = try .parseIpAndPort(addr) };
    }
};

pub const ReceiveFromResult = struct {
    from: Address,
    len: usize,
};

pub const ReceiveMsgResult = struct {
    from: Address,
    len: usize,
    flags: u32,
    /// Number of bytes of ancillary data written to the control buffer.
    control_len: usize,
};

pub const RecvMessage = struct {
    buf: []u8,
    from: Address = undefined,
    len: u32 = 0,
    flags: u32 = 0,
};

pub const Socket = struct {
    handle: Handle,
    address: Address,

    pub fn open(sock_type: os.net.Type, domain: os.net.Domain, protocol: os.net.Protocol) !Socket {
        var op = ev.NetOpen.init(domain, sock_type, protocol, .{ .nonblocking = true });
        try waitForIo(&op.c);
        const handle = try op.getResult();
        return .{ .handle = handle, .address = undefined };
    }

    pub fn close(self: Socket) void {
        var op = ev.NetClose.init(self.handle);
        waitForIoUncancelable(&op.c);
        _ = op.getResult() catch {};
    }

    /// Enable or disable address reuse (SO_REUSEADDR)
    /// Allows binding to an address in TIME_WAIT state
    pub fn setReuseAddress(self: Socket, enabled: bool) !void {
        try self.setBoolOption(os.posix.SOL.SOCKET, os.posix.SO.REUSEADDR, enabled);
    }

    /// Enable or disable port reuse (SO_REUSEPORT)
    /// Allows multiple sockets to bind to the same port for load balancing
    /// Note: Not supported on Windows
    pub fn setReusePort(self: Socket, enabled: bool) !void {
        if (builtin.os.tag == .windows) {
            return error.Unsupported;
        }
        try self.setBoolOption(os.posix.SOL.SOCKET, os.posix.SO.REUSEPORT, enabled);
    }

    /// Enable or disable TCP keepalive (SO_KEEPALIVE)
    /// Periodically sends keepalive probes to detect dead connections
    pub fn setKeepAlive(self: Socket, enabled: bool) !void {
        try self.setBoolOption(os.posix.SOL.SOCKET, os.posix.SO.KEEPALIVE, enabled);
    }

    /// Enable or disable Nagle's algorithm (TCP_NODELAY)
    /// When enabled (true), disables buffering for low-latency communication.
    ///
    /// TCP streams from `connect` and `accept`, in both the native API and
    /// `std.Io`, have it enabled already, as in Go. zio writes through buffered
    /// writers that flush a whole message at a time, so Nagle has nothing left to
    /// coalesce. All it still does is hold back the tail of a message that goes
    /// out in more than one write, such as a body spanning several TLS records,
    /// until the peer ACKs what came before, which a delayed ACK makes up to 40ms.
    /// A failure to enable it there is ignored: the stream works either way, and
    /// it can fail on a connection the peer has already reset.
    pub fn setNoDelay(self: Socket, enabled: bool) !void {
        try os.net.setNoDelay(self.handle, enabled);
    }

    /// Whether Nagle's algorithm is disabled (TCP_NODELAY)
    pub fn getNoDelay(self: Socket) !bool {
        // Zeroed first: Windows writes this option as a one-byte BOOLEAN.
        var value: c_int = 0;
        try os.net.getsockopt(self.handle, os.posix.IPPROTO.TCP, os.posix.TCP.NODELAY, std.mem.asBytes(&value));
        return value != 0;
    }

    /// Set the system-level send buffer size (SO_SNDBUF)
    /// Note: The kernel may not grant the full requested size due to system limits.
    /// Use getSendBufferSize() to verify the actual buffer size allocated.
    /// Larger buffers can improve throughput, especially for UDP to prevent packet loss.
    pub fn setSendBufferSize(self: Socket, size: usize) !void {
        try self.setIntOption(os.posix.SOL.SOCKET, os.posix.SO.SNDBUF, size);
    }

    /// Set the system-level receive buffer size (SO_RCVBUF)
    /// Note: The kernel may not grant the full requested size due to system limits.
    /// Use getReceiveBufferSize() to verify the actual buffer size allocated.
    /// Larger buffers can improve throughput, especially for UDP to prevent packet loss.
    pub fn setReceiveBufferSize(self: Socket, size: usize) !void {
        try self.setIntOption(os.posix.SOL.SOCKET, os.posix.SO.RCVBUF, size);
    }

    /// Get the current system-level send buffer size (SO_SNDBUF)
    /// Returns the actual buffer size allocated by the kernel, which may differ
    /// from the requested size due to kernel limits and internal overhead.
    pub fn getSendBufferSize(self: Socket) !usize {
        return self.getIntOption(os.posix.SOL.SOCKET, os.posix.SO.SNDBUF);
    }

    /// Get the current system-level receive buffer size (SO_RCVBUF)
    /// Returns the actual buffer size allocated by the kernel, which may differ
    /// from the requested size due to kernel limits and internal overhead.
    pub fn getReceiveBufferSize(self: Socket) !usize {
        return self.getIntOption(os.posix.SOL.SOCKET, os.posix.SO.RCVBUF);
    }

    /// Helper function to set a boolean socket option (POSIX)
    fn setBoolOption(self: Socket, level: i32, optname: u32, enabled: bool) !void {
        if (builtin.os.tag == .windows) {
            const value: c_int = if (enabled) 1 else 0;
            const rc = os.windows.setsockopt(self.handle, level, optname, std.mem.asBytes(&value).ptr, @sizeOf(c_int));
            if (rc == os.windows.SOCKET_ERROR) {
                return error.Unexpected;
            }
        } else {
            const value: c_int = if (enabled) 1 else 0;
            const bytes = std.mem.asBytes(&value);
            try os.net.setsockopt(self.handle, level, optname, bytes);
        }
    }

    /// Helper function to set an integer socket option
    fn setIntOption(self: Socket, level: i32, optname: u32, value: usize) !void {
        const int_value: c_int = @intCast(value);
        if (builtin.os.tag == .windows) {
            const rc = os.windows.setsockopt(self.handle, level, optname, std.mem.asBytes(&int_value).ptr, @sizeOf(c_int));
            if (rc == os.windows.SOCKET_ERROR) {
                return error.Unexpected;
            }
        } else {
            const bytes = std.mem.asBytes(&int_value);
            try os.net.setsockopt(self.handle, level, optname, bytes);
        }
    }

    /// Helper function to get an integer socket option
    fn getIntOption(self: Socket, level: i32, optname: u32) !usize {
        var int_value: c_int = undefined;
        if (builtin.os.tag == .windows) {
            var len: c_int = @sizeOf(c_int);
            const rc = os.windows.getsockopt(self.handle, level, @intCast(optname), std.mem.asBytes(&int_value).ptr, &len);
            if (rc == os.windows.SOCKET_ERROR) {
                return error.Unexpected;
            }
        } else {
            try os.net.getsockopt(self.handle, level, optname, std.mem.asBytes(&int_value));
        }
        return @intCast(int_value);
    }

    /// Bind the socket to an address
    pub fn bind(self: *Socket, addr: Address) !void {
        // Copy addr to self.address so NetBind can update it with actual bound address
        self.address = addr;
        var addr_len = getSockAddrLen(&self.address.any);

        var op = ev.NetBind.init(self.handle, &self.address.any, &addr_len);
        try waitForIo(&op.c);
        try op.getResult();
    }

    /// Mark the socket as a listening socket
    pub fn listen(self: *Socket, backlog: u31) !void {
        var op = ev.NetListen.init(self.handle, backlog);
        try waitForIo(&op.c);
        try op.getResult();
    }

    pub const ConnectOptions = struct {
        timeout: Timeout = .none,
    };

    /// Connect the socket to a remote address
    pub fn connect(self: *Socket, addr: Address, options: ConnectOptions) !void {
        self.address = addr;
        const addr_len = getSockAddrLen(&self.address.any);

        var op = ev.NetConnect.init(self.handle, &self.address.any, addr_len);
        try timedWaitForIo(&op.c, options.timeout);
        try op.getResult();
    }

    /// Receives data from the socket into the provided buffer.
    /// Returns the number of bytes received, which may be less than buf.len.
    /// A return value of 0 indicates the socket has been shut down.
    pub fn receive(self: Socket, buf: []u8, timeout: Timeout) !usize {
        var storage: [1]os.iovec = undefined;
        return readBuf(self.handle, .fromSlice(buf, &storage), timeout);
    }

    /// Sends data from the provided buffer to the socket.
    /// Returns the number of bytes sent, which may be less than buf.len.
    pub fn send(self: Socket, buf: []const u8, timeout: Timeout) !usize {
        var storage: [1]os.iovec_const = undefined;
        return writeBuf(self.handle, .fromSlice(buf, &storage), timeout);
    }

    /// Receives a datagram from the socket, returning the sender's address and bytes read.
    /// Used for UDP and other datagram-based protocols.
    pub fn receiveFrom(self: Socket, buf: []u8, timeout: Timeout) !ReceiveFromResult {
        var iovecs: [1]os.iovec = undefined;
        var peer_addr: Address = undefined;
        var peer_addr_len: os.net.socklen_t = @sizeOf(Address);
        var op = ev.NetRecvFrom.init(self.handle, .fromSlice(buf, &iovecs), .{}, &peer_addr.any, &peer_addr_len);
        try timedWaitForIo(&op.c, timeout);
        const len = try op.getResult();
        return .{ .from = .fromPosix(&peer_addr.any, peer_addr_len), .len = len };
    }

    /// Sends a datagram to the specified address.
    /// Used for UDP and other datagram-based protocols.
    pub fn sendTo(self: Socket, addr: Address, data: []const u8, timeout: Timeout) !usize {
        var storage: [1]os.iovec_const = undefined;
        const addr_len = getSockAddrLen(&addr.any);
        var op = ev.NetSendTo.init(self.handle, .fromSlice(data, &storage), .{}, &addr.any, addr_len);
        try timedWaitForIo(&op.c, timeout);
        return try op.getResult();
    }

    /// Receives a message with sender address and ancillary data (control messages).
    /// The control buffer receives ancillary data (e.g., credentials, file descriptors).
    /// Returns sender address, bytes read, message flags, and the length of the
    /// ancillary data written to the control buffer.
    pub fn receiveMsg(
        self: Socket,
        buf: ev.ReadBuf,
        control: ?[]u8,
        timeout: Timeout,
    ) !ReceiveMsgResult {
        var peer_addr: Address = undefined;
        var addr_len: os.net.socklen_t = @sizeOf(Address);
        var op = ev.NetRecvMsg.init(self.handle, buf, .{}, &peer_addr.any, &addr_len, control);
        try timedWaitForIo(&op.c, timeout);
        const os_result = try op.getResult();
        return .{
            .from = .fromPosix(&peer_addr.any, addr_len),
            .len = os_result.len,
            .flags = os_result.flags,
            .control_len = os_result.controllen,
        };
    }

    /// Sends a message with optional destination address and ancillary data (control messages).
    /// If addr is null, the socket must be connected. If addr is provided, sends to that address.
    /// The control buffer contains ancillary data to send (e.g., credentials, file descriptors).
    /// Returns the number of bytes sent.
    pub fn sendMsg(
        self: Socket,
        buf: ev.WriteBuf,
        addr: ?Address,
        control: ?[]const u8,
        timeout: Timeout,
    ) !usize {
        const addr_ptr = if (addr) |a| &a.any else null;
        const addr_len = if (addr) |a| getSockAddrLen(&a.any) else 0;
        var op = ev.NetSendMsg.init(self.handle, buf, .{}, addr_ptr, addr_len, control);
        try timedWaitForIo(&op.c, timeout);
        return try op.getResult();
    }

    /// Receives up to `messages.len` queued datagrams, waiting for the first.
    /// When an error follows the first datagram, the datagrams received are
    /// returned and this call doesn't report the error.
    pub fn receiveFromBatch(
        self: Socket,
        messages: []RecvMessage,
        timeout: Timeout,
    ) (ev.NetRecvMmsg.Error || common.Timeoutable)!u32 {
        if (messages.len == 0) return 0;

        var slots: [64]ev.NetRecvMmsg.Slot = undefined;
        const n = @min(messages.len, slots.len);
        for (0..n) |i| {
            slots[i] = .{ .data = messages[i].buf };
        }

        var op = ev.NetRecvMmsg.init(self.handle, slots[0..n], .{});
        try timedWaitForIo(&op.c, timeout);
        const count = try op.getResult();

        for (0..count) |i| {
            messages[i].from = Address.fromPosix(@ptrCast(&slots[i].addr), slots[i].addr_len);
            messages[i].len = slots[i].received_len;
            messages[i].flags = slots[i].msg_flags;
        }

        return count;
    }

    pub fn shutdown(self: Socket, how: ShutdownHow) !void {
        var op = ev.NetShutdown.init(self.handle, how);
        try waitForIo(&op.c);
        try op.getResult();
    }
};

pub const Server = struct {
    socket: Socket,

    pub const AcceptOptions = struct {
        timeout: Timeout = .none,
    };

    /// Accepts the next incoming connection.
    ///
    /// TCP connections come with Nagle's algorithm disabled. They inherit
    /// that from the listener, which `IpAddress.listen` sets up; a listener
    /// created some other way needs `setNoDelay` on the listening socket
    /// before connections arrive.
    ///
    /// `ConnectionAborted` is not reported: a connection that failed while
    /// waiting in the accept queue is skipped and the next one is taken
    /// instead. Depending on the platform, such a connection can also be
    /// accepted like any other, and the failure is then reported by a later
    /// operation on the stream. The timeout covers the whole call, not each
    /// attempt, so a stream of failed connections cannot extend it.
    ///
    /// The descriptor limits and `SystemResources` are a temporary shortage, so a
    /// server should back off and accept again rather than exit on them.
    ///
    /// Shutting down the listener makes a pending accept fail with
    /// `SocketNotListening` on Linux only; elsewhere it keeps waiting, so cancel
    /// the task to stop it portably.
    pub fn accept(self: Server, options: AcceptOptions) !Stream {
        const deadline = options.timeout.toDeadline();
        while (true) {
            var peer_addr: Address = undefined;
            var peer_addr_len: os.net.socklen_t = @sizeOf(Address);

            var op = ev.NetAccept.init(self.socket.handle, &peer_addr.any, &peer_addr_len);
            if (deadline == .none) {
                try common.waitForIoPreferInline(&op.c);
            } else {
                try timedWaitForIo(&op.c, deadline);
            }
            const handle = op.getResult() catch |err| switch (err) {
                error.ConnectionAborted => {
                    // An attempt that completes inline finishes the race before
                    // the timer gets a turn, even past the deadline.
                    if (deadline != .none and deadline.durationFromNow().value == 0) return error.Timeout;
                    continue;
                },
                else => |e| return e,
            };
            const address: Address = .fromPosix(&peer_addr.any, peer_addr_len);
            return .{ .socket = .{ .handle = handle, .address = address } };
        }
    }

    pub fn shutdown(self: Server, how: ShutdownHow) !void {
        return self.socket.shutdown(how);
    }

    pub fn close(self: Server) void {
        return self.socket.close();
    }
};

pub const Stream = struct {
    socket: Socket,

    /// Reads data from the stream into the provided buffer.
    /// Returns the number of bytes read, which may be less than buf.len.
    /// A return value of 0 indicates end-of-stream.
    pub fn read(self: Stream, buf: []u8, timeout: Timeout) !usize {
        var storage: [1]os.iovec = undefined;
        return readBuf(self.socket.handle, .fromSlice(buf, &storage), timeout);
    }

    /// Reads data from the stream into multiple buffers using vectored I/O.
    /// Returns the number of bytes read across all buffers, which may be less than the total capacity.
    /// A return value of 0 indicates end-of-stream.
    pub fn readVec(self: Stream, bufs: [][]u8, timeout: Timeout) !usize {
        var storage: [max_vecs]os.iovec = undefined;
        return readBuf(self.socket.handle, .fromSlices(bufs, &storage), timeout);
    }

    /// Writes data from the provided buffer to the stream.
    /// Returns the number of bytes written, which may be less than buf.len.
    pub fn write(self: Stream, buf: []const u8, timeout: Timeout) !usize {
        var storage: [1]os.iovec_const = undefined;
        return writeBuf(self.socket.handle, .fromSlice(buf, &storage), timeout);
    }

    /// Writes data from the provided buffer to the stream until it is empty.
    /// Returns an error if the stream is closed or if the write fails.
    pub fn writeAll(self: Stream, buf: []const u8, timeout: Timeout) !void {
        var offset: usize = 0;
        while (offset < buf.len) {
            const n = try self.write(buf[offset..], timeout);
            offset += n;
        }
    }

    /// Writes data from multiple buffers to the stream using vectored I/O.
    /// Returns the number of bytes written across all buffers, which may be less than the total.
    pub fn writeVec(self: Stream, bufs: []const []const u8, timeout: Timeout) !usize {
        var storage: [max_vecs]os.iovec_const = undefined;
        return writeBuf(self.socket.handle, .fromSlices(bufs, &storage), timeout);
    }

    /// Shuts down all or part of a full-duplex connection.
    pub fn shutdown(self: Stream, how: ShutdownHow) !void {
        return self.socket.shutdown(how);
    }

    /// Closes the stream.
    pub fn close(self: Stream) void {
        self.socket.close();
    }

    pub const Reader = struct {
        handle: Handle,
        interface: std.Io.Reader,
        timeout: Timeout = .none,
        err: ?(ev.NetRecv.Error || common.Timeoutable) = null,

        pub fn init(handle: Handle, buffer: []u8) Reader {
            return .{
                .handle = handle,
                .interface = .{
                    .vtable = &.{
                        .stream = streamImpl,
                        .readVec = readVecImpl,
                    },
                    .buffer = buffer,
                    .seek = 0,
                    .end = 0,
                },
            };
        }

        pub fn fromStd(stream: std.Io.net.Stream, io: std.Io, buffer: []u8) Reader {
            std.debug.assert(Runtime.fromIo(io) != null); // adopting the handle needs a zio-backed std.Io
            return init(stdIoHandleToZio(stream.socket.handle), buffer);
        }

        pub fn setTimeout(self: *Reader, timeout: Timeout) void {
            self.timeout = timeout;
        }

        fn streamImpl(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const dest = limit.slice(try io_w.writableSliceGreedy(1));
            var data: [1][]u8 = .{dest};
            const n = try readVecImpl(io_r, &data);
            io_w.advance(n);
            return n;
        }

        fn readVecImpl(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
            const r: *Reader = @alignCast(@fieldParentPtr("interface", io_r));
            var storage: [1 + max_vecs]os.iovec = undefined;
            const dest_n, const data_size = if (builtin.os.tag == .windows)
                try io_r.writableVectorWsa(&storage, data)
            else
                try io_r.writableVectorPosix(&storage, data);
            if (dest_n == 0) return 0;

            const n = readBuf(r.handle, .{ .iovecs = storage[0..dest_n] }, r.timeout) catch |err| {
                r.err = err;
                return error.ReadFailed;
            };

            if (n == 0) {
                return error.EndOfStream;
            }
            if (n > data_size) {
                io_r.end += n - data_size;
                return data_size;
            }
            return n;
        }
    };

    pub const Writer = struct {
        handle: Handle,
        interface: std.Io.Writer,
        timeout: Timeout = .none,
        err: ?(ev.NetSend.Error || common.Timeoutable) = null,

        pub fn init(handle: Handle, buffer: []u8) Writer {
            return .{
                .handle = handle,
                .interface = .{
                    .vtable = &.{
                        .drain = drainImpl,
                        .sendFile = sendFileImpl,
                    },
                    .buffer = buffer,
                },
            };
        }

        pub fn fromStd(stream: std.Io.net.Stream, io: std.Io, buffer: []u8) Writer {
            std.debug.assert(Runtime.fromIo(io) != null); // adopting the handle needs a zio-backed std.Io
            return init(stdIoHandleToZio(stream.socket.handle), buffer);
        }

        /// Sets the timeout of each write, including those of `sendFile`.
        /// On Windows, `sendFile` with a timeout reads the file and sends it
        /// through the buffer instead of using TransmitFile, which can't be
        /// interrupted without resetting the connection.
        pub fn setTimeout(self: *Writer, timeout: Timeout) void {
            self.timeout = timeout;
        }

        fn drainImpl(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const w: *Writer = @alignCast(@fieldParentPtr("interface", io_w));
            const buffered = io_w.buffered();
            const n = writeSplatHeader(w.handle, buffered, data, splat, w.timeout) catch |err| {
                w.err = err;
                return error.WriteFailed;
            };
            return io_w.consume(n);
        }

        /// `std.Io.Writer` vtable `sendFile`: zero(ish)-copy file-to-socket
        /// transfer via `ev.NetSendFile`. The writer's own buffered bytes act as
        /// the header and must precede the file body; `limit` caps only the
        /// file-origin bytes (header excluded), per the std contract.
        fn sendFileImpl(io_w: *std.Io.Writer, file_reader: *std.Io.File.Reader, limit: std.Io.Limit) std.Io.Writer.FileError!usize {
            const w: *Writer = @alignCast(@fieldParentPtr("interface", io_w));

            // Aborting a TransmitFile resets the connection, so a timeout
            // that cuts one would end the transfer even if it was making
            // progress. With a timeout, std's fallback reads the file and
            // sends it through `drain` instead, one buffer per timed write.
            if (builtin.os.tag == .windows and w.timeout != .none) return error.Unimplemented;

            const header = io_w.buffered();
            const reader_buffered = limit.slice(file_reader.interface.buffered());

            // First flush the writer's buffered bytes and/or the reader's
            // already-buffered bytes before touching the file. Returns partial
            // progress; std's sendFileAll loops back for the file body.
            if (header.len != 0 or reader_buffered.len != 0) {
                var iovs: [2]os.iovec_const = undefined;
                const parts = [_][]const u8{ header, reader_buffered };
                var op = ev.NetSend.init(w.handle, ev.WriteBuf.fromSlices(&parts, &iovs), .{});
                timedWaitForIo(&op.c, w.timeout) catch |err| {
                    w.err = err;
                    return error.WriteFailed;
                };
                const n = op.getResult() catch |err| {
                    w.err = err;
                    return error.WriteFailed;
                };
                file_reader.interface.toss(n -| header.len);
                return io_w.consume(n);
            }

            // Lend both the writer's and the reader's buffers to the fallback
            // loop; both are free here (any buffered bytes were flushed above).
            // The ev layer decides how to use them (double-buffer / split /
            // serial).
            const bufs: [2][]u8 = .{ io_w.buffer, file_reader.interface.buffer };

            // Stream the file body directly from the current read position.
            const want = @backingInt(limit);
            if (want == 0) return 0;

            var op = ev.NetSendFile.init(
                w.handle,
                stdIoFileHandleToZio(file_reader.file.handle),
                file_reader.pos,
                want,
                bufs,
            );
            timedWaitForIo(&op.c, w.timeout) catch |err| {
                w.err = err;
                return error.WriteFailed;
            };
            const sent = op.getResult() catch |err| switch (err) {
                error.Canceled => {
                    w.err = error.Canceled;
                    return error.WriteFailed;
                },
                // Defer to std's read/drain fallback.
                error.Unimplemented => return error.Unimplemented,
                // Errors unique to the file-read side; surface as ReadFailed.
                error.InputOutput, error.IsDir, error.NotOpenForReading, error.Unseekable => return error.ReadFailed,
                // Remaining errors are all part of the send-side set.
                else => |e| {
                    w.err = @errorCast(e);
                    return error.WriteFailed;
                },
            };
            if (sent == 0) return error.EndOfStream;
            file_reader.pos += sent;
            return io_w.consume(sent); // header is empty here, so this returns `sent`
        }
    };

    /// Creates a buffered reader for the given stream.
    pub fn reader(stream: Stream, buffer: []u8) Reader {
        return .init(stream.socket.handle, buffer);
    }

    /// Creates a buffered writer for the given stream.
    pub fn writer(stream: Stream, buffer: []u8) Writer {
        return .init(stream.socket.handle, buffer);
    }
};

pub fn tcpConnectToHost(
    name: []const u8,
    port: u16,
    options: IpAddress.ConnectOptions,
) !Stream {
    const host = try HostName.init(name);
    return host.connect(port, options);
}

pub fn tcpConnectToAddress(addr: IpAddress, options: IpAddress.ConnectOptions) !Stream {
    return addr.connect(options);
}

test {
    std.testing.refAllDecls(@This());
}

test "IpAddress: getFamily" {
    const ipv4 = try IpAddress.parseIp4("127.0.0.1", 80);
    try std.testing.expectEqual(IpAddress.Family.ipv4, ipv4.getFamily());

    const ipv6 = try IpAddress.parseIp6("::1", 80);
    try std.testing.expectEqual(IpAddress.Family.ipv6, ipv6.getFamily());
}

test "IpAddress: parseIp accepts only valid addresses" {
    const valid = [_]struct { []const u8, [16]u8 }{
        .{ "::", @splat(0) },
        .{ "1::", .{ 0, 1 } ++ @as([14]u8, @splat(0)) },
        .{ "1:2:3:4:5:6:7::", .{ 0, 1, 0, 2, 0, 3, 0, 4, 0, 5, 0, 6, 0, 7, 0, 0 } },
        .{ "::ffff:1.2.3.4", .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 1, 2, 3, 4 } },
        .{ "64:ff9b::1.2.3.4", .{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4 } },
        .{ "ABCD::ef", .{ 0xab, 0xcd } ++ @as([12]u8, @splat(0)) ++ .{ 0, 0xef } },
    };
    for (valid) |case| {
        const addr = try IpAddress.parseIp(case[0], 0);
        try std.testing.expectEqual(case[1], addr.in6.addr);
    }

    const invalid = [_][]const u8{
        "01.2.3.4",          "1.2.3.+4",              "1.2.3.04", "256.1.1.1",
        "::1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8::",     ":1::2",    "1::2:",
        "00001::",           "1:2::3:4::5",           ":::",      "1::2.3.4.5:6",
        "::ffff:01.2.3.4",   "1:2:3:4:5:6:7:1.2.3.4",
    };
    for (invalid) |text| {
        try std.testing.expectError(error.InvalidIpAddress, IpAddress.parseIp(text, 0));
    }
}

test "IpAddress: parseIpAndPort rejects text around the address and loose ports" {
    for ([_][]const u8{ "x[::1]y:80", "[::1]]:80", "[::1]x:80", "[::1]:8_0", "1.2.3.4:+80", "[::1]:", "[::1]" }) |text| {
        try std.testing.expect(std.meta.isError(IpAddress.parseIpAndPort(text)));
    }
}

test "IpAddress: parseIpAndPort reads what format writes" {
    for ([_][]const u8{ "1.2.3.4", "::ffff:1.2.3.4", "fe80::1", "::" }) |text| {
        const addr = try IpAddress.parseIp(text, 8080);
        var buf: [64]u8 = undefined;
        const printed = try std.fmt.bufPrint(&buf, "{f}", .{addr});
        const parsed = try IpAddress.parseIpAndPort(printed);
        try std.testing.expectEqual(addr.getFamily(), parsed.getFamily());
        try std.testing.expectEqual(addr.getPort(), parsed.getPort());
        switch (addr.getFamily()) {
            .ipv4 => try std.testing.expectEqual(addr.in.addr, parsed.in.addr),
            .ipv6 => try std.testing.expectEqual(addr.in6.addr, parsed.in6.addr),
        }
    }
}

test "tcpConnectToAddress: basic" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const ServerTask = struct {
        fn run(server_port: *Channel(u16)) !void {
            const addr = try IpAddress.parseIp4("127.0.0.1", 0);
            const server = try addr.listen(.{});
            defer server.close();

            try server_port.send(server.socket.address.ip.getPort());

            var stream = try server.accept(.{});
            defer stream.close();

            var read_buffer: [256]u8 = undefined;
            var reader = stream.reader(&read_buffer);

            const msg = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expectEqualStrings("hello", msg);
        }
    };

    const ClientTask = struct {
        fn run(server_port: *Channel(u16)) !void {
            const port = try server_port.receive();
            const addr = try IpAddress.parseIp4("127.0.0.1", port);

            var stream = try tcpConnectToAddress(addr, .{});
            defer stream.close();

            var write_buffer: [256]u8 = undefined;
            var writer = stream.writer(&write_buffer);

            try writer.interface.writeAll("hello\n");
            try writer.interface.flush();

            stream.shutdown(.both) catch {};
        }
    };

    var server_port_buf: [1]u16 = undefined;
    var server_port_ch = Channel(u16).init(&server_port_buf);

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(ServerTask.run, .{&server_port_ch});
    try group.spawn(ClientTask.run, .{&server_port_ch});

    try group.wait();
}

test "tcpConnectToHost: basic" {
    if (builtin.os.tag == .macos or builtin.os.tag == .netbsd) return error.SkipZigTest;

    const ServerTask = struct {
        fn run(server_port: *Channel(u16)) !void {
            const addr = try IpAddress.parseIp4("127.0.0.1", 0);
            const server = try addr.listen(.{});
            defer server.close();

            std.log.info("Server listening on port {}\n", .{server.socket.address.ip.getPort()});

            try server_port.send(server.socket.address.ip.getPort());

            var stream = try server.accept(.{});
            defer stream.close();

            var read_buffer: [256]u8 = undefined;
            var reader = stream.reader(&read_buffer);

            const msg = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expectEqualStrings("hello", msg);
        }
    };

    const ClientTask = struct {
        fn run(server_port: *Channel(u16)) !void {
            const port = try server_port.receive();
            std.log.info("Client connecting to port {}\n", .{port});

            var stream = try tcpConnectToHost("localhost", port, .{});
            defer stream.close();

            var write_buffer: [256]u8 = undefined;
            var writer = stream.writer(&write_buffer);

            try writer.interface.writeAll("hello\n");
            try writer.interface.flush();

            try stream.shutdown(.both);
        }
    };

    const runtime = try Runtime.init(std.testing.allocator, .{ .thread_pool = .{} });
    defer runtime.deinit();

    var server_port_buf: [1]u16 = undefined;
    var server_port_ch = Channel(u16).init(&server_port_buf);

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(ServerTask.run, .{&server_port_ch});
    try group.spawn(ClientTask.run, .{&server_port_ch});

    try group.wait();
}

test "Stream.Writer.sendFile transfers a file over a socket" {
    const Io = std.Io;
    const path = "test-native-sendfile";
    const total = 40_000;

    const runtime = try Runtime.init(std.testing.allocator, .{ .thread_pool = .{} });
    defer runtime.deinit();
    const io = runtime.io();

    const ServerTask = struct {
        fn run(server_port: *Channel(u16)) !void {
            const addr = try IpAddress.parseIp4("127.0.0.1", 0);
            const server = try addr.listen(.{});
            defer server.close();

            try server_port.send(server.socket.address.ip.getPort());

            var stream = try server.accept(.{});
            defer stream.close();

            var received: usize = 0;
            var buf: [4096]u8 = undefined;
            while (received < total) {
                const n = stream.read(&buf, .none) catch break;
                if (n == 0) break;
                for (buf[0..n], received..) |b, i| {
                    try std.testing.expectEqual(@as(u8, @intCast(i % 251)), b);
                }
                received += n;
            }
            try std.testing.expectEqual(@as(usize, total), received);
        }
    };

    const ClientTask = struct {
        fn run(client_io: Io, server_port: *Channel(u16)) !void {
            // Create the source file with a known pattern.
            {
                var f = try Io.Dir.cwd().createFile(client_io, path, .{ .truncate = true });
                defer f.close(client_io);
                var fw_buf: [4096]u8 = undefined;
                var fw = f.writer(client_io, &fw_buf);
                var i: usize = 0;
                while (i < total) : (i += 1) {
                    try fw.interface.writeByte(@intCast(i % 251));
                }
                try fw.interface.flush();
            }
            defer Io.Dir.cwd().deleteFile(client_io, path) catch {};

            var f = try Io.Dir.cwd().openFile(client_io, path, .{});
            defer f.close(client_io);
            var fr_buf: [4096]u8 = undefined;
            var fr = f.reader(client_io, &fr_buf);

            const port = try server_port.receive();
            const addr = try IpAddress.parseIp4("127.0.0.1", port);
            var stream = try tcpConnectToAddress(addr, .{});
            defer stream.close();

            var write_buffer: [4096]u8 = undefined;
            var writer = stream.writer(&write_buffer);

            const sent = try writer.interface.sendFileAll(&fr, .unlimited);
            try std.testing.expectEqual(@as(usize, total), sent);
            try writer.interface.flush();

            stream.shutdown(.both) catch {};
        }
    };

    var server_port_buf: [1]u16 = undefined;
    var server_port_ch = Channel(u16).init(&server_port_buf);

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(ServerTask.run, .{&server_port_ch});
    try group.spawn(ClientTask.run, .{ io, &server_port_ch });

    try group.wait();
}

test "Stream.Writer.sendFile honors a byte limit" {
    const Io = std.Io;
    const path = "test-native-sendfile-limit";
    const total = 40_000;
    const limit = 10_000;

    const runtime = try Runtime.init(std.testing.allocator, .{ .thread_pool = .{} });
    defer runtime.deinit();
    const io = runtime.io();

    const ServerTask = struct {
        fn run(server_port: *Channel(u16)) !void {
            const addr = try IpAddress.parseIp4("127.0.0.1", 0);
            const server = try addr.listen(.{});
            defer server.close();

            try server_port.send(server.socket.address.ip.getPort());

            var stream = try server.accept(.{});
            defer stream.close();

            // Read until the sender closes; it must deliver exactly `limit`
            // bytes of the file pattern and nothing more.
            var received: usize = 0;
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = stream.read(&buf, .none) catch break;
                if (n == 0) break;
                for (buf[0..n], received..) |b, i| {
                    try std.testing.expectEqual(@as(u8, @intCast(i % 251)), b);
                }
                received += n;
            }
            try std.testing.expectEqual(@as(usize, limit), received);
        }
    };

    const ClientTask = struct {
        fn run(client_io: Io, server_port: *Channel(u16)) !void {
            // Create a source file larger than the limit.
            {
                var f = try Io.Dir.cwd().createFile(client_io, path, .{ .truncate = true });
                defer f.close(client_io);
                var fw_buf: [4096]u8 = undefined;
                var fw = f.writer(client_io, &fw_buf);
                var i: usize = 0;
                while (i < total) : (i += 1) {
                    try fw.interface.writeByte(@intCast(i % 251));
                }
                try fw.interface.flush();
            }
            defer Io.Dir.cwd().deleteFile(client_io, path) catch {};

            var f = try Io.Dir.cwd().openFile(client_io, path, .{});
            defer f.close(client_io);
            var fr_buf: [4096]u8 = undefined;
            var fr = f.reader(client_io, &fr_buf);

            const port = try server_port.receive();
            const addr = try IpAddress.parseIp4("127.0.0.1", port);
            var stream = try tcpConnectToAddress(addr, .{});
            defer stream.close();

            var write_buffer: [4096]u8 = undefined;
            var writer = stream.writer(&write_buffer);

            // Only `limit` file bytes are sent, even though the file is larger.
            const sent = try writer.interface.sendFileAll(&fr, .limited(limit));
            try std.testing.expectEqual(@as(usize, limit), sent);
            try writer.interface.flush();

            stream.shutdown(.both) catch {};
        }
    };

    var server_port_buf: [1]u16 = undefined;
    var server_port_ch = Channel(u16).init(&server_port_buf);

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(ServerTask.run, .{&server_port_ch});
    try group.spawn(ClientTask.run, .{ io, &server_port_ch });

    try group.wait();
}

test "Stream.Writer.sendFile completes a transfer that stalls on a full socket buffer" {
    const Io = std.Io;
    const path = "test-native-sendfile-stall";
    // With both socket buffers shrunk below, this comfortably overruns the
    // in-flight window, so the sender must hit WouldBlock and wait for the
    // receiver at least once instead of completing inline.
    const total = 1024 * 1024;

    const runtime = try Runtime.init(std.testing.allocator, .{ .thread_pool = .{} });
    defer runtime.deinit();
    const io = runtime.io();

    const ServerTask = struct {
        fn run(server_port: *Channel(u16)) !void {
            const addr = try IpAddress.parseIp4("127.0.0.1", 0);
            const server = try addr.listen(.{});
            defer server.close();

            // Keep the receive window small (the accepted socket inherits it,
            // and it is set before the client connects) so the file doesn't
            // have to be huge to fill it.
            try server.socket.setReceiveBufferSize(16 * 1024);

            try server_port.send(server.socket.address.ip.getPort());

            var stream = try server.accept(.{});
            defer stream.close();

            var received: usize = 0;
            var next_stall: usize = 0;
            var buf: [4096]u8 = undefined;
            while (received < total) {
                // Stall periodically (including before the first read) so the
                // sender repeatedly fills the socket buffers, parks on the
                // write edge, and resumes, rather than going through a single
                // park/resume cycle.
                if (received >= next_stall) {
                    try runtime_mod.sleep(.fromMilliseconds(50));
                    next_stall += 128 * 1024;
                }
                const n = stream.read(&buf, .none) catch break;
                if (n == 0) break;
                for (buf[0..n], received..) |b, i| {
                    try std.testing.expectEqual(@as(u8, @intCast(i % 251)), b);
                }
                received += n;
            }
            try std.testing.expectEqual(total, received);
        }
    };

    const ClientTask = struct {
        fn run(client_io: Io, server_port: *Channel(u16)) !void {
            // Create the source file with a known pattern.
            {
                var f = try Io.Dir.cwd().createFile(client_io, path, .{ .truncate = true });
                defer f.close(client_io);
                var fw_buf: [4096]u8 = undefined;
                var fw = f.writer(client_io, &fw_buf);
                var i: usize = 0;
                while (i < total) : (i += 1) {
                    try fw.interface.writeByte(@intCast(i % 251));
                }
                try fw.interface.flush();
            }
            defer Io.Dir.cwd().deleteFile(client_io, path) catch {};

            var f = try Io.Dir.cwd().openFile(client_io, path, .{});
            defer f.close(client_io);
            var fr_buf: [4096]u8 = undefined;
            var fr = f.reader(client_io, &fr_buf);

            const port = try server_port.receive();
            const addr = try IpAddress.parseIp4("127.0.0.1", port);
            var stream = try tcpConnectToAddress(addr, .{});
            defer stream.close();
            try stream.socket.setSendBufferSize(16 * 1024);

            var write_buffer: [4096]u8 = undefined;
            var writer = stream.writer(&write_buffer);

            const sent = try writer.interface.sendFileAll(&fr, .unlimited);
            try std.testing.expectEqual(total, sent);
            try writer.interface.flush();

            stream.shutdown(.both) catch {};
        }
    };

    var server_port_buf: [1]u16 = undefined;
    var server_port_ch = Channel(u16).init(&server_port_buf);

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(ServerTask.run, .{&server_port_ch});
    try group.spawn(ClientTask.run, .{ io, &server_port_ch });

    try group.wait();
}

test "Stream.Writer.sendFile cancellation unblocks a stalled transfer" {
    const Io = std.Io;
    const path = "test-native-sendfile-cancel";

    const runtime = try Runtime.init(std.testing.allocator, .{ .thread_pool = .{} });
    defer runtime.deinit();
    const io = runtime.io();

    // A file much larger than the socket buffers, which both ends pin small, so
    // the send stalls once they fill and the peer never reads.
    const total = 4 * 1024 * 1024;
    {
        var f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        var fw_buf: [4096]u8 = undefined;
        var fw = f.writer(io, &fw_buf);
        const zeros: [4096]u8 = @splat(0);
        var written: usize = 0;
        while (written < total) : (written += zeros.len) {
            try fw.interface.writeAll(&zeros);
        }
        try fw.interface.flush();
    }
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    const Outcome = struct {
        completed: bool = false,
        send_err: ?anyerror = null, // error returned by sendFileAll (null = succeeded)
        writer_err: ?anyerror = null, // diagnostic stashed on the writer
    };

    // Accepts a connection and then sits idle without reading, so the sender's
    // socket buffers fill and the transfer stalls. Held open until canceled.
    const ServerTask = struct {
        fn run(server_port: *Channel(u16)) void {
            const addr = IpAddress.parseIp4("127.0.0.1", 0) catch return;
            const server = addr.listen(.{}) catch return;
            defer server.close();
            // Autotuning can grow a loopback receive buffer past the size of the
            // file, so it is pinned small. The accepted socket inherits it.
            server.socket.setReceiveBufferSize(64 * 1024) catch return;
            server_port.send(server.socket.address.ip.getPort()) catch return;
            var stream = server.accept(.{}) catch return;
            defer stream.close();
            runtime_mod.sleep(.fromMilliseconds(60_000)) catch {}; // until canceled
        }
    };

    const Sender = struct {
        fn run(client_io: Io, server_port: *Channel(u16), out: *Outcome) void {
            defer out.completed = true;
            const port = server_port.receive() catch |e| {
                out.send_err = e;
                return;
            };
            var f = Io.Dir.cwd().openFile(client_io, path, .{}) catch |e| {
                out.send_err = e;
                return;
            };
            defer f.close(client_io);
            var fr_buf: [4096]u8 = undefined;
            var fr = f.reader(client_io, &fr_buf);

            const addr = IpAddress.parseIp4("127.0.0.1", port) catch |e| {
                out.send_err = e;
                return;
            };
            var stream = tcpConnectToAddress(addr, .{}) catch |e| {
                out.send_err = e;
                return;
            };
            defer stream.close();
            stream.socket.setSendBufferSize(64 * 1024) catch |e| {
                out.send_err = e;
                return;
            };

            var wbuf: [4096]u8 = undefined;
            var writer = stream.writer(&wbuf);
            // Stalls once the socket buffers are full; cancellation makes it return.
            if (writer.interface.sendFileAll(&fr, .unlimited)) |_| {} else |err| {
                out.send_err = err;
                out.writer_err = writer.err;
            }
        }
    };

    // The test body runs as the runtime's main task, so we can spawn/sleep/cancel
    // directly. Spawn the server and sender independently so we can cancel *only*
    // the sender: the server's connection stays open, making the sender's own
    // cancellation the unambiguous reason the stalled send returns (if the server
    // were canceled too, its socket close could reset the send first and surface
    // a connection error instead of Canceled). sender.cancel() blocks until the
    // sender finishes, which only happens if cancellation unblocks the send (a
    // hang here means it did not).
    var server_port_buf: [1]u16 = undefined;
    var server_port_ch = Channel(u16).init(&server_port_buf);

    var outcome: Outcome = .{};
    var server = try runtime.spawn(ServerTask.run, .{&server_port_ch});
    defer server.cancel();
    var sender = try runtime.spawn(Sender.run, .{ io, &server_port_ch, &outcome });
    defer sender.cancel();
    // Let the sender connect and fill the socket buffers, then block in the send.
    try runtime_mod.sleep(.fromMilliseconds(100));
    sender.cancel();

    // The stalled send was interrupted, and the cancellation propagated out
    // through the std.Io.Writer sendFile path as WriteFailed + writer.err.
    try std.testing.expect(outcome.completed);
    try std.testing.expectEqual(error.WriteFailed, outcome.send_err.?);
    try std.testing.expectEqual(error.Canceled, outcome.writer_err.?);
}

test "Stream.Writer.sendFile times out a stalled transfer" {
    const Io = std.Io;
    const path = "test-native-sendfile-timeout";

    const runtime = try Runtime.init(std.testing.allocator, .{ .thread_pool = .{} });
    defer runtime.deinit();
    const io = runtime.io();

    // Much larger than the socket buffers, which both ends pin small, so the
    // send stalls once they fill and the peer never reads.
    const total = 4 * 1024 * 1024;
    {
        var f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        var fw_buf: [4096]u8 = undefined;
        var fw = f.writer(io, &fw_buf);
        const zeros: [4096]u8 = @splat(0);
        var written: usize = 0;
        while (written < total) : (written += zeros.len) {
            try fw.interface.writeAll(&zeros);
        }
        try fw.interface.flush();
    }
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();
    try server.socket.setReceiveBufferSize(64 * 1024);

    var client = try tcpConnectToAddress(server.socket.address.ip, .{});
    defer client.close();
    try client.socket.setSendBufferSize(64 * 1024);

    var peer = try server.accept(.{});
    defer peer.close();

    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var fr_buf: [4096]u8 = undefined;
    var fr = f.reader(io, &fr_buf);

    var wbuf: [4096]u8 = undefined;
    var writer = client.writer(&wbuf);
    writer.setTimeout(.{ .duration = .fromMilliseconds(100) });

    try std.testing.expectError(error.WriteFailed, writer.interface.sendFileAll(&fr, .unlimited));
    try std.testing.expectEqual(error.Timeout, writer.err.?);
}

test "Stream.Writer.sendFile with a timeout completes a transfer that outlasts it" {
    // On macOS CI the transfer sometimes makes no progress for a whole
    // timeout, even though the reader keeps reading.
    if (builtin.os.tag == .macos) return error.SkipZigTest;

    const Io = std.Io;
    const path = "test-native-sendfile-slow-reader";

    const runtime = try Runtime.init(std.testing.allocator, .{ .thread_pool = .{} });
    defer runtime.deinit();
    const io = runtime.io();

    const total = 2 * 1024 * 1024;
    {
        var f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        var fw_buf: [4096]u8 = undefined;
        var fw = f.writer(io, &fw_buf);
        const zeros: [4096]u8 = @splat(0);
        var written: usize = 0;
        while (written < total) : (written += zeros.len) {
            try fw.interface.writeAll(&zeros);
        }
        try fw.interface.flush();
    }
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    // Reads in small pieces with a pause after each, so the transfer takes
    // several times the timeout but never stalls for a whole one.
    const SlowReader = struct {
        fn run(stream: Stream, received: *usize) !void {
            var buf: [16 * 1024]u8 = undefined;
            while (true) {
                const n = try stream.read(&buf, .none);
                if (n == 0) break;
                received.* += n;
                try runtime_mod.sleep(.fromMilliseconds(5));
            }
        }
    };

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();
    try server.socket.setReceiveBufferSize(64 * 1024);

    var client = try tcpConnectToAddress(server.socket.address.ip, .{});
    defer client.close();
    try client.socket.setSendBufferSize(64 * 1024);

    var peer = try server.accept(.{});
    defer peer.close();

    var received: usize = 0;
    var reader = try runtime.spawn(SlowReader.run, .{ peer, &received });
    defer reader.cancel();

    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var fr_buf: [4096]u8 = undefined;
    var fr = f.reader(io, &fr_buf);

    var wbuf: [4096]u8 = undefined;
    var writer = client.writer(&wbuf);
    writer.setTimeout(.{ .duration = .fromMilliseconds(100) });

    const start = Timestamp.now(.awake);
    try std.testing.expectEqual(total, try writer.interface.sendFileAll(&fr, .unlimited));
    try writer.interface.flush();
    try client.shutdown(.send);
    try reader.join();
    try std.testing.expectEqual(total, received);
    // The transfer did outlast the timeout.
    try std.testing.expect(start.untilNow(.awake).toMilliseconds() > 100);
}

test "Stream.Writer.sendFile reports the bytes sent before a cancellation" {
    const Io = std.Io;
    const path = "test-native-sendfile-cancel-progress";

    const runtime = try Runtime.init(std.testing.allocator, .{ .thread_pool = .{} });
    defer runtime.deinit();
    const io = runtime.io();

    // Much larger than the socket buffers, which both ends pin small, so the
    // send stalls partway once they fill and the peer never reads.
    const total = 4 * 1024 * 1024;
    {
        var f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        var fw_buf: [4096]u8 = undefined;
        var fw = f.writer(io, &fw_buf);
        const zeros: [4096]u8 = @splat(0);
        var written: usize = 0;
        while (written < total) : (written += zeros.len) {
            try fw.interface.writeAll(&zeros);
        }
        try fw.interface.flush();
    }
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    const Outcome = struct {
        completed: bool = false,
        send_result: anyerror!usize = error.Unexpected,
        pos: u64 = 0,
        // What the next cancellation point reports after the send returned.
        after: ?anyerror = null,
    };

    // Reads the first chunk and reports its size, so the sender is known to
    // be partway through. Then stops reading, so the send stalls, until told
    // to drain the rest, and reports the total it received. A failure is
    // reported in place of either, so the test fails instead of waiting.
    const ServerTask = struct {
        fn run(server_port: *Channel(u16), events: *Channel(anyerror!usize), drain: *Channel(void)) void {
            serve(server_port, events, drain) catch |err| {
                events.send(err) catch return;
            };
        }

        fn serve(server_port: *Channel(u16), events: *Channel(anyerror!usize), drain: *Channel(void)) !void {
            const addr = try IpAddress.parseIp4("127.0.0.1", 0);
            const server = try addr.listen(.{});
            defer server.close();
            try server.socket.setReceiveBufferSize(64 * 1024);
            try server_port.send(server.socket.address.ip.getPort());
            var stream = try server.accept(.{});
            defer stream.close();

            var buf: [4096]u8 = undefined;
            var total_received = try stream.read(&buf, .none);
            try events.send(total_received);

            try drain.receive();
            while (true) {
                const n = try stream.read(&buf, .none);
                if (n == 0) break;
                total_received += n;
            }
            try events.send(total_received);
        }
    };

    const Sender = struct {
        fn run(client_io: Io, server_port: *Channel(u16), out: *Outcome) !void {
            defer out.completed = true;
            const port = try server_port.receive();
            var f = try Io.Dir.cwd().openFile(client_io, path, .{});
            defer f.close(client_io);
            var fr_buf: [4096]u8 = undefined;
            var fr = f.reader(client_io, &fr_buf);

            const addr = try IpAddress.parseIp4("127.0.0.1", port);
            var stream = try tcpConnectToAddress(addr, .{});
            defer stream.close();
            try stream.socket.setSendBufferSize(64 * 1024);

            var wbuf: [4096]u8 = undefined;
            var writer = stream.writer(&wbuf);
            // A single call, so its result is the op's own result.
            out.send_result = writer.interface.sendFile(&fr, .unlimited);
            out.pos = fr.pos;
            runtime_mod.sleep(.fromMilliseconds(60_000)) catch |err| {
                out.after = err;
            };
        }
    };

    var server_port_buf: [1]u16 = undefined;
    var server_port_ch = Channel(u16).init(&server_port_buf);
    var events_buf: [2]anyerror!usize = undefined;
    var events_ch = Channel(anyerror!usize).init(&events_buf);
    var drain_buf: [1]void = undefined;
    var drain_ch = Channel(void).init(&drain_buf);

    var outcome: Outcome = .{};
    var server = try runtime.spawn(ServerTask.run, .{ &server_port_ch, &events_ch, &drain_ch });
    defer server.cancel();
    var sender = try runtime.spawn(Sender.run, .{ io, &server_port_ch, &outcome });
    defer sender.cancel();

    // Once the first bytes arrived, give the sender time to fill the socket
    // buffers and block in the send, then cancel it.
    _ = try (try events_ch.receive());
    try runtime_mod.sleep(.fromMilliseconds(50));
    sender.cancel();

    // The bytes that went out are reported and the reader is advanced past
    // them; the cancellation shows up at the next cancellation point instead.
    try std.testing.expect(outcome.completed);
    const sent = try outcome.send_result;
    try std.testing.expect(sent < total);
    try std.testing.expectEqual(sent, outcome.pos);
    try std.testing.expectEqual(error.Canceled, outcome.after.?);

    // The sender closed its end, so the server reads exactly what was sent.
    // Windows resets the connection when a TransmitFile is aborted, so the
    // peer can't read the rest there.
    if (builtin.os.tag == .windows) return;
    try drain_ch.send({});
    try std.testing.expectEqual(sent, try (try events_ch.receive()));
}

test "IpAddress: initIp4" {
    const addr = IpAddress.initIp4(@splat(0), 8080);
    try std.testing.expectEqual(os.net.AF.INET, addr.any.family);
}

test "IpAddress: initIp6" {
    const addr = IpAddress.initIp6(@splat(0), 8080, 0, 0);
    try std.testing.expectEqual(os.net.AF.INET6, addr.any.family);
}

test "IpAddress: setPort/v4" {
    var addr = IpAddress.initIp4(@splat(0), 0);
    addr.setPort(8080);
    try std.testing.expectEqual(8080, addr.getPort());
}

test "IpAddress: setPort/v6" {
    var addr = IpAddress.initIp6(@splat(0), 0, 0, 0);
    addr.setPort(8080);
    try std.testing.expectEqual(8080, addr.getPort());
}

test "IpAddress: parseIp4" {
    const addr = try IpAddress.parseIp4("127.0.0.1", 8080);
    try std.testing.expectEqual(os.net.AF.INET, addr.any.family);
    try std.testing.expectEqual(8080, addr.getPort());

    var buf: [32]u8 = undefined;
    const formatted = try std.fmt.bufPrint(&buf, "{f}", .{addr});
    try std.testing.expectEqualStrings("127.0.0.1:8080", formatted);
}

test "IpAddress: parseIp6" {
    const addr = try IpAddress.parseIp6("::1", 8080);
    try std.testing.expectEqual(os.net.AF.INET6, addr.any.family);
    try std.testing.expectEqual(8080, addr.getPort());

    var buf: [64]u8 = undefined;
    const formatted = try std.fmt.bufPrint(&buf, "{f}", .{addr});
    try std.testing.expectEqualStrings("[::1]:8080", formatted);
}

test "IpAddress: parseIp" {
    const addr1 = try IpAddress.parseIp("127.0.0.1", 8080);
    try std.testing.expectEqual(os.net.AF.INET, addr1.any.family);
    try std.testing.expectEqual(8080, addr1.getPort());

    const addr2 = try IpAddress.parseIp("::1", 8080);
    try std.testing.expectEqual(os.net.AF.INET6, addr2.any.family);
    try std.testing.expectEqual(8080, addr2.getPort());
}

test "IpAddress: parseIpAndPort" {
    const addr1 = try IpAddress.parseIpAndPort("127.0.0.1:8080");
    try std.testing.expectEqual(os.net.AF.INET, addr1.any.family);
    try std.testing.expectEqual(8080, addr1.getPort());

    var buf1: [32]u8 = undefined;
    const formatted1 = try std.fmt.bufPrint(&buf1, "{f}", .{addr1});
    try std.testing.expectEqualStrings("127.0.0.1:8080", formatted1);

    const addr2 = try IpAddress.parseIpAndPort("[::1]:8080");
    try std.testing.expectEqual(os.net.AF.INET6, addr2.any.family);
    try std.testing.expectEqual(8080, addr2.getPort());

    var buf2: [64]u8 = undefined;
    const formatted2 = try std.fmt.bufPrint(&buf2, "{f}", .{addr2});
    try std.testing.expectEqualStrings("[::1]:8080", formatted2);
}

test "Address: parseIp" {
    const addr1 = try Address.parseIp("127.0.0.1", 8080);
    try std.testing.expectEqual(os.net.AF.INET, addr1.any.family);
    try std.testing.expectEqual(8080, addr1.ip.getPort());

    const addr2 = try Address.parseIp("::1", 8080);
    try std.testing.expectEqual(os.net.AF.INET6, addr2.any.family);
    try std.testing.expectEqual(8080, addr2.ip.getPort());
}

test "Address: parseIpAndHost" {
    const addr1 = try Address.parseIpAndHost("127.0.0.1:8080");
    try std.testing.expectEqual(os.net.AF.INET, addr1.any.family);
    try std.testing.expectEqual(8080, addr1.ip.getPort());

    var buf1: [32]u8 = undefined;
    const formatted1 = try std.fmt.bufPrint(&buf1, "{f}", .{addr1});
    try std.testing.expectEqualStrings("127.0.0.1:8080", formatted1);

    const addr2 = try Address.parseIpAndHost("[::1]:8080");
    try std.testing.expectEqual(os.net.AF.INET6, addr2.any.family);
    try std.testing.expectEqual(8080, addr2.ip.getPort());

    var buf2: [64]u8 = undefined;
    const formatted2 = try std.fmt.bufPrint(&buf2, "{f}", .{addr2});
    try std.testing.expectEqualStrings("[::1]:8080", formatted2);
}

test "IpAddress: isPrivate IPv4" {
    // RFC 1918 private ranges
    try std.testing.expect((try IpAddress.parseIp4("10.0.0.0", 0)).isPrivate());
    try std.testing.expect((try IpAddress.parseIp4("10.0.0.1", 0)).isPrivate());
    try std.testing.expect((try IpAddress.parseIp4("10.255.255.255", 0)).isPrivate());

    try std.testing.expect((try IpAddress.parseIp4("172.16.0.0", 0)).isPrivate());
    try std.testing.expect((try IpAddress.parseIp4("172.16.0.1", 0)).isPrivate());
    try std.testing.expect((try IpAddress.parseIp4("172.31.255.255", 0)).isPrivate());

    try std.testing.expect((try IpAddress.parseIp4("192.168.0.0", 0)).isPrivate());
    try std.testing.expect((try IpAddress.parseIp4("192.168.1.1", 0)).isPrivate());
    try std.testing.expect((try IpAddress.parseIp4("192.168.255.255", 0)).isPrivate());

    // Public addresses
    try std.testing.expect(!(try IpAddress.parseIp4("8.8.8.8", 0)).isPrivate());
    try std.testing.expect(!(try IpAddress.parseIp4("1.1.1.1", 0)).isPrivate());
    try std.testing.expect(!(try IpAddress.parseIp4("9.255.255.255", 0)).isPrivate());
    try std.testing.expect(!(try IpAddress.parseIp4("11.0.0.0", 0)).isPrivate());
    try std.testing.expect(!(try IpAddress.parseIp4("172.15.255.255", 0)).isPrivate());
    try std.testing.expect(!(try IpAddress.parseIp4("172.32.0.0", 0)).isPrivate());
    try std.testing.expect(!(try IpAddress.parseIp4("192.167.255.255", 0)).isPrivate());
    try std.testing.expect(!(try IpAddress.parseIp4("192.169.0.0", 0)).isPrivate());

    // Loopback is not private
    try std.testing.expect(!(try IpAddress.parseIp4("127.0.0.1", 0)).isPrivate());
}

test "IpAddress: isPrivate IPv6" {
    // RFC 4193 Unique Local Addresses (fc00::/7)
    try std.testing.expect((try IpAddress.parseIp6("fc00::", 0)).isPrivate());
    try std.testing.expect((try IpAddress.parseIp6("fc00::1", 0)).isPrivate());
    try std.testing.expect((try IpAddress.parseIp6("fd00::", 0)).isPrivate());
    try std.testing.expect((try IpAddress.parseIp6("fd00::1", 0)).isPrivate());
    try std.testing.expect((try IpAddress.parseIp6("fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", 0)).isPrivate());

    // Public addresses
    try std.testing.expect(!(try IpAddress.parseIp6("2001:db8::1", 0)).isPrivate());
    try std.testing.expect(!(try IpAddress.parseIp6("2606:4700:4700::1111", 0)).isPrivate());
    try std.testing.expect(!(try IpAddress.parseIp6("fe00::", 0)).isPrivate());

    // Loopback is not private
    try std.testing.expect(!(try IpAddress.parseIp6("::1", 0)).isPrivate());
}

test "IpAddress: isLoopback IPv4" {
    // Entire 127.0.0.0/8 range
    try std.testing.expect((try IpAddress.parseIp4("127.0.0.0", 0)).isLoopback());
    try std.testing.expect((try IpAddress.parseIp4("127.0.0.1", 0)).isLoopback());
    try std.testing.expect((try IpAddress.parseIp4("127.255.255.255", 0)).isLoopback());
    try std.testing.expect((try IpAddress.parseIp4("127.1.2.3", 0)).isLoopback());

    // Not loopback
    try std.testing.expect(!(try IpAddress.parseIp4("126.255.255.255", 0)).isLoopback());
    try std.testing.expect(!(try IpAddress.parseIp4("128.0.0.0", 0)).isLoopback());
    try std.testing.expect(!(try IpAddress.parseIp4("8.8.8.8", 0)).isLoopback());
}

test "IpAddress: isLoopback IPv6" {
    // Only ::1 is loopback for IPv6
    try std.testing.expect((try IpAddress.parseIp6("::1", 0)).isLoopback());

    // Not loopback
    try std.testing.expect(!(try IpAddress.parseIp6("::", 0)).isLoopback());
    try std.testing.expect(!(try IpAddress.parseIp6("::2", 0)).isLoopback());
    try std.testing.expect(!(try IpAddress.parseIp6("fe80::1", 0)).isLoopback());
    try std.testing.expect(!(try IpAddress.parseIp6("2001:db8::1", 0)).isLoopback());
}

test "IpAddress: isLinkLocalUnicast IPv4" {
    // 169.254.0.0/16 range
    try std.testing.expect((try IpAddress.parseIp4("169.254.0.0", 0)).isLinkLocalUnicast());
    try std.testing.expect((try IpAddress.parseIp4("169.254.0.1", 0)).isLinkLocalUnicast());
    try std.testing.expect((try IpAddress.parseIp4("169.254.255.255", 0)).isLinkLocalUnicast());
    try std.testing.expect((try IpAddress.parseIp4("169.254.123.45", 0)).isLinkLocalUnicast());

    // Not link-local
    try std.testing.expect(!(try IpAddress.parseIp4("169.253.255.255", 0)).isLinkLocalUnicast());
    try std.testing.expect(!(try IpAddress.parseIp4("169.255.0.0", 0)).isLinkLocalUnicast());
    try std.testing.expect(!(try IpAddress.parseIp4("8.8.8.8", 0)).isLinkLocalUnicast());
}

test "IpAddress: isLinkLocalUnicast IPv6" {
    // fe80::/10 range
    try std.testing.expect((try IpAddress.parseIp6("fe80::", 0)).isLinkLocalUnicast());
    try std.testing.expect((try IpAddress.parseIp6("fe80::1", 0)).isLinkLocalUnicast());
    try std.testing.expect((try IpAddress.parseIp6("fe80::1234:5678", 0)).isLinkLocalUnicast());
    try std.testing.expect((try IpAddress.parseIp6("febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff", 0)).isLinkLocalUnicast());

    // Not link-local
    try std.testing.expect(!(try IpAddress.parseIp6("fec0::", 0)).isLinkLocalUnicast());
    try std.testing.expect(!(try IpAddress.parseIp6("fe7f::", 0)).isLinkLocalUnicast());
    try std.testing.expect(!(try IpAddress.parseIp6("2001:db8::1", 0)).isLinkLocalUnicast());
    try std.testing.expect(!(try IpAddress.parseIp6("::1", 0)).isLinkLocalUnicast());
}

test "IpAddress: isUnspecified IPv4" {
    // 0.0.0.0
    try std.testing.expect((try IpAddress.parseIp4("0.0.0.0", 0)).isUnspecified());

    // Not unspecified
    try std.testing.expect(!(try IpAddress.parseIp4("0.0.0.1", 0)).isUnspecified());
    try std.testing.expect(!(try IpAddress.parseIp4("8.8.8.8", 0)).isUnspecified());
}

test "IpAddress: isUnspecified IPv6" {
    // ::
    try std.testing.expect((try IpAddress.parseIp6("::", 0)).isUnspecified());

    // Not unspecified
    try std.testing.expect(!(try IpAddress.parseIp6("::1", 0)).isUnspecified());
    try std.testing.expect(!(try IpAddress.parseIp6("::2", 0)).isUnspecified());
    try std.testing.expect(!(try IpAddress.parseIp6("2001:db8::1", 0)).isUnspecified());
}

test "IpAddress: isMulticast IPv4" {
    // 224.0.0.0/4 range (224.0.0.0 - 239.255.255.255)
    try std.testing.expect((try IpAddress.parseIp4("224.0.0.0", 0)).isMulticast());
    try std.testing.expect((try IpAddress.parseIp4("224.0.0.1", 0)).isMulticast());
    try std.testing.expect((try IpAddress.parseIp4("239.255.255.255", 0)).isMulticast());
    try std.testing.expect((try IpAddress.parseIp4("230.1.2.3", 0)).isMulticast());

    // Not multicast
    try std.testing.expect(!(try IpAddress.parseIp4("223.255.255.255", 0)).isMulticast());
    try std.testing.expect(!(try IpAddress.parseIp4("240.0.0.0", 0)).isMulticast());
    try std.testing.expect(!(try IpAddress.parseIp4("8.8.8.8", 0)).isMulticast());
}

test "IpAddress: isMulticast IPv6" {
    // ff00::/8 range
    try std.testing.expect((try IpAddress.parseIp6("ff00::", 0)).isMulticast());
    try std.testing.expect((try IpAddress.parseIp6("ff01::1", 0)).isMulticast());
    try std.testing.expect((try IpAddress.parseIp6("ff02::1", 0)).isMulticast());
    try std.testing.expect((try IpAddress.parseIp6("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", 0)).isMulticast());

    // Not multicast
    try std.testing.expect(!(try IpAddress.parseIp6("fe00::", 0)).isMulticast());
    try std.testing.expect(!(try IpAddress.parseIp6("2001:db8::1", 0)).isMulticast());
    try std.testing.expect(!(try IpAddress.parseIp6("::1", 0)).isMulticast());
}

test "IpAddress: isBroadcast IPv4" {
    // Broadcast
    try std.testing.expect((try IpAddress.parseIp4("255.255.255.255", 0)).isBroadcast());

    // Not broadcast
    try std.testing.expect(!(try IpAddress.parseIp4("255.255.255.254", 0)).isBroadcast());
    try std.testing.expect(!(try IpAddress.parseIp4("8.8.8.8", 0)).isBroadcast());
    try std.testing.expect(!(try IpAddress.parseIp4("0.0.0.0", 0)).isBroadcast());
}

test "IpAddress: isBroadcast IPv6" {
    // IPv6 has no broadcast concept
    try std.testing.expect(!(try IpAddress.parseIp6("::", 0)).isBroadcast());
    try std.testing.expect(!(try IpAddress.parseIp6("ff02::1", 0)).isBroadcast());
    try std.testing.expect(!(try IpAddress.parseIp6("2001:db8::1", 0)).isBroadcast());
}

test "IpAddress: isGlobalUnicast IPv4" {
    // Global unicast addresses (including private per RFC)
    try std.testing.expect((try IpAddress.parseIp4("8.8.8.8", 0)).isGlobalUnicast());
    try std.testing.expect((try IpAddress.parseIp4("1.1.1.1", 0)).isGlobalUnicast());
    try std.testing.expect((try IpAddress.parseIp4("93.184.216.34", 0)).isGlobalUnicast());
    try std.testing.expect((try IpAddress.parseIp4("10.0.0.1", 0)).isGlobalUnicast()); // private but still global unicast
    try std.testing.expect((try IpAddress.parseIp4("172.16.0.1", 0)).isGlobalUnicast()); // private but still global unicast
    try std.testing.expect((try IpAddress.parseIp4("192.168.1.1", 0)).isGlobalUnicast()); // private but still global unicast

    // Not global unicast
    try std.testing.expect(!(try IpAddress.parseIp4("127.0.0.1", 0)).isGlobalUnicast()); // loopback
    try std.testing.expect(!(try IpAddress.parseIp4("169.254.1.1", 0)).isGlobalUnicast()); // link-local
    try std.testing.expect(!(try IpAddress.parseIp4("224.0.0.1", 0)).isGlobalUnicast()); // multicast
    try std.testing.expect(!(try IpAddress.parseIp4("0.0.0.0", 0)).isGlobalUnicast()); // unspecified
    try std.testing.expect(!(try IpAddress.parseIp4("255.255.255.255", 0)).isGlobalUnicast()); // broadcast
}

test "IpAddress: isGlobalUnicast IPv6" {
    // Global unicast addresses (including private per RFC)
    try std.testing.expect((try IpAddress.parseIp6("2001:db8::1", 0)).isGlobalUnicast());
    try std.testing.expect((try IpAddress.parseIp6("2606:4700:4700::1111", 0)).isGlobalUnicast());
    try std.testing.expect((try IpAddress.parseIp6("fc00::1", 0)).isGlobalUnicast()); // private but still global unicast
    try std.testing.expect((try IpAddress.parseIp6("fd00::1", 0)).isGlobalUnicast()); // private but still global unicast

    // Not global unicast
    try std.testing.expect(!(try IpAddress.parseIp6("::1", 0)).isGlobalUnicast()); // loopback
    try std.testing.expect(!(try IpAddress.parseIp6("fe80::1", 0)).isGlobalUnicast()); // link-local
    try std.testing.expect(!(try IpAddress.parseIp6("ff02::1", 0)).isGlobalUnicast()); // multicast
    try std.testing.expect(!(try IpAddress.parseIp6("::", 0)).isGlobalUnicast()); // unspecified
}

test "UnixAddress: init" {
    if (!has_unix_sockets) return error.SkipZigTest;

    const path = "zio-test-socket.sock";
    defer os.fs.dirDeleteFile(os.fs.cwd(), path) catch {};

    const addr = try UnixAddress.init(path);
    try std.testing.expectEqual(os.net.AF.UNIX, addr.any.family);
}

test "getSockAddrLen: unix pathname includes NUL terminator" {
    if (!has_unix_sockets) return error.SkipZigTest;

    const path_off = @offsetOf(os.net.sockaddr.un, "path");
    const path = "/tmp/zio-test.sock";

    const addr = try UnixAddress.init(path);
    // Pathname sockets are NUL-terminated, so the length covers the string plus
    // the terminating NUL.
    const expected: os.net.socklen_t = @intCast(path_off + path.len + 1);
    try std.testing.expectEqual(expected, getSockAddrLen(&addr.any));
}

test "getSockAddrLen: unix abstract has no trailing padding" {
    if (!has_unix_sockets) return error.SkipZigTest;
    // The abstract namespace is a Linux-specific extension.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const path_off = @offsetOf(os.net.sockaddr.un, "path");
    // Abstract names start with a NUL byte and are matched verbatim. The length
    // must cover exactly the name (leading NUL + the bytes after it) with no
    // terminator and no trailing zero padding.
    const name = "\x00zio-test-abstract";

    const addr = try UnixAddress.init(name);
    const expected: os.net.socklen_t = @intCast(path_off + name.len);
    try std.testing.expectEqual(expected, getSockAddrLen(&addr.any));
}

test "UnixAddress: format" {
    if (!has_unix_sockets) return error.SkipZigTest;

    var buf: [64]u8 = undefined;

    // Pathname socket prints the path as-is.
    {
        const addr = try UnixAddress.init("/tmp/zio-test.sock");
        try std.testing.expectEqualStrings("/tmp/zio-test.sock", try std.fmt.bufPrint(&buf, "{f}", .{addr}));
    }

    // Abstract socket renders its leading NUL as '@' (Linux only).
    if (builtin.os.tag == .linux) {
        const addr = try UnixAddress.init("\x00zio-test-abstract");
        try std.testing.expectEqualStrings("@zio-test-abstract", try std.fmt.bufPrint(&buf, "{f}", .{addr}));
    }
}

pub fn checkListen(addr: anytype, options: anytype, write_buffer: []u8) !void {
    const Test = struct {
        pub fn serverFn(server: Server) !void {
            const client = try server.accept(.{});
            defer client.close();

            var buf: [32]u8 = undefined;
            var reader = client.reader(&buf);

            const line = try reader.interface.takeDelimiterExclusive('\n');
            try std.testing.expectEqualStrings("hello", line);

            client.shutdown(.both) catch {};
        }

        pub fn clientFn(server: Server, write_buffer_inner: []u8) !void {
            const client = try server.socket.address.connect(.{});
            defer client.close();

            var writer = client.writer(write_buffer_inner);

            try writer.interface.writeAll("hello\n");
            try writer.interface.flush();

            client.shutdown(.both) catch {};
        }
    };

    const runtime = try Runtime.init(std.testing.allocator, .{ .thread_pool = .{} });
    defer runtime.deinit();

    const server = try addr.listen(options);
    defer server.close();

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(Test.serverFn, .{server});
    try group.spawn(Test.clientFn, .{ server, write_buffer });

    try group.wait();
}

pub fn checkBind(server_addr: anytype, client_addr: anytype) !void {
    const Test = struct {
        pub fn serverFn(socket: Socket) !void {
            var buf: [1024]u8 = undefined;
            const result = try socket.receiveFrom(&buf, .none);

            try std.testing.expectEqualStrings("hello", buf[0..result.len]);

            const bytes_sent = try socket.sendTo(result.from, buf[0..result.len], .none);
            try std.testing.expectEqual(result.len, bytes_sent);
        }

        pub fn clientFn(server_socket: Socket, client_addr_inner: @TypeOf(client_addr)) !void {
            const client_socket = try client_addr_inner.bind(.{});
            defer client_socket.close();

            const test_data = "hello";
            const bytes_sent = try client_socket.sendTo(server_socket.address, test_data, .none);
            try std.testing.expectEqual(test_data.len, bytes_sent);

            var buf: [1024]u8 = undefined;
            const result = try client_socket.receiveFrom(&buf, .none);
            try std.testing.expectEqualStrings(test_data, buf[0..result.len]);
        }
    };

    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const socket = try server_addr.bind(.{});
    defer socket.close();

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(Test.serverFn, .{socket});
    try group.spawn(Test.clientFn, .{ socket, client_addr });

    try group.wait();
}

pub fn checkShutdown(addr: anytype, options: anytype) !void {
    const Test = struct {
        pub fn serverFn(server: Server) !void {
            const client = try server.accept(.{});
            defer client.close();
            client.shutdown(.send) catch {};
        }

        pub fn clientFn(server: Server) !void {
            const client = try server.socket.address.connect(.{});
            defer client.close();

            var buf: [32]u8 = undefined;
            var reader = client.reader(&buf);

            try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());

            client.shutdown(.both) catch {};
        }
    };

    const runtime = try Runtime.init(std.testing.allocator, .{ .thread_pool = .{} });
    defer runtime.deinit();

    const server = try addr.listen(options);
    defer server.close();

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(Test.serverFn, .{server});
    try group.spawn(Test.clientFn, .{server});

    try group.wait();
}

test "UnixAddress: listen/accept/connect/read/write" {
    if (!has_unix_sockets) return error.SkipZigTest;

    const path = "zio-test-socket.sock";
    defer os.fs.dirDeleteFile(os.fs.cwd(), path) catch {};

    var write_buffer: [32]u8 = undefined;
    const addr = try UnixAddress.init(path);
    try checkListen(addr, UnixAddress.ListenOptions{}, &write_buffer);
}

test "UnixAddress: listen/accept/connect/read/write abstract" {
    if (!has_unix_sockets) return error.SkipZigTest;
    // The abstract namespace is a Linux-specific extension.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    // No filesystem entry to clean up: abstract sockets vanish when the last
    // reference is closed. The leading NUL selects the abstract namespace.
    var write_buffer: [32]u8 = undefined;
    const addr = try UnixAddress.init("\x00zio-test-abstract-stream");
    try checkListen(addr, UnixAddress.ListenOptions{}, &write_buffer);
}

test "IpAddress: listen/accept/connect/read/write IPv4" {
    var write_buffer: [32]u8 = undefined;
    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    try checkListen(addr, IpAddress.ListenOptions{}, &write_buffer);
}

test "IpAddress: connected and accepted streams have Nagle's algorithm disabled" {
    const Test = struct {
        fn serverFn(server: Server) !void {
            const stream = try server.accept(.{});
            defer stream.close();
            try std.testing.expect(try stream.socket.getNoDelay());
        }

        fn clientFn(server: Server) !void {
            const stream = try server.socket.address.connect(.{});
            defer stream.close();
            try std.testing.expect(try stream.socket.getNoDelay());
        }
    };

    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(Test.serverFn, .{server});
    try group.spawn(Test.clientFn, .{server});

    try group.wait();
    // A group logs its tasks' errors rather than returning them.
    try std.testing.expect(!group.hasFailed());
}

test "IpAddress: connect binds to local_address" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();

    // Borrow a free port by listening on it briefly.
    const port = blk: {
        const probe = try addr.listen(.{});
        defer probe.close();
        break :blk probe.socket.address.ip.getPort();
    };

    const local = try IpAddress.parseIp4("127.0.0.1", port);
    const client = try server.socket.address.ip.connect(.{ .local_address = local });
    defer client.close();
    const conn = try server.accept(.{});
    defer conn.close();

    try std.testing.expectEqual(local.in.addr, conn.socket.address.ip.in.addr);
    try std.testing.expectEqual(port, conn.socket.address.ip.getPort());
}

test "IpAddress: connect binds to a local_address with port 0" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();

    const client = try server.socket.address.ip.connect(.{ .local_address = addr });
    defer client.close();
    const conn = try server.accept(.{});
    defer conn.close();

    try std.testing.expectEqual(addr.in.addr, conn.socket.address.ip.in.addr);
    try std.testing.expect(conn.socket.address.ip.getPort() != 0);
}

test "IpAddress: connect binds to a non-default loopback local_address" {
    // Only Linux routes all of 127.0.0.0/8 to loopback by default.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();

    const local = try IpAddress.parseIp4("127.0.0.2", 0);
    const client = try server.socket.address.ip.connect(.{ .local_address = local });
    defer client.close();
    const conn = try server.accept(.{});
    defer conn.close();

    try std.testing.expectEqual(local.in.addr, conn.socket.address.ip.in.addr);
    try std.testing.expect(conn.socket.address.ip.getPort() != 0);
}

test "IpAddress: connect rejects a local_address of another family" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const remote = try IpAddress.parseIp4("127.0.0.1", 1);
    const local = try IpAddress.parseIp6("::1", 0);
    try std.testing.expectError(error.AddressFamilyUnsupported, remote.connect(.{ .local_address = local }));
}

test "IpAddress: reuse_address does not enable duplicate listeners" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const first_addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const first = try first_addr.listen(.{});
    defer first.close();

    const second_addr = try IpAddress.parseIp4("127.0.0.1", first.socket.address.ip.getPort());
    try std.testing.expectError(error.AddressInUse, second_addr.listen(.{ .reuse_address = true }));
}

test "IpAddress: reuse_port allows duplicate listeners" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const first_addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const first = try first_addr.listen(.{ .reuse_port = true });
    defer first.close();

    const second_addr = try IpAddress.parseIp4("127.0.0.1", first.socket.address.ip.getPort());
    const second = try second_addr.listen(.{ .reuse_port = true });
    defer second.close();
}

test "IpAddress: listen/accept/connect/read/write IPv6" {
    var write_buffer: [32]u8 = undefined;
    const addr = try IpAddress.parseIp6("::1", 0);
    checkListen(addr, IpAddress.ListenOptions{}, &write_buffer) catch |err| {
        if (err == error.AddressUnavailable) return error.SkipZigTest;
        return err;
    };
}

test "UnixAddress: listen/accept/connect/read/write unbuffered" {
    if (!has_unix_sockets) return error.SkipZigTest;

    const path = "zio-test-socket.sock";
    defer os.fs.dirDeleteFile(os.fs.cwd(), path) catch {};

    const addr = try UnixAddress.init(path);
    try checkListen(addr, UnixAddress.ListenOptions{}, &.{});
}

test "IpAddress: listen/accept/connect/read/write unbuffered IPv4" {
    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    try checkListen(addr, IpAddress.ListenOptions{}, &.{});
}

test "IpAddress: listen/accept/connect/read/write unbuffered IPv6" {
    const addr = try IpAddress.parseIp6("::1", 0);
    checkListen(addr, IpAddress.ListenOptions{}, &.{}) catch |err| {
        if (err == error.AddressUnavailable) return error.SkipZigTest;
        return err;
    };
}

test "IpAddress: bind/sendTo/receiveFrom IPv4" {
    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    try checkBind(addr, addr);
}

test "IpAddress: bind/sendTo/receiveFrom IPv6" {
    const addr = try IpAddress.parseIp6("::1", 0);
    checkBind(addr, addr) catch |err| {
        if (err == error.AddressUnavailable) return error.SkipZigTest;
        return err;
    };
}

test "UnixAddress: bind/sendTo/receiveFrom" {
    if (!has_unix_sockets) return error.SkipZigTest;
    // Windows doesn't support UDP Unix sockets
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const server_path = "zio-test-udp-server.sock";
    defer os.fs.dirDeleteFile(os.fs.cwd(), server_path) catch {};

    const client_path = "zio-test-udp-client.sock";
    defer os.fs.dirDeleteFile(os.fs.cwd(), client_path) catch {};

    const server_addr = try UnixAddress.init(server_path);
    const client_addr = try UnixAddress.init(client_path);
    try checkBind(server_addr, client_addr);
}

test "UnixAddress: listen/accept/connect/read/EOF" {
    if (!has_unix_sockets) return error.SkipZigTest;

    const path = "zio-test-socket.sock";
    defer os.fs.dirDeleteFile(os.fs.cwd(), path) catch {};

    const addr = try UnixAddress.init(path);
    try checkShutdown(addr, UnixAddress.ListenOptions{});
}

test "Socket: buffer size get/set" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    // Create a UDP socket for testing
    const socket = try Socket.open(.dgram, .ipv4, .udp);
    defer socket.close();

    // Test send buffer size
    const desired_send_size: usize = 32 * 1024; // 32 KB
    try socket.setSendBufferSize(desired_send_size);
    const actual_send_size = try socket.getSendBufferSize();
    // The kernel may grant a different size, but it should be > 0
    try std.testing.expect(actual_send_size > 0);

    // Test receive buffer size
    const desired_recv_size: usize = 64 * 1024; // 64 KB
    try socket.setReceiveBufferSize(desired_recv_size);
    const actual_recv_size = try socket.getReceiveBufferSize();
    // The kernel may grant a different size, but it should be > 0
    try std.testing.expect(actual_recv_size > 0);

    // Verify that setting different sizes results in different values
    // (though kernel may adjust them)
    const new_send_size: usize = 16 * 1024; // 16 KB
    try socket.setSendBufferSize(new_send_size);
    const updated_send_size = try socket.getSendBufferSize();
    try std.testing.expect(updated_send_size > 0);
}

test "IpAddress: listen/accept/connect/read/EOF IPv4" {
    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    try checkShutdown(addr, IpAddress.ListenOptions{});
}

test "IpAddress: listen/accept/connect/read/EOF IPv6" {
    const addr = try IpAddress.parseIp6("::1", 0);
    checkShutdown(addr, IpAddress.ListenOptions{}) catch |err| {
        if (err == error.AddressUnavailable) return error.SkipZigTest;
        return err;
    };
}

test "Server: accept timeout" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();

    const result = server.accept(.{ .timeout = Timeout.fromMilliseconds(10) });
    try std.testing.expectError(error.Timeout, result);
}

test "Server: accept deadline timeout" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();

    const deadline = Timeout.fromMilliseconds(10).toDeadline();
    const result = server.accept(.{ .timeout = deadline });
    try std.testing.expectError(error.Timeout, result);
}

test "Server: accepted sockets are nonblocking and close-on-exec" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();
    const client = try server.socket.address.ip.connect(.{});
    defer client.close();
    const conn = try server.accept(.{});
    defer conn.close();

    const system = os.posix.system;
    const fl_flags = system.fcntl(conn.socket.handle, system.F.GETFL, @as(c_int, 0));
    try std.testing.expect(fl_flags & (@as(c_int, 1) << @bitOffsetOf(system.O, "NONBLOCK")) != 0);
    const fd_flags = system.fcntl(conn.socket.handle, system.F.GETFD, @as(c_int, 0));
    try std.testing.expect(fd_flags & system.FD_CLOEXEC != 0);
}

test "Socket: connect from an explicitly bound socket" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();

    var socket = try Socket.open(.stream, .ipv4, .ip);
    defer socket.close();
    try socket.bind(.{ .ip = addr });
    const local = socket.address.ip;
    try socket.connect(server.socket.address, .{});

    const conn = try server.accept(.{});
    defer conn.close();
    try std.testing.expectEqual(local.getPort(), conn.socket.address.ip.getPort());
}

test "Server: accept never reports ConnectionAborted" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();

    // Call it first so the inferred error set is resolved by the time the check
    // below runs.
    const result = server.accept(.{ .timeout = Timeout.fromMilliseconds(10) });
    try std.testing.expectError(error.Timeout, result);

    const AcceptError = @typeInfo(@typeInfo(@TypeOf(Server.accept)).@"fn".return_type.?).error_union.error_set;
    comptime {
        for (compat.errorNames(AcceptError).?) |name| {
            if (std.mem.eql(u8, name, "ConnectionAborted")) {
                @compileError("Server.accept must retry ConnectionAborted, not report it");
            }
        }
    }
}

test "Server: accept cancellation" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();

    const Acceptor = struct {
        fn run(srv: Server) !void {
            const stream = try srv.accept(.{});
            stream.close();
        }
    };

    // The test body runs as the runtime's main task, so spawn the acceptor and
    // give it time to block in accept before canceling. cancel() blocks until
    // the acceptor finishes, which only happens if the cancellation broke out of
    // the accept retry loop (a hang here means it did not).
    var handle = try runtime.spawn(Acceptor.run, .{server});
    defer handle.cancel();
    try runtime_mod.sleep(.fromMilliseconds(50));
    handle.cancel();

    try std.testing.expectError(error.Canceled, handle.join());
}

test "Stream.Reader/Writer.fromStd" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();
    const io = runtime.io();

    var server = try std.Io.net.IpAddress.listen(&.{ .ip4 = .loopback(0) }, io, .{});
    defer server.deinit(io);

    const stream = try std.Io.net.IpAddress.connect(&server.socket.address, io, .{ .mode = .stream });
    defer stream.close(io);

    var read_buf: [64]u8 = undefined;
    var write_buf: [64]u8 = undefined;
    const reader = Stream.Reader.fromStd(stream, io, &read_buf);
    const writer = Stream.Writer.fromStd(stream, io, &write_buf);

    try std.testing.expectEqual(stdIoHandleToZio(stream.socket.handle), reader.handle);
    try std.testing.expectEqual(stdIoHandleToZio(stream.socket.handle), writer.handle);
}

// Multi-executor socket stress: drives concurrent socket I/O across several
// executors with byte-level verification (task migration on). Besides exercising
// cross-loop socket usage, it is a regression test for the race-group
// use-after-free fixed in completion.zig: on a multi-threaded backend (IOCP, and
// epoll/kqueue once a socket op is serviced cross-loop) a timed op's I/O and its
// timeout timer can complete on different loops at once, which the fix makes
// safe. It stresses:
//
//   * concurrent full-duplex - each connection's reader and writer run as
//     separate tasks that may land on different executors, so recv and send for
//     the same fd are driven from different loops at once;
//   * migration mid-connection - each echo handler spawns+joins a tiny task
//     every round, bouncing across executors, so one socket's reads/writes move
//     between loops over the connection's life;
//   * fd reuse across loops - many short connections in waves, so closed fd
//     numbers get reused by new sockets, possibly on different loops.
//
// A lost wakeup (the failure mode of a per-loop readiness backend on a fd whose
// loop changed) would stall the op until its finite timeout, which is counted as
// an error; std.testing.allocator also fails on any leak, exercising the shared
// table teardown.
test "multi-executor: cross-loop socket stress (full-duplex + migration + fd reuse)" {
    if (builtin.single_threaded) return error.SkipZigTest;

    const H = struct {
        const executors = 3;
        const waves = 5;
        const per_wave = 12;
        const total = 8 * 1024;
        const chunk = 2048;
        const io_timeout = Timeout.fromMilliseconds(5_000);

        const Shared = struct {
            conns: std.atomic.Value(u32) = .init(0),
            verified: std.atomic.Value(u32) = .init(0),
            errors: std.atomic.Value(u32) = .init(0),
            done: std.atomic.Value(bool) = .init(false),
        };

        fn pat(id: usize, i: usize) u8 {
            return @truncate(id *% 31 +% i);
        }

        fn nudge() void {}

        fn handler(stream: Stream, sh: *Shared) void {
            defer stream.close();
            var buf: [chunk]u8 = undefined;
            while (true) {
                const n = stream.read(&buf, io_timeout) catch {
                    _ = sh.errors.fetchAdd(1, .monotonic);
                    return;
                };
                if (n == 0) return; // peer closed its send side
                stream.writeAll(buf[0..n], io_timeout) catch {
                    _ = sh.errors.fetchAdd(1, .monotonic);
                    return;
                };
                // Spawning round-robins to another executor; joining wakes us
                // from there, migrating this handler (and the socket's next op)
                // to a different loop.
                var h = runtime_mod.spawn(nudge, .{}) catch return;
                h.join();
            }
        }

        fn server(port_ch: *Channel(u16), sh: *Shared) void {
            const addr = IpAddress.parseIp4("127.0.0.1", 0) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                port_ch.send(0) catch {};
                return;
            };
            const srv = addr.listen(.{ .reuse_address = true }) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                port_ch.send(0) catch {};
                return;
            };
            defer srv.close();
            port_ch.send(srv.socket.address.ip.getPort()) catch return;

            var handlers: Group = .init;
            defer handlers.wait() catch {};
            while (!sh.done.load(.acquire)) {
                const stream = srv.accept(.{ .timeout = Timeout.fromMilliseconds(50) }) catch |err| {
                    if (err == error.Timeout) continue; // re-check the done flag
                    break;
                };
                handlers.spawn(handler, .{ stream, sh }) catch {
                    stream.close();
                };
            }
        }

        fn writer(stream: Stream, id: usize, sh: *Shared) void {
            var buf: [chunk]u8 = undefined;
            var sent: usize = 0;
            while (sent < total) {
                const this = @min(chunk, total - sent);
                for (0..this) |i| buf[i] = pat(id, sent + i);
                stream.writeAll(buf[0..this], io_timeout) catch {
                    _ = sh.errors.fetchAdd(1, .monotonic);
                    return;
                };
                sent += this;
            }
        }

        fn reader(stream: Stream, id: usize, sh: *Shared) void {
            var buf: [chunk]u8 = undefined;
            var got: usize = 0;
            while (got < total) {
                const want = @min(chunk, total - got);
                var off: usize = 0;
                while (off < want) {
                    const n = stream.read(buf[off..want], io_timeout) catch {
                        _ = sh.errors.fetchAdd(1, .monotonic);
                        return;
                    };
                    if (n == 0) {
                        _ = sh.errors.fetchAdd(1, .monotonic); // premature EOF
                        return;
                    }
                    for (0..n) |k| {
                        if (buf[off + k] != pat(id, got + off + k)) {
                            _ = sh.errors.fetchAdd(1, .monotonic);
                            return;
                        }
                    }
                    off += n;
                }
                got += want;
            }
            _ = sh.verified.fetchAdd(1, .monotonic);
        }

        fn client(port: u16, id: usize, sh: *Shared) void {
            const addr = IpAddress.parseIp4("127.0.0.1", port) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                return;
            };
            const stream = addr.connect(.{ .timeout = io_timeout }) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                return;
            };
            defer stream.close();

            // Reader and writer on the same fd, on (likely) different executors.
            var dup: Group = .init;
            dup.spawn(writer, .{ stream, id, sh }) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                return;
            };
            dup.spawn(reader, .{ stream, id, sh }) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                dup.wait() catch {};
                return;
            };
            dup.wait() catch {};
            _ = sh.conns.fetchAdd(1, .monotonic);
        }
    };

    const runtime = try Runtime.init(std.testing.allocator, .{ .executors = .exact(H.executors) });
    defer runtime.deinit();

    var sh: H.Shared = .{};
    var port_buf: [1]u16 = undefined;
    var port_ch = Channel(u16).init(&port_buf);

    var server_group: Group = .init;
    try server_group.spawn(H.server, .{ &port_ch, &sh });
    // Signal the acceptor to stop *before* draining it, so an early return from
    // any `try` below can't leave it looping forever.
    defer {
        sh.done.store(true, .release);
        server_group.wait() catch {};
    }

    const port = try port_ch.receive();
    try std.testing.expect(port != 0);

    var id: usize = 0;
    for (0..H.waves) |_| {
        var clients: Group = .init;
        for (0..H.per_wave) |_| {
            try clients.spawn(H.client, .{ port, id, &sh });
            id += 1;
        }
        try clients.wait();
    }

    try std.testing.expectEqual(@as(u32, 0), sh.errors.load(.monotonic));
    try std.testing.expectEqual(@as(u32, H.waves * H.per_wave), sh.conns.load(.monotonic));
    try std.testing.expectEqual(@as(u32, H.waves * H.per_wave), sh.verified.load(.monotonic));
}

// Regression test for the cancel/readiness race on cross-loop socket ops.
//
// A socket op parks in the (fd, dir) waiter queue of the loop that owns the fd's
// poller registration, but stays owned by the loop that submitted it. So a recv
// carrying a timeout gets cancelled by its timer on the submitting loop while the
// owner services it on another thread. The owner runs the syscall and stores the
// result under the shard lock but marks the op completed only after unlocking, so
// a cancel landing in that window must not complete it a second time, and must
// not discard bytes the kernel already moved out of the socket.
//
// Each pair writes one byte per jittered tick against a reader whose recv timeout
// is drawn from the same distribution, so recvs park and their timers expire
// alongside arriving data. The reader hops to another executor after every byte,
// so the loop submitting the recv is usually not the loop owning the fd.
//
// The failure is asserted as byte loss rather than as a crash: a recv whose
// result the racing cancel overwrote consumed bytes that nobody will ever
// receive, so the reader runs out of input and sees EOF early. That holds in any
// build mode, though safe builds usually trip the double-completion assertion
// first.
/// Decodes an `@intFromError` code stored in an atomic slot. 0 means nothing
/// was recorded.
fn errName(code: u16) []const u8 {
    if (code == 0) return "none";
    return @errorName(@errorFromInt(code));
}

test "multi-executor: timeout cancel racing a cross-loop readiness edge" {
    if (builtin.single_threaded) return error.SkipZigTest;
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const H = struct {
        const pairs = 8;
        const per_pair = 300;

        // Failures are counted per cause, not lumped together: when this test
        // fails it is on a machine nobody can attach a debugger to, and
        // "expected 0, found 2" does not say whether a reader lost a byte or a
        // writer tripped over a peer that had already gone away. The two mean
        // different things - the first is the bug this test hunts, the second
        // is usually a consequence of it - and the counters have to tell them
        // apart on their own.
        const Shared = struct {
            /// Reader saw EOF before the peer had sent `per_pair` bytes.
            short_reads: std.atomic.Value(u32) = .init(0),
            read_errors: std.atomic.Value(u32) = .init(0),
            write_errors: std.atomic.Value(u32) = .init(0),
            /// First error of each kind, as `@intFromError`; 0 means none.
            first_read_err: std.atomic.Value(u16) = .init(0),
            first_write_err: std.atomic.Value(u16) = .init(0),
            // u32, not u64: 32-bit targets have no lock-free 64-bit atomics, and
            // the total (pairs * per_pair) is far below 2^32 anyway.
            bytes: std.atomic.Value(u32) = .init(0),
            timeouts: std.atomic.Value(u32) = .init(0),

            /// Keeps the first error only, so a cascade cannot bury the cause.
            fn note(slot: *std.atomic.Value(u16), err: anyerror) void {
                _ = slot.cmpxchgStrong(0, @intCast(@intFromError(err)), .monotonic, .monotonic);
            }
        };

        fn nudge() void {}

        /// Reader timeouts and writer ticks are drawn from this same
        /// distribution, so an expiring timer and an arriving byte land together
        /// often enough to hit the window.
        fn delay(rand: std.Random) Duration {
            return .fromMicroseconds(200 + rand.uintLessThan(u64, 2_000));
        }

        fn reader(stream: Stream, sh: *Shared, seed: u64) void {
            defer stream.close();
            var rng = std.Random.DefaultPrng.init(seed);
            var buf: [64]u8 = undefined;
            var got: usize = 0;
            while (got < per_pair) {
                const n = stream.read(&buf, .{ .duration = delay(rng.random()) }) catch |err| switch (err) {
                    // The timer won the race: expected, and the whole point.
                    error.Timeout => {
                        _ = sh.timeouts.fetchAdd(1, .monotonic);
                        continue;
                    },
                    else => |e| {
                        Shared.note(&sh.first_read_err, e);
                        _ = sh.read_errors.fetchAdd(1, .monotonic);
                        return;
                    },
                };
                // The peer sends per_pair bytes before it closes, so EOF here means
                // bytes went missing: a completed recv was overwritten by a cancel.
                // This is also what terminates the loop if the race eats a byte,
                // instead of hanging.
                if (n == 0) {
                    _ = sh.short_reads.fetchAdd(1, .monotonic);
                    return;
                }
                got += n;
                _ = sh.bytes.fetchAdd(@intCast(n), .monotonic);
                // Hop to another executor, so the next recv is submitted from a
                // loop other than the one owning this fd's registration.
                var h = runtime_mod.spawn(nudge, .{}) catch |e| {
                    Shared.note(&sh.first_read_err, e);
                    _ = sh.read_errors.fetchAdd(1, .monotonic);
                    return;
                };
                h.join();
            }
        }

        fn writer(stream: Stream, sh: *Shared, seed: u64) void {
            defer stream.close();
            var rng = std.Random.DefaultPrng.init(seed);
            for (0..per_pair) |_| {
                runtime_mod.sleep(delay(rng.random())) catch |e| {
                    Shared.note(&sh.first_write_err, e);
                    _ = sh.write_errors.fetchAdd(1, .monotonic);
                    return;
                };
                stream.writeAll("x", .none) catch |e| {
                    Shared.note(&sh.first_write_err, e);
                    _ = sh.write_errors.fetchAdd(1, .monotonic);
                    return;
                };
            }
        }
    };

    const runtime = try Runtime.init(std.testing.allocator, .{ .executors = .exact(4) });
    defer runtime.deinit();

    const listen_addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const srv = try listen_addr.listen(.{ .reuse_address = true });
    defer srv.close();
    const connect_addr = try IpAddress.parseIp4("127.0.0.1", srv.socket.address.ip.getPort());

    var sh: H.Shared = .{};
    var tasks: Group = .init;
    errdefer tasks.cancel();

    // connect() returns once the handshake is queued in the backlog, so both ends
    // can be built inline here: no acceptor task, and every task lives in one
    // group, so a single join settles every counter read below.
    for (0..H.pairs) |i| {
        const client = try connect_addr.connect(.{ .timeout = Timeout.fromSeconds(5) });
        const server = try srv.accept(.{ .timeout = Timeout.fromSeconds(5) });
        try tasks.spawn(H.reader, .{ server, &sh, i * 2 });
        try tasks.spawn(H.writer, .{ client, &sh, i * 2 + 1 });
    }
    try tasks.wait();

    const short_reads = sh.short_reads.load(.monotonic);
    const read_errors = sh.read_errors.load(.monotonic);
    const write_errors = sh.write_errors.load(.monotonic);
    if (short_reads != 0 or read_errors != 0 or write_errors != 0) {
        std.debug.print(
            \\
            \\  short reads (EOF before {d} bytes): {d}
            \\  read errors:  {d} (first: {s})
            \\  write errors: {d} (first: {s})
            \\  bytes: {d} of {d}, timeouts: {d}
            \\
        , .{
            H.per_pair,                   short_reads,
            read_errors,                  errName(sh.first_read_err.load(.monotonic)),
            write_errors,                 errName(sh.first_write_err.load(.monotonic)),
            sh.bytes.load(.monotonic),    H.pairs * H.per_pair,
            sh.timeouts.load(.monotonic),
        });
    }
    // A short read is the failure this test exists to catch: the peer sends
    // exactly `per_pair` bytes before closing, so an early EOF means a
    // completed recv was discarded by a racing cancel. Write errors are
    // reported separately because they are usually the downstream effect of a
    // reader that already gave up and closed, not an independent fault.
    try std.testing.expectEqual(0, short_reads);
    try std.testing.expectEqual(0, read_errors);
    try std.testing.expectEqual(0, write_errors);
    try std.testing.expectEqual(H.pairs * H.per_pair, sh.bytes.load(.monotonic));
    // The cancel path has to have been taken at all, or nothing above is evidence.
    // How often it lands in the window is machine-dependent, so this asserts only
    // the floor that means the same thing everywhere.
    try std.testing.expect(sh.timeouts.load(.monotonic) > 0);
}

// Migration-disabled bypass: with pinned scheduling the executors do not share
// a loop group, so each loop registers its sockets purely locally. A
// connection's reader and writer still run as separate tasks that land on
// different executors, so the same fd is driven from two loops at once (each
// owning its own direction in its own table) - verify that still works.
test "multi-executor: full-duplex with pinned scheduling" {
    if (zio_options.scheduling != .pinned) return error.SkipZigTest;

    const H = struct {
        const conns = 16;
        const total = 4 * 1024;
        const chunk = 1024;
        const io_timeout = Timeout.fromMilliseconds(5_000);

        const Shared = struct {
            verified: std.atomic.Value(u32) = .init(0),
            errors: std.atomic.Value(u32) = .init(0),
            done: std.atomic.Value(bool) = .init(false),
        };

        fn pat(id: usize, i: usize) u8 {
            return @truncate(id *% 31 +% i);
        }

        fn handler(stream: Stream, sh: *Shared) void {
            defer stream.close();
            var buf: [chunk]u8 = undefined;
            while (true) {
                const n = stream.read(&buf, io_timeout) catch {
                    _ = sh.errors.fetchAdd(1, .monotonic);
                    return;
                };
                if (n == 0) return;
                stream.writeAll(buf[0..n], io_timeout) catch {
                    _ = sh.errors.fetchAdd(1, .monotonic);
                    return;
                };
            }
        }

        fn server(port_ch: *Channel(u16), sh: *Shared) void {
            const addr = IpAddress.parseIp4("127.0.0.1", 0) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                port_ch.send(0) catch {};
                return;
            };
            const srv = addr.listen(.{ .reuse_address = true }) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                port_ch.send(0) catch {};
                return;
            };
            defer srv.close();
            port_ch.send(srv.socket.address.ip.getPort()) catch return;

            var handlers: Group = .init;
            defer handlers.wait() catch {};
            while (!sh.done.load(.acquire)) {
                const stream = srv.accept(.{ .timeout = Timeout.fromMilliseconds(50) }) catch |err| {
                    if (err == error.Timeout) continue;
                    break;
                };
                handlers.spawn(handler, .{ stream, sh }) catch stream.close();
            }
        }

        fn writer(stream: Stream, id: usize, sh: *Shared) void {
            var buf: [chunk]u8 = undefined;
            var sent: usize = 0;
            while (sent < total) {
                const this = @min(chunk, total - sent);
                for (0..this) |i| buf[i] = pat(id, sent + i);
                stream.writeAll(buf[0..this], io_timeout) catch {
                    _ = sh.errors.fetchAdd(1, .monotonic);
                    return;
                };
                sent += this;
            }
        }

        fn reader(stream: Stream, id: usize, sh: *Shared) void {
            var buf: [chunk]u8 = undefined;
            var got: usize = 0;
            while (got < total) {
                const n = stream.read(buf[0..@min(chunk, total - got)], io_timeout) catch {
                    _ = sh.errors.fetchAdd(1, .monotonic);
                    return;
                };
                if (n == 0) {
                    _ = sh.errors.fetchAdd(1, .monotonic);
                    return;
                }
                for (0..n) |k| {
                    if (buf[k] != pat(id, got + k)) {
                        _ = sh.errors.fetchAdd(1, .monotonic);
                        return;
                    }
                }
                got += n;
            }
            _ = sh.verified.fetchAdd(1, .monotonic);
        }

        fn client(port: u16, id: usize, sh: *Shared) void {
            const addr = IpAddress.parseIp4("127.0.0.1", port) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                return;
            };
            const stream = addr.connect(.{ .timeout = io_timeout }) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                return;
            };
            defer stream.close();
            var dup: Group = .init;
            dup.spawn(writer, .{ stream, id, sh }) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                return;
            };
            dup.spawn(reader, .{ stream, id, sh }) catch {
                _ = sh.errors.fetchAdd(1, .monotonic);
                dup.wait() catch {};
                return;
            };
            dup.wait() catch {};
        }
    };

    const runtime = try Runtime.init(std.testing.allocator, .{ .executors = .exact(3) });
    defer runtime.deinit();

    var sh: H.Shared = .{};
    var port_buf: [1]u16 = undefined;
    var port_ch = Channel(u16).init(&port_buf);

    var server_group: Group = .init;
    try server_group.spawn(H.server, .{ &port_ch, &sh });
    defer {
        sh.done.store(true, .release);
        server_group.wait() catch {};
    }

    const port = try port_ch.receive();
    try std.testing.expect(port != 0);

    var clients: Group = .init;
    var id: usize = 0;
    for (0..H.conns) |_| {
        try clients.spawn(H.client, .{ port, id, &sh });
        id += 1;
    }
    try clients.wait();

    try std.testing.expectEqual(@as(u32, 0), sh.errors.load(.monotonic));
    try std.testing.expectEqual(@as(u32, H.conns), sh.verified.load(.monotonic));
}

test "a canceled task does not start another operation" {
    // The cancellation check has to happen before the operation is submitted.
    // An operation that completes inline never parks -- `waitTask` returns on
    // its fast path -- so a check that only lives in the park loop would let a
    // canceled task keep issuing work indefinitely, as long as each one
    // finished without blocking. A small write on a fresh socket is that case.
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const Outcome = struct {
        after_recancel: ?anyerror = null,
    };

    const ServerTask = struct {
        fn run(server_port: *Channel(u16)) !void {
            const addr = try IpAddress.parseIp4("127.0.0.1", 0);
            const server = try addr.listen(.{});
            defer server.close();
            try server_port.send(server.socket.address.ip.getPort());
            var stream = try server.accept(.{});
            defer stream.close();
            // Never reads; the client only needs a peer to exist.
            runtime_mod.sleep(.fromMilliseconds(60_000)) catch {};
        }
    };

    const ClientTask = struct {
        fn run(server_port: *Channel(u16), outcome: *Outcome) !void {
            const port = try server_port.receive();
            const addr = try IpAddress.parseIp4("127.0.0.1", port);
            var stream = try tcpConnectToAddress(addr, .{});
            defer stream.close();

            // Wait to be canceled, then put the cancellation back and try to
            // write. The write must report it rather than run.
            runtime_mod.sleep(.fromMilliseconds(60_000)) catch |err| {
                std.debug.assert(err == error.Canceled);
                runtime_mod.recancel();
                outcome.after_recancel = if (stream.writeAll("x", .none)) |_| null else |e| e;
            };
        }
    };

    var server_port_buf: [1]u16 = undefined;
    var server_port_ch = Channel(u16).init(&server_port_buf);
    var outcome: Outcome = .{};

    var group: Group = .init;
    try group.spawn(ServerTask.run, .{&server_port_ch});
    try group.spawn(ClientTask.run, .{ &server_port_ch, &outcome });

    runtime_mod.sleep(.fromMilliseconds(100)) catch {};
    group.cancel();

    try std.testing.expectEqual(@as(?anyerror, error.Canceled), outcome.after_recancel);
}

test "Socket: receiveFromBatch keeps the first message when a later slot fails" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (comptime !@hasDecl(ev.Backend, "selectedEngine")) return error.SkipZigTest;

    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();
    // Readiness backends report the pending reset before reading any data.
    if (runtime.main_executor.loop.backend.selectedEngine() != .io_uring) return error.SkipZigTest;

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try addr.listen(.{});
    defer server.close();
    const client = try server.socket.address.ip.connect(.{});
    const conn = try server.accept(.{});
    defer conn.close();

    // The data stays readable after the reset, and the reset is reported
    // once it has been consumed, so the slot after the data fails.
    try client.writeAll("aaa", .none);
    const linger: extern struct { onoff: c_int, linger: c_int } = .{ .onoff = 1, .linger = 0 };
    try os.net.setsockopt(client.socket.handle, os.net.SOL.SOCKET, os.net.SO.LINGER, std.mem.asBytes(&linger));
    client.close();

    var buf0: [64]u8 = undefined;
    var buf1: [64]u8 = undefined;
    var messages = [_]RecvMessage{
        .{ .buf = &buf0 },
        .{ .buf = &buf1 },
    };
    const n = try conn.socket.receiveFromBatch(&messages, .{ .duration = .fromSeconds(1) });
    try std.testing.expectEqual(1, n);
    try std.testing.expectEqualStrings("aaa", messages[0].buf[0..messages[0].len]);
}

test "Socket: receiveMsg reports the length of the control data" {
    if (!has_unix_sockets or builtin.os.tag == .windows) return error.SkipZigTest;

    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const fds = try os.net.socketpair(.unix, .dgram, .ip, .{ .nonblocking = true });
    defer for (fds) |fd| os.net.close(fd);
    const sender: Socket = .{ .handle = fds[0], .address = undefined };
    const receiver: Socket = .{ .handle = fds[1], .address = undefined };

    const cmsghdr = std.posix.system.cmsghdr;
    const data_offset = os.net.cmsg_data_offset;
    const control_len = data_offset + @sizeOf(os.net.fd_t);
    var send_control: [std.mem.alignForward(usize, control_len, os.net.cmsg_align)]u8 align(@alignOf(cmsghdr)) = @splat(0);
    std.mem.bytesAsValue(cmsghdr, send_control[0..@sizeOf(cmsghdr)]).* = .{
        .len = @intCast(control_len),
        .level = os.net.SOL.SOCKET,
        .type = std.posix.system.SCM.RIGHTS,
    };
    @memcpy(send_control[data_offset..][0..@sizeOf(os.net.fd_t)], std.mem.asBytes(&fds[0]));
    var send_iov = [_]os.iovec_const{os.net.iovecConstFromSlice("x")};
    _ = try sender.sendMsg(.{ .iovecs = &send_iov }, null, &send_control, .none);

    var buf: [8]u8 = undefined;
    var iov: [1]os.iovec = undefined;
    var control: [64]u8 align(@alignOf(cmsghdr)) = undefined;
    const result = try receiver.receiveMsg(.fromSlice(&buf, &iov), &control, .none);
    try std.testing.expectEqual(1, result.len);
    try std.testing.expect(result.control_len >= control_len);
    try std.testing.expect(result.control_len <= send_control.len);
    os.net.close(std.mem.bytesToValue(os.net.fd_t, control[data_offset..][0..@sizeOf(os.net.fd_t)]));
}

test "Socket: a send flag the socket doesn't support fails" {
    // Only Linux rejects MSG_OOB on UDP; FreeBSD and Wine send the datagram
    // anyway, and macOS fails with an errno zio doesn't map.
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    var sender = try addr.bind(.{});
    defer sender.close();
    var receiver = try addr.bind(.{});
    defer receiver.close();

    // UDP has no out-of-band data, so the flag has to reach the kernel for
    // this to fail.
    var iov = [_]os.iovec_const{os.net.iovecConstFromSlice("x")};
    var op = ev.NetSendMsg.init(sender.handle, .{ .iovecs = &iov }, .{ .oob = true }, &receiver.address.any, getSockAddrLen(&receiver.address.any), null);
    try waitForIo(&op.c);
    try std.testing.expectError(error.OperationNotSupported, op.getResult());
}

test "Socket: a UDP receive is not failed by an ICMP error for an earlier datagram" {
    // Windows fails the next receive with WSAECONNRESET once an ICMP port
    // unreachable comes back for a datagram sent to a closed port, unless
    // SIO_UDP_CONNRESET is off. POSIX systems never report it on an
    // unconnected socket.
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    var socket = try addr.bind(.{});
    defer socket.close();
    var peer = try addr.bind(.{});
    defer peer.close();

    var gone = try addr.bind(.{});
    const gone_address = gone.address;
    gone.close();

    _ = try socket.sendTo(gone_address, "lost", .none);
    _ = try peer.sendTo(socket.address, "hello", .none);

    var buf: [64]u8 = undefined;
    const result = try socket.receiveFrom(&buf, .{ .duration = .fromSeconds(1) });
    try std.testing.expectEqualStrings("hello", buf[0..result.len]);
}

test "Socket: receiveFromBatch drains multiple queued datagrams" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    const addr = try IpAddress.parseIp4("127.0.0.1", 0);
    var sender = try addr.bind(.{});
    defer sender.close();
    var receiver = try addr.bind(.{});
    defer receiver.close();

    _ = try sender.sendTo(receiver.address, "aaa", .none);
    _ = try sender.sendTo(receiver.address, "bbb", .none);
    _ = try sender.sendTo(receiver.address, "ccc", .none);

    var buf0: [64]u8 = undefined;
    var buf1: [64]u8 = undefined;
    var buf2: [64]u8 = undefined;
    var messages = [_]RecvMessage{
        .{ .buf = &buf0 },
        .{ .buf = &buf1 },
        .{ .buf = &buf2 },
    };
    const timeout: Timeout = .{ .duration = .fromSeconds(1) };
    const n = try receiver.receiveFromBatch(&messages, timeout);
    try std.testing.expect(n >= 1);
    try std.testing.expectEqualStrings("aaa", messages[0].buf[0..messages[0].len]);
}

test "HostName: validate" {
    // Valid hostnames
    try HostName.validate("example");
    try HostName.validate("example.com");
    try HostName.validate("www.example.com");
    try HostName.validate("sub.domain.example.com");
    try HostName.validate("example.com.");
    try HostName.validate("host-name.example.com.");
    try HostName.validate("123.example.com.");
    try HostName.validate("a-b.com");
    try HostName.validate("a.b.c.d.e.f.g");
    try HostName.validate("127.0.0.1");
    try HostName.validate("::1");
    try HostName.validate("2001:db8::1");
    try HostName.validate(@as([63]u8, @splat('a')) ++ ".com"); // Label exactly 63 chars (valid)
    try HostName.validate(@as([126 * 2]u8, @bitCast(@as([126][2]u8, @splat(.{ 'a', '.' })))) ++ "a"); // 253 chars, the longest encodable bare name (valid)
    try HostName.validate(@as([126 * 2]u8, @bitCast(@as([126][2]u8, @splat(.{ 'a', '.' })))) ++ "a."); // 254 chars, the same name with the root dot (valid)

    // Invalid hostnames
    try std.testing.expectError(error.InvalidHostName, HostName.validate(""));
    try std.testing.expectError(error.InvalidHostName, HostName.validate(".example.com"));
    try std.testing.expectError(error.InvalidHostName, HostName.validate("example.com.."));
    try std.testing.expectError(error.InvalidHostName, HostName.validate("host..domain"));
    try std.testing.expectError(error.InvalidHostName, HostName.validate("-hostname"));
    try std.testing.expectError(error.InvalidHostName, HostName.validate("hostname-"));
    try std.testing.expectError(error.InvalidHostName, HostName.validate("a.-.b"));
    try std.testing.expectError(error.InvalidHostName, HostName.validate("host_name.com"));
    try std.testing.expectError(error.InvalidHostName, HostName.validate("."));
    try std.testing.expectError(error.InvalidHostName, HostName.validate(".."));
    try std.testing.expectError(error.InvalidHostName, HostName.validate(@as([64]u8, @splat('a')) ++ ".com")); // Label length 64 (too long)
    try std.testing.expectError(error.NameTooLong, HostName.validate(@as([126 * 2]u8, @bitCast(@as([126][2]u8, @splat(.{ 'a', '.' })))) ++ "aa")); // 254 chars bare: one octet too long on the wire
    try std.testing.expectError(error.NameTooLong, HostName.validate(@as([127 * 2]u8, @bitCast(@as([127][2]u8, @splat(.{ 'a', '.' })))) ++ "a")); // 255 chars bare (too long)
    try std.testing.expectError(error.NameTooLong, HostName.validate(@as([127 * 2]u8, @bitCast(@as([127][2]u8, @splat(.{ 'a', '.' })))) ++ "a.")); // 255 chars plus the root dot (too long)
}

test "HostName: eql" {
    const a = try HostName.init("Example.COM");
    const b = try HostName.init("example.com");
    const c = try HostName.init("other.com");

    try std.testing.expect(a.eql(b));
    try std.testing.expect(b.eql(a));
    try std.testing.expect(!a.eql(c));
}

test "HostName: lookup" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("localhost");
    var storage: [32]HostName.LookupResult = undefined;
    const count = try host.lookup(&storage, .{ .port = 80 });

    try std.testing.expect(count > 0);
    for (storage[0..count]) |entry| {
        switch (entry) {
            .address => |addr| {
                try std.testing.expectEqual(80, addr.getPort());
            },
            .canonical_name => unreachable,
        }
    }
}

test "HostName: lookup with family filter" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("localhost");
    var storage: [32]HostName.LookupResult = undefined;
    const count = try host.lookup(&storage, .{ .port = 80, .family = .ipv4 });

    for (storage[0..count]) |entry| {
        switch (entry) {
            .address => |addr| {
                try std.testing.expectEqual(IpAddress.Family.ipv4, addr.getFamily());
            },
            .canonical_name => unreachable,
        }
    }
}

test "HostName: lookup with canonical name" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("localhost");
    var storage: [32]HostName.LookupResult = undefined;
    var cname_buf: [HostName.max_len]u8 = undefined;
    const count = try host.lookup(&storage, .{ .port = 80, .canonical_name_buffer = &cname_buf });

    var has_canonical_name = false;
    var has_address = false;
    for (storage[0..count]) |entry| {
        switch (entry) {
            .address => {
                has_address = true;
            },
            .canonical_name => |name| {
                has_canonical_name = true;
                try std.testing.expect(name.bytes.len > 0);
            },
        }
    }
    try std.testing.expect(has_canonical_name);
    try std.testing.expect(has_address);
}

test "HostName: lookup www.github.com follows CNAME" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("www.github.com");
    var storage: [32]HostName.LookupResult = undefined;
    var cname_buf: [HostName.max_len]u8 = undefined;
    const count = try host.lookup(&storage, .{ .port = 80, .canonical_name_buffer = &cname_buf });

    var canonical_name: ?HostName = null;
    var has_address = false;
    for (storage[0..count]) |entry| {
        switch (entry) {
            .address => has_address = true,
            .canonical_name => |name| canonical_name = name,
        }
    }
    try std.testing.expect(has_address);
    const cname = canonical_name orelse return error.NoCanonicalName;
    try std.testing.expectEqualStrings("github.com", cname.bytes);
}

test "HostName: connect" {
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    if (builtin.os.tag == .netbsd) return error.SkipZigTest;

    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const ServerTask = struct {
        fn run(server: Server) !void {
            const conn = try server.accept(.{});
            defer conn.close();
            var buf: [32]u8 = undefined;
            _ = try conn.read(&buf, .none);
        }
    };

    const server_addr = try IpAddress.parseIp4("127.0.0.1", 0);
    const server = try server_addr.listen(.{});
    defer server.close();

    const port = server.socket.address.ip.getPort();

    var server_task = try rt.spawn(ServerTask.run, .{server});
    defer server_task.cancel();

    const host = try HostName.init("localhost");
    var stream = try host.connect(port, .{});
    defer stream.close();

    try stream.writeAll("hello", .none);

    try server_task.join();
}

test "HostName: lookup with no storage" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("localhost");
    var storage: [0]HostName.LookupResult = undefined;
    try std.testing.expectEqual(0, try host.lookup(&storage, .{ .port = 80 }));
}

test "HostName: lookup localhost" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("localhost");
    var storage: [32]HostName.LookupResult = undefined;
    const count = try host.lookup(&storage, .{ .port = 80 });

    try std.testing.expect(count > 0);
}

test "HostName: lookup numeric IPv4" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("127.0.0.1");
    var storage: [32]HostName.LookupResult = undefined;
    const count = try host.lookup(&storage, .{ .port = 8080 });

    try std.testing.expectEqual(1, count);
    try std.testing.expect(storage[0] == .address);
    try std.testing.expectEqual(IpAddress.Family.ipv4, storage[0].address.getFamily());
    try std.testing.expectEqual(8080, storage[0].address.getPort());
}

test "HostName: lookup numeric IPv6" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("::1");
    var storage: [32]HostName.LookupResult = undefined;
    const count = try host.lookup(&storage, .{ .port = 8080 });

    try std.testing.expectEqual(1, count);
    try std.testing.expect(storage[0] == .address);
    try std.testing.expectEqual(IpAddress.Family.ipv6, storage[0].address.getFamily());
    try std.testing.expectEqual(8080, storage[0].address.getPort());
}

test "HostName: lookup numeric IPv4 with no storage" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("127.0.0.1");
    var storage: [0]HostName.LookupResult = undefined;
    try std.testing.expectEqual(0, try host.lookup(&storage, .{ .port = 8080 }));
}

test "HostName: lookup numeric IPv6 with no storage" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("::1");
    var storage: [0]HostName.LookupResult = undefined;
    try std.testing.expectEqual(0, try host.lookup(&storage, .{ .port = 8080 }));
}

test "HostName: lookup numeric IPv4 wrong family" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("127.0.0.1");
    var storage: [32]HostName.LookupResult = undefined;
    try std.testing.expectError(error.AddressFamilyUnsupported, host.lookup(&storage, .{ .port = 8080, .family = .ipv6 }));
}

test "HostName: lookup numeric IPv6 wrong family" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("::1");
    var storage: [32]HostName.LookupResult = undefined;
    try std.testing.expectError(error.AddressFamilyUnsupported, host.lookup(&storage, .{ .port = 8080, .family = .ipv4 }));
}

test "HostName: lookup google.com" {
    const rt = try Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    const host = try HostName.init("google.com");
    var storage: [32]HostName.LookupResult = undefined;
    const count = try host.lookup(&storage, .{ .port = 443 });

    try std.testing.expect(count > 0);
    var has_ipv4 = false;
    var has_ipv6 = false;
    for (storage[0..count]) |entry| {
        switch (entry) {
            .address => |addr| {
                try std.testing.expectEqual(443, addr.getPort());
                switch (addr.getFamily()) {
                    .ipv4 => has_ipv4 = true,
                    .ipv6 => has_ipv6 = true,
                }
            },
            .canonical_name => unreachable,
        }
    }
    // google.com is dual-stack; a default (unspecified-family) lookup must
    // return both A and AAAA addresses via the batched query.
    try std.testing.expect(has_ipv4);
    if (builtin.os.tag != .macos and builtin.os.tag != .windows) {
        try std.testing.expect(has_ipv6);
    }
}

test "HostName: lookup through the system resolver" {
    const rt = try Runtime.init(std.testing.allocator, .{ .dns = .{ .custom_resolver = false } });
    defer rt.deinit();

    const host = try HostName.init("localhost");
    var storage: [32]HostName.LookupResult = undefined;
    var cname_buf: [HostName.max_len]u8 = undefined;
    const count = try host.lookup(&storage, .{ .port = 80, .family = .ipv4, .canonical_name_buffer = &cname_buf });

    try std.testing.expect(count >= 2);
    try std.testing.expect(storage[0] == .canonical_name);
    for (storage[1..count]) |entry| {
        try std.testing.expectEqual(IpAddress.Family.ipv4, entry.address.getFamily());
        try std.testing.expectEqual(80, entry.address.getPort());
    }
}

test "HostName: lookup without a runtime" {
    const host = try HostName.init("127.0.0.1");
    var storage: [4]HostName.LookupResult = undefined;
    const count = try host.lookup(&storage, .{ .port = 8080 });

    try std.testing.expectEqual(1, count);
    try std.testing.expectEqual(8080, storage[0].address.getPort());
    try std.testing.expectEqual(IpAddress.Family.ipv4, storage[0].address.getFamily());
}
