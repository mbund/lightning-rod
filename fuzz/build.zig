const std = @import("std");

pub fn build(b: *std.Build) void {
    const seed = b.option(u32, "seed", "Deterministic fuzz mutation seed") orelse 0;
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const bytes = b.option([]const u8, "bytes", "A file of one input each fuzz step runs alone without --fuzz, as .zig-cache/f/crash keeps a failed one");
    const runner = fuzzRunner(b, seed, .failures, if (bytes) |path| .{ .cwd_relative = path } else null);
    const lighting = b.dependency("lighting", .{ .target = target, .optimize = optimize }).module("lighting");
    const storage = b.dependency("storage", .{ .target = target, .optimize = optimize });
    const records = b.dependency("records", .{ .target = target, .optimize = optimize });
    const chunks = b.dependency("chunks", .{ .target = target, .optimize = optimize });
    const system = b.dependency("system", .{ .target = target, .optimize = optimize }).module("system");
    const storage_model = b.createModule(.{ .root_source_file = storage.path("src/model_test.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "storage", .module = storage.module("storage") }} });
    const records_model = b.createModule(.{
        .root_source_file = records.path("src/model_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "records", .module = records.module("records") },
            .{ .name = "storage", .module = storage.module("storage") },
        },
    });
    const encoding = b.createModule(.{
        .root_source_file = chunks.path("src/encoding.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "records", .module = records.module("records") }, .{ .name = "storage", .module = storage.module("storage") } },
    });
    const test_step = b.step("test", "Run saved inputs for every fuzzer");
    for ([_][]const u8{ "storage", "records", "chunks", "lighting" }) |name| {
        const tests = b.addTest(.{
            .name = b.fmt("{s}-fuzz", .{name}),
            // The native Debug backend does not emit the coverage tables required by fuzzing.
            .use_llvm = true,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "storage", .module = storage.module("storage") },
                    .{ .name = "lighting", .module = lighting },
                    .{ .name = "records_model", .module = records_model },
                    .{ .name = "storage_model", .module = storage_model },
                    .{ .name = "encoding", .module = encoding },
                    .{ .name = "system", .module = system },
                },
            }),
            .filters = &.{"fuzz"},
            .test_runner = .{ .path = runner, .mode = .server },
        });
        const run = b.addRunArtifact(tests);
        // Fuzz discovery needs the test results even when saved inputs already passed.
        run.has_side_effects = true;
        b.step(name, b.fmt("Fuzz {s} with --fuzz -j1", .{name})).dependOn(&run.step);
        test_step.dependOn(&run.step);
    }
    // The occlusion geometry's fuzz test lives with the package's own tests, which read its
    // private state.
    const occlusion = b.addTest(.{
        .name = "occlusion-fuzz",
        .use_llvm = true,
        .root_module = b.dependency("occlusion", .{ .target = target, .optimize = optimize }).module("occlusion"),
        .filters = &.{"fuzz"},
        .test_runner = .{ .path = runner, .mode = .server },
    });
    const run_occlusion = b.addRunArtifact(occlusion);
    run_occlusion.has_side_effects = true;
    b.step("occlusion", "Fuzz occlusion with --fuzz -j1").dependOn(&run_occlusion.step);
    test_step.dependOn(&run_occlusion.step);
    const guard = b.addExecutable(.{
        .name = "fuzz-thread-guard",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/thread_guard_test.zig"), .target = target, .optimize = optimize }),
    });
    const check_guard = b.addRunArtifact(guard);
    check_guard.addCheck(.{ .expect_term = .{ .signal = .SYS } });
    test_step.dependOn(&check_guard.step);
}

/// What errors a test logs are, in a runner prepared for it.
pub const Logged = enum { failures, printed };

/// The deterministic fuzz runner: one thread, its mutations from `seed`. `b` is this package's.
/// Built without `--fuzz`, a test runs its corpus, or with `replay` only that one input.
pub fn fuzzRunner(b: *std.Build, seed: u32, logged: Logged, replay: ?std.Build.LazyPath) std.Build.LazyPath {
    const executable = b.addExecutable(.{
        .name = "prepare-fuzz-runner",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/prepare_runner.zig"), .target = b.graph.host, .optimize = .debug }),
    });
    const prepare = b.addRunArtifact(executable);
    prepare.addFileArg(std.Build.LazyPath.zig_lib.path(b, "compiler/test_runner.zig"));
    prepare.addArg(b.fmt("{d}", .{seed}));
    prepare.addArg(@tagName(logged));
    prepare.addArg(if (replay == null) "corpus" else "replay");
    const source = prepare.addOutputFileArg("test_runner.zig");
    const files = b.addWriteFiles();
    _ = files.addCopyFile(b.path("src/single_thread.zig"), "single_thread.zig");
    if (replay) |input| _ = files.addCopyFile(input, "replay.bin");
    return files.addCopyFile(source, "test_runner.zig");
}
