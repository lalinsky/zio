// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! `GetAddrInfoExW` with a completion routine. Windows resolves on a system
//! thread and calls the routine there, which hands the lookup back to its
//! loop as an external completion. No pool thread is held while it runs.

const std = @import("std");
const Loop = @import("../loop.zig").Loop;
const net = @import("../../os/net.zig");
const windows = @import("../../os/windows.zig");
const dns = @import("root.zig");
const NetLookup = dns.NetLookup;

const ADDRINFOEXW = windows.ADDRINFOEXW;

/// What `GetAddrInfoExW` reports for a lookup ended by `GetAddrInfoExCancel`.
const WSA_E_CANCELLED: u32 = 10111;

pub const Internal = struct {
    overlapped: windows.OVERLAPPED = undefined,
    cancel_handle: windows.HANDLE = undefined,
    head: ?*ADDRINFOEXW = null,
    loop: *Loop = undefined,
    /// Keeps `GetAddrInfoExCancel` and the completion routine apart, so the
    /// cancel never uses a handle Windows retired when the routine returned.
    cancel_state: std.atomic.Value(CancelState) = .init(.idle),
    /// The thread inside `GetAddrInfoExCancel`, in case Windows runs the
    /// routine from within that call.
    cancel_thread: std.Thread.Id = undefined,
    /// Windows may read the name, service and hints until the lookup completes.
    name: [dns.max_name_len + 1]u16 = undefined,
    port: [6]u16 = undefined,
    hints: ADDRINFOEXW = undefined,
};

const CancelState = enum(u8) {
    /// Neither the cancel nor the routine has claimed the handle.
    idle,
    /// `GetAddrInfoExCancel` is running; the routine waits for it to return.
    canceling,
    /// The routine is done with the lookup; a cancel no longer touches it.
    done,
};

pub fn start(loop: *Loop, op: *NetLookup) void {
    net.ensureWSAInitialized();
    op.internal = .{ .loop = loop };
    const internal = &op.internal;

    if (op.name.len > dns.max_name_len or std.mem.findScalar(u8, op.name, 0) != null) {
        return finish(loop, op, error.UnknownHostName);
    }
    const name_len = std.unicode.utf8ToUtf16Le(&internal.name, op.name) catch return finish(loop, op, error.UnknownHostName);
    internal.name[name_len] = 0;
    var port_buf: [6]u8 = undefined;
    const port = dns.portZ(&port_buf, op.port);
    for (port, 0..) |ch, i| internal.port[i] = ch;
    internal.port[port.len] = 0;

    const hints = &internal.hints;
    hints.* = std.mem.zeroes(ADDRINFOEXW);
    hints.ai_family = dns.familyHint(op.family);
    hints.ai_socktype = net.SOCK.STREAM;
    hints.ai_protocol = net.IPPROTO.TCP;
    if (op.canonical_name_buffer != null) hints.ai_flags = @bitCast(windows.AI{ .CANONNAME = true });

    internal.overlapped = std.mem.zeroes(windows.OVERLAPPED);
    const rc = windows.GetAddrInfoExW(
        @ptrCast(&internal.name),
        @ptrCast(&internal.port),
        windows.NS_DNS,
        null,
        hints,
        &internal.head,
        null,
        &internal.overlapped,
        completionRoutine,
        &internal.cancel_handle,
    );
    if (rc == windows.WSA_IO_PENDING) {
        // The routine may already be running, but it cannot hand the lookup
        // back to this loop before this thread processes completions.
        loop.beginExternal();
        return;
    }
    // Done without the routine: an immediate answer or failure.
    if (rc == 0) {
        setResult(op);
    } else {
        op.c.setError(winsockToError(rc));
    }
    loop.state.markCompleted(&op.c);
}

pub fn cancel(_: *Loop, op: *NetLookup) void {
    const internal = &op.internal;
    internal.cancel_thread = std.Thread.getCurrentId();
    // Already done: the routine has returned or is about to, and the handle
    // may be retired.
    if (internal.cancel_state.cmpxchgStrong(.idle, .canceling, .acq_rel, .monotonic) != null) return;
    _ = windows.GetAddrInfoExCancel(&internal.cancel_handle);
    // Fails only when the routine ran inside the call and already finished.
    _ = internal.cancel_state.cmpxchgStrong(.canceling, .idle, .release, .monotonic);
}

fn finish(loop: *Loop, op: *NetLookup, err: NetLookup.Error) void {
    op.c.setError(err);
    loop.state.markCompleted(&op.c);
}

fn completionRoutine(err: u32, _: u32, overlapped: ?*windows.OVERLAPPED) callconv(.winapi) void {
    const internal: *Internal = @fieldParentPtr("overlapped", overlapped.?);
    const op: *NetLookup = @fieldParentPtr("internal", internal);
    const loop = internal.loop;
    if (err == 0) {
        setResult(op);
    } else if (err == WSA_E_CANCELLED) {
        if (internal.head) |h| windows.FreeAddrInfoExW(h);
        op.c.setError(error.Canceled);
    } else {
        if (internal.head) |h| windows.FreeAddrInfoExW(h);
        op.c.setError(winsockToError(err));
    }
    claimHandle(internal);
    // The lookup may be freed once handed back.
    loop.finishExternal(&op.c);
}

/// Marks the lookup done, first waiting out a `GetAddrInfoExCancel` running
/// on another thread: Windows retires the handle once the routine returns.
/// A cancel on this same thread means Windows called the routine from inside
/// it, and waiting would never end.
fn claimHandle(internal: *Internal) void {
    while (true) {
        const state = internal.cancel_state.cmpxchgWeak(.idle, .done, .acquire, .acquire) orelse return;
        if (state == .canceling and internal.cancel_thread == std.Thread.getCurrentId()) {
            internal.cancel_state.store(.done, .release);
            return;
        }
        std.atomic.spinLoopHint();
    }
}

/// Copies the answer into the caller's buffers, frees it, and sets the result.
fn setResult(op: *NetLookup) void {
    const head = op.internal.head;
    defer if (head) |h| windows.FreeAddrInfoExW(h);

    var result: NetLookup.Result = .{ .count = 0, .canonical_name = null };
    if (head) |h| {
        if (h.ai_canonname) |cname_w| {
            const name_w = std.mem.sliceTo(cname_w, 0);
            var buf: [3 * (dns.max_name_len + 1)]u8 = undefined;
            if (name_w.len <= dns.max_name_len) {
                if (std.unicode.utf16LeToUtf8(&buf, name_w)) |len| {
                    result.canonical_name = dns.storeCanonicalName(op, buf[0..len]);
                } else |_| {}
            }
        }
    }
    var it = head;
    while (it) |info| : (it = info.ai_next) {
        const addr = info.ai_addr orelse continue;
        if (!dns.appendAddress(op, &result.count, @ptrCast(addr), info.ai_addrlen)) break;
    }
    op.c.setResult(.net_lookup, result);
}

fn winsockToError(err: i64) NetLookup.Error {
    const code = std.math.cast(u16, err) orelse return error.Unexpected;
    const wsa_err: windows.WinsockError = @fromBackingInt(code);
    return switch (wsa_err) {
        .EAFNOSUPPORT => error.AddressFamilyUnsupported,
        .NO_DATA => error.UnknownHostName,
        .NO_RECOVERY => error.NameServerFailure,
        .NOTINITIALISED => error.SystemResources,
        .TRY_AGAIN => error.TemporaryNameServerFailure,
        .TYPE_NOT_FOUND => error.ServiceUnavailable,
        .NOT_ENOUGH_MEMORY => error.SystemResources,
        .HOST_NOT_FOUND => error.UnknownHostName,
        else => error.Unexpected,
    };
}
