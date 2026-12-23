//! A fuzzer's coverage guided target: inputs Zig's fuzzer chooses, each run by `runBytes` under
//! the registry explorer and the package's own, with every check of the mode its bytes draw. A run
//! that parts, fails or panics fails its input. A bound reached is a stop, as a seed's run has it.
//! What the simulation logs is the harness's to judge, as in the seeded fuzzer: the runner counts
//! no logged error as a failure.
//!
//!   zig build coverage --fuzz -j1          in Debug, or with --release=safe -Dverify
//!   zig build fuzz -Dbytes=FILE            replays an input, f/crash in the local cache for one that failed
//!
//! Under --fuzz, Zig reruns every run step of the build, the registries' extraction from each
//! release's jar included unless LIGHTNING_ROD_REGISTRIES names them prepared, as CI does.

const builtin = @import("builtin");
const std = @import("std");
const fuzz = @import("simulation_fuzz");
const package = @import("explorer");

/// The corpus: the first bytes of the generators of the seeded fuzzer's first seeds, and the
/// inputs the explorers keep.
const corpus_seeds = 4;

/// The explorers, the input and the corpus, kept here rather than on the stack.
const Context = struct {
    explorers: [2]fuzz.Explorer = undefined,
    count: usize = 0,
    input: [fuzz.harness.input_bytes]u8 = undefined,
    corpus: [corpus_seeds][fuzz.harness.input_bytes]u8 = undefined,
    /// The corpus, as long as the fuzzer runs.
    inputs: []const []const u8 = &.{},
};

var context: Context = .{};

/// The fuzzer's bytes for an input, or the corpus input's. The build leaves std uninstrumented, its
/// counters the most of an input's time, and std built so sees no fuzzer: the bytes the Smith would
/// ask of it are asked here, as the Smith asks them.
fn draw(smith: *std.testing.Smith, input: []u8) void {
    const hash = 1;
    if (builtin.fuzz and smith.in == null) {
        const abi = std.Build.abi.fuzz;
        return abi.fuzzer_bytes(@bitCast(@as(u32, hash | 1)), .fromSlice(input), .fromSlice(std.testing.Smith.baselineWeights(u8)));
    }
    smith.bytesWithHash(input, hash);
}

fn runInput(self: *Context, smith: *std.testing.Smith) !void {
    draw(smith, &self.input);
    // Kept, and shown only for an input that failed.
    var output: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer output.deinit();
    const agreed = fuzz.runBytes(std.heap.page_allocator, std.testing.io, &self.input, self.explorers[0..self.count], &output.writer) catch |err| {
        std.debug.print("{s}", .{output.written()});
        return err;
    };
    if (agreed) return;
    std.debug.print("{s}", .{output.written()});
    return error.RunsPart;
}

test "coverage guided simulation fuzz" {
    // As the seeded fuzzer logs.
    std.testing.log_level = .err;
    context = .{};
    context.explorers[0] = fuzz.registry.create();
    context.count = 1;
    if (package.create()) |own| {
        context.explorers[1] = own;
        context.count = 2;
    }
    var kept: usize = 0;
    for (context.explorers[0..context.count]) |explorer| kept += explorer.inputs.len;
    const inputs = try std.heap.page_allocator.alloc([]const u8, corpus_seeds + kept);
    for (&context.corpus, inputs[0..corpus_seeds], 1..) |*bytes, *input, seed| {
        var generator: std.Random.DefaultPrng = .init(seed);
        generator.fill(bytes);
        input.* = bytes;
    }
    var at: usize = corpus_seeds;
    for (context.explorers[0..context.count]) |explorer| {
        @memcpy(inputs[at..][0..explorer.inputs.len], explorer.inputs);
        at += explorer.inputs.len;
    }
    context.inputs = inputs;
    try std.testing.fuzz(&context, runInput, .{ .corpus = context.inputs });
}
