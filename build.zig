// SPDX-FileCopyrightText: 2025 Lukáš Lalinský
// SPDX-License-Identifier: MIT

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Defaults for the compile-time options in src/options.zig. A root module's
    // `zio_options` declaration wins over these.
    const backend = b.option(BuildOptions.Backend, "backend", "Override the default event loop backend");
    const scheduling = b.option(BuildOptions.Scheduling, "scheduling", "Scheduling discipline: single_executor, pinned or work_stealing (default work_stealing)");
    const resolve_beneath_mode = b.option(BuildOptions.ResolveBeneathMode, "resolve-beneath-mode", "How to handle resolve_beneath on platforms without kernel support: strict (error.Unsupported) or best_effort (log warning, continue)");
    const no_hacks = b.option(bool, "no-hacks", "Avoid unsafe performance tricks (bool smuggling, etc.)");
    const scheduler_metrics = b.option(bool, "scheduler_metrics", "Count scheduler events (parks, steals, wake batches) in per-executor counters readable via Runtime.schedulerMetrics (default true)");
    const debug_cancel = b.option(bool, "debug_cancel", "Report tasks that keep running after swallowing error.Canceled, with stack traces (default false)");

    const build_options: BuildOptions = .{
        .backend = backend,
        .scheduling = scheduling orelse .work_stealing,
        .resolve_beneath_mode = resolve_beneath_mode orelse .strict,
        .no_hacks = no_hacks orelse false,
        .scheduler_metrics = scheduler_metrics orelse true,
        .debug_cancel = debug_cancel orelse false,
    };

    const zio = b.addModule("zio", .{
        .root_source_file = b.path("src/zio.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = target.result.os.tag != .freestanding,
    });
    zio.addOptions("zio_build_options", build_options.create(b));

    const zio_lib = b.addLibrary(.{
        .name = "zio",
        .root_module = zio,
        .linkage = .static,
    });
    b.installArtifact(zio_lib);

    const install_docs = b.addInstallDirectory(.{
        .source_dir = zio_lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });

    const docs_step = b.step("docs", "Install docs into zig-out/docs");
    docs_step.dependOn(&install_docs.step);

    // Examples configuration
    const examples = [_]struct { name: []const u8, file: []const u8 }{
        .{ .name = "hello-world", .file = "examples/hello_world.zig" },
        .{ .name = "sleep", .file = "examples/sleep.zig" },
        .{ .name = "tcp-echo-server", .file = "examples/tcp_echo_server.zig" },
        .{ .name = "tcp-echo-server-stdio", .file = "examples/tcp_echo_server_stdio.zig" },
        .{ .name = "tcp-client", .file = "examples/tcp_client.zig" },
        .{ .name = "http-server", .file = "examples/http_server.zig" },
        .{ .name = "http-client", .file = "examples/http_client.zig" },
        .{ .name = "mutex-demo", .file = "examples/mutex_demo.zig" },
        .{ .name = "producer-consumer", .file = "examples/producer_consumer.zig" },
        .{ .name = "parallel-grep", .file = "examples/parallel_grep.zig" },
        .{ .name = "ntp-client", .file = "examples/ntp_client.zig" },
        .{ .name = "signal-demo", .file = "examples/signal_demo.zig" },
        .{ .name = "udp-echo-server", .file = "examples/udp_echo_server.zig" },
        .{ .name = "ping", .file = "examples/ping.zig" },
        .{ .name = "coro-demo", .file = "examples/coro_demo.zig" },
        .{ .name = "ev-demo", .file = "examples/ev_demo.zig" },
        .{ .name = "stderr-smoke", .file = "examples/stderr_smoke.zig" },
    };

    // Create examples step. -Dexample=<name> limits it to a single example
    // (e.g. `zig build examples -Dexample=http-bench`).
    const examples_step = b.step("examples", "Build examples");
    const only_example = b.option([]const u8, "example", "Build/run only this example by name");

    // Create example executables
    for (examples) |example| {
        if (only_example) |name| if (!std.mem.eql(u8, name, example.name)) continue;
        const exe = b.addExecutable(.{
            .name = example.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(example.file),
                .target = target,
                .optimize = optimize,
            }),
        });
        exe.root_module.addImport("zio", zio);

        const install_exe = b.addInstallArtifact(exe, .{});
        examples_step.dependOn(&install_exe.step);
    }

    // Single-threaded build of hello-world to verify single-threaded support
    if (only_example == null) {
        const hello_world_st = b.addExecutable(.{
            .name = "hello-world-single-threaded",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/hello_world.zig"),
                .target = target,
                .optimize = optimize,
                .single_threaded = true,
            }),
        });
        hello_world_st.root_module.addImport("zio", zio);
        examples_step.dependOn(&b.addInstallArtifact(hello_world_st, .{}).step);
    }

    addStandaloneTests(b, target, build_options);

    // Tests
    const emit_test_bin = b.option(bool, "emit-test-bin", "Build test binary without running") orelse false;
    const test_filter = b.option([]const u8, "test-filter", "Filter for test names");

    const lib_unit_tests = b.addTest(.{
        .root_module = zio,
        .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
        .filters = if (test_filter) |f| &.{f} else &.{},
    });

    const test_step = b.step("test", "Run unit tests");
    if (emit_test_bin) {
        test_step.dependOn(&b.addInstallArtifact(lib_unit_tests, .{}).step);
    } else {
        const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);
        run_lib_unit_tests.has_side_effects = true;
        test_step.dependOn(&run_lib_unit_tests.step);
    }
}

/// How a standalone program has to end.
const StandaloneOutcome = enum {
    /// main returned an error: exit code 1.
    error_exit,
    /// std.process.abort after a panic.
    abort,
};

const StandaloneTest = struct {
    name: []const u8,
    outcome: StandaloneOutcome,
    /// Each must appear in stderr. Every program marks the line its trace has
    /// to point at with a `// trace: <name>` comment, which only shows up in
    /// stderr if the trace was symbolized.
    stderr: []const []const u8,
};

const standalone_tests = [_]StandaloneTest{
    .{ .name = "error_after_deinit", .outcome = .error_exit, .stderr = &.{
        "error: SomeError",
        "// trace: error_after_deinit",
    } },
    .{ .name = "panic_in_main", .outcome = .abort, .stderr = &.{
        "panic: boom from main",
        "// trace: panic_in_main",
    } },
    .{ .name = "panic_in_task", .outcome = .abort, .stderr = &.{
        "panic: boom from task",
        "// trace: panic_in_task",
    } },
};

/// `zig build standalone`: programs that install `zio.debug_io` as std's debug
/// Io and then crash, checked by how they end and what they print. They cover
/// what std does through debug_io while crashing (locking stderr, reading the
/// executable's debug info to symbolize a trace), which the unit tests cannot
/// reach because the test runner keeps std's own debug Io.
///
/// Always built in Debug: the checks need error return traces and debug info.
fn addStandaloneTests(b: *std.Build, target: std.Build.ResolvedTarget, build_options: BuildOptions) void {
    const step = b.step("standalone", "Run the standalone crash tests");

    const zio = b.createModule(.{
        .root_source_file = b.path("src/zio.zig"),
        .target = target,
        .optimize = .Debug,
        .link_libc = target.result.os.tag != .freestanding,
    });
    zio.addOptions("zio_build_options", build_options.create(b));

    for (standalone_tests) |t| {
        const exe = b.addExecutable(.{
            .name = t.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tests/standalone/{s}.zig", .{t.name})),
                .target = target,
                .optimize = .Debug,
                .imports = &.{.{ .name = "zio", .module = zio }},
            }),
        });

        const run = b.addRunArtifact(exe);
        run.setName(b.fmt("standalone {s}", .{t.name}));
        run.has_side_effects = true;
        run.addCheck(.{
            .expect_term = switch (t.outcome) {
                .error_exit => .{ .exited = 1 },
                // std.process.abort ends a Windows process with exit code 3.
                .abort => if (target.result.os.tag == .windows) .{ .exited = 3 } else .{ .signal = .ABRT },
            },
        });
        for (t.stderr) |match| run.expectStdErrMatch(match);
        step.dependOn(&run.step);
    }
}

const BuildOptions = struct {
    const Backend = enum { poll, linux, epoll, kqueue, io_uring, iocp };
    const Scheduling = enum { single_executor, pinned, work_stealing };
    const ResolveBeneathMode = enum { strict, best_effort };

    backend: ?Backend,
    scheduling: Scheduling,
    resolve_beneath_mode: ResolveBeneathMode,
    no_hacks: bool,
    scheduler_metrics: bool,
    debug_cancel: bool,

    // Enums are passed as tag names and mapped back to zio's own types in
    // src/options.zig.
    fn create(self: BuildOptions, b: *std.Build) *std.Build.Step.Options {
        const options = b.addOptions();
        options.addOption(?[]const u8, "backend", if (self.backend) |v| @tagName(v) else null);
        options.addOption([]const u8, "scheduling", @tagName(self.scheduling));
        options.addOption([]const u8, "resolve_beneath_mode", @tagName(self.resolve_beneath_mode));
        options.addOption(bool, "no_hacks", self.no_hacks);
        options.addOption(bool, "scheduler_metrics", self.scheduler_metrics);
        options.addOption(bool, "debug_cancel", self.debug_cancel);
        return options;
    }
};
