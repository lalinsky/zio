// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! libinfo's asynchronous `getaddrinfo`. The reply arrives as a mach message
//! on a port that a `MachPort` child completion watches through kqueue, so no
//! thread is held while the lookup runs.

const std = @import("std");
const completion_mod = @import("../completion.zig");
const Completion = completion_mod.Completion;
const MachPort = completion_mod.MachPort;
const Loop = @import("../loop.zig").Loop;
const net = @import("../../os/net.zig");
const darwin = @import("../../os/darwin.zig");
const dns = @import("root.zig");
const NetLookup = dns.NetLookup;

pub const Internal = struct {
    port: MachPort = undefined,
    /// Written by `replyCallback` while `getaddrinfo_async_handle_reply` runs.
    status: i32 = 0,
    head: ?*std.c.addrinfo = null,
};

/// A received mach message: header plus room for the trailer.
const MachMsgRcv = extern struct {
    header: darwin.mach_msg_header_t,
    _trailer: [32]u8,
};

pub fn start(loop: *Loop, op: *NetLookup) void {
    var name_buf: [dns.max_name_len + 1]u8 = undefined;
    const name = dns.nameZ(&name_buf, op.name) orelse return finish(loop, op, error.UnknownHostName);
    var port_buf: [6]u8 = undefined;
    const port = dns.portZ(&port_buf, op.port);

    var hints: std.c.addrinfo = std.mem.zeroes(std.c.addrinfo);
    hints.family = dns.familyHint(op.family);
    hints.socktype = net.SOCK.STREAM;
    hints.protocol = net.IPPROTO.TCP;
    if (op.canonical_name_buffer != null) hints.flags.CANONNAME = true;

    op.internal = .{};
    var machport: darwin.mach_port_t = 0;
    const rc = darwin.getaddrinfo_async_start(&machport, name.ptr, port.ptr, &hints, replyCallback, op);
    if (rc != 0) return finish(loop, op, dns.eaiToError(rc));
    if (machport == 0) return finish(loop, op, error.Unexpected);

    op.internal.port = .init(machport);
    op.internal.port.c.userdata = op;
    op.internal.port.c.callback = onPortReady;
    loop.addInternal(&op.internal.port.c);
}

pub fn cancel(loop: *Loop, op: *NetLookup) void {
    loop.cancel(&op.internal.port.c);
}

fn finish(loop: *Loop, op: *NetLookup, err: NetLookup.Error) void {
    op.c.setError(err);
    loop.state.markCompleted(&op.c);
}

fn onPortReady(loop: *Loop, child: *Completion) void {
    const op: *NetLookup = @ptrCast(@alignCast(child.userdata.?));
    const machport = op.internal.port.port;

    op.internal.port.getResult() catch |err| {
        darwin.getaddrinfo_async_cancel(machport);
        return finish(loop, op, switch (err) {
            error.Canceled => error.Canceled,
            error.Unexpected => error.Unexpected,
        });
    };

    var msg: MachMsgRcv = undefined;
    const status = darwin.mach_msg(
        &msg.header,
        darwin.MACH_RCV_MSG,
        0,
        @sizeOf(MachMsgRcv),
        machport,
        .NONE,
        darwin.MACH_PORT_NULL,
    );
    if (status != 0) {
        darwin.getaddrinfo_async_cancel(machport);
        return finish(loop, op, error.Unexpected);
    }

    // Runs `replyCallback` synchronously.
    const reply_rc = darwin.getaddrinfo_async_handle_reply(&msg.header);
    const head = op.internal.head;
    defer if (head) |h| net.freeaddrinfo(h);
    if (reply_rc != 0) return finish(loop, op, error.Unexpected);
    if (op.internal.status != 0) return finish(loop, op, dns.eaiToError(op.internal.status));

    var result: NetLookup.Result = .{ .count = 0, .canonical_name = null };
    if (head) |h| {
        if (h.canonname) |cname| result.canonical_name = dns.storeCanonicalName(op, std.mem.sliceTo(cname, 0));
    }
    var it = head;
    while (it) |info| : (it = info.next) {
        const addr = info.addr orelse continue;
        if (!dns.appendAddress(op, &result.count, addr, info.addrlen)) break;
    }
    op.c.setResult(.net_lookup, result);
    loop.state.markCompleted(&op.c);
}

fn replyCallback(status: i32, head: ?*std.c.addrinfo, context: ?*anyopaque) callconv(.c) void {
    const op: *NetLookup = @ptrCast(@alignCast(context));
    op.internal.status = status;
    op.internal.head = head;
}
