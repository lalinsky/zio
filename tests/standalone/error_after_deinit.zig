// SPDX-FileCopyrightText: 2026 Lukáš Lalinský
// SPDX-License-Identifier: MIT

//! `main` returns an error after the runtime is gone, so std prints the error
//! return trace through `debug_io` with no runtime behind it (issue #958).

const std = @import("std");
const zio = @import("zio");

pub const std_options_debug_io = zio.debug_io;

pub fn main(init: std.process.Init) !void {
    var rt = try zio.Runtime.init(init.gpa, .{ .executors = .auto });
    defer rt.deinit();
    _ = rt.io();

    return error.SomeError; // trace: error_after_deinit
}
