// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! Whole-file operations driven by the loop.
//!
//! `FileReadAll` opens a file, reads it to the end and closes it as one
//! operation. It never reaches the I/O backend: a single thread-pool job does
//! the whole sequence, so a backend without native file I/O pays one round
//! trip instead of one per step. Without a loop (`executeBlocking`) the same
//! sequence runs on the calling thread.

const std = @import("std");
const completion_mod = @import("completion.zig");
const Completion = completion_mod.Completion;
const Cancelable = completion_mod.Cancelable;
const Work = completion_mod.Work;
const DelegatedWork = completion_mod.DelegatedWork;
const Loop = @import("loop.zig").Loop;
const fs = @import("../os/fs.zig");
const os = @import("../os/root.zig");
const ReadBuf = @import("buf.zig").ReadBuf;

/// Reads the file at `path`, relative to `dir`, into memory from `allocator`.
///
/// The result's `data` belongs to the caller, who frees it with the same
/// allocator. On error nothing stays allocated. To read into a buffer the
/// caller already has, pass a `std.heap.FixedBufferAllocator` over it.
///
/// With a loop, the allocator is called from a thread-pool thread while the
/// operation runs, so it must not be one that only the submitting thread may
/// use.
pub const FileReadAll = struct {
    c: Completion,
    result_private_do_not_touch: Result = undefined,
    linked_work: DelegatedWork = .{},

    dir: fs.fd_t,
    path: []const u8,
    allocator: std.mem.Allocator,
    /// Fails with `error.StreamTooLong` once the file holds more than this
    /// many bytes.
    limit: std.Io.Limit,

    pub const Result = struct {
        /// The file's contents, allocated with `allocator`.
        data: []u8,
        /// The file's metadata, taken after it was opened and before it was
        /// read.
        stat: fs.FileStatInfo,
    };

    pub const Error = fs.FileOpenError || fs.FileReadError || error{ OutOfMemory, StreamTooLong } || Cancelable;

    pub const Options = struct {
        dir: fs.fd_t,
        path: []const u8,
        allocator: std.mem.Allocator,
        limit: std.Io.Limit = .unlimited,
    };

    pub fn init(options: Options) FileReadAll {
        return .{
            .c = .init(.file_read_all),
            .dir = options.dir,
            .path = options.path,
            .allocator = options.allocator,
            .limit = options.limit,
        };
    }

    pub fn getResult(self: *const FileReadAll) Error!Result {
        return self.c.getResult(.file_read_all);
    }
};

/// Starts the operation. Called by `Loop.add` on the loop's thread.
pub fn start(loop: *Loop, op: *FileReadAll) void {
    const thread_pool = loop.thread_pool orelse {
        op.c.setError(error.Unexpected);
        loop.state.markCompleted(&op.c);
        return;
    };
    const lw = &op.linked_work;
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
/// thread. A job still queued is dropped; a running one stops at its next
/// interruptible syscall, then closes the file and frees what it read.
pub fn cancel(loop: *Loop, op: *FileReadAll) void {
    loop.cancelLinkedWork(&op.c, &op.linked_work);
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

/// The smallest step the buffer grows by when the size is unknown or wrong.
const min_grow = 4096;

fn readAll(op: *FileReadAll) FileReadAll.Error!FileReadAll.Result {
    const allocator = op.allocator;
    const limit = op.limit.toInt() orelse std.math.maxInt(usize);

    const fd = try fs.openat(op.dir, op.path, .{});
    defer fs.close(fd) catch {};
    const info = fs.fstat(fd) catch |err| return switch (err) {
        // Cannot happen for a file just opened.
        error.InvalidFileDescriptor => error.Unexpected,
        else => |e| e,
    };
    if (info.kind == .directory) return error.IsDir;

    // Trust the size of a regular file for the first allocation. Others,
    // and files in /proc and /sys, report 0 and grow as they are read.
    const size_hint: usize = if (info.kind == .file) std.math.cast(usize, info.size) orelse limit else 0;

    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    try list.ensureTotalCapacityPrecise(allocator, @min(size_hint, limit));

    while (true) {
        if (list.items.len == list.capacity) {
            // Full: read one byte aside to tell the end of the file from a
            // file that grew or did not report its size, so an exact-size
            // buffer never has to grow.
            var probe: [1]u8 = undefined;
            if (try readSome(fd, &probe) == 0) break;
            if (list.items.len >= limit) return error.StreamTooLong;
            const grow = @max(list.capacity, min_grow);
            try list.ensureTotalCapacityPrecise(allocator, list.capacity +| @min(grow, limit - list.items.len));
            list.appendAssumeCapacity(probe[0]);
            continue;
        }
        const n = try readSome(fd, list.unusedCapacitySlice());
        if (n == 0) break;
        list.items.len += n;
    }

    // An empty list has no allocation, and its slice an undefined pointer.
    if (list.capacity == 0) return .{ .data = &.{}, .stat = info };
    return .{ .data = try list.toOwnedSlice(allocator), .stat = info };
}

fn readSome(fd: fs.fd_t, buffer: []u8) fs.FileReadError!usize {
    var iov: [1]os.iovec = undefined;
    return fs.readv(fd, ReadBuf.fromSlice(buffer[0..@min(buffer.len, fs.max_rw_count)], &iov).iovecs);
}
