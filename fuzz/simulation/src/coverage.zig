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

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const package = @import("explorer");

/// The corpus: the first bytes of the generators of the seeded fuzzer's first seeds.
const corpus_seeds = 4;

/// The explorers, the input and the corpus, kept here rather than on the stack.
const Context = struct {
    explorers: [2]fuzz.Explorer = undefined,
    count: usize = 0,
    input: [fuzz.harness.input_bytes]u8 = undefined,
    corpus: [corpus_seeds][fuzz.harness.input_bytes]u8 = undefined,
    inputs: [corpus_seeds][]const u8 = undefined,
};

var context: Context = .{};

fn runInput(self: *Context, smith: *std.testing.Smith) !void {
    smith.bytesWithHash(&self.input, 1);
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
    for (&context.corpus, &context.inputs, 1..) |*bytes, *input, seed| {
        var generator: std.Random.DefaultPrng = .init(seed);
        generator.fill(bytes);
        input.* = bytes;
    }
    try std.testing.fuzz(&context, runInput, .{ .corpus = &context.inputs });
}
