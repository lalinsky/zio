// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! Blocking `getaddrinfo`, run on the loop's thread pool, or directly by
//! `executeBlocking` on every platform.
//!
//! `getaddrinfo` cannot be interrupted, so a lookup canceled once a worker has
//! picked it up runs to the end. Only one still queued is dropped. The work
//! carries no cancel token: a signal would not stop the call, and the loop
//! would keep re-sending it until the call returned.

const std = @import("std");
const completion_mod = @import("../completion.zig");
const Work = completion_mod.Work;
const DelegatedWork = completion_mod.DelegatedWork;
const Loop = @import("../loop.zig").Loop;
const net = @import("../../os/net.zig");
const dns = @import("root.zig");
const NetLookup = dns.NetLookup;

pub const Internal = struct {
    linked_work: DelegatedWork = .{},
};

pub fn start(loop: *Loop, op: *NetLookup, internal: *Internal) void {
    const thread_pool = loop.thread_pool orelse {
        op.c.setError(error.NoThreadPool);
        loop.state.markCompleted(&op.c);
        return;
    };
    const lw = &internal.linked_work;
    lw.linked_context = .{ .loop = loop, .linked = &op.c };
    lw.work = Work.init(work, null);
    lw.work.completion_fn = Loop.loopLinkedWorkComplete;
    lw.work.completion_context = @ptrCast(&lw.linked_context);
    // Pool work finishes through `loopLinkedWorkComplete`, and
    // `ThreadPool.stop` joins the worker, so this is not `beginExternal`.
    loop.state.pool_inflight += 1;
    thread_pool.submit(&lw.work);
}

pub fn cancel(loop: *Loop, internal: *Internal) void {
    const thread_pool = loop.thread_pool orelse return;
    thread_pool.cancel(&internal.linked_work.work);
}

fn work(w: *Work) void {
    const lw: *DelegatedWork = @fieldParentPtr("work", w);
    resolve(lw.linked_context.linked.cast(NetLookup));
}

/// Resolves `op` on the calling thread and sets its result.
pub fn resolve(op: *NetLookup) void {
    if (lookup(op)) |result| {
        op.c.setResult(.net_lookup, result);
    } else |err| {
        op.c.setError(err);
    }
}

fn lookup(op: *NetLookup) NetLookup.Error!NetLookup.Result {
    var name_buf: [dns.max_name_len + 1]u8 = undefined;
    const name = dns.nameZ(&name_buf, op.name) orelse return error.UnknownHostName;
    var port_buf: [6]u8 = undefined;
    const port = dns.portZ(&port_buf, op.port);

    var hints: net.addrinfo = std.mem.zeroes(net.addrinfo);
    hints.family = dns.familyHint(op.family);
    hints.socktype = net.SOCK.STREAM;
    hints.protocol = net.IPPROTO.TCP;
    if (op.canonical_name_buffer != null) hints.flags.CANONNAME = true;

    var head: ?*net.addrinfo = null;
    net.getaddrinfo(name.ptr, port.ptr, &hints, &head) catch |err| return switch (err) {
        error.ServiceNotAvailable => error.ServiceUnavailable,
        error.InvalidFlags, error.SocketTypeNotSupported => error.Unexpected,
        else => |e| e,
    };
    defer if (head) |h| net.freeaddrinfo(h);

    var result: NetLookup.Result = .{ .count = 0, .canonical_name = null };
    if (head) |h| {
        if (h.canonname) |cname| result.canonical_name = dns.storeCanonicalName(op, std.mem.sliceTo(cname, 0));
    }
    var it = head;
    while (it) |info| : (it = info.next) {
        const addr = info.addr orelse continue;
        if (!dns.appendAddress(op, &result.count, @ptrCast(addr), @intCast(info.addrlen))) break;
    }
    return result;
}
