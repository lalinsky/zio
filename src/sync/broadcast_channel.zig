// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

const std = @import("std");
const Runtime = @import("../runtime.zig").Runtime;
const yield = @import("../runtime.zig").yield;
const Group = @import("../group.zig").Group;
const SimpleQueue = @import("../utils/simple_queue.zig").SimpleQueue;
const WaitNode = @import("../utils/wait_queue.zig").WaitNode;
const Barrier = @import("Barrier.zig");
const select = @import("../select.zig").select;
const common = @import("../common.zig");
const Waiter = common.Waiter;
const Closeable = @import("../common.zig").Closeable;
const Mutex = @import("Mutex.zig");

/// Consumer position tracker.
/// This is separate from the generic BroadcastChannel(T) since it only stores positions.
const BroadcastChannelConsumer = struct {
    read_pos: usize,
};

/// Type-erased broadcast channel implementation that operates on raw bytes.
/// This is the core implementation shared by all BroadcastChannel(T) instances to reduce code size.
const BroadcastChannelImpl = struct {
    buffer: [*]u8,
    elem_size: usize,
    capacity: usize, // number of elements
    write_pos: usize = 0,
    write_idx: usize = 0,

    mutex: Mutex = .init,
    wait_queue: SimpleQueue(WaitNode) = .empty,

    closed: bool = false,

    const Self = @This();

    fn elemPtr(self: *Self, index: usize) [*]u8 {
        return self.buffer + (index * self.elem_size);
    }

    fn readIndex(self: *const Self, unread: usize) usize {
        std.debug.assert(unread > 0 and unread <= self.capacity);
        return if (self.write_idx >= unread)
            self.write_idx - unread
        else
            self.capacity - (unread - self.write_idx);
    }

    fn subscribe(self: *Self) BroadcastChannelConsumer {
        self.mutex.lockUncancelable();
        defer self.mutex.unlock();
        return .{ .read_pos = self.write_pos };
    }

    fn receive(self: *Self, consumer: *BroadcastChannelConsumer, elem_ptr: [*]u8) !void {
        while (true) {
            // A `Waiter` is single-use: `Waiter.wait` compares the signal count
            // against `expected` and never consumes it, so a waiter that has
            // been signaled once satisfies every later `wait(1, ...)`
            // immediately. Reusing one across iterations lets a woken-but-empty
            // consumer spin here, re-pushing a node that is still queued.
            var waiter: Waiter = .init();
            defer waiter.deinit();

            self.mutex.lockUncancelable();

            const unread = self.write_pos -% consumer.read_pos;
            if (unread > self.capacity) {
                consumer.read_pos = self.write_pos -% self.capacity;
                self.mutex.unlock();
                return error.Lagged;
            }

            if (unread > 0) {
                const src = self.elemPtr(self.readIndex(unread));
                @memcpy(elem_ptr[0..self.elem_size], src[0..self.elem_size]);
                consumer.read_pos +%= 1;
                self.mutex.unlock();
                return;
            }

            if (self.closed) {
                self.mutex.unlock();
                return error.Closed;
            }

            self.wait_queue.push(&waiter.node);
            self.mutex.unlock();

            waiter.wait(1, .allow_cancel) catch |err| {
                self.mutex.lockUncancelable();
                const was_in_queue = self.wait_queue.remove(&waiter.node);
                self.mutex.unlock();
                if (!was_in_queue) {
                    // Popped by send() or close() — wait for its signal to
                    // finish touching `waiter` before returning. No wake
                    // transfer is needed because send()/close() already popped
                    // and signaled every waiter queued at that time.
                    waiter.wait(1, .no_cancel);
                }
                return err;
            };
        }
    }

    fn tryReceive(self: *Self, consumer: *BroadcastChannelConsumer, elem_ptr: [*]u8) !void {
        self.mutex.lockUncancelable();
        defer self.mutex.unlock();

        const unread = self.write_pos -% consumer.read_pos;

        if (unread > self.capacity) {
            consumer.read_pos = self.write_pos -% self.capacity;
            return error.Lagged;
        }

        if (unread == 0) {
            if (self.closed) {
                return error.Closed;
            }
            return error.WouldBlock;
        }

        const src = self.elemPtr(self.readIndex(unread));
        @memcpy(elem_ptr[0..self.elem_size], src[0..self.elem_size]);
        consumer.read_pos +%= 1;
    }

    fn send(self: *Self, elem_ptr: [*]const u8) !void {
        self.mutex.lockUncancelable();

        if (self.closed) {
            self.mutex.unlock();
            return error.Closed;
        }

        const dest = self.elemPtr(self.write_idx);
        @memcpy(dest[0..self.elem_size], elem_ptr[0..self.elem_size]);
        self.write_pos +%= 1;
        self.write_idx += 1;
        if (self.write_idx == self.capacity) self.write_idx = 0;

        var waiters = self.wait_queue.popAll();
        self.mutex.unlock();

        while (waiters.pop()) |node| {
            Waiter.fromNode(node).signal();
        }
    }

    fn close(self: *Self) void {
        self.mutex.lockUncancelable();

        self.closed = true;

        var waiters = self.wait_queue.popAll();
        self.mutex.unlock();

        while (waiters.pop()) |node| {
            Waiter.fromNode(node).signal();
        }
    }
};

/// Type-erased async receive operation for BroadcastChannelImpl
const AsyncReceiveImpl = struct {
    channel: *BroadcastChannelImpl,
    consumer: *BroadcastChannelConsumer,

    const RecvSelf = @This();

    pub const WaitContext = struct {
        result_ptr: [*]u8 = undefined,
        result: ?(Closeable || error{Lagged})!void = null,
    };

    pub fn asyncWait(self: *const RecvSelf, waiter: *Waiter, ctx: *WaitContext, result_ptr: [*]u8) common.AsyncWaitState {
        ctx.result_ptr = result_ptr;
        ctx.result = null;

        self.channel.mutex.lockUncancelable();

        // Unhook any previous registration so a re-poll never
        // double-registers; one that is already gone was popped and signaled
        // by a send or close without a claim.
        const had_registration = self.channel.wait_queue.remove(&waiter.node);

        const unread = self.channel.write_pos -% self.consumer.read_pos;

        if (unread > 0 or self.channel.closed) {
            // Claim before any consuming side effect: a lost arm must leave
            // read_pos untouched.
            switch (waiter.tryClaim()) {
                .won => {},
                .busy => unreachable,
                .lost => {
                    self.channel.mutex.unlock();
                    return .decided;
                },
            }
            if (unread > self.channel.capacity) {
                self.consumer.read_pos = self.channel.write_pos -% self.channel.capacity;
                ctx.result = error.Lagged;
            } else if (unread > 0) {
                const src = self.channel.elemPtr(self.channel.readIndex(unread));
                @memcpy(ctx.result_ptr[0..self.channel.elem_size], src[0..self.channel.elem_size]);
                self.consumer.read_pos +%= 1;
                ctx.result = {};
            } else {
                ctx.result = error.Closed;
            }
            self.channel.mutex.unlock();
            return if (had_registration) .ready else .ready_signaled;
        }

        // Slow path: enqueue and wait
        self.channel.wait_queue.push(&waiter.node);
        self.channel.mutex.unlock();
        return if (had_registration) .queued else .requeued;
    }

    pub fn asyncCancelWait(self: *const RecvSelf, waiter: *Waiter, ctx: *WaitContext) bool {
        _ = ctx;
        self.channel.mutex.lockUncancelable();
        const was_in_queue = self.channel.wait_queue.remove(&waiter.node);
        self.channel.mutex.unlock();
        return was_in_queue;
    }

    pub fn getResult(self: *const RecvSelf, ctx: *WaitContext) (Closeable || error{Lagged})!void {
        // Fast path: result already set by asyncWait
        if (ctx.result) |r| {
            return r;
        }

        // Slow path: woken from wait, read from buffer now
        self.channel.mutex.lockUncancelable();

        const unread = self.channel.write_pos -% self.consumer.read_pos;

        // Check if lagged
        if (unread > self.channel.capacity) {
            self.consumer.read_pos = self.channel.write_pos -% self.channel.capacity;
            self.channel.mutex.unlock();
            return error.Lagged;
        }

        // Message available
        if (unread > 0) {
            const src = self.channel.elemPtr(self.channel.readIndex(unread));
            @memcpy(ctx.result_ptr[0..self.channel.elem_size], src[0..self.channel.elem_size]);
            self.consumer.read_pos +%= 1;
            self.channel.mutex.unlock();
            return;
        }

        // Channel closed
        if (self.channel.closed) {
            self.channel.mutex.unlock();
            return error.Closed;
        }

        unreachable;
    }
};

/// A broadcast channel for sending values to multiple consumers.
///
/// A broadcast channel allows sending values to multiple independent consumers,
/// where each consumer receives all messages sent after they subscribe. This is
/// implemented as a fixed-capacity ring buffer with non-blocking sends.
///
/// Unlike regular channels, broadcast channels have these characteristics:
/// - Producers never block - sending always succeeds immediately
/// - When full, new messages overwrite the oldest buffered messages
/// - Each consumer maintains its own read position
/// - Slow consumers that fall too far behind receive `error.Lagged`
/// - New subscribers only receive messages sent after subscription
///
/// This design is similar to Tokio's broadcast channel and is useful for
/// implementing pub/sub patterns, event distribution, or message broadcasting.
///
/// This implementation provides cooperative synchronization for the zio runtime.
/// Consumers waiting for messages will suspend and yield to the executor.
///
/// ## Example
///
/// ```zig
/// fn broadcaster(ch: *BroadcastChannel(u32)) !void {
///     for (0..10) |i| {
///         try ch.send(@intCast(i));
///     }
/// }
///
/// fn listener(rt: *Runtime, ch: *BroadcastChannel(u32)) !void {
///     var consumer = ch.subscribe();
///
///     while (ch.receive(&consumer)) |value| {
///         std.debug.print("Received: {}\n", .{value});
///     } else |err| switch (err) {
///         error.Closed => {},
///         error.Lagged => {}, // Fell behind, continue from current position
///         else => return err,
///     }
/// }
///
/// var buffer: [5]u32 = undefined;
/// var channel = BroadcastChannel(u32).init(&buffer);
///
/// var task1 = try runtime.spawn(broadcaster, .{runtime, &channel });
/// var task2 = try runtime.spawn(listener, .{runtime, &channel });
/// var task3 = try runtime.spawn(listener, .{runtime, &channel });
/// ```
pub fn BroadcastChannel(comptime T: type) type {
    return struct {
        impl: BroadcastChannelImpl,

        const Self = @This();

        /// Consumer handle for receiving broadcast messages.
        /// Must remain valid while subscribed to the channel.
        pub const Consumer = BroadcastChannelConsumer;

        /// Initialize a broadcast channel with the provided buffer.
        /// The buffer's length determines the channel capacity.
        pub fn init(buffer: []T) Self {
            std.debug.assert(buffer.len > 0);
            return .{
                .impl = .{
                    .buffer = std.mem.sliceAsBytes(buffer).ptr,
                    .elem_size = @sizeOf(T),
                    .capacity = buffer.len,
                },
            };
        }

        /// Subscribes a consumer to the channel.
        ///
        /// The consumer begins at the current write position and will only receive
        /// messages sent after subscription. Past messages are not available.
        pub fn subscribe(self: *Self) Consumer {
            return self.impl.subscribe();
        }

        /// Receives the next message for this consumer, blocking if none available.
        ///
        /// Suspends the current task if no new messages are available until one is sent.
        ///
        /// Returns `error.Lagged` if the consumer has fallen too far behind (more than
        /// buffer capacity) and missed messages. After a Lagged error, the consumer is
        /// automatically advanced to the oldest available message and can continue receiving.
        ///
        /// Returns `error.Closed` if the channel is closed and no more messages are available.
        /// Returns `error.Canceled` if the task is cancelled while waiting.
        pub fn receive(self: *Self, consumer: *Consumer) !T {
            var result: T = undefined;
            try self.impl.receive(consumer, std.mem.asBytes(&result).ptr);
            return result;
        }

        /// Tries to receive a message without blocking.
        ///
        /// Returns immediately with a message if available, otherwise returns an error.
        ///
        /// Returns `error.WouldBlock` if no new messages are available.
        /// Returns `error.Lagged` if the consumer has fallen too far behind.
        /// Returns `error.Closed` if the channel is closed and no more messages are available.
        pub fn tryReceive(self: *Self, consumer: *Consumer) !T {
            var result: T = undefined;
            try self.impl.tryReceive(consumer, std.mem.asBytes(&result).ptr);
            return result;
        }

        /// Broadcasts a message to all consumers.
        ///
        /// This operation never blocks. If the buffer is full, the oldest message is
        /// overwritten. Slow consumers that haven't read the overwritten message will
        /// receive `error.Lagged` on their next receive attempt.
        ///
        /// Returns `error.Closed` if the channel has been closed.
        pub fn send(self: *Self, item: T) !void {
            return self.impl.send(std.mem.asBytes(&item).ptr);
        }

        /// Closes the channel.
        ///
        /// After closing, all send operations will fail with `error.Closed`.
        /// Consumers can still drain any buffered messages before receiving `error.Closed`.
        pub fn close(self: *Self) void {
            self.impl.close();
        }

        /// Creates an AsyncReceive operation for use with select().
        ///
        /// Returns a single-shot future that will receive one value from the channel
        /// for the specified consumer. Create a new AsyncReceive for each select() operation.
        ///
        /// Example:
        /// ```zig
        /// var consumer = channel.subscribe();
        ///
        /// var recv = channel.asyncReceive(&consumer);
        /// const result = try select(.{ .recv = &recv });
        /// switch (result) {
        ///     .recv => |val| std.debug.print("Received: {}\n", .{val}),
        /// }
        /// ```
        pub fn asyncReceive(self: *Self, consumer: *Consumer) AsyncReceive(T) {
            return AsyncReceive(T).init(&self.impl, consumer);
        }
    };
}

/// AsyncReceive represents a pending receive operation on a BroadcastChannel.
/// This type implements the Future protocol and can be used with select().
///
/// Each AsyncReceive is single-shot - it represents one receive operation for a specific consumer.
/// Create a new AsyncReceive for each select() operation.
///
/// Example:
/// ```zig
/// var consumer1 = channel.subscribe();
/// var consumer2 = channel.subscribe();
///
/// const result = try select(.{
///     .ch1 = channel.asyncReceive(&consumer1),
///     .ch2 = other_channel.asyncReceive(&consumer2),
/// });
/// ```
pub fn AsyncReceive(comptime T: type) type {
    return struct {
        impl: AsyncReceiveImpl,

        const Self = @This();

        pub const Result = error{ Closed, Lagged }!T;

        pub const WaitContext = struct {
            impl_ctx: AsyncReceiveImpl.WaitContext = .{},
            result: T = undefined,
        };

        fn init(channel: *BroadcastChannelImpl, consumer: *BroadcastChannelConsumer) Self {
            return .{
                .impl = .{
                    .channel = channel,
                    .consumer = consumer,
                },
            };
        }

        /// Register for notification when receive can complete, or claim the
        /// select if it can complete now.
        pub fn asyncWait(self: *const Self, waiter: *Waiter, ctx: *WaitContext) common.AsyncWaitState {
            return self.impl.asyncWait(waiter, &ctx.impl_ctx, std.mem.asBytes(&ctx.result).ptr);
        }

        /// Cancel a pending wait operation.
        /// Returns true if removed, false if already removed by completion (wake in-flight).
        pub fn asyncCancelWait(self: *const Self, waiter: *Waiter, ctx: *WaitContext) bool {
            return self.impl.asyncCancelWait(waiter, &ctx.impl_ctx);
        }

        /// Get the result of the receive operation.
        /// Must only be called after asyncWait() returns false or the wait_node is woken.
        pub fn getResult(self: *const Self, ctx: *WaitContext) Result {
            try self.impl.getResult(&ctx.impl_ctx);
            return ctx.result;
        }
    };
}

test "BroadcastChannel: basic send and receive" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [10]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);
    var barrier = Barrier.init(2);

    const TestFn = struct {
        fn sender(ch: *BroadcastChannel(u32), b: *Barrier) !void {
            _ = try b.wait(); // Wait for receiver to subscribe
            try ch.send(1);
            try ch.send(2);
            try ch.send(3);
        }

        fn receiver(ch: *BroadcastChannel(u32), results: *[3]u32, b: *Barrier) !void {
            var consumer = ch.subscribe();
            _ = try b.wait(); // Signal that we're subscribed

            results[0] = try ch.receive(&consumer);
            results[1] = try ch.receive(&consumer);
            results[2] = try ch.receive(&consumer);
        }
    };

    var results: [3]u32 = undefined;

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(TestFn.sender, .{ &channel, &barrier });
    try group.spawn(TestFn.receiver, .{ &channel, &results, &barrier });

    try group.wait();
    try std.testing.expect(!group.hasFailed());

    try std.testing.expectEqual(1, results[0]);
    try std.testing.expectEqual(2, results[1]);
    try std.testing.expectEqual(3, results[2]);
}

test "BroadcastChannel: multiple consumers receive same messages" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [10]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);
    var barrier = Barrier.init(4); // 3 receivers + 1 sender

    const TestFn = struct {
        fn sender(ch: *BroadcastChannel(u32), b: *Barrier) !void {
            _ = try b.wait(); // Wait for all consumers to subscribe
            try ch.send(10);
            try ch.send(20);
            try ch.send(30);
        }

        fn receiver(ch: *BroadcastChannel(u32), sum: *u32, b: *Barrier) !void {
            var consumer = ch.subscribe();
            _ = try b.wait(); // Signal that we're subscribed

            sum.* += try ch.receive(&consumer);
            sum.* += try ch.receive(&consumer);
            sum.* += try ch.receive(&consumer);
        }
    };

    var sum1: u32 = 0;
    var sum2: u32 = 0;
    var sum3: u32 = 0;

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(TestFn.sender, .{ &channel, &barrier });
    try group.spawn(TestFn.receiver, .{ &channel, &sum1, &barrier });
    try group.spawn(TestFn.receiver, .{ &channel, &sum2, &barrier });
    try group.spawn(TestFn.receiver, .{ &channel, &sum3, &barrier });

    try group.wait();
    try std.testing.expect(!group.hasFailed());

    // All consumers should receive all messages
    try std.testing.expectEqual(60, sum1);
    try std.testing.expectEqual(60, sum2);
    try std.testing.expectEqual(60, sum3);
}

test "BroadcastChannel: lagged consumer" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [3]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);
    var consumer = channel.subscribe();

    // Send more items than buffer capacity without consuming
    try channel.send(1);
    try channel.send(2);
    try channel.send(3);
    try channel.send(4); // This overwrites item 1
    try channel.send(5); // This overwrites item 2

    // First receive should return Lagged since we missed items 1 and 2
    const err = channel.receive(&consumer);
    try std.testing.expectError(error.Lagged, err);

    // After lag, we should be positioned at the oldest available (3)
    const val1 = try channel.receive(&consumer);
    try std.testing.expectEqual(3, val1);

    const val2 = try channel.receive(&consumer);
    try std.testing.expectEqual(4, val2);

    const val3 = try channel.receive(&consumer);
    try std.testing.expectEqual(5, val3);
}

test "BroadcastChannel: tryReceive" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [5]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);
    var consumer = channel.subscribe();

    // tryReceive on empty channel should return WouldBlock
    const err1 = channel.tryReceive(&consumer);
    try std.testing.expectError(error.WouldBlock, err1);

    // Send some items
    try channel.send(42);
    try channel.send(43);

    // tryReceive should succeed
    const val1 = try channel.tryReceive(&consumer);
    try std.testing.expectEqual(42, val1);

    const val2 = try channel.tryReceive(&consumer);
    try std.testing.expectEqual(43, val2);

    // tryReceive on caught-up consumer should return WouldBlock
    const err2 = channel.tryReceive(&consumer);
    try std.testing.expectError(error.WouldBlock, err2);
}

test "BroadcastChannel: new subscriber doesn't receive old messages" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [10]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);

    // Send messages before subscribing
    try channel.send(1);
    try channel.send(2);
    try channel.send(3);

    // Now subscribe
    var consumer = channel.subscribe();

    // Send new message
    try channel.send(4);

    // Should only receive message 4, not 1, 2, 3
    const val = try channel.receive(&consumer);
    try std.testing.expectEqual(4, val);

    // tryReceive should return WouldBlock (no more messages)
    const err = channel.tryReceive(&consumer);
    try std.testing.expectError(error.WouldBlock, err);
}

test "BroadcastChannel: close prevents new sends" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [10]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);

    // Send before closing
    try channel.send(1);

    // Close the channel
    channel.close();

    // Try to send after closing should fail
    const err = channel.send(2);
    try std.testing.expectError(error.Closed, err);
}

test "BroadcastChannel: consumers can drain after close" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [10]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);
    var barrier = Barrier.init(2);

    const TestFn = struct {
        fn sender(ch: *BroadcastChannel(u32), b: *Barrier) !void {
            _ = try b.wait(); // Wait for receiver to subscribe
            try ch.send(1);
            try ch.send(2);
            try ch.send(3);
            ch.close();
        }

        fn receiver(ch: *BroadcastChannel(u32), results: *[4]?u32, b: *Barrier) !void {
            var consumer = ch.subscribe();
            _ = try b.wait(); // Signal that we're subscribed

            // Should be able to drain all messages
            results[0] = ch.receive(&consumer) catch null;
            results[1] = ch.receive(&consumer) catch null;
            results[2] = ch.receive(&consumer) catch null;
            // This should return Closed
            results[3] = ch.receive(&consumer) catch null;
        }
    };

    var results: [4]?u32 = .{ null, null, null, null };

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(TestFn.sender, .{ &channel, &barrier });
    try group.spawn(TestFn.receiver, .{ &channel, &results, &barrier });

    try group.wait();
    try std.testing.expect(!group.hasFailed());

    try std.testing.expectEqual(1, results[0]);
    try std.testing.expectEqual(2, results[1]);
    try std.testing.expectEqual(3, results[2]);
    try std.testing.expectEqual(null, results[3]); // Closed
}

test "BroadcastChannel: waiting consumers wake on close" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [10]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);
    var barrier = Barrier.init(2);

    const TestFn = struct {
        fn waiter(ch: *BroadcastChannel(u32), got_closed: *bool, b: *Barrier) !void {
            var consumer = ch.subscribe();
            _ = try b.wait(); // Signal that we're subscribed and about to wait

            // Wait for message (channel is empty, so will block)
            const err = ch.receive(&consumer);
            if (err) |_| {
                // Shouldn't get a value
            } else |e| {
                if (e == error.Closed) {
                    got_closed.* = true;
                }
            }
        }

        fn closer(ch: *BroadcastChannel(u32), b: *Barrier) !void {
            _ = try b.wait(); // Wait for waiter to be ready
            ch.close();
        }
    };

    var got_closed = false;

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(TestFn.waiter, .{ &channel, &got_closed, &barrier });
    try group.spawn(TestFn.closer, .{ &channel, &barrier });

    try group.wait();
    try std.testing.expect(!group.hasFailed());

    try std.testing.expect(got_closed);
}

test "BroadcastChannel: tryReceive returns Closed when channel closed and empty" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [10]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);
    var consumer = channel.subscribe();

    // Close the empty channel
    channel.close();

    // tryReceive should return Closed
    const err = channel.tryReceive(&consumer);
    try std.testing.expectError(error.Closed, err);
}

test "BroadcastChannel: asyncReceive with select - basic" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [5]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);
    var barrier = Barrier.init(2);

    const TestFn = struct {
        fn sender(ch: *BroadcastChannel(u32), b: *Barrier) !void {
            _ = try b.wait();
            try yield(); // Let receiver start waiting
            try ch.send(42);
        }

        fn receiver(ch: *BroadcastChannel(u32), b: *Barrier) !void {
            var consumer = ch.subscribe();
            _ = try b.wait();

            const result = try select(.{ .recv = ch.asyncReceive(&consumer) });
            switch (result) {
                .recv => |val| {
                    try std.testing.expectEqual(42, try val);
                },
            }
        }
    };

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(TestFn.sender, .{ &channel, &barrier });
    try group.spawn(TestFn.receiver, .{ &channel, &barrier });

    try group.wait();
    try std.testing.expect(!group.hasFailed());
}

test "BroadcastChannel: asyncReceive with select - already ready" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [5]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);

    var consumer = channel.subscribe();

    // Send first, so receiver finds it ready
    try channel.send(99);

    var recv = channel.asyncReceive(&consumer);
    const result = try select(.{ .recv = &recv });
    switch (result) {
        .recv => |val| {
            try std.testing.expectEqual(99, try val);
        },
    }
}

test "BroadcastChannel: asyncReceive with select - closed channel" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [5]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);

    var consumer = channel.subscribe();

    channel.close();

    var recv = channel.asyncReceive(&consumer);
    const result = try select(.{ .recv = &recv });
    switch (result) {
        .recv => |val| {
            try std.testing.expectError(error.Closed, val);
        },
    }
}

test "BroadcastChannel: asyncReceive with select - lagged consumer" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [3]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);

    var consumer = channel.subscribe();

    // Send more items than buffer capacity without consuming
    try channel.send(1);
    try channel.send(2);
    try channel.send(3);
    try channel.send(4); // This overwrites item 1
    try channel.send(5); // This overwrites item 2

    // asyncReceive should return Lagged immediately
    var recv = channel.asyncReceive(&consumer);
    const result = try select(.{ .recv = &recv });
    switch (result) {
        .recv => |val| {
            try std.testing.expectError(error.Lagged, val);
        },
    }
}

test "BroadcastChannel: select with multiple broadcast channels" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer1: [5]u32 = undefined;
    var channel1 = BroadcastChannel(u32).init(&buffer1);

    var buffer2: [5]u32 = undefined;
    var channel2 = BroadcastChannel(u32).init(&buffer2);

    var subscribed: std.atomic.Value(bool) = .init(false);

    const TestFn = struct {
        fn selectTask(ch1: *BroadcastChannel(u32), ch2: *BroadcastChannel(u32), which: *u8, ready: *std.atomic.Value(bool)) !void {
            var c1 = ch1.subscribe();
            var c2 = ch2.subscribe();
            ready.store(true, .release);

            var recv1 = ch1.asyncReceive(&c1);
            var recv2 = ch2.asyncReceive(&c2);

            const result = try select(.{ .ch1 = &recv1, .ch2 = &recv2 });
            switch (result) {
                .ch1 => |val| {
                    try std.testing.expectEqual(42, try val);
                    which.* = 1;
                },
                .ch2 => |val| {
                    try std.testing.expectEqual(99, try val);
                    which.* = 2;
                },
            }
        }

        fn sender2(ch: *BroadcastChannel(u32), ready: *std.atomic.Value(bool)) !void {
            while (!ready.load(.acquire)) try yield();
            try ch.send(99);
        }
    };

    var which: u8 = 0;

    var group: Group = .init;
    defer group.cancel();

    try group.spawn(TestFn.selectTask, .{ &channel1, &channel2, &which, &subscribed });
    try group.spawn(TestFn.sender2, .{ &channel2, &subscribed });

    try group.wait();
    try std.testing.expect(!group.hasFailed());

    // ch2 should win
    try std.testing.expectEqual(2, which);
}

test "BroadcastChannel: position counter overflow handling" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [3]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);

    var consumer = channel.subscribe();

    // Simulate near-overflow condition by setting positions close to usize max
    // This tests that wrapping arithmetic works correctly
    const near_max = std.math.maxInt(usize) - 5;

    channel.impl.mutex.lockUncancelable();
    channel.impl.write_pos = near_max;
    consumer.read_pos = near_max;
    channel.impl.mutex.unlock();

    // Send items that will cause write_pos to wrap around
    try channel.send(100);
    try channel.send(101);
    try channel.send(102);

    // Verify we can receive correctly even after overflow
    const val1 = try channel.tryReceive(&consumer);
    try std.testing.expectEqual(100, val1);

    const val2 = try channel.tryReceive(&consumer);
    try std.testing.expectEqual(101, val2);

    const val3 = try channel.tryReceive(&consumer);
    try std.testing.expectEqual(102, val3);

    // At this point: write_pos has wrapped to (maxInt - 2),
    // consumer.read_pos has wrapped to (maxInt - 2)
    // Send more items - write_pos will continue wrapping
    try channel.send(103);
    try channel.send(104);
    try channel.send(105);

    // Receive them to verify wrapping arithmetic works
    const val4 = try channel.tryReceive(&consumer);
    try std.testing.expectEqual(103, val4);

    const val5 = try channel.tryReceive(&consumer);
    try std.testing.expectEqual(104, val5);

    const val6 = try channel.tryReceive(&consumer);
    try std.testing.expectEqual(105, val6);

    // Now test lag detection with wrapped counters
    // Send more than buffer capacity without consuming
    try channel.send(200);
    try channel.send(201);
    try channel.send(202);
    try channel.send(203); // This overwrites oldest (200)

    // Next receive should detect lag correctly even with wrapped positions
    const err = channel.tryReceive(&consumer);
    try std.testing.expectError(error.Lagged, err);

    // After lag, we should be at the oldest available message (201)
    const val7 = try channel.tryReceive(&consumer);
    try std.testing.expectEqual(201, val7);
}

test "BroadcastChannel: cancelling parked consumers does not re-queue a live wait node" {
    // Regression test for a reused `Waiter` in `receive`. Cancelling a consumer
    // that is parked in `receive` hands its pending signal to the next queued
    // consumer, which then wakes with nothing to read and loops. With a single
    // waiter shared across those iterations, the second `wait(1, ...)` returned
    // immediately off the already-satisfied signal count and the loop pushed a
    // wait node that was still linked into the queue. Under runtime safety that
    // trips `assert(!item.in_list)` in `SimpleQueue.push`; without it, the queue
    // is corrupted and the runtime deadlocks.
    const runtime = try Runtime.init(std.testing.allocator, .{ .executors = .exact(8) });
    defer runtime.deinit();

    var buffer: [4]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);

    const TestFn = struct {
        fn consumer(ch: *BroadcastChannel(u32)) void {
            var seat = ch.subscribe();
            while (true) {
                _ = ch.receive(&seat) catch return;
            }
        }

        fn producer(ch: *BroadcastChannel(u32), n: u32) void {
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                ch.send(i) catch return;
                yield() catch return;
            }
        }
    };

    // Each round parks several consumers on the same channel and then cancels
    // them out from under it while the producer is still waking them.
    for (0..200) |_| {
        var group: Group = .init;
        for (0..32) |_| try group.spawn(TestFn.consumer, .{&channel});
        try group.spawn(TestFn.producer, .{ &channel, 16 });
        group.cancel();
    }
}

test "BroadcastChannel: canceled receive does not spuriously wake select waiter" {
    const Event = @import("Event.zig");

    const runtime = try Runtime.init(std.testing.allocator, .{ .executors = .exact(1) });
    defer runtime.deinit();

    var buffer: [4]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);
    var consumer1 = channel.subscribe();
    var done: Event = .init;

    const TestFn = struct {
        fn receiver(ch: *BroadcastChannel(u32), c: *BroadcastChannel(u32).Consumer, d: *Event) !u32 {
            defer d.set();
            return ch.receive(c);
        }
    };

    var task1 = try runtime.spawn(TestFn.receiver, .{ &channel, &consumer1, &done });
    defer task1.cancel();

    // Wait until task1 is parked on channel.wait_queue.
    while (true) {
        channel.impl.mutex.lockUncancelable();
        const parked = !channel.impl.wait_queue.isEmpty();
        channel.impl.mutex.unlock();
        if (parked) break;
        try yield();
    }

    // Send pops task1 from wait_queue and schedules it; requestCancel marks it
    // canceled before it resumes on the single executor.
    try channel.send(42);
    task1.requestCancel();

    // Subscribe consumer2 after the send (unread == 0) and park in select
    // before task1 runs its cancellation cleanup.
    var consumer2 = channel.subscribe();
    var recv2 = channel.asyncReceive(&consumer2);
    const result = try select(.{ .bc = &recv2, .done = &done });
    switch (result) {
        .bc => return error.TestUnexpectedResult,
        .done => {},
    }

    try std.testing.expectError(error.Canceled, task1.join());
}

test "BroadcastChannel: non-power-of-two capacity wraparound does not collide slots" {
    const runtime = try Runtime.init(std.testing.allocator, .{});
    defer runtime.deinit();

    var buffer: [3]u32 = undefined;
    var channel = BroadcastChannel(u32).init(&buffer);

    var consumer_try = channel.subscribe();
    var consumer_recv = channel.subscribe();
    var consumer_async = channel.subscribe();

    const start_pos = std.math.maxInt(usize) - 1;
    channel.impl.mutex.lockUncancelable();
    channel.impl.write_pos = start_pos;
    consumer_try.read_pos = start_pos;
    consumer_recv.read_pos = start_pos;
    consumer_async.read_pos = start_pos;
    channel.impl.mutex.unlock();

    // Send 3 items across the usize wraparound boundary (positions max-1, max, 0)
    // without draining at 0. With modulo indexing, maxInt(usize) % 3 == 0 == 0 % 3,
    // which would overwrite item 20 in slot 0 without triggering error.Lagged.
    try channel.send(10);
    try channel.send(20);
    try channel.send(30);

    try std.testing.expectEqual(10, try channel.tryReceive(&consumer_try));
    try std.testing.expectEqual(20, try channel.tryReceive(&consumer_try));
    try std.testing.expectEqual(30, try channel.tryReceive(&consumer_try));
    try std.testing.expectError(error.WouldBlock, channel.tryReceive(&consumer_try));

    try std.testing.expectEqual(10, try channel.receive(&consumer_recv));
    try std.testing.expectEqual(20, try channel.receive(&consumer_recv));
    try std.testing.expectEqual(30, try channel.receive(&consumer_recv));

    for ([_]u32{ 10, 20, 30 }) |expected| {
        var recv = channel.asyncReceive(&consumer_async);
        const result = try select(.{ .recv = &recv });
        switch (result) {
            .recv => |val| try std.testing.expectEqual(expected, try val),
        }
    }
}
