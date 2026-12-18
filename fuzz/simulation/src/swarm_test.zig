//! The swarm draw: every range within its bounds, and the least simulation distance from the
//! domains' own rule.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const Swarm = fuzz.swarm.Swarm;
const storage = @import("lightning_rod").storage;

test "every range of the draw holds what a run had before it drew, and its own bounds" {
    for (0..4096) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const swarm: Swarm = .draw(prng.random(), 200);
        try std.testing.expect(swarm.modes.count() > 0 and swarm.cuts.count() > 0);
        try std.testing.expect(swarm.checkpoint_bytes >= 4096 and swarm.checkpoint_bytes <= @as(u64, swarm.wal_pages) * storage.page_size / 2);
        try std.testing.expect(std.math.isPowerOfTwo(swarm.ring_bytes));
    }
}

test "the least simulation distance is the least whose entities tick the whole ground around the home column" {
    const Simulation = fuzz.vanilla.Domains.Simulation;
    const half: i32 = fuzz.tape.ground_columns / 2;
    var least: ?i32 = null;
    var distance: i32 = fuzz.swarm.simulation_distance_max;
    while (distance >= 0) : (distance -= 1) {
        var area = try Simulation.init(std.testing.allocator, .{ .sources = 1, .maximum_radius = fuzz.swarm.simulation_distance_max, .forced = 0 });
        defer area.deinit(std.testing.allocator);
        // The home player, in column 0, 0, as the scene places it.
        area.move(0, .{ .world = 0, .x = 0, .z = 0, .radius = distance });
        area.update();
        var all = true;
        var x: i32 = -half;
        while (x <= half) : (x += 1) {
            var z: i32 = -half;
            while (z <= half) : (z += 1) all = all and area.reached(.{ .world = 0, .x = x, .z = z }, .entities);
        }
        if (all) least = distance;
    }
    try std.testing.expectEqual(@as(?i32, fuzz.swarm.least_simulation_distance), least);
}
