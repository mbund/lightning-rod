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
    pub const Configuration = struct {};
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

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*Levels {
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
        };
        deps.world_blocks.mark(self.blocks.marks);
        if (deps.entities != null) try deps.world_blocks.follow(.init(Levels, self, wakeSleepers));
        return self;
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
        try sleeping.wakeListening(section.world, .{ .low = low, .high = high }, .{ .blocks = true }, .{ .context = &edited, .reaches = Edited.reaches });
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
