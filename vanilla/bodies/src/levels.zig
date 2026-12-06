//! The world as bodies read it, one for every kind that moves: the blocks in memory, their
//! classes, room to gather colliders in, and for each world a level with its
//! height, its border and the entities bodies collide with. Mobs, boats, items and orbs all read
//! through it.

const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const worlds = @import("worlds");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Blocks = @import("vanilla_content").blocks.Blocks;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const body = @import("body.zig");
const mob_blocks = @import("mob_blocks.zig");
const EntityCollisions = @import("entity_collisions.zig").EntityCollisions;
const Players = @import("players").players.Players;
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;

pub const Levels = struct {
    pub const id = "minecraft:body_levels";
    pub const Configuration = struct {
        /// Level.random, which vanilla seeds anew every start: what is drawn of it matters, in its
        /// order and kind, not the values.
        seed: u64 = 0x6d6f6273,
    };
    pub const Dependencies = struct {
        chunks: *chunks.Chunks,
        world_blocks: *WorldBlocks,
        worlds: *worlds.Worlds,
        block_definitions: *Blocks,
        /// The border bodies collide with, and the entities, where the server has them.
        world_border: ?*WorldBorder = null,
        collisions: ?*EntityCollisions = null,
    };

    deps: Dependencies,
    blocks: *mob_blocks.MobBlocks,
    /// Room to gather colliders in, which every move fills and leaves.
    colliders: *body.Colliders,
    air: u16,
    /// Level.random: one for the server, which every kind and block draws from as vanilla's level
    /// does, mobs, explosions and containers alike.
    random: JavaRandom,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Levels {
        const self = try allocator.create(Levels);
        const colliders = try allocator.create(body.Colliders);
        // The tick's pool: what a move meets takes pages while it is gathered, however much.
        colliders.* = try .init(allocator, &deps.world_blocks.pool);
        self.* = .{
            .deps = deps,
            .blocks = try mob_blocks.MobBlocks.init(allocator, deps.block_definitions),
            .colliders = colliders,
            .air = @intCast(game_data.registry.blockStateId("minecraft:air").?),
            .random = .init(@bitCast(config.seed)),
        };
        deps.world_blocks.mark(self.blocks.marks);
        return self;
    }

    /// Level.random for what draws through std.Random still, the enchantment effects: eight of
    /// its bits a byte, so the draws come from the level but not in vanilla's kinds.
    pub fn stdRandom(self: *Levels) std.Random {
        return std.Random.init(&self.random, struct {
            fn fill(random: *JavaRandom, bytes: []u8) void {
                for (bytes) |*byte| byte.* = @truncate(@as(u32, @bitCast(random.next(8))));
            }
        }.fill);
    }

    /// The world as a body in it reads it.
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
