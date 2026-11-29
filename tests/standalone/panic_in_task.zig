// SPDX-FileCopyrightText: 2026 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! A spawned task panics, so std prints the panic's stack trace through
//! `debug_io` from a coroutine stack.

const std = @import("std");
const zio = @import("zio");

pub const std_options_debug_io = zio.debug_io;

fn crash() void {
    @panic("boom from task"); // trace: panic_in_task
}

pub fn main(init: std.process.Init) !void {
    var rt = try zio.Runtime.init(init.gpa, .{ .executors = .auto });
    defer rt.deinit();

    var task = try rt.spawn(crash, .{});
    task.join();
}
