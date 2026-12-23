//! The random tick rules a tool builds without a simulation are the server's: the importer keeps
//! counts under them, and the server reads those only when its own rules are the same.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const Server = fuzz.Server;
const server = fuzz.server;
const vanilla = fuzz.vanilla;
const DeterministicIo = @import("lightning_rod").storage.system.DeterministicIo;

test "the random tick rules built without a simulation are those the server's plugins register" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 1 });
    defer deterministic.deinit();
    var running: Server = undefined;
    try running.open(allocator, deterministic.io(), .{ .view_distance = 2, .simulation_distance = 2, .stepped = true }, 1, .idle, "rules/world", .fresh, false);
    defer running.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const rules = try vanilla.randomTickRules(arena.allocator(), running.simulation.get(vanilla.Blocks));
    const ticking = running.simulation.get(vanilla.RandomTicks);
    try std.testing.expectEqualSlices(u8, &ticking.topology.fingerprint, &rules.layer.fingerprint(vanilla.RandomTicks.id));
}
