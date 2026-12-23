//! The swarm draw: every range within its bounds, and the least simulation distance from the
//! domains' own rule.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const Swarm = fuzz.swarm.Swarm;
const storage = @import("lightning_rod").storage;
const DeterministicIo = storage.system.DeterministicIo;

test "every range of the draw holds what a run had before it drew, and its own bounds" {
    for (0..4096) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const swarm: Swarm = .draw(prng.random(), 200);
        try std.testing.expect(swarm.checkpoint_bytes >= 4096 and swarm.checkpoint_bytes <= @as(u64, swarm.wal_pages) * storage.page_size / 2);
        try std.testing.expect(std.math.isPowerOfTwo(swarm.ring_bytes));
        try std.testing.expect(swarm.away == 0 or swarm.away == fuzz.swarm.away_ticks);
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

/// A seed's runs with its draw changed to reach one bound: every check after it holds, and its
/// seed line says it was reached. The tick it was reached at.
fn reachBound(mode: fuzz.harness.Mode, comptime change: fn (*Swarm) void) !u64 {
    var prng: std.Random.DefaultPrng = .init(1);
    var swarm: Swarm = .draw(prng.random(), bound_ticks);
    swarm.entity_memory = null;
    swarm.disk.disk_full = null;
    swarm.disk.kernel_death = null;
    change(&swarm);
    const explorers = [_]fuzz.Explorer{fuzz.registry.create()};
    var bytes: [16 * 1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    const agreed = try fuzz.harness.runDrawn(std.heap.page_allocator, std.testing.io, .{ .mode = mode, .ticks = bound_ticks }, &explorers, 1, &swarm, &writer);
    std.debug.print("{s}", .{writer.buffered()});
    try std.testing.expect(agreed);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), " bound=none") == null);
    const marker = " reached@";
    const at = std.mem.lastIndexOf(u8, writer.buffered(), marker).? + marker.len;
    const digits = std.mem.sliceTo(writer.buffered()[at..], '\n');
    return std.fmt.parseInt(u64, std.mem.trimEnd(u8, digits, " "), 10);
}

/// Ticks of events a bound test runs: the bounds are armed early in them.
const bound_ticks = 12;

test "a disk that fills up stops the server cleanly, and its disk with room again holds the last durable commit" {
    _ = try reachBound(.crash, struct {
        fn change(swarm: *Swarm) void {
            swarm.disk.disk_full = 2;
        }
    }.change);
}

test "a replay fills its disk where the straight run did and reaches the same bound at the same tick" {
    _ = try reachBound(.replay, struct {
        fn change(swarm: *Swarm) void {
            swarm.disk.disk_full = 2;
        }
    }.change);
}

test "entities with less than a tick's room stop the server cleanly before its first tick" {
    const reached = try reachBound(.crash, struct {
        fn change(swarm: *Swarm) void {
            swarm.entity_memory = fuzz.swarm.entity_memory_min;
        }
    }.change);
    try std.testing.expectEqual(@as(u64, 1), reached);
}

test "entities that use up their memory stop the server cleanly between ticks" {
    const reached = try reachBound(.crash, struct {
        fn change(swarm: *Swarm) void {
            swarm.entity_memory = fuzz.swarm.entity_memory_min + 8 * fuzz.entities.pool.page_bytes;
        }
    }.change);
    try std.testing.expect(reached > 1);
}

test "a kernel that dies under the server fails it with an I/O error, and its disk holds what a power cut would" {
    _ = try reachBound(.power, struct {
        fn change(swarm: *Swarm) void {
            swarm.disk.kernel_death = .{ .at = 2, .share = 1 << 31 };
        }
    }.change);
}

test "a full disk that fails the chunk store under terrain's writes is a bound at a crash's reads" {
    // A coverage guided input (CI run 51195838565): its disk fills, terrain's next write fails the
    // chunk store, and the tick's own steps pass before a crash reads the ground from it.
    const explorers = [_]fuzz.Explorer{fuzz.registry.create()};
    var bytes: [16 * 1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    const agreed = try fuzz.harness.runBytes(std.heap.page_allocator, std.testing.io, @embedFile("inputs/full_disk_ground.bytes"), &explorers, &writer);
    std.debug.print("{s}", .{writer.buffered()});
    try std.testing.expect(agreed);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), " bound=DiskFull") != null);
}

/// Whether a server of the fuzzer's scene opens with `bytes` of entity memory past what players
/// take.
fn opensWith(bytes: usize) !bool {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 1 });
    defer deterministic.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    var swarm: Swarm = .draw(prng.random(), bound_ticks);
    swarm.entity_memory = bytes;
    // The most of each distance the draw takes: open sizes nothing smaller by them.
    swarm.view_distance = fuzz.swarm.view_distance_max;
    swarm.simulation_distance = fuzz.swarm.simulation_distance_max;
    var server: fuzz.Server = undefined;
    server.open(std.heap.page_allocator, deterministic.io(), fuzz.harness.setup(deterministic.disk, &swarm), 1, .one_moving, fuzz.harness.world_path, .fresh, true) catch |err| switch (err) {
        error.MemoryExhausted, error.EntitiesFull => return false,
        else => return err,
    };
    _ = server.letGo();
    return true;
}

test "the entity memory floor is the least a server opens with, so it runs out in a tick" {
    const page_bytes = fuzz.entities.pool.page_bytes;
    var low: usize = 0;
    var high: usize = fuzz.swarm.entity_memory_max / page_bytes;
    try std.testing.expect(try opensWith(high * page_bytes));
    // The least page count that opens lies in (low, high].
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (try opensWith(middle * page_bytes)) high = middle else low = middle;
    }
    try std.testing.expectEqual(high * page_bytes, fuzz.swarm.entity_memory_min);
}
