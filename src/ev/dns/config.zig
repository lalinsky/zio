// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! The resolver's view of /etc/hosts and /etc/resolv.conf.
//!
//! Every loop has a `Config` with both files parsed, so that a lookup does not
//! have to read them. Nothing checks the files in the background. A lookup asks
//! `Config.claimCheck` first, and when a check is due it runs a `ConfigLoad`
//! before it goes on. Lookups that come during that check use what is there.
//!
//! The parsed files never change. A lookup works on a `Snapshot`, which stays
//! valid when a newer version of a file is installed meanwhile.
//!
//! All of it belongs to the loop's thread.

const std = @import("std");
const completion_mod = @import("../completion.zig");
const Completion = completion_mod.Completion;
const FileStat = completion_mod.FileStat;
const FileReadAll = completion_mod.FileReadAll;
const Loop = @import("../loop.zig").Loop;
const fs = @import("../../os/fs.zig");
const log = @import("../../common.zig").log;
const Duration = @import("../../time.zig").Duration;
const Timestamp = @import("../../time.zig").Timestamp;
const Hosts = @import("../../dns/resolver/hosts.zig").Hosts;
const ResolvConf = @import("../../dns/resolver/resolvconf.zig").ResolvConf;
const address_order = @import("address_order.zig");
const dns = @import("root.zig");

const check_interval: Duration = .fromSeconds(5);
/// Block lists make for hosts files of several megabytes.
const max_file_size = 64 * 1024 * 1024;

/// One loop's parsed files.
pub const Config = struct {
    hosts: Source(Hosts) = .{ .path = "/etc/hosts" },
    resolv_conf: Source(ResolvConf) = .{ .path = "/etc/resolv.conf" },
    next_check: Timestamp = .zero,
    /// For `options rotate`.
    rotation: usize = 0,
    /// Not from a file, but kept for the same reason.
    routes: address_order.Routes = .{},

    /// Lookups that are still running keep their snapshots.
    pub fn deinit(self: *Config) void {
        if (self.hosts.current) |file| file.release();
        if (self.resolv_conf.current) |file| file.release();
    }

    /// Whether the caller has to run a `ConfigLoad` before `snapshot`. Until
    /// the files have been loaded once that is every caller. Later it is one
    /// caller per check interval.
    pub fn claimCheck(self: *Config, now: Timestamp) bool {
        const loaded = self.hosts.current != null and self.resolv_conf.current != null;
        if (loaded and now.value < self.next_check.value) return false;
        self.next_check = now.addDuration(check_interval);
        return true;
    }

    /// Which server a lookup asks first, if they take turns.
    pub fn nextRotation(self: *Config) usize {
        defer self.rotation +%= 1;
        return self.rotation;
    }

    /// The current files. The caller must release it.
    pub fn snapshot(self: *Config) Snapshot {
        return .{
            .hosts = self.hosts.current.?.acquire(),
            .resolv_conf = self.resolv_conf.current.?.acquire(),
        };
    }
};

pub const Snapshot = struct {
    hosts: *Parsed(Hosts),
    resolv_conf: *Parsed(ResolvConf),

    pub fn release(self: Snapshot) void {
        self.hosts.release();
        self.resolv_conf.release();
    }
};

/// A parsed file, freed with its last reference.
fn Parsed(comptime T: type) type {
    return struct {
        const Self = @This();

        value: T,
        refs: usize,
        allocator: std.mem.Allocator,

        /// Takes over `value`, also on failure.
        fn create(allocator: std.mem.Allocator, value: T) error{OutOfMemory}!*Self {
            const self = allocator.create(Self) catch |err| {
                var unused = value;
                unused.deinit();
                return err;
            };
            self.* = .{ .value = value, .refs = 1, .allocator = allocator };
            return self;
        }

        fn acquire(self: *Self) *Self {
            self.refs += 1;
            return self;
        }

        fn release(self: *Self) void {
            self.refs -= 1;
            if (self.refs > 0) return;
            self.value.deinit();
            self.allocator.destroy(self);
        }
    };
}

/// A file and its latest parsed version.
fn Source(comptime T: type) type {
    return struct {
        path: []const u8,
        current: ?*Parsed(T) = null,
        /// Identifies the version of the file in `current`. Null when that is
        /// not from the file but the fallback.
        stamp: ?Stamp = null,

        pub fn install(self: *@This(), file: *Parsed(T), stamp: ?Stamp) void {
            if (self.current) |old| old.release();
            self.current = file;
            self.stamp = stamp;
        }
    };
}

const Stamp = struct {
    inode: fs.ino_t,
    size: u64,
    mtime: i96,

    fn init(info: fs.FileStatInfo) Stamp {
        return .{ .inode = info.inode, .size = info.size, .mtime = info.mtime };
    }
};

pub fn parse(comptime T: type, allocator: std.mem.Allocator, data: []const u8) !*Parsed(T) {
    var reader: std.Io.Reader = .fixed(data);
    return .create(allocator, try T.parse(allocator, &reader));
}

/// What to use without a file: no hosts, and a name server on this machine.
fn fallback(comptime T: type, allocator: std.mem.Allocator) !*Parsed(T) {
    return .create(allocator, switch (T) {
        Hosts => .{ .arena = .init(allocator), .by_name = .empty },
        ResolvConf => try .default(allocator),
        else => comptime unreachable,
    });
}

/// Brings a loop's `Config` up to date, reading only files that have changed.
///
/// A file that cannot be read keeps its previous version, and one that is
/// missing or not ours to read is replaced by the fallback.
///
/// Follows the same rules as `UdpExchange`: `on_done` is called exactly once,
/// after a cancel as well, as the last thing and with nothing running anymore.
pub const ConfigLoad = struct {
    options: Options,
    hosts: FileLoad(Hosts),
    resolv_conf: FileLoad(ResolvConf),
    /// How many of the two are not done.
    running: usize,
    canceled: bool,

    pub const Outcome = enum {
        /// `Config.snapshot` can be used.
        ready,
        /// There is no memory for even the fallbacks.
        failed,
        canceled,
    };

    pub const Options = struct {
        userdata: ?*anyopaque,
        on_done: *const fn (loop: *Loop, load: *ConfigLoad) void,
        /// Must outlive the load.
        config: *Config,
    };

    pub fn start(self: *ConfigLoad, loop: *Loop, options: Options) void {
        if (!dns.resolver_supported) @compileError("the DNS resolver does not support this backend");
        self.options = options;
        self.canceled = false;
        self.running = 2;
        self.hosts.start(loop, self, &options.config.hosts);
        self.resolv_conf.start(loop, self, &options.config.resolv_conf);
    }

    /// Ends the load early. Must not be called after `on_done`.
    pub fn cancel(self: *ConfigLoad, loop: *Loop) void {
        if (self.canceled) return;
        self.canceled = true;
        // Has the next lookup check again.
        self.options.config.next_check = .zero;
        self.hosts.cancel(loop);
        self.resolv_conf.cancel(loop);
    }

    /// Valid from `on_done`.
    pub fn getOutcome(self: *const ConfigLoad) Outcome {
        if (self.canceled) return .canceled;
        const config = self.options.config;
        if (config.hosts.current == null or config.resolv_conf.current == null) return .failed;
        return .ready;
    }

    fn fileDone(self: *ConfigLoad, loop: *Loop) void {
        self.running -= 1;
        if (self.running == 0) self.options.on_done(loop, self);
    }
};

/// Checks one file, and reads it if it has changed.
fn FileLoad(comptime T: type) type {
    return struct {
        const Self = @This();

        parent: *ConfigLoad,
        source: *Source(T),
        step: union(enum) {
            stat: FileStat,
            read: FileReadAll,
            done,
        },

        fn start(self: *Self, loop: *Loop, parent: *ConfigLoad, source: *Source(T)) void {
            self.parent = parent;
            self.source = source;
            // Without a version to compare, go straight to reading.
            if (source.stamp == null) return self.read(loop);
            self.step = .{ .stat = .init(fs.cwd(), source.path, .{}) };
            self.addChild(loop, &self.step.stat.c, onStat);
        }

        fn cancel(self: *Self, loop: *Loop) void {
            switch (self.step) {
                .done => {},
                inline else => |*op| loop.cancel(&op.c),
            }
        }

        fn addChild(self: *Self, loop: *Loop, child: *Completion, callback: *const Completion.CallbackFn) void {
            child.userdata = self;
            child.callback = callback;
            loop.addInternal(child);
        }

        fn fromChild(loop: *Loop, child: *Completion) *Self {
            std.debug.assert(child.getLoop() == loop);
            return @ptrCast(@alignCast(child.userdata.?));
        }

        fn onStat(loop: *Loop, child: *Completion) void {
            const self = fromChild(loop, child);
            const info = self.step.stat.getResult() catch |err| {
                self.keepOrFallBack(loop, err);
                return self.done(loop);
            };
            if (self.parent.canceled or std.meta.eql(self.source.stamp, Stamp.init(info))) return self.done(loop);
            self.read(loop);
        }

        fn read(self: *Self, loop: *Loop) void {
            self.step = .{ .read = .init(.{
                .dir = fs.cwd(),
                .path = self.source.path,
                .allocator = loop.allocator,
                .limit = .limited(max_file_size),
            }) };
            self.addChild(loop, &self.step.read.c, onRead);
        }

        fn onRead(loop: *Loop, child: *Completion) void {
            const self = fromChild(loop, child);
            if (self.step.read.getResult()) |result| {
                defer loop.allocator.free(result.data);
                if (parse(T, loop.allocator, result.data)) |file| {
                    self.source.install(file, .init(result.stat));
                } else |err| {
                    self.keepOrFallBack(loop, err);
                }
            } else |err| {
                self.keepOrFallBack(loop, err);
            }
            self.done(loop);
        }

        /// Deals with a file there is no new version of.
        fn keepOrFallBack(self: *Self, loop: *Loop, err: anyerror) void {
            const source = self.source;
            switch (err) {
                error.Canceled => return,
                // Nothing for us to read, and that may well be on purpose.
                error.FileNotFound,
                error.NotDir,
                error.IsDir,
                error.SymLinkLoop,
                error.AccessDenied,
                error.PermissionDenied,
                => if (source.current != null and source.stamp == null) return,
                else => {
                    log.warn("dns: failed to load {s}: {}", .{ source.path, err });
                    if (source.current != null) return;
                },
            }
            const file = fallback(T, loop.allocator) catch |e| {
                log.warn("dns: failed to set up the defaults for {s}: {}", .{ source.path, e });
                return;
            };
            source.install(file, null);
        }

        fn done(self: *Self, loop: *Loop) void {
            self.step = .done;
            self.parent.fileDone(loop);
        }
    };
}

// -- Tests ---------------------------------------------------------------------

const os = @import("../../os/root.zig");
const ThreadPool = @import("../thread_pool.zig").ThreadPool;

const Fixture = struct {
    thread_pool: ThreadPool,
    loop: Loop,
    config: Config,
    load: ConfigLoad,
    done_count: usize,
    path_bufs: [2][64]u8,

    fn init(self: *Fixture, comptime name: []const u8) !void {
        try self.thread_pool.init(.{ .min_threads = 1, .max_threads = 2 });
        errdefer self.thread_pool.deinit();
        try self.loop.init(.{ .thread_pool = &self.thread_pool, .allocator = std.testing.allocator });
        // Other test runs may use the same directory.
        var id: u64 = undefined;
        try os.posix.getrandom(std.mem.asBytes(&id));
        self.config = .{
            .hosts = .{ .path = try std.fmt.bufPrint(&self.path_bufs[0], "zio-test-{x}-" ++ name ++ "-hosts", .{id}) },
            .resolv_conf = .{ .path = try std.fmt.bufPrint(&self.path_bufs[1], "zio-test-{x}-" ++ name ++ "-resolv.conf", .{id}) },
        };
        self.done_count = 0;
    }

    fn deinit(self: *Fixture) void {
        for ([_][]const u8{ self.config.hosts.path, self.config.resolv_conf.path }) |path| {
            fs.dirDeleteFile(fs.cwd(), path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => std.debug.panic("failed to delete {s}: {}", .{ path, err }),
            };
        }
        self.thread_pool.stop();
        self.config.deinit();
        self.loop.deinit();
        self.thread_pool.deinit();
    }

    fn write(path: []const u8, contents: []const u8) !void {
        const fd = try fs.createat(fs.cwd(), path, .{ .truncate = true, .mode = 0o644 });
        defer fs.close(fd) catch |err| std.debug.panic("close failed: {}", .{err});
        const iov = [_]os.iovec_const{os.iovecConstFromSlice(contents)};
        try std.testing.expectEqual(contents.len, try fs.pwritev(fd, &iov, 0));
    }

    fn begin(self: *Fixture) void {
        self.load.start(&self.loop, .{ .userdata = self, .on_done = onDone, .config = &self.config });
    }

    fn onDone(_: *Loop, load: *ConfigLoad) void {
        const self: *Fixture = @ptrCast(@alignCast(load.options.userdata.?));
        self.done_count += 1;
    }

    fn run(self: *Fixture) !ConfigLoad.Outcome {
        self.done_count = 0;
        self.begin();
        try self.loop.run();
        try std.testing.expectEqual(1, self.done_count);
        return self.load.getOutcome();
    }

    fn expectServer(self: *Fixture, expected: []const u8) !void {
        const snapshot = self.config.snapshot();
        defer snapshot.release();
        var buf: [64]u8 = undefined;
        const actual = try std.fmt.bufPrint(&buf, "{f}", .{snapshot.resolv_conf.value.servers[0]});
        try std.testing.expectEqualStrings(expected, actual);
    }

    fn hasHost(self: *Fixture, name: []const u8) bool {
        const snapshot = self.config.snapshot();
        defer snapshot.release();
        return snapshot.hosts.value.lookupByName(name) != null;
    }
};

test "ConfigLoad: only changed files are read again" {
    var f: Fixture = undefined;
    try f.init("changed");
    defer f.deinit();
    try Fixture.write(f.config.hosts.path, "10.0.0.1 a.test\n");
    try Fixture.write(f.config.resolv_conf.path, "nameserver 10.0.0.53\n");

    try std.testing.expectEqual(.ready, try f.run());
    try std.testing.expect(f.hasHost("a.test"));
    try f.expectServer("10.0.0.53:53");

    const old = f.config.snapshot();
    defer old.release();
    try std.testing.expectEqual(.ready, try f.run());
    try std.testing.expectEqual(old.hosts, f.config.hosts.current.?);
    try std.testing.expectEqual(old.resolv_conf, f.config.resolv_conf.current.?);

    try Fixture.write(f.config.hosts.path, "10.0.0.1 other.test\n");
    try std.testing.expectEqual(.ready, try f.run());
    try std.testing.expect(!f.hasHost("a.test"));
    try std.testing.expect(f.hasHost("other.test"));
    try std.testing.expectEqual(old.resolv_conf, f.config.resolv_conf.current.?);
    // The old version is still there for those who hold it.
    try std.testing.expect(old.hosts.value.lookupByName("a.test") != null);
}

test "ConfigLoad: missing files have fallbacks until they appear" {
    var f: Fixture = undefined;
    try f.init("missing");
    defer f.deinit();

    try std.testing.expectEqual(.ready, try f.run());
    try f.expectServer("127.0.0.1:53");
    const before = f.config.resolv_conf.current.?;
    try std.testing.expectEqual(.ready, try f.run());
    try std.testing.expectEqual(before, f.config.resolv_conf.current.?);

    try Fixture.write(f.config.resolv_conf.path, "nameserver 10.0.0.53\n");
    try std.testing.expectEqual(.ready, try f.run());
    try f.expectServer("10.0.0.53:53");

    try fs.dirDeleteFile(fs.cwd(), f.config.resolv_conf.path);
    try std.testing.expectEqual(.ready, try f.run());
    try f.expectServer("127.0.0.1:53");
}

test "ConfigLoad: a failed reload keeps what is there" {
    var f: Fixture = undefined;
    try f.init("failed");
    defer f.deinit();
    f.loop.allocator = std.testing.failing_allocator;
    try std.testing.expectEqual(.failed, try f.run());

    f.loop.allocator = std.testing.allocator;
    try Fixture.write(f.config.resolv_conf.path, "nameserver 10.0.0.53\n");
    try std.testing.expectEqual(.ready, try f.run());

    try Fixture.write(f.config.resolv_conf.path, "nameserver 10.0.0.100\n");
    f.loop.allocator = std.testing.failing_allocator;
    try std.testing.expectEqual(.ready, try f.run());
    try f.expectServer("10.0.0.53:53");

    f.loop.allocator = std.testing.allocator;
    try std.testing.expectEqual(.ready, try f.run());
    try f.expectServer("10.0.0.100:53");
}

test "ConfigLoad: canceled at every point" {
    var polls: usize = 0;
    while (true) : (polls += 1) {
        var f: Fixture = undefined;
        try f.init("canceled");
        defer f.deinit();
        try Fixture.write(f.config.hosts.path, "10.0.0.1 a.test\n");

        f.begin();
        for (0..polls) |_| {
            if (f.done_count == 0) try f.loop.poll(.max);
        }
        const finished = f.done_count > 0;
        if (!finished) {
            f.load.cancel(&f.loop);
            f.load.cancel(&f.loop);
            try f.loop.run();
        }
        try std.testing.expectEqual(1, f.done_count);
        const expected: ConfigLoad.Outcome = if (finished) .ready else .canceled;
        try std.testing.expectEqual(expected, f.load.getOutcome());
        if (finished) break;
    }
    try std.testing.expect(polls > 0);
}

test "Config: one caller per interval checks, all of them until the first load" {
    var f: Fixture = undefined;
    try f.init("claim");
    defer f.deinit();
    const now: Timestamp = .fromSeconds(100);
    try std.testing.expect(f.config.claimCheck(now));
    try std.testing.expect(f.config.claimCheck(now));

    try std.testing.expectEqual(.ready, try f.run());
    try std.testing.expect(!f.config.claimCheck(now));
    try std.testing.expect(!f.config.claimCheck(.fromSeconds(104)));
    try std.testing.expect(f.config.claimCheck(.fromSeconds(105)));

    // A check that was canceled is left to the next caller.
    f.done_count = 0;
    f.begin();
    f.load.cancel(&f.loop);
    try f.loop.run();
    try std.testing.expect(f.config.claimCheck(.fromSeconds(106)));
}
