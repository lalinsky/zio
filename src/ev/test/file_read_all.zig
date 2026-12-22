const std = @import("std");
const builtin = @import("builtin");
const ev = @import("../root.zig");
const os = @import("../../os/root.zig");
const executeBlocking = @import("../blocking.zig").executeBlocking;
const file_mod = @import("../file.zig");
const ev_backend = @import("../backend.zig");

const LoopFixture = struct {
    thread_pool: ev.ThreadPool,
    loop: ev.Loop,

    fn init(self: *LoopFixture) !void {
        try self.thread_pool.init(.{ .min_threads = 1, .max_threads = 2 });
        errdefer self.thread_pool.deinit();
        try self.loop.init(.{ .thread_pool = &self.thread_pool });
    }

    fn deinit(self: *LoopFixture) void {
        // Completion callbacks wake the loop, so stop the workers first.
        self.thread_pool.stop();
        self.loop.deinit();
        self.thread_pool.deinit();
    }

    fn readAll(self: *LoopFixture, op: *ev.FileReadAll) !void {
        self.loop.add(&op.c);
        try self.loop.run();
        try std.testing.expectEqual(.dead, op.c.loadState().phase);
    }
};

/// A file in the working directory, removed again by `deinit`.
const TestFile = struct {
    path: []const u8,

    fn create(path: []const u8, contents: []const u8) !TestFile {
        const fd = try os.fs.createat(os.fs.cwd(), path, .{ .truncate = true, .mode = 0o644 });
        defer os.fs.close(fd) catch {};
        var written: usize = 0;
        while (written < contents.len) {
            var iov: [1]os.iovec_const = undefined;
            const buf = ev.WriteBuf.fromSlice(contents[written..], &iov);
            written += try os.fs.pwritev(fd, buf.iovecs, written);
        }
        return .{ .path = path };
    }

    fn deinit(self: TestFile) void {
        os.fs.dirDeleteFile(os.fs.cwd(), self.path) catch {};
    }
};

test "FileReadAll: reads a whole file" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    var contents: [10000]u8 = undefined;
    for (&contents, 0..) |*b, i| b.* = @truncate(i *% 31);
    const file = try TestFile.create("test-read-all.bin", &contents);
    defer file.deinit();

    var op = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = file.path, .allocator = std.testing.allocator });
    try f.readAll(&op);
    const result = try op.getResult();
    defer std.testing.allocator.free(result.data);
    try std.testing.expectEqualSlices(u8, &contents, result.data);
    try std.testing.expectEqual(contents.len, result.stat.size);
    try std.testing.expectEqual(.file, result.stat.kind);
}

test "FileReadAll: an empty file" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    const file = try TestFile.create("test-read-all-empty.bin", "");
    defer file.deinit();

    var op = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = file.path, .allocator = std.testing.allocator });
    try f.readAll(&op);
    const result = try op.getResult();
    defer std.testing.allocator.free(result.data);
    try std.testing.expectEqual(0, result.data.len);
}

test "FileReadAll: the limit" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    const file = try TestFile.create("test-read-all-limit.txt", "0123456789");
    defer file.deinit();

    // Exactly at the limit is fine.
    var at = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = file.path, .allocator = std.testing.allocator, .limit = .limited(10) });
    try f.readAll(&at);
    const result = try at.getResult();
    defer std.testing.allocator.free(result.data);
    try std.testing.expectEqualStrings("0123456789", result.data);

    // One byte over is not, and nothing stays allocated.
    var over = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = file.path, .allocator = std.testing.allocator, .limit = .limited(9) });
    try f.readAll(&over);
    try std.testing.expectError(error.StreamTooLong, over.getResult());
}

test "FileReadAll: into a fixed buffer of the exact size" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    const file = try TestFile.create("test-read-all-fixed.txt", "hello, world");
    defer file.deinit();

    var buffer: [12]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buffer);
    var op = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = file.path, .allocator = fba.allocator() });
    try f.readAll(&op);
    const result = try op.getResult();
    try std.testing.expectEqualStrings("hello, world", result.data);
    try std.testing.expectEqual(@as([*]u8, &buffer), result.data.ptr);

    // A buffer one byte short runs out of memory.
    var short: [11]u8 = undefined;
    var short_fba: std.heap.FixedBufferAllocator = .init(&short);
    var op_short = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = file.path, .allocator = short_fba.allocator() });
    try f.readAll(&op_short);
    try std.testing.expectError(error.OutOfMemory, op_short.getResult());
}

test "FileReadAll: a file that reports no size" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    // procfs reports a size of 0 for files that are not empty.
    var op = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = "/proc/self/status", .allocator = std.testing.allocator });
    try f.readAll(&op);
    const result = try op.getResult();
    defer std.testing.allocator.free(result.data);
    try std.testing.expectEqual(0, result.stat.size);
    try std.testing.expect(std.mem.startsWith(u8, result.data, "Name:"));
}

test "FileReadAll: a file that was not modified is not read" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    const path = "test-read-all-known.txt";
    const file = try TestFile.create(path, "first");
    defer file.deinit();

    var op = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = path, .allocator = std.testing.allocator });
    try f.readAll(&op);
    const first = try op.getResult();
    defer std.testing.allocator.free(first.data);

    // The allocator shows that nothing is read.
    const options: ev.FileReadAll.Options = .{ .dir = os.fs.cwd(), .path = path, .allocator = std.testing.failing_allocator, .known_stat = first.stat };
    op = .init(options);
    try f.readAll(&op);
    try std.testing.expectError(error.NotModified, op.getResult());
    op = .init(options);
    executeBlocking(&op.c);
    try std.testing.expectError(error.NotModified, op.getResult());

    // Any difference has the file read.
    var others: [3]os.fs.FileStatInfo = @splat(first.stat);
    others[0].inode +%= 1;
    others[1].size += 1;
    others[2].mtime -= 1;
    for (others) |other| {
        op = .init(.{ .dir = os.fs.cwd(), .path = path, .allocator = std.testing.allocator, .known_stat = other });
        try f.readAll(&op);
        const result = try op.getResult();
        defer std.testing.allocator.free(result.data);
        try std.testing.expectEqualStrings("first", result.data);
    }

    _ = try TestFile.create(path, "second version");
    op = .init(.{ .dir = os.fs.cwd(), .path = path, .allocator = std.testing.allocator, .known_stat = first.stat });
    try f.readAll(&op);
    const second = try op.getResult();
    defer std.testing.allocator.free(second.data);
    try std.testing.expectEqualStrings("second version", second.data);
}

test "FileReadAll: errors" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    var missing = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = "test-read-all-does-not-exist", .allocator = std.testing.allocator });
    try f.readAll(&missing);
    try std.testing.expectError(error.FileNotFound, missing.getResult());

    var dir = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = ".", .allocator = std.testing.allocator });
    try f.readAll(&dir);
    try std.testing.expectError(error.IsDir, dir.getResult());
}

test "FileReadAll: cancel before start" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    var op = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = "test-read-all-does-not-exist", .allocator = std.testing.allocator });
    f.loop.cancel(&op.c);
    try f.readAll(&op);
    try std.testing.expectError(error.Canceled, op.getResult());
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "FileReadAll: cancel a read blocked on a FIFO, then reuse the op" {
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest;

    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    const path = "test-read-all.fifo";
    _ = std.c.unlink(path);
    try std.testing.expectEqual(0, mkfifo(path, 0o600));
    defer _ = std.c.unlink(path);

    // Hold a writer open so the open completes and the read blocks.
    const holder_r = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0);
    defer _ = std.posix.system.close(holder_r);
    const holder_w = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true }, 0);
    defer _ = std.posix.system.close(holder_w);

    var op = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = path, .allocator = std.testing.allocator });
    f.loop.add(&op.c);

    var timer: ev.Timer = .init(.{ .duration = .fromMilliseconds(50) });
    timer.c.userdata = &op;
    timer.c.callback = struct {
        fn cb(loop: *ev.Loop, c: *ev.Completion) void {
            const target: *ev.FileReadAll = @ptrCast(@alignCast(c.userdata.?));
            loop.cancel(&target.c);
        }
    }.cb;
    f.loop.add(&timer.c);

    try f.loop.run();
    try std.testing.expectError(error.Canceled, op.getResult());

    // The canceled run must not leak into the next one.
    const file = try TestFile.create("test-read-all-reuse.txt", "second run");
    defer file.deinit();
    op.path = file.path;
    try f.readAll(&op);
    const result = try op.getResult();
    defer std.testing.allocator.free(result.data);
    try std.testing.expectEqualStrings("second run", result.data);
}

test "FileReadAll: without a loop" {
    const file = try TestFile.create("test-read-all-blocking.txt", "no loop here");
    defer file.deinit();

    var op = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = file.path, .allocator = std.testing.allocator });
    executeBlocking(&op.c);
    const result = try op.getResult();
    defer std.testing.allocator.free(result.data);
    try std.testing.expectEqualStrings("no loop here", result.data);
}

test "FileReadAll: takes the native route where the backend has one" {
    var f: LoopFixture = undefined;
    try f.init();
    defer f.deinit();

    const file = try TestFile.create("test-read-all-route.txt", "route");
    defer file.deinit();

    var op = ev.FileReadAll.init(.{ .dir = os.fs.cwd(), .path = file.path, .allocator = std.testing.allocator });
    try f.readAll(&op);
    const result = try op.getResult();
    defer std.testing.allocator.free(result.data);
    try std.testing.expectEqualStrings("route", result.data);

    // From the backend, not from `native_support`, so a wrong rule there
    // fails here. Backends that read files themselves sequence the steps,
    // even where the open, stat and close still go to the pool.
    const native = switch (comptime ev_backend.backend) {
        .io_uring, .iocp => true,
        .linux => f.loop.backend.selectedEngine() == .io_uring,
        .epoll, .poll, .kqueue => false,
    };
    try std.testing.expectEqual(if (native) file_mod.Route.native else file_mod.Route.thread_pool, op.internal.route);
}
