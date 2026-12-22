// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! Whole-file operations driven by the loop.
//!
//! `FileReadAll` opens a file, reads it to the end and closes it as one
//! operation. It never reaches the I/O backend directly. The loop picks a
//! route when the operation starts:
//!
//!   - `native`: open, stat, reads and close as child completions, on a
//!     backend that reads files itself (io_uring, IOCP). Each child goes
//!     wherever the loop sends it: on IOCP the open, stat and close still
//!     take the thread pool, but the reads do not.
//!   - `thread_pool`: the whole sequence as one thread-pool job, so a backend
//!     that would send every step to the pool pays one round trip instead of
//!     one per step.
//!
//! Without a loop (`executeBlocking`) the sequence runs on the calling thread.

const std = @import("std");
const completion_mod = @import("completion.zig");
const Completion = completion_mod.Completion;
const Cancelable = completion_mod.Cancelable;
const Work = completion_mod.Work;
const DelegatedWork = completion_mod.DelegatedWork;
const FileOpen = completion_mod.FileOpen;
const FileStat = completion_mod.FileStat;
const FileReadStreaming = completion_mod.FileReadStreaming;
const FileClose = completion_mod.FileClose;
const Backend = @import("backend.zig").Backend;
const Loop = @import("loop.zig").Loop;
const fs = @import("../os/fs.zig");
const os = @import("../os/root.zig");
const ReadBuf = @import("buf.zig").ReadBuf;

/// Reads the file at `path`, relative to `dir`, into memory from `allocator`.
///
/// The result's `data` belongs to the caller, who frees it with the same
/// allocator. On error nothing stays allocated. To read into a buffer the
/// caller already has, pass a `std.heap.FixedBufferAllocator` over it and
/// set `limit` to the buffer's length. Without the limit, a file that reports
/// no size (in /proc or /sys) grows the buffer in 4 KiB steps and can fail
/// with `error.OutOfMemory` even though it fits.
///
/// With a loop, the allocator is called from the loop's thread or from a
/// thread-pool thread while the operation runs, so it must not be one that
/// only the submitting thread may use.
pub const FileReadAll = struct {
    c: Completion,
    result_private_do_not_touch: Result = undefined,
    internal: Internal = .{},

    dir: fs.fd_t,
    path: []const u8,
    allocator: std.mem.Allocator,
    /// Fails with `error.StreamTooLong` once the file holds more than this
    /// many bytes.
    limit: std.Io.Limit,
    /// The `stat` of an earlier result. If the file is still the same one, with
    /// the same size and modification time, it is not read and the operation
    /// fails with `error.NotModified`.
    known_stat: ?fs.FileStatInfo,

    pub const Result = struct {
        /// The file's contents, allocated with `allocator`.
        data: []u8,
        /// The file's metadata, taken after it was opened and before it was
        /// read.
        stat: fs.FileStatInfo,
    };

    pub const Error = fs.FileOpenError || fs.FileReadError || error{ OutOfMemory, StreamTooLong, NotModified } || Cancelable;

    pub const Options = struct {
        dir: fs.fd_t,
        path: []const u8,
        allocator: std.mem.Allocator,
        limit: std.Io.Limit = .unlimited,
        known_stat: ?fs.FileStatInfo = null,
    };

    pub fn init(options: Options) FileReadAll {
        return .{
            .c = .init(.file_read_all),
            .dir = options.dir,
            .path = options.path,
            .allocator = options.allocator,
            .limit = options.limit,
            .known_stat = options.known_stat,
        };
    }

    pub fn getResult(self: *const FileReadAll) Error!Result {
        return self.c.getResult(.file_read_all);
    }
};

pub const Route = enum { native, thread_pool };

/// Whether to sequence the steps as child completions. A backend that reads
/// files itself does; elsewhere only one that does every step itself would,
/// and `.maybe` is decided per loop when the operation starts.
pub const native_support: completion_mod.Support = blk: {
    if (Backend.supports_nonblocking_file_io) break :blk .yes;
    const ops = [_]completion_mod.Op{ .file_open, .file_stat, .file_read_streaming, .file_close };
    var support: completion_mod.Support = .yes;
    for (ops) |op| switch (Backend.capability(op)) {
        .no => break :blk completion_mod.Support.no,
        .maybe => support = .maybe,
        .yes => {},
    };
    break :blk support;
};

const Internal = struct {
    route: Route = .thread_pool,
    linked_work: DelegatedWork = .{},
    native: if (native_support == .no) void else Native = if (native_support == .no) {} else .{},
};

/// The state of the native route, between its child completions.
const Native = struct {
    /// One child runs at a time.
    child: union {
        open: FileOpen,
        stat: FileStat,
        read: FileReadStreaming,
        close: FileClose,
    } = undefined,
    /// The running child a cancel goes to. Null while closing, which always
    /// runs to the end.
    cancelable: ?*Completion = null,
    canceled: bool = false,
    fd: fs.fd_t = undefined,
    /// From the open, so the reads reach the OS the way the loop set the
    /// handle up for (on IOCP, overlapped through the port).
    streaming_route: completion_mod.StreamingRoute = undefined,
    stat: fs.FileStatInfo = undefined,
    buffer: Buffer = undefined,
    /// What to report once the file is closed.
    outcome: FileReadAll.Error!void = {},
};

/// Whether the loop reads files itself, without the thread pool.
pub fn readsNatively(loop: *Loop) bool {
    return switch (native_support) {
        .yes => true,
        .no => false,
        // Only the Linux backend that picks io_uring or epoll at run time.
        .maybe => loop.backend.selectedEngine() == .io_uring,
    };
}

/// Starts the operation. Called by `Loop.add` on the loop's thread.
pub fn start(loop: *Loop, op: *FileReadAll) void {
    if (readsNatively(loop)) {
        op.internal.route = .native;
        return nativeStart(loop, op);
    }
    op.internal.route = .thread_pool;
    const thread_pool = loop.thread_pool orelse {
        op.c.setError(error.Unexpected);
        loop.state.markCompleted(&op.c);
        return;
    };
    const lw = &op.internal.linked_work;
    lw.linked_context = .{ .loop = loop, .linked = &op.c };
    lw.work = Work.init(work, null);
    lw.work.completion_fn = Loop.loopLinkedWorkComplete;
    lw.work.completion_context = @ptrCast(&lw.linked_context);
    // Interrupts a read blocked on a FIFO or a device. Fresh for every run:
    // a cancel leaves the token canceled, and would fail a re-added op.
    lw.token = .{};
    lw.work.cancel_token = &lw.token;
    loop.state.pool_inflight += 1;
    thread_pool.submit(&lw.work);
}

/// Cancels a running operation. Called by the loop's cancel pass on its
/// thread. The file is still closed and what was read freed; the operation
/// completes as canceled unless it finished first.
pub fn cancel(loop: *Loop, op: *FileReadAll) void {
    switch (op.internal.route) {
        // A job still queued is dropped; a running one stops at its next
        // interruptible syscall.
        .thread_pool => loop.cancelLinkedWork(&op.c, &op.internal.linked_work),
        .native => if (native_support != .no) {
            const native = &op.internal.native;
            native.canceled = true;
            if (native.cancelable) |child| loop.cancel(child);
        },
    }
}

/// Runs the operation on the calling thread, without a loop.
pub fn executeBlocking(c: *Completion) void {
    run(c.cast(FileReadAll));
}

fn work(w: *Work) void {
    const lw: *DelegatedWork = @fieldParentPtr("work", w);
    run(lw.linked_context.linked.cast(FileReadAll));
}

fn run(op: *FileReadAll) void {
    if (readAll(op)) |result| {
        op.c.setResult(.file_read_all, result);
    } else |err| {
        op.c.setError(err);
    }
}

fn readAll(op: *FileReadAll) FileReadAll.Error!FileReadAll.Result {
    const fd = try fs.openat(op.dir, op.path, .{});
    defer fs.close(fd) catch {};
    const info = fs.fstat(fd) catch |err| return statError(err);
    if (isKnown(op, info)) return error.NotModified;

    var buffer: Buffer = try .init(op, info);
    errdefer buffer.deinit();
    while (true) {
        const n = try fs.readv(fd, ReadBuf.fromSlice(buffer.next(), &buffer.iov_storage).iovecs);
        // As on the native route: a canceled read with more to come reports
        // the cancel, not the limit. The read itself may have taken it in.
        if (n > 0) try os.syscall_cancel.checkCanceled();
        if (try buffer.advance(n)) break;
    }
    return .{ .data = try buffer.finish(), .stat = info };
}

/// Whether the caller already has this version of the file.
fn isKnown(op: *const FileReadAll, info: fs.FileStatInfo) bool {
    const known = op.known_stat orelse return false;
    return info.inode == known.inode and info.size == known.size and info.mtime == known.mtime;
}

fn statError(err: fs.FileStatError) FileReadAll.Error {
    return switch (err) {
        // Cannot happen for a file just opened.
        error.InvalidFileDescriptor => error.Unexpected,
        else => |e| e,
    };
}

// -- Native route --------------------------------------------------------------

fn nativeStart(loop: *Loop, op: *FileReadAll) void {
    if (native_support == .no) unreachable;
    const native = &op.internal.native;
    native.* = .{};
    native.child = .{ .open = .init(op.dir, op.path, .{}) };
    addChild(loop, op, &native.child.open.c, onOpened, true);
}

/// Starts the next child. `cancelable` says whether a cancel may reach it.
/// Nothing touches the operation after `addInternal`: a child that finishes
/// inside it can complete the operation, and its owner may then free it.
fn addChild(loop: *Loop, op: *FileReadAll, child: *Completion, callback: *const fn (*Loop, *Completion) void, cancelable: bool) void {
    child.userdata = op;
    child.callback = callback;
    op.internal.native.cancelable = if (cancelable) child else null;
    loop.addInternal(child);
}

fn parentOf(child: *Completion) *FileReadAll {
    return @ptrCast(@alignCast(child.userdata.?));
}

fn onOpened(loop: *Loop, child: *Completion) void {
    const op = parentOf(child);
    const native = &op.internal.native;
    native.cancelable = null;
    const opened = native.child.open.getResult() catch |err| return nativeFinish(loop, op, err);
    native.fd = opened.fd;
    native.streaming_route = opened.streaming_route;
    if (native.canceled) return closeWith(loop, op, error.Canceled);
    native.child = .{ .stat = .init(native.fd, null, .{}) };
    addChild(loop, op, &native.child.stat.c, onStat, true);
}

fn onStat(loop: *Loop, child: *Completion) void {
    const op = parentOf(child);
    const native = &op.internal.native;
    native.cancelable = null;
    native.stat = native.child.stat.getResult() catch |err| return closeWith(loop, op, statError(err));
    if (native.canceled) return closeWith(loop, op, error.Canceled);
    if (isKnown(op, native.stat)) return closeWith(loop, op, error.NotModified);
    native.buffer = Buffer.init(op, native.stat) catch |err| return closeWith(loop, op, err);
    readNext(loop, op);
}

fn readNext(loop: *Loop, op: *FileReadAll) void {
    const native = &op.internal.native;
    native.child = .{ .read = .init(native.fd, .fromSlice(native.buffer.next(), &native.buffer.iov_storage)) };
    native.child.read.streaming_route = native.streaming_route;
    addChild(loop, op, &native.child.read.c, onRead, true);
}

fn onRead(loop: *Loop, child: *Completion) void {
    const op = parentOf(child);
    const native = &op.internal.native;
    native.cancelable = null;
    const n = native.child.read.getResult() catch |err| return failRead(loop, op, err);
    // Before `advance`, which may grow the buffer or fail at the limit: a
    // canceled read with more to come reports the cancel. One that hit the
    // end of the file has finished and keeps its result.
    if (n > 0 and native.canceled) return failRead(loop, op, error.Canceled);
    const done = native.buffer.advance(n) catch |err| return failRead(loop, op, err);
    if (!done) return readNext(loop, op);
    const data = native.buffer.finish() catch |err| return failRead(loop, op, err);
    op.result_private_do_not_touch = .{ .data = data, .stat = native.stat };
    closeWith(loop, op, {});
}

fn failRead(loop: *Loop, op: *FileReadAll, err: FileReadAll.Error) void {
    op.internal.native.buffer.deinit();
    closeWith(loop, op, err);
}

/// Closes the file, then completes with `outcome`. With a result, it is
/// already stored in the operation.
fn closeWith(loop: *Loop, op: *FileReadAll, outcome: FileReadAll.Error!void) void {
    const native = &op.internal.native;
    native.outcome = outcome;
    native.child = .{ .close = .init(native.fd) };
    // A close is never canceled: the descriptor would leak.
    addChild(loop, op, &native.child.close.c, onClosed, false);
}

fn onClosed(loop: *Loop, child: *Completion) void {
    const op = parentOf(child);
    // As on the thread-pool route, a failed close does not fail the read.
    nativeFinish(loop, op, op.internal.native.outcome);
}

fn nativeFinish(loop: *Loop, op: *FileReadAll, outcome: FileReadAll.Error!void) void {
    if (outcome) |_| {
        op.c.setResult(.file_read_all, op.result_private_do_not_touch);
    } else |err| {
        op.c.setError(err);
    }
    loop.state.markCompleted(&op.c);
}

// -- Buffer --------------------------------------------------------------------

/// The smallest step the buffer grows by when the size is unknown or wrong.
const min_grow = 4096;

/// The read-to-the-end loop shared by both routes: where the next read goes,
/// and what its count means.
const Buffer = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(u8) = .empty,
    limit: usize,
    /// Read aside when the list is full, to tell the end of the file from a
    /// file that grew or did not report its size, so an exact-size buffer
    /// never has to grow.
    probe: [1]u8 = undefined,
    iov_storage: [1]os.iovec = undefined,

    fn init(op: *const FileReadAll, info: fs.FileStatInfo) FileReadAll.Error!Buffer {
        if (info.kind == .directory) return error.IsDir;
        var self: Buffer = .{
            .allocator = op.allocator,
            .limit = op.limit.toInt() orelse std.math.maxInt(usize),
        };
        // Trust the size of a regular file for the first allocation. Others,
        // and files in /proc and /sys, report 0 and grow as they are read.
        const size_hint: usize = if (info.kind == .file) std.math.cast(usize, info.size) orelse self.limit else 0;
        try self.list.ensureTotalCapacityPrecise(self.allocator, @min(size_hint, self.limit));
        return self;
    }

    fn deinit(self: *Buffer) void {
        self.list.deinit(self.allocator);
    }

    fn full(self: *const Buffer) bool {
        return self.list.items.len == self.list.capacity;
    }

    /// Where the next read goes.
    fn next(self: *Buffer) []u8 {
        if (self.full()) return &self.probe;
        const free = self.list.unusedCapacitySlice();
        return free[0..@min(free.len, fs.max_rw_count)];
    }

    /// Takes in a read of `n` bytes into `next()`. True at the end of the file.
    fn advance(self: *Buffer, n: usize) FileReadAll.Error!bool {
        if (n == 0) return true;
        if (!self.full()) {
            self.list.items.len += n;
            return false;
        }
        if (self.list.items.len >= self.limit) return error.StreamTooLong;
        const grow = @max(self.list.capacity, min_grow);
        try self.list.ensureTotalCapacityPrecise(self.allocator, self.list.capacity +| @min(grow, self.limit - self.list.items.len));
        self.list.appendAssumeCapacity(self.probe[0]);
        return false;
    }

    /// Hands over the data. On failure the list still owns it.
    fn finish(self: *Buffer) FileReadAll.Error![]u8 {
        // An empty list has no allocation, and its slice an undefined pointer.
        if (self.list.capacity == 0) return &.{};
        return self.list.toOwnedSlice(self.allocator);
    }
};
