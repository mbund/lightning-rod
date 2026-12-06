const game_data = @import("game_data");
const std = @import("std");
const chunks = @import("chunks");
const entities = @import("entities");
const inventories = @import("inventories");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Loot = @import("vanilla_items").loot_registry.Loot;
const loot = @import("vanilla_items").loot;
const item_data = @import("vanilla_items").item_data;
const Items = @import("vanilla_items").items.Items;
const Levels = @import("vanilla_bodies").levels.Levels;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const Experience = @import("vanilla_survival").experience.Experience;
const MiningRegistry = @import("mining_registry.zig").MiningRegistry;
const assert = std.debug.assert;

/// What blocks drop as they break, Block.getDrops, popResource and spawnAfterBreak, for every
/// way a block breaks: all of it drawn from Level.random, in vanilla's order.
pub const BlockLoot = struct {
    pub const id = "minecraft:block_loot";

    pub const Configuration = struct { scratch_bytes: usize = 64 * 1024 };
    pub const Dependencies = struct {
        loot: *Loot,
        mining: *MiningRegistry,
        levels: *Levels,
        world_blocks: *WorldBlocks,
        inventories: *inventories.Inventories,
        items: *Items,
        dropped: *ItemEntities,
        experience: *Experience,
    };

    deps: Dependencies,
    scratch: std.heap.FixedBufferAllocator,
    /// Tables that asked more than the scratch or the drops hold, which dropped nothing.
    exhausted: u64 = 0,

    pub const Tool = struct {
        item: ?inventories.Item = null,
        kind: ?u32 = null,
        enchanted: bool = false,

        pub fn resolve(self: *Tool, items: *Items, stack: ?inventories.Stack) !*const Tool {
            const item_id: ?inventories.Item = if (stack) |held| held.item else null;
            if (!std.meta.eql(self.item, item_id)) {
                var resolved: Tool = .{ .item = item_id };
                if (stack) |held| {
                    const prepared = try items.acquire(held);
                    defer prepared.release();
                    resolved.kind = prepared.view.kind;
                    resolved.enchanted = prepared.view.value(.enchantments) != null;
                }
                self.* = resolved;
            }
            assert((self.item == null) == (self.kind == null));
            return self;
        }
    };

    pub const Result = struct {
        speed: f32,
        harvest: bool,
        experience: game_data.physics_data.Experience,
    };

    /// A block as it breaks, what its loot table is asked with.
    pub const Broken = struct {
        world: u32,
        position: chunks.Position,
        state: u16,
        /// LootContextParams.TOOL and the player who broke it, if any.
        tool: ?item_data.View = null,
        player: ?u128 = null,
        /// LootContextParams.THIS_ENTITY: whether an entity broke it.
        entity: bool = true,
        /// LootContextParams.EXPLOSION_RADIUS, for a block an explosion broke.
        explosion_radius: ?f32 = null,
    };

    /// A stack thrown from a block.
    pub const Pop = struct { position: chunks.Position, stack: inventories.Stack };

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*BlockLoot {
        const self = try allocator.create(BlockLoot);
        self.* = .{ .deps = deps, .scratch = .init(try allocator.alloc(u8, configuration.scratch_bytes)) };
        return self;
    }

    pub fn table(self: *const BlockLoot, state: u16) ?*const loot.Table {
        assert(state < game_data.registry.block_state_to_block.len);
        return self.deps.loot.tables.blocks[game_data.registry.block_state_to_block[state]];
    }

    /// Block.getDrops: the stacks its loot table gives, empty ones left out. A table that asks
    /// more than its scratch or the drops hold gives none, and is counted.
    pub fn drops(self: *BlockLoot, broken: Broken, output: *[loot.maximum_drops]inventories.Stack) ![]inventories.Stack {
        const found = self.table(broken.state) orelse return output[0..0];
        assert(found.offsets.len <= 16);
        var neighbors: [16]loot.Neighbor = undefined;
        for (found.offsets, neighbors[0..found.offsets.len]) |offset, *neighbor| {
            neighbor.* = .{ .offset = offset, .state = 0 };
            const at: chunks.Position = .{
                .x = std.math.add(i32, broken.position.x, offset.x) catch continue,
                .y = std.math.add(i32, broken.position.y, offset.y) catch continue,
                .z = std.math.add(i32, broken.position.z, offset.z) catch continue,
            };
            neighbor.state = (try self.deps.world_blocks.read(1, broken.world, .{at}))[0];
        }
        self.scratch.reset();
        const context: loot.Context = .{
            .items = self.deps.items.deps.definitions,
            .state = broken.state,
            .player = broken.player,
            .location = .{ .world = broken.world, .x = @floatFromInt(broken.position.x), .y = @floatFromInt(broken.position.y), .z = @floatFromInt(broken.position.z) },
            .tool = broken.tool,
            .neighbors = neighbors[0..found.offsets.len],
            .entity = broken.entity,
            .explosion_radius = broken.explosion_radius,
            .random = &self.deps.levels.random,
            .scratch = &self.scratch,
        };
        var buffer: [loot.maximum_drops]loot.Drop = undefined;
        const evaluated = found.evaluate(&context, &buffer) catch |err| switch (err) {
            error.OutOfMemory, error.LootCapacity => {
                self.exhausted += 1;
                return output[0..0];
            },
            else => return err,
        };
        var count: usize = 0;
        for (evaluated) |drop| {
            if (drop.count <= 0) continue;
            output[count] = .{ .item = try item_data.define(self.deps.inventories, drop.kind, drop.components), .count = drop.count };
            count += 1;
        }
        return output[0..count];
    }

    /// Block.popResource for each, in order: from a point within a quarter block of the block's
    /// centre, half an item's height down, thrown as a new ItemEntity throws itself.
    pub fn pop(self: *BlockLoot, world: u32, pops: []const Pop) !void {
        var spawns: [64]ItemEntities.Spawn = undefined;
        var made: [64]entities.Id = undefined;
        const random = &self.deps.levels.random;
        // EntityType.ITEM's height, a float, halved as a double.
        const half_item: f64 = @as(f32, 0.25) / 2.0;
        var at: usize = 0;
        while (at < pops.len) {
            const batch = pops[at..@min(pops.len, at + spawns.len)];
            for (batch, spawns[0..batch.len]) |thrown, *spawn| {
                assert(thrown.stack.count > 0);
                // Mth.nextDouble(random, -0.25, 0.25) on each axis.
                const x = @as(f64, @floatFromInt(thrown.position.x)) + 0.5 + (random.nextDouble() * 0.5 + -0.25);
                const y = @as(f64, @floatFromInt(thrown.position.y)) + 0.5 + (random.nextDouble() * 0.5 + -0.25) - half_item;
                const z = @as(f64, @floatFromInt(thrown.position.z)) + 0.5 + (random.nextDouble() * 0.5 + -0.25);
                spawn.* = .{ .world = world, .position = .{ x, y, z }, .velocity = .{ random.nextDouble() * 0.2 - 0.1, 0.2, random.nextDouble() * 0.2 - 0.1 }, .stack = thrown.stack };
            }
            try self.deps.dropped.createMany(spawns[0..batch.len], made[0..batch.len]);
            at += batch.len;
        }
    }

    /// The experience a block gives as it breaks, before a tool's enchantments change it:
    /// DropExperienceBlock's IntProvider sampled, its rolls in order.
    pub fn experience(self: *BlockLoot, state: u16) i32 {
        const range = self.deps.mining.get(state).experience;
        assert(range.rolls == 0 or range.bound > 0);
        var value: i32 = range.minimum;
        for (0..range.rolls) |_| value += self.deps.levels.random.nextIntBounded(range.bound);
        assert(value >= range.minimum and value <= range.maximum());
        return value;
    }

    /// Block.popExperience: orbs at the block's centre.
    pub fn award(self: *BlockLoot, world: u32, position: chunks.Position, amount: i32) !void {
        if (amount <= 0) return;
        try self.deps.experience.award(world, .{ @as(f64, @floatFromInt(position.x)) + 0.5, @as(f64, @floatFromInt(position.y)) + 0.5, @as(f64, @floatFromInt(position.z)) + 0.5 }, amount);
    }

    /// Block.dropResources for each block in turn, broken with nothing in hand: its loot thrown,
    /// then spawnAfterBreak's experience.
    pub fn dropResources(self: *BlockLoot, broken: []const Broken) !void {
        for (broken) |block| {
            assert(block.tool == null);
            var stacks: [loot.maximum_drops]inventories.Stack = undefined;
            var pops: [loot.maximum_drops]Pop = undefined;
            const found = try self.drops(block, &stacks);
            for (found, pops[0..found.len]) |stack, *thrown| thrown.* = .{ .position = block.position, .stack = stack };
            try self.pop(block.world, pops[0..found.len]);
            try self.award(block.world, block.position, self.experience(block.state));
        }
    }
};
