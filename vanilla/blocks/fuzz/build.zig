//! The explosions' fuzzer: the registry explorer and the explosions' own, with every check.

const std = @import("std");
const simulation_fuzz = @import("simulation_fuzz");

pub fn build(b: *std.Build) void {
    simulation_fuzz.addFuzzer(b, .{ .name = "explosions", .explorer = b.path("explosions.zig") });
}
