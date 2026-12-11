//! The world as bodies read it, one for every kind that moves: the blocks in memory, their
//! classes, room to gather colliders in, and for each world a level with its
//! height, its border and the entities bodies collide with. Mobs, boats, items and orbs all read
//! through it.

const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const worlds = @import("worlds");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Batch = @import("world_blocks").Batch;
const entities = @import("entities");
const Blocks = @import("vanilla_content").blocks.Blocks;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const body = @import("body.zig");
const mob_blocks = @import("mob_blocks.zig");
const EntityCollisions = @import("entity_collisions.zig").EntityCollisions;
const Players = @import("players").players.Players;
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;
const LevelRandom = @import("vanilla_world").level_random.LevelRandom;

pub const Levels = struct {
    pub const id = "minecraft:body_levels";
    pub const Configuration = struct {
        /// Sections whose blocks of 4x4x4 are known to hold, or not, what affects a moving body: a
        /// power of two. Forgetting one only means looking at it again.
        clear_sections: usize = 4096,
    };
    pub const Dependencies = struct {
        chunks: *chunks.Chunks,
        world_blocks: *WorldBlocks,
        worlds: *worlds.Worlds,
        block_definitions: *Blocks,
        level_random: *LevelRandom,
        /// The border bodies collide with, and the entities, where the server has them.
        world_border: ?*WorldBorder = null,
        collisions: ?*EntityCollisions = null,
        /// The entities, whose sleepers block edits wake, where the server has them.
        entities: ?*entities.Entities = null,
    };

    deps: Dependencies,
    blocks: *mob_blocks.MobBlocks,
    /// Room to gather colliders in, which every move fills and leaves.
    colliders: *body.Colliders,
    air: u16,
    /// Level.random, which the weather shares.
    random: *JavaRandom,
    /// Per block state, bit `affecting`: whether a body moving in or through it can be changed by
    /// it. Space without any is crossed without reading its blocks.
    affecting_states: []u8,
    /// Which blocks of 4x4x4 of sections read lately hold such states.
    occupied: chunks.occupancy.Table,
    /// The states of the section `occupancy` reads.
    section_states: [4096]u16 = undefined,

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Levels {
        const self = try allocator.create(Levels);
        const colliders = try allocator.create(body.Colliders);
        // The tick's pool: what a move meets takes pages while it is gathered, however much.
        colliders.* = try .init(allocator, &deps.world_blocks.pool);
        self.* = .{
            .deps = deps,
            .blocks = try mob_blocks.MobBlocks.init(allocator, deps.block_definitions),
            .colliders = colliders,
            .air = @intCast(game_data.registry.blockStateId("minecraft:air").?),
            .random = &deps.level_random.random,
            .affecting_states = try allocator.alloc(u8, game_data.registry.block_state_names.len),
            .occupied = try chunks.occupancy.Table.init(allocator, configuration.clear_sections),
        };
        try self.markAffecting();
        // After the blocks' own tags, which they follow first.
        try deps.block_definitions.registry.onChange(self, markAffecting);
        deps.world_blocks.mark(self.blocks.marks);
        try deps.world_blocks.follow(.init(Levels, self, blocksEdited));
        return self;
    }

    /// Blocks were edited: the section's space is looked at again, and sleepers near wake.
    fn blocksEdited(self: *Levels, batch: Batch) !void {
        self.occupied.forget(batch.section);
        if (self.deps.entities != null) try self.wakeSleepers(batch);
    }

    /// Blocks without a collision shape whose shapes follow more than the block, which a body
    /// inside them may meet. Erring towards more only costs time: their space is looked at block
    /// by block.
    const contextual_blocks = [_][]const u8{ "minecraft:scaffolding", "minecraft:light", "minecraft:structure_void" };

    const affecting: u8 = 1;

    /// What affects a moving body, by state, and the space known not to hold it forgotten, as
    /// tags may have changed what does.
    fn markAffecting(self: *Levels) !void {
        const registry = game_data.registry;
        for (registry.block_state_names, self.affecting_states, 0..) |name, *property, state| {
            const shape = registry.collision_shapes[registry.block_state_collision_shape[state]];
            const block = name[0 .. std.mem.indexOfScalar(u8, name, '[') orelse name.len];
            const contextual = for (contextual_blocks) |listed| {
                if (std.mem.eql(u8, block, listed)) break true;
            } else false;
            // What holds a fluid, and what handles entityInside, as the game data says.
            const inside = game_data.physics.get(@intCast(state)).fluid != .none or game_data.physics.meetings(@intCast(registry.block_state_to_block[state])).inside;
            // What a fast fall through ends the fall at, as Entity.move clips for it.
            const resets_fall = self.blocks.get(@intCast(state)).flags.fall_damage_resetting;
            property.* = if (shape.count > 0 or contextual or inside or resets_fall) affecting else 0;
        }
        self.occupied.clear();
    }

    /// Whether no block of 4x4x4 within a block of the box from `from` to `to` holds anything that
    /// affects a moving body: then a move or a trace between them meets nothing, no fluid or
    /// block acts on it, and nothing below slows it.
    pub fn clear(self: *Levels, world: u32, from: [3]f64, to: [3]f64) !bool {
        var low: [3]i32 = undefined;
        var high: [3]i32 = undefined;
        for (0..3) |axis| {
            const a = @min(from[axis], to[axis]);
            const b = @max(from[axis], to[axis]);
            // Far or strange paths are looked at block by block.
            if (!std.math.isFinite(a) or !std.math.isFinite(b) or b - a > 128 or @abs(a) > 30_000_000 or @abs(b) > 30_000_000) return false;
            low[axis] = @as(i32, @intFromFloat(@floor(a))) - 1;
            high[axis] = @as(i32, @intFromFloat(@floor(b))) + 1;
        }
        const dimension = (self.deps.worlds.get(world) orelse return error.UnknownWorld).dimension;
        const minimum = dimension.minimumSection() * 16;
        const maximum = minimum + @as(i32, @intCast(dimension.sectionCount() * 16));
        var sy = low[1] >> 4;
        while (sy <= high[1] >> 4) : (sy += 1) {
            if (sy * 16 >= maximum or sy * 16 + 15 < minimum) continue;
            var sx = low[0] >> 4;
            while (sx <= high[0] >> 4) : (sx += 1) {
                var sz = low[2] >> 4;
                while (sz <= high[2] >> 4) : (sz += 1) {
                    const section: chunks.Section = .{ .world = world, .x = sx, .y = sy, .z = sz };
                    if (blocksWithin(section, low, high) & try self.occupancy(section) != 0) return false;
                }
            }
        }
        return true;
    }

    /// The blocks of 4x4x4 of a section that a box of cells reaches.
    fn blocksWithin(section: chunks.Section, low: [3]i32, high: [3]i32) u64 {
        const base: [3]i32 = .{ section.x * 16, section.y * 16, section.z * 16 };
        var span: [3][2]u6 = undefined;
        for (0..3) |axis| {
            span[axis] = .{ @intCast(@divFloor(@max(low[axis] - base[axis], 0), 4)), @intCast(@divFloor(@min(high[axis] - base[axis], 15), 4)) };
        }
        const row = (@as(u64, 0xf) >> @intCast(3 - (span[0][1] - span[0][0]))) << span[0][0];
        var result: u64 = 0;
        var y = span[1][0];
        while (y <= span[1][1]) : (y += 1) {
            var z = span[2][0];
            while (z <= span[2][1]) : (z += 1) result |= row << (y * 16 + z * 4);
        }
        return result;
    }

    /// A section's blocks of 4x4x4 that hold what affects a moving body, read once until edited.
    fn occupancy(self: *Levels, section: chunks.Section) !u64 {
        if (self.occupied.get(section)) |mask| return mask;
        const loaded = self.deps.world_blocks;
        // What is not in memory holds nothing yet, and is looked at again.
        const place = loaded.place(section.world, section.x, section.y, section.z) orelse return 0;
        loaded.view(place).copy(&self.section_states);
        const mask = try chunks.occupancy.of(.{ .dense = @ptrCast(&self.section_states) }, self.affecting_states, affecting);
        self.occupied.put(section, mask);
        return mask;
    }

    /// Sleepers listening for blocks wake where an edit is within a block of their boxes: what
    /// they rest on, are in or are next to may have changed. Those of the sections about the
    /// edited one, a section each way, are looked at. A great many edits at once stand for every
    /// block of the section.
    fn wakeSleepers(self: *Levels, batch: Batch) !void {
        const sleeping = &self.deps.entities.?.sleeping;
        if (sleeping.countOf(sleeping.kinds) == 0) return;
        const section = batch.section;
        if (!entities.space.holdsEntities(section.x, section.y, section.z)) return;
        const low: [3]f64 = .{ @floatFromInt((section.x - 1) * 16), @floatFromInt((section.y - 1) * 16), @floatFromInt((section.z - 1) * 16) };
        const high: [3]f64 = .{ std.math.nextAfter(f64, low[0] + 48, -std.math.inf(f64)), std.math.nextAfter(f64, low[1] + 48, -std.math.inf(f64)), std.math.nextAfter(f64, low[2] + 48, -std.math.inf(f64)) };
        const Edited = struct {
            section: chunks.Section,
            edits: []const chunks.BlockEdit,
            fn reaches(context: *anyopaque, reach: entities.Feet) bool {
                const edited: *const @This() = @ptrCast(@alignCast(context));
                if (edited.edits.len > 64) return true;
                const origin: [3]i32 = .{ edited.section.x * 16, edited.section.y * 16, edited.section.z * 16 };
                for (edited.edits) |edit| {
                    const block: [3]f64 = .{ @floatFromInt(origin[0] + @as(i32, edit.index & 15)), @floatFromInt(origin[1] + @as(i32, edit.index >> 8)), @floatFromInt(origin[2] + @as(i32, (edit.index >> 4) & 15)) };
                    const meets = for (reach.low, reach.high, block) |from, to, corner| {
                        if (corner + 1 < from - 1 or corner > to + 1) break false;
                    } else true;
                    if (meets) return true;
                }
                return false;
            }
        };
        var edited: Edited = .{ .section = section, .edits = batch.edits };
        try sleeping.wakeListening(section.world, .{ .low = low, .high = high }, .{ .blocks = true }, .all, .{ .context = &edited, .reaches = Edited.reaches });
    }

    /// Level.random for what draws through std.Random still, the enchantment effects: eight of
    /// its bits a byte, so the draws come from the level but not in vanilla's kinds.
    pub fn stdRandom(self: *Levels) std.Random {
        return std.Random.init(self.random, struct {
            fn fill(random: *JavaRandom, bytes: []u8) void {
                for (bytes) |*byte| byte.* = @truncate(@as(u32, @bitCast(random.next(8))));
            }
        }.fill);
    }

    /// The world as a body in it reads it.
    /// What blocks do to the bodies that meet them, by block name, which their plugins register
    /// before a section in memory holds them: the sections' marks follow it.
    pub fn registerBehaviour(self: *Levels, names: []const []const u8, behaviour: @import("block_effects.zig").Behaviour) !void {
        for (names) |name| {
            const block = game_data.registry.blocks[@import("vanilla_content").state_names.block(name) orelse return error.UnknownBlock];
            if (self.deps.world_blocks.holdsAny(@intCast(block.min_state), @intCast(block.max_state))) return error.BlockBehaviourTooLate;
        }
        try self.blocks.registerBehaviour(names, behaviour);
    }

    pub fn level(self: *Levels, world: u32) body.Level {
        const definition = self.deps.worlds.get(world).?;
        return .{
            .loaded = self.deps.world_blocks,
            .blocks = self.blocks,
            .world = world,
            .minimum_y = definition.dimension.minimumSection() * 16,
            .height = @intCast(definition.dimension.sectionCount() * 16),
            .air = self.air,
            .border = if (self.deps.world_border) |border| border.bounds(world) else null,
            .colliders = self.colliders,
            .entities = if (self.deps.collisions) |collisions| collisions.source() else null,
            .biome_zoom_seed = Players.hashed_seed,
        };
    }
};
