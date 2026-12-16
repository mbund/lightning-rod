//! The inventories' fuzzer: the registry explorer and the inventories' own, with every check.

const std = @import("std");
const simulation_fuzz = @import("simulation_fuzz");

pub fn build(b: *std.Build) void {
    simulation_fuzz.addFuzzer(b, .{ .name = "inventories", .explorer = b.path("inventories.zig") });
}
