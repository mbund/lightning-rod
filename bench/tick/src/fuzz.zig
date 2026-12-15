//! Seeded random events thrown at the ground around a player, so a run and its replay can be held
//! to each other tick by tick: blocks set and taken under and beside what lies still,
//! items, orbs, arrows and tridents, boats, sand, TNT, animals, their young growing up and their
//! breeding, the player walking off and back, checkpoints and restarts. What comes next is drawn
//! from the seed alone, never from the world, so the replay meets the same events, and takes what
//! reached each tick from outside from the first run's records.

const std = @import("std");
const assert = std.debug.assert;
const vanilla = @import("vanilla");
const game_data = @import("game_data");
const Simulation = @import("main.zig").Simulation;
const Digests = @import("lightning_rod").Digests;

/// The ground events land on: around the player's 8, 8, on the flat world's grass at 64.
const low: [2]i32 = .{ -24, -24 };
const high: [2]i32 = .{ 40, 40 };
const ground = 64;

const placeable = [_][]const u8{
    "minecraft:air",                  "minecraft:air",            "minecraft:stone",
    "minecraft:dirt",                 "minecraft:water[level=0]", "minecraft:ice",
    "minecraft:blue_ice",             "minecraft:sand",           "minecraft:oak_slab[type=bottom,waterlogged=false]",
    "minecraft:farmland[moisture=0]", "minecraft:cobweb",         "minecraft:lava[level=0]",
    "minecraft:snow[layers=1]",       "minecraft:white_carpet",   "minecraft:glass",
    "minecraft:soul_sand",            "minecraft:magma_block",    "minecraft:honey_block",
    "minecraft:short_grass",
};
const droppable = [_][]const u8{ "minecraft:cobblestone", "minecraft:dirt", "minecraft:wheat", "minecraft:bone" };
const falling = [_][]const u8{ "minecraft:sand", "minecraft:gravel", "minecraft:red_concrete_powder" };
const variants = @typeInfo(@FieldType(vanilla.Boats.Model, "variant")).@"enum".field_names.len;

pub const Fuzz = struct {
    random: std.Random.DefaultPrng,
    states: [placeable.len]u16,
    falling_states: [falling.len]u16,
    items: [droppable.len]@FieldType(@FieldType(vanilla.ItemEntities.Spawn, "stack"), "item"),
    arrow: @FieldType(@FieldType(vanilla.ItemEntities.Spawn, "stack"), "item"),
    trident: @FieldType(@FieldType(vanilla.ItemEntities.Spawn, "stack"), "item"),
    /// The animals it spawned, which its breeding and feeding pick among.
    animals: [256]u64 = undefined,
    animal_count: usize = 0,
    /// How far east of home the player is, and the far end of a walk under way.
    out: f64 = 0,
    turn: ?f64 = null,
    returning: bool = false,
    /// The second player's connection generation while it is here, the last one given, and whether
    /// it came or went before this tick.
    guest: ?u32 = null,
    generation: u32 = 0,
    presence: ?enum { join, leave } = null,

    pub fn init(simulation: *Simulation, seed: u64) !Fuzz {
        var self: Fuzz = .{ .random = .init(seed), .states = undefined, .falling_states = undefined, .items = undefined, .arrow = undefined, .trident = undefined };
        for (&self.states, placeable) |*state, name| state.* = @intCast(game_data.registry.blockStateId(name) orelse return error.UnknownBlockState);
        for (&self.falling_states, falling) |*state, name| state.* = @intCast(game_data.registry.blockStateId(name) orelse return error.UnknownBlockState);
        const items = simulation.get(vanilla.Items);
        for (&self.items, droppable) |*item, name| item.* = try items.define(name);
        self.arrow = try items.define("minecraft:arrow");
        self.trident = try items.define("minecraft:trident");
        return self;
    }

    /// Where the player stands east of home this tick.
    pub fn playerX(self: *const Fuzz) f64 {
        return 8 + self.out;
    }

    /// The events before a tick, each noted in the run.
    pub fn step(self: *Fuzz, simulation: *Simulation, world: u32, tick: usize, run: *Run, slot_free: bool) !void {
        const r = self.random.random();
        if (self.walk(r)) try run.note(tick, .walk_off);
        if (chance(r, 30)) {
            // Up to eight edits in one call, as an explosion or a player's build makes them.
            var edits: [8]vanilla.BlockEdit = undefined;
            const count = 1 + r.uintLessThan(usize, edits.len);
            for (edits[0..count]) |*edit| {
                const at = cell(r);
                edit.* = .{ .position = .{ .x = at[0], .y = ground + r.intRangeAtMost(i32, -1, 2), .z = at[1] }, .state = self.states[r.uintLessThan(usize, self.states.len)] };
            }
            try simulation.get(vanilla.WorldBlocks).set(world, edits[0..count], .{});
            try run.note(tick, .edits);
        }
        if (chance(r, 10)) {
            const dropped = simulation.get(vanilla.ItemEntities);
            const count = 1 + r.uintLessThan(usize, 4);
            const at = spot(r, 1, 6);
            for (0..count) |_| {
                const velocity: [3]f64 = .{ (r.float(f64) - 0.5) * 0.2, r.float(f64) * 0.2, (r.float(f64) - 0.5) * 0.2 };
                _ = try dropped.create(world, at, velocity, .{ .item = self.items[r.uintLessThan(usize, self.items.len)], .count = 1 + r.uintLessThan(u16, 64) });
            }
            try run.note(tick, .items);
        }
        if (chance(r, 5)) {
            try simulation.get(vanilla.Experience).award(world, spot(r, 1, 4), r.intRangeAtMost(i32, 1, 30));
            try run.note(tick, .orbs);
        }
        if (chance(r, 3)) {
            const projectiles = simulation.get(vanilla.Projectiles);
            const count = 1 + r.uintLessThan(usize, 8);
            const tridents = chance(r, 20);
            const from = spot(r, 4, 12);
            for (0..count) |index| {
                const turn = r.float(f64) * 2 * std.math.pi;
                const third = index % 3;
                try projectiles.launch(.{
                    .kind = if (tridents) .trident else .arrow,
                    .world = world,
                    .position = from,
                    .velocity = projectiles.aim(.{ @cos(turn), r.float(f64) - 0.3, @sin(turn) }, 0.3 + r.float(f64) * 2.7, 1.0),
                    .owner = .{ .player = 0 },
                    .stack = .{ .item = if (tridents) self.trident else self.arrow, .count = 1 },
                    .pickup = if (third == 1) .allowed else .disallowed,
                    .loyalty = if (tridents and third != 0) 3 else 0,
                });
            }
            try run.note(tick, if (tridents) .tridents else .arrows);
        }
        if (chance(r, 2)) {
            _ = try simulation.get(vanilla.Boats).spawn(.{ .model = .{ .variant = @fromBackingInt(@intCast(r.uintLessThan(usize, variants))) }, .world = world, .position = spot(r, 1, 5), .yaw = r.float(f32) * 360 });
            try run.note(tick, .boat);
        }
        if (chance(r, 3)) {
            const at = cell(r);
            _ = try simulation.get(vanilla.FallingBlocks).fall(world, .{ .x = at[0], .y = ground + r.intRangeAtMost(i32, 4, 14), .z = at[1] }, self.falling_states[r.uintLessThan(usize, self.falling_states.len)]);
            try run.note(tick, .falling);
        }
        if (chance(r, 0.5)) {
            _ = try simulation.get(vanilla.Tnt).spawn(.{ .world = world, .position = spot(r, 1, 3), .fuse = r.intRangeAtMost(i16, 1, 80) });
            try run.note(tick, .tnt);
        }
        if (chance(r, 1) and self.animal_count < self.animals.len) {
            const species = if (r.boolean()) simulation.get(vanilla.Cow).species else simulation.get(vanilla.Sheep).species;
            const baby = r.boolean();
            const id = try simulation.get(vanilla.Mobs).spawn(.{ .species = species, .world = world, .position = spot(r, 1, 2), .yaw = r.float(f32) * 360, .baby = baby });
            self.animals[self.animal_count] = id;
            self.animal_count += 1;
            try run.note(tick, if (baby) .baby else .animal);
        }
        if (chance(r, 1.5) and self.animal_count > 0) {
            const mobs = simulation.get(vanilla.Mobs);
            const picked = self.animals[r.uintLessThan(usize, self.animal_count)];
            if (try mobs.get(picked)) |mob| if (!mob.entity.removed) {
                // Grown, or near enough that it grows within a few ticks, or in love.
                switch (r.uintLessThan(u8, 3)) {
                    0 => mobs.setAge(mob, -r.intRangeAtMost(i32, 1, 40)),
                    1 => mobs.setAge(mob, 0),
                    else => try mobs.setInLove(mob, null),
                }
                try run.note(tick, .animal_changed);
            };
        }
        if (chance(r, 0.4)) {
            // Every plugin's as the next tick ends, which with verification on asserts the tick digest
            // is as it was. Its record keeps it, so a replay checkpoints where this run did.
            simulation.requestCheckpoint();
            try run.note(tick, .checkpoint);
        }
        if (chance(r, 0.2)) {
            try simulation.get(vanilla.Projectiles).restart();
            try simulation.get(vanilla.ItemEntities).restart();
            try run.note(tick, .restart);
        }
        // A second player comes and goes, through the sessions as any does.
        self.presence = null;
        if (chance(r, 0.5)) {
            if (self.guest == null and !slot_free) {
                // The last guest's slot is still held until every observer forgot it.
            } else if (self.guest == null) {
                self.generation += 1;
                self.guest = self.generation;
                self.presence = .join;
                try run.note(tick, .join);
            } else {
                self.presence = .leave;
                self.guest = null;
                try run.note(tick, .leave);
            }
        }
    }

    /// The player walks a block a tick: now and then off east, past where its columns tick, and
    /// back home again.
    fn walk(self: *Fuzz, r: std.Random) bool {
        if (self.turn) |far| {
            if (!self.returning) {
                self.out = @min(far, self.out + 1);
                if (self.out == far) self.returning = true;
            } else {
                self.out = @max(0, self.out - 1);
                if (self.out == 0) self.turn = null;
            }
            return false;
        }
        if (chance(r, 0.4)) {
            self.turn = @floatFromInt(r.intRangeAtMost(i32, 40, 240));
            self.returning = false;
        }
        return self.turn != null;
    }

    fn cell(r: std.Random) [2]i32 {
        return .{ r.intRangeAtMost(i32, low[0], high[0]), r.intRangeAtMost(i32, low[1], high[1]) };
    }

    /// A place over the ground, `from` to `to` blocks up.
    fn spot(r: std.Random, from: f64, to: f64) [3]f64 {
        const at = cell(r);
        return .{ @as(f64, @floatFromInt(at[0])) + r.float(f64), ground + from + r.float(f64) * (to - from), @as(f64, @floatFromInt(at[1])) + r.float(f64) };
    }
};

/// What the fuzz step does with each seed.
pub const Mode = enum {
    /// A straight run, then its replay from the first tick in a fresh simulation, as step 3a checks.
    replay,
    /// A straight run, then a trial restarting from each checkpoint it made, at random ticks and
    /// at the hard ones, and one trial restarting from every checkpoint in turn.
    restarts,
    /// A short straight run checkpointing every tick, then a trial restarting from each tick.
    sweep,
};

/// What happened before a tick, for a seed whose runs part to be followed by hand.
pub const What = enum { edits, items, orbs, arrows, tridents, boat, falling, tnt, animal, baby, animal_changed, checkpoint, restart, walk_off, join, leave };
pub const Event = struct { tick: usize, what: What };

/// Why the straight run checkpointed after a tick: a restart from there is a trial.
pub const Why = enum { random, first, last, asks, join, leave, fuses, releases, columns, requested, sweep };
pub const Checkpoint = struct { tick: u64, why: Why };

/// One seed's run: each tick's digest, part by part as the simulation registered them, and the
/// events before each tick, both by tick, the first tick being 1.
pub const Run = struct {
    allocator: std.mem.Allocator,
    seed: u64,
    /// The parts' names, which the plugins keep for as long as the program runs.
    names: [Digests.parts_max][]const u8 = undefined,
    count: usize = 0,
    digests: std.ArrayList(Digests.Snapshot) = .empty,
    events: std.ArrayList(Event) = .empty,
    /// What reached each tick from outside the simulation, as the tick recorded it, and how many
    /// ticks of them a replay has taken.
    inputs: std.ArrayList([]u8) = .empty,
    replayed: usize = 0,
    /// The ticks a checkpoint ended, and why.
    checkpoints: std.ArrayList(Checkpoint) = .empty,

    pub fn deinit(self: *Run) void {
        for (self.inputs.items) |bytes| self.allocator.free(bytes);
        self.inputs.deinit(self.allocator);
        self.digests.deinit(self.allocator);
        self.events.deinit(self.allocator);
        self.checkpoints.deinit(self.allocator);
    }

    /// A tick's record, kept for the replay.
    pub fn keepInputs(self: *Run, bytes: []const u8) !void {
        try self.inputs.append(self.allocator, try self.allocator.dupe(u8, bytes));
    }

    /// The last tick's record again, after a checkpoint ended it once it had run.
    pub fn amendInputs(self: *Run, bytes: []const u8) void {
        const last = self.inputs.items[self.inputs.items.len - 1];
        assert(last.len == bytes.len);
        @memcpy(last, bytes);
    }

    /// The record of the next tick to replay.
    pub fn nextInputs(self: *Run) ![]const u8 {
        if (self.replayed == self.inputs.items.len) return error.ReplayRanOut;
        self.replayed += 1;
        return self.inputs.items[self.replayed - 1];
    }

    /// The tick digest as the tick ends, every part of it.
    pub fn record(self: *Run, simulation: *Simulation) !void {
        try self.digests.append(self.allocator, try self.take(simulation));
    }

    fn take(self: *Run, simulation: *Simulation) !Digests.Snapshot {
        const parts = simulation.digests.registered();
        if (self.count == 0) {
            for (parts, self.names[0..parts.len]) |part, *name| name.* = part.name;
            self.count = parts.len;
        }
        if (parts.len != self.count) return error.DigestPartsChanged;
        var snapshot: Digests.Snapshot = @splat(0);
        try simulation.digests.take(&snapshot);
        return snapshot;
    }

    pub fn note(self: *Run, tick: usize, what: What) !void {
        try self.events.append(self.allocator, .{ .tick = tick, .what = what });
    }

    pub fn checkpointed(self: *Run, tick: u64, why: Why) !void {
        try self.checkpoints.append(self.allocator, .{ .tick = tick, .why = why });
    }

    pub fn whyAt(self: *const Run, tick: u64) ?Why {
        for (self.checkpoints.items) |checkpoint| if (checkpoint.tick == tick) return checkpoint.why;
        return null;
    }

    /// Holds a replay's tick to this run's, on every part. Where they part, says so with the
    /// restarts the replay made, the parts that differ and the events of the twenty ticks before.
    pub fn agrees(self: *Run, simulation: *Simulation, tick: u64, restarts: []const u64, writer: *std.Io.Writer) !bool {
        const replayed = try self.take(simulation);
        const straight = &self.digests.items[tick - 1];
        if (std.mem.eql(u64, straight[0..self.count], replayed[0..self.count])) return true;
        try writer.print("fuzz seed={d}: a replay restarted at", .{self.seed});
        for (restarts) |restart| try writer.print(" {d}({s})", .{ restart, if (self.whyAt(restart)) |why| @tagName(why) else "?" });
        if (restarts.len == 0) try writer.writeAll(" no tick");
        try writer.print(" parts from the straight run at tick {d} in", .{tick});
        for (self.names[0..self.count], straight[0..self.count], replayed[0..self.count]) |name, one, other| if (one != other) try writer.print(" {s}", .{name});
        try writer.writeAll(", after");
        for (self.events.items) |event| if (event.tick <= tick and event.tick + 20 >= tick) try writer.print(" {s}@{d}", .{ @tagName(event.what), event.tick });
        try writer.writeAll("\n");
        return false;
    }
};

/// True `percent` times in a hundred.
pub fn chance(r: std.Random, percent: f64) bool {
    return r.float(f64) * 100 < percent;
}
