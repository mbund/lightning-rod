//! Flint and steel and fire charges, as vanilla 1.21.8's FlintAndSteelItem.useOn and
//! FireChargeItem.useOn: they light an unlit campfire, candle or candle cake that is not under
//! water, or else set fire on the face they are used on where fire can stay. Flint and steel
//! wears, a fire charge is used up. What the clicked block does first, as TNT does, is the
//! block's: its handler is bound before these.

const std = @import("std");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const chunks = @import("chunks");
const game_data = @import("game_data");
const Players = @import("players").players.Players;
const Blocks = @import("vanilla_content").blocks.Blocks;
const state_names = @import("vanilla_content").state_names;
const ItemActions = @import("vanilla_items").item_actions.ItemActions;
const item_actions = @import("vanilla_items").item_actions;
const HeldItems = @import("vanilla_inventory").held_items.HeldItems;
const Levels = @import("vanilla_bodies").levels.Levels;
const Effects = @import("vanilla_world").world_effects.Effects;
const Fire = @import("fire.zig").Fire;
const hits_module = @import("vanilla_bodies").hits;
const Hits = hits_module.Hits;

const registry = game_data.registry;

/// The face a place's block was used on, by its id: down, up, north, south, west, east.
const faces = [6][3]i32{ .{ 0, -1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, -1 }, .{ 0, 0, 1 }, .{ -1, 0, 0 }, .{ 1, 0, 0 } };

/// Which tags hold what can be lit, and whether it must say it is dry: CampfireBlock.canLight,
/// CandleBlock.canLight and CandleCakeBlock.canLight.
const lightable = [_]struct { tag: []const u8, dry: bool }{
    .{ .tag = "minecraft:campfires", .dry = true },
    .{ .tag = "minecraft:candles", .dry = true },
    .{ .tag = "minecraft:candle_cakes", .dry = false },
};

pub const FireStarters = struct {
    pub const id = "minecraft:fire_starters";
    pub const Configuration = struct {
        /// Level.threadSafeRandom, which only picks the seeds of sounds.
        seed: u64 = 0x6669726573,
    };
    pub const Dependencies = struct {
        actions: *ItemActions,
        world_blocks: *WorldBlocks,
        fire: *Fire,
        held_items: *HeldItems,
        players: *Players,
        levels: *Levels,
        block_definitions: *Blocks,
        hits: *Hits,
    };

    deps: Dependencies,
    effects: Effects,
    sound_seeds: std.Random.DefaultPrng,
    flint_and_steel: u32,
    fire_charge: u32,
    /// By state: the same block lit, or none for what cannot be lit.
    lit: []u16,
    /// By block: the campfires tag.
    campfires: []bool,
    /// The blocks burning projectiles light, by name.
    shot_blocks: [][]const u8,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*FireStarters {
        const self = try allocator.create(FireStarters);
        self.* = .{
            .deps = deps,
            .effects = try .init(allocator, deps.players),
            .sound_seeds = .init(config.seed),
            .flint_and_steel = @intCast(registry.itemId("minecraft:flint_and_steel") orelse return error.UnknownItem),
            .fire_charge = @intCast(registry.itemId("minecraft:fire_charge") orelse return error.UnknownItem),
            .lit = try allocator.alloc(u16, registry.block_state_names.len),
            .campfires = try allocator.alloc(bool, registry.blocks.len),
            .shot_blocks = try allocator.alloc([]const u8, registry.blocks.len),
        };
        try self.readTags();
        try deps.block_definitions.registry.onChange(self, readTags);
        try deps.actions.on(item_actions.Binding.bind(FireStarters, self, use));
        // Burning projectiles light what the tags held as the server started.
        var count: usize = 0;
        for (registry.blocks, 0..) |info, block| {
            const states = self.lit[@intCast(info.min_state) .. @as(usize, @intCast(info.max_state)) + 1];
            if (std.mem.indexOfNone(u16, states, &.{none}) != null) {
                self.shot_blocks[count] = state_names.nameOf(@intCast(block));
                count += 1;
            }
        }
        try deps.hits.registerProjectileHit(self.shot_blocks[0..count], .{ .context = self, .run = projectileHit });
        return self;
    }

    /// CampfireBlock, CandleBlock and CandleCakeBlock.onProjectileHit: a burning projectile lights
    /// what can be, a campfire where it may act, with flags 11.
    fn projectileHit(context: *anyopaque, hit: hits_module.BlockHit) anyerror!void {
        const self: *FireStarters = @ptrCast(@alignCast(context));
        if (!hit.burning) return;
        const lit = self.litState(hit.state) orelse return;
        if (self.isCampfire(hit.state) and !hit.may_interact) return;
        try self.deps.world_blocks.set(hit.world, &.{.{ .position = hit.position, .state = lit }}, .{ .immediate = true });
    }

    /// The tags come with the definitions, which a datapack may change.
    fn readTags(self: *FireStarters) !void {
        @memset(self.lit, none);
        @memset(self.campfires, false);
        const blocks = self.deps.block_definitions.client.get("minecraft:block") orelse return;
        var renamed: [112]u8 = undefined;
        for (lightable) |kind| {
            const found = blocks.tags.find(kind.tag) orelse continue;
            for (blocks.tags.members(found)) |member| {
                if (member >= blocks.entries.len) continue;
                const block = state_names.block(blocks.entries[member].name) orelse continue;
                if (std.mem.eql(u8, kind.tag, "minecraft:campfires")) self.campfires[block] = true;
                const info = registry.blocks[block];
                for (@as(usize, @intCast(info.min_state))..@as(usize, @intCast(info.max_state)) + 1) |state| {
                    const name = registry.block_state_names[state];
                    const at = std.mem.indexOf(u8, name, "lit=false") orelse continue;
                    if (kind.dry and std.mem.indexOf(u8, name, "waterlogged=false") == null) continue;
                    const lit_name = try std.fmt.bufPrint(&renamed, "{s}lit=true{s}", .{ name[0..at], name[at + "lit=false".len ..] });
                    self.lit[state] = state_names.id(lit_name) orelse return error.UnknownBlockState;
                }
            }
        }
    }

    const none: u16 = 0;

    /// The state lit, for a state that can be: what fire starters and burning projectiles light.
    pub fn litState(self: *const FireStarters, state: u16) ?u16 {
        const lit = self.lit[state];
        return if (lit == none) null else lit;
    }

    /// Whether a state is of a campfire.
    pub fn isCampfire(self: *const FireStarters, state: u16) bool {
        return self.campfires[registry.block_state_to_block[state]];
    }

    fn use(self: *FireStarters, context: *const item_actions.Context) !item_actions.Result {
        const hit = context.hit orelse return .pass;
        const kind = context.item.kind;
        const flint = kind == self.flint_and_steel;
        if (!flint and kind != self.fire_charge) return .pass;
        if (hit.face < 0 or hit.face > 5) return .pass;
        const player = context.player;
        const world = player.world;
        const clicked: chunks.Position = .{ .x = hit.position.x, .y = hit.position.y, .z = hit.position.z };
        const state = (try self.deps.world_blocks.read(1, world, .{clicked}))[0];
        // Flags 11 for flint and steel, setBlockAndUpdate's 3 for a fire charge.
        const flags: reactions.Flags = .{ .immediate = flint };
        if (self.litState(state)) |lit| {
            self.sound(world, clicked, flint, player);
            try self.deps.world_blocks.set(world, &.{.{ .position = clicked, .state = lit }}, flags);
        } else {
            const face = faces[@intCast(hit.face)];
            const target: chunks.Position = .{ .x = clicked.x + face[0], .y = clicked.y + face[1], .z = clicked.z + face[2] };
            if (!try self.deps.fire.canBePlacedAt(world, target)) return .denied;
            self.sound(world, target, flint, player);
            try self.deps.world_blocks.set(world, &.{.{ .position = target, .state = try self.deps.fire.stateAt(world, target) }}, flags);
        }
        if (flint) try self.deps.held_items.wear(context.player, context.hand, 1) else try self.deps.held_items.consume(context.player, context.hand);
        return .applied;
    }

    /// Flint and steel strikes for all but its user, whose client plays it already. A fire charge
    /// sounds for everyone, its pitch of two draws.
    fn sound(self: *FireStarters, world: u32, position: chunks.Position, flint: bool, player: *const Players.Player) void {
        const random = self.deps.levels.random;
        const seed: i64 = @bitCast(self.sound_seeds.next());
        if (flint) {
            const pitch = random.nextFloat() * 0.4 + 0.8;
            self.effects.blockSound(world, position, "minecraft:item.flintandsteel.use", .blocks, 1, pitch, seed, player.handle.?.index);
        } else {
            const first = random.nextFloat();
            const second = random.nextFloat();
            self.effects.blockSound(world, position, "minecraft:item.firecharge.use", .blocks, 1, (first - second) * 0.2 + 1, seed, null);
        }
    }
};
