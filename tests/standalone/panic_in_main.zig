// SPDX-FileCopyrightText: 2026 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! `main` panics while the runtime is running, so std prints the panic's stack
//! trace through `debug_io` from the main task.

const std = @import("std");
const zio = @import("zio");

pub const std_options_debug_io = zio.debug_io;

pub fn main(init: std.process.Init) !void {
    var rt = try zio.Runtime.init(init.gpa, .{ .executors = .auto });
    defer rt.deinit();

    @panic("boom from main"); // trace: panic_in_main
}
