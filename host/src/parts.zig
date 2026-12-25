const std = @import("std");
const builtin = @import("builtin");
const lightning_rod = @import("lightning_rod");
const metrics = lightning_rod.metrics;
const terrain = @import("terrain");
const Chunks = @import("chunks").Chunks;
const Worker = @import("chunks").GenerationWorker;
const Disk = @import("records").Disk;
const Keeper = @import("records").Keeper;
const Loops = lightning_rod.system.loop.Loops;
const Part = lightning_rod.system.loop.Part;
const timing = @import("timing.zig");

/// Every part of a server but its tick, on the loops that step them. The thread that ticks has them
/// go on `until` its next tick. Single-threaded it steps all of them itself meanwhile, else each has
/// a thread of its own, and nothing else differs.
pub const Parts = struct {
    allocator: std.mem.Allocator,
    worlds: []World,
    workers: []Worker,
    kinds: []Kind,
    /// The longest step of each kind of part between two ticks.
    steps: std.EnumArray(Kind, metrics.Timer),
    loops: Loops,

    /// What a world's parts work on.
    pub const World = struct {
        terrain: terrain.terrain.Terrain,
        disk: Disk,

        pub fn of(simulation: anytype, keeper: *Keeper) World {
            return .{
                .terrain = .{ .chunks = simulation.get(Chunks), .streaming = simulation.get(terrain.streaming.Streaming), .io = simulation.io },
                .disk = .{ .keeper = keeper },
            };
        }
    };

    const Kind = enum { sessions, terrain, generation, disk };

    /// As many generate each world as its chunks say, the same for all. One loop needs no second
    /// worker.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, network: Part, worlds: []const World, registry: *metrics.Registry) !*Parts {
        const threads = worlds[0].terrain.chunks.generation_workers;
        for (worlds) |world| if (world.terrain.chunks.generation_workers != threads) return error.InvalidGenerationWorkers;
        const each = if (builtin.single_threaded) 1 else threads;
        const self = try allocator.create(Parts);
        errdefer allocator.destroy(self);
        self.allocator = allocator;
        self.worlds = try allocator.dupe(World, worlds);
        errdefer allocator.free(self.worlds);
        self.workers = try allocator.alloc(Worker, worlds.len * each);
        errdefer allocator.free(self.workers);
        self.kinds = try allocator.alloc(Kind, 1 + worlds.len * (each + 2));
        errdefer allocator.free(self.kinds);
        const parts = try allocator.alloc(Part, self.kinds.len);
        errdefer allocator.free(parts);
        self.loops = .{ .io = io, .parts = parts };
        inline for (comptime std.enums.values(Kind)) |kind| self.steps.set(kind, try registry.timer(.{ .name = "server.step." ++ @tagName(kind), .description = "Longest step of a part between two ticks" }));
        self.kinds[0] = .sessions;
        parts[0] = network;
        for (self.worlds, 0..) |*world, index| {
            const at = 1 + index * (each + 2);
            self.kinds[at] = .terrain;
            parts[at] = world.terrain.part();
            for (self.workers[index * each ..][0..each], parts[at + 1 ..][0..each], self.kinds[at + 1 ..][0..each], 0..) |*worker, *part, *kind, number| {
                worker.* = .{ .queue = world.terrain.chunks.generation };
                kind.* = .generation;
                part.* = worker.part(number);
            }
            self.kinds[at + 1 + each] = .disk;
            parts[at + 1 + each] = world.disk.part();
        }
        return self;
    }

    /// Whatever goes still comes to rest first.
    pub fn deinit(self: *Parts) void {
        self.loops.rest(null) catch {};
        // The worlds may outlive the parts, and close after them: nothing of theirs still rings one.
        for (self.worlds) |*world| {
            std.debug.assert(world.disk.keeper.bell == null);
            for (world.terrain.chunks.generation.workers) |bell| std.debug.assert(bell == null);
        }
        self.allocator.free(self.loops.parts);
        self.allocator.free(self.kinds);
        self.allocator.free(self.workers);
        self.allocator.free(self.worlds);
        self.allocator.destroy(self);
    }

    /// From the start, or on from a `rest` that was for a reload.
    pub fn start(self: *Parts) !void {
        // Loops that could not start step nothing.
        errdefer for (self.worlds) |*world| world.disk.release();
        for (self.worlds) |*world| try world.disk.start(self.loops.apart);
        try self.loops.start();
    }

    /// Between two ticks. The error of what failed ends it. A step that took longer than a tick is
    /// told of at once: on one loop it made the tick late.
    pub fn until(self: *Parts, time: i96) !void {
        try self.loops.until(time);
        for (self.loops.parts, self.kinds) |*part, kind| {
            const took = part.longest.swap(0, .monotonic);
            if (took != 0) self.steps.get(kind).observe(took);
            if (took > timing.tick_ns) std.log.warn("event=part_stalled part={s} step_ms={d}", .{ part.name, took / std.time.ns_per_ms });
        }
        try self.check();
    }

    /// All of them come to rest and their threads end. From then on whoever waits for a keeper steps
    /// it.
    pub fn rest(self: *Parts, deadline: ?std.Io.Clock.Timestamp) !void {
        try self.loops.rest(if (deadline) |by| by.raw.nanoseconds else null);
        try self.check();
    }

    /// The same for good, after the last tick and before the stop's commit, which takes what terrain
    /// writes meanwhile. The light the tick has in memory is made into frames first, so a start after
    /// it solves none: this thread hands it over, a round at a time, and terrain makes the frames.
    /// That is given up at the deadline.
    pub fn leave(self: *Parts, deadline: std.Io.Clock.Timestamp) !void {
        // No player takes frames any more.
        try self.loops.settle(&self.loops.parts[0], null);
        const by = deadline.raw.nanoseconds;
        for (self.worlds) |*world| if (!try self.handOver(world.terrain.streaming.deps.lighting, by)) {
            std.log.warn("event=light_handover_incomplete reason=Timeout", .{});
            break;
        };
        try self.rest(null);
    }

    /// Whether all of a world's light is made into frames, before the deadline.
    fn handOver(self: *Parts, lighting: *terrain.lighting.Lighting, by: i96) !bool {
        while (lighting.leave(&self.loops.home)) while (true) {
            try self.loops.look();
            if (lighting.handedOut()) break;
            if (std.Io.Clock.now(.awake, self.loops.io).nanoseconds >= by) return false;
            self.loops.own(by);
        };
        return true;
    }

    fn check(self: *Parts) !void {
        for (self.worlds) |*world| try world.disk.keeper.check();
    }
};
