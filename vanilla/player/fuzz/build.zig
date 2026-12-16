//! The players' fuzzer: the registry explorer and the players' own, with every check.

const std = @import("std");
const simulation_fuzz = @import("simulation_fuzz");

pub fn build(b: *std.Build) void {
    simulation_fuzz.addFuzzer(b, .{ .name = "players", .explorer = b.path("players.zig") });
}
