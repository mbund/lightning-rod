//! CampfireBlock and SoulCampfireBlock: placed facing where the player looks, lit unless placed
//! in water, and a signal fire over a hay bale, which they keep up with as the block below changes.
//! Water filling one puts it out (fluids.zig), as do shovels (tool_actions.zig).
//!
//! CampfireBlockEntity: four slots of food, each cooking for its recipe's time while the campfire
//! burns and cooling two a tick while it is out, the cooked food dropped. Its slots are the
//! block's inventory, and it ticks among the furnaces while it holds food (furnace.zig).

const std = @import("std");
const game_data = @import("game_data");
const inventories = @import("inventories");
const item_data = @import("vanilla_items").item_data;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const HeldItems = @import("vanilla_inventory").held_items.HeldItems;
const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
const placement = @import("vanilla_blocks").placement;
const containers = @import("containers.zig");

const assert = std.debug.assert;

/// The slots of a campfire's inventory.
pub const slots = 4;
/// A campfire's record: format byte 4, then each slot's progress and cooking time.
pub const encoded_bytes = 1 + slots * 8;

/// Direction.from2DDataValue order, which Direction.fromYRot indexes by quarter turn.
pub const Facing = enum(u2) { south, west, north, east };
pub const Kind = enum(u1) { campfire, soul_campfire };
pub const Properties = struct { facing: Facing, lit: bool, signal_fire: bool, waterlogged: bool };

/// Each kind's 32 states, in the registry's order: facing, then lit, signal fire and waterlogged,
/// each true before false.
pub const Layout = struct {
    first: [2]u16,

    /// The registry orders facings north, south, west, east.
    const registry_facing = [4]Facing{ .north, .south, .west, .east };

    pub fn init() !Layout {
        var self: Layout = undefined;
        for (&self.first, [_][]const u8{ "campfire", "soul_campfire" }) |*first, name| {
            var buffer: [96]u8 = undefined;
            first.* = @intCast(game_data.registry.blockStateId(try std.fmt.bufPrint(&buffer, "minecraft:{s}[facing=north,lit=true,signal_fire=true,waterlogged=true]", .{name})).?);
        }
        // The layout `stateOf` counts on, checked against every name.
        for (self.first, [_][]const u8{ "campfire", "soul_campfire" }) |first, name| for (0..32) |offset| {
            var buffer: [96]u8 = undefined;
            const state: u16 = first + @as(u16, @intCast(offset));
            const properties = self.propertiesOf(state);
            const expected = try std.fmt.bufPrint(&buffer, "minecraft:{s}[facing={t},lit={},signal_fire={},waterlogged={}]", .{ name, properties.facing, properties.lit, properties.signal_fire, properties.waterlogged });
            if (!std.mem.eql(u8, game_data.registry.blockStateName(state).?, expected)) return error.UnexpectedCampfireStates;
        };
        return self;
    }

    pub fn kindOf(self: Layout, state: u16) ?Kind {
        for (self.first, 0..) |first, kind| if (state >= first and state < first + 32) return @fromBackingInt(@intCast(kind));
        return null;
    }

    pub fn propertiesOf(self: Layout, state: u16) Properties {
        const offset = state - self.first[@backingInt(self.kindOf(state).?)];
        return .{
            .facing = registry_facing[offset / 8],
            .lit = offset & 4 == 0,
            .signal_fire = offset & 2 == 0,
            .waterlogged = offset & 1 == 0,
        };
    }

    pub fn stateOf(self: Layout, kind: Kind, properties: Properties) u16 {
        const facing: u16 = @intCast(std.mem.indexOfScalar(Facing, &registry_facing, properties.facing).?);
        return self.first[@backingInt(kind)] + facing * 8 + @as(u16, @intFromBool(!properties.lit)) * 4 + @as(u16, @intFromBool(!properties.signal_fire)) * 2 + @intFromBool(!properties.waterlogged);
    }
};

/// CampfireBlockEntity.cookingProgress and cookingTime, by slot.
pub const State = struct {
    progress: [slots]u32 = @splat(0),
    time: [slots]u32 = @splat(0),

    pub fn decode(bytes: []const u8) !State {
        if (bytes.len != encoded_bytes or bytes[0] != 4) return error.CorruptCampfire;
        var self: State = .{};
        for (0..slots) |slot| {
            self.progress[slot] = std.mem.readInt(u32, bytes[1 + slot * 8 ..][0..4], .little);
            self.time[slot] = std.mem.readInt(u32, bytes[5 + slot * 8 ..][0..4], .little);
            if (self.progress[slot] > self.time[slot] or self.time[slot] > std.math.maxInt(i32)) return error.CorruptCampfire;
        }
        return self;
    }

    pub fn encode(self: State, bytes: []u8) []const u8 {
        assert(bytes.len >= encoded_bytes);
        bytes[0] = 4;
        for (0..slots) |slot| {
            assert(self.progress[slot] <= self.time[slot]);
            std.mem.writeInt(u32, bytes[1 + slot * 8 ..][0..4], self.progress[slot], .little);
            std.mem.writeInt(u32, bytes[5 + slot * 8 ..][0..4], self.time[slot], .little);
        }
        return bytes[0..encoded_bytes];
    }
};

/// The most CampfireBlockEntity.getUpdateTag takes.
pub const data_max = @import("vanilla_content").container_blocks.campfire_data_max;

/// CampfireBlockEntity.getUpdateTag: ContainerHelper.saveAllItems keeping the list when empty, each
/// food with its slot, id and count, as clients are told what lies on the campfire. Components are
/// not sent: food shows as its plain item.
pub fn updateTag(output: *[data_max]u8, items: *@import("vanilla_items").items.Items, contents: [slots]?inventories.Stack) ![]const u8 {
    var writer: std.Io.Writer = .fixed(output);
    var count: i32 = 0;
    for (contents) |stack| count += @intFromBool(stack != null);
    try writer.writeByte(10);
    try tagName(&writer, 9, "Items");
    try writer.writeByte(10);
    try writer.writeInt(i32, count, .big);
    for (contents, 0..) |value, slot| {
        const stack = value orelse continue;
        try tagName(&writer, 1, "Slot");
        try writer.writeByte(@intCast(slot));
        const name = game_data.registry.item_names[try items.kind(stack)];
        try tagName(&writer, 8, "id");
        try writer.writeInt(u16, @intCast(name.len), .big);
        try writer.writeAll(name);
        try tagName(&writer, 3, "count");
        try writer.writeInt(i32, stack.count, .big);
        try writer.writeByte(0);
    }
    try writer.writeByte(0);
    return writer.buffered();
}

fn tagName(writer: *std.Io.Writer, tag: u8, name: []const u8) !void {
    try writer.writeByte(tag);
    try writer.writeInt(u16, @intCast(name.len), .big);
    try writer.writeAll(name);
}

/// CampfireBlockEntity.cookTick while lit, else cooldownTick: the slots after, food that is done
/// dropped as it finishes, slot by slot.
pub fn advance(self: *containers.Containers, key: containers.Key, state: *State, lit: bool, contents: [slots]inventories.Contents) ![slots]?inventories.Stack {
    var next: [slots]?inventories.Stack = undefined;
    for (contents, &next) |value, *stack| stack.* = value.stack;
    if (!lit) {
        for (&state.progress, state.time) |*progress, time| if (progress.* > 0) {
            progress.* = @min(progress.* -| 2, time);
        };
        return next;
    }
    const corner: [3]f64 = .{ @floatFromInt(key.position.x), @floatFromInt(key.position.y), @floatFromInt(key.position.z) };
    const items = self.deps.inventory.deps.items;
    for (&next, &state.progress, state.time) |*stack, *progress, time| {
        const food = stack.* orelse continue;
        // Food goes in with its recipe's time, never 0, and leaves once its progress reaches it.
        assert(time > 0 and progress.* < time);
        progress.* += 1;
        if (progress.* < time) continue;
        // RecipeManager.CachedCheck.getRecipeFor, the food itself when nothing cooks it any more.
        const cooked: inventories.Stack = if (self.deps.campfire_recipes.table.recipes[try items.kind(food)]) |recipe| .{
            .item = recipe.item_id orelse try item_data.define(self.deps.inventories, recipe.output, recipe.components),
            .count = recipe.count,
        } else food;
        try self.dropStacks(key.world, corner, &.{cooked});
        stack.* = null;
    }
    return next;
}

pub const Campfires = struct {
    pub const id = "minecraft:campfires";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
        players: *Players,
        player_states: *PlayerStates,
        containers: *containers.Containers,
        held_items: *HeldItems,
    };

    deps: Dependencies,
    layout: Layout,
    hay_block: u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Campfires {
        const self = try allocator.create(Campfires);
        self.* = .{ .deps = deps, .layout = try .init(), .hay_block = game_data.registry.block_state_to_block[@intCast(game_data.registry.blockStateId("minecraft:hay_block[axis=y]").?)] };
        for (self.layout.first) |first| {
            try deps.actions.register(BlockActions.Handler.init(self, first, first + 31, apply));
            for (first..first + 32) |state| try deps.world_blocks.on(.shape, &.{@intCast(state)}, .init(Campfires, self, shape));
        }
        return self;
    }

    /// CampfireBlock.isSmokeSource.
    fn smokes(self: *const Campfires, below: u16) bool {
        return game_data.registry.block_state_to_block[below] == self.hay_block;
    }

    fn apply(self: *Campfires, request: BlockActions.Request) !BlockActions.Result {
        return switch (request.action) {
            .place => self.place(request),
            .use => self.placeFood(request),
            .remove => .pass,
        };
    }

    /// CampfireBlock.getStateForPlacement: placement already let still water in, which is what
    /// puts it out.
    fn place(self: *Campfires, request: BlockActions.Request) !BlockActions.Result {
        const world = request.player.world;
        const position = request.position;
        const water = self.layout.propertiesOf(request.state).waterlogged;
        const below = (try self.deps.world_blocks.read(1, world, .{.{ .x = position.x, .y = position.y - 1, .z = position.z }}))[0];
        const quarter: usize = @intFromFloat(@mod(@floor(request.player.rotation.yaw / 90.0 + 0.5), 4));
        const state = self.layout.stateOf(self.layout.kindOf(request.state).?, .{
            .facing = @fromBackingInt(@intCast(quarter)),
            .lit = !water,
            .signal_fire = self.smokes(below),
            .waterlogged = water,
        });
        if (placement.obstructed(self.deps.players, self.deps.player_states, world, position, state)) return .denied;
        try self.deps.world_blocks.set(world, &.{.{ .position = position, .state = state }}, .{});
        return .applied;
    }

    /// CampfireBlock.useItemOn: what the minecraft:campfire_input set holds goes in the first
    /// empty slot (CampfireBlockEntity.placeFood), one of it, and with none empty the use is
    /// still taken. Anything else gives way.
    fn placeFood(self: *Campfires, request: BlockActions.Request) !BlockActions.Result {
        const hit = request.hit orelse return .pass;
        const food = request.held orelse return .pass;
        if (self.deps.player_states.of(request.player).gamemode == .spectator) return .pass;
        const owner = self.deps.containers.deps;
        const recipe = owner.campfire_recipes.table.recipes[try owner.inventory.deps.items.kind(food)] orelse return .pass;
        const key: containers.Key = .{ .world = request.player.world, .position = request.position };
        var at: [slots]inventories.Slot = undefined;
        var contents: [slots]inventories.Contents = undefined;
        for (&at, 0..) |*slot, index| slot.* = .{ .owner = key.owner(), .index = @intCast(index) };
        try owner.inventories.getMany(&at, &contents);
        const free = for (contents, 0..) |value, index| {
            if (value.stack == null) break index;
        } else return .applied;
        const state = (try self.deps.containers.campfire(key)) orelse return .denied;
        state.time[free] = recipe.ticks;
        state.progress[free] = 0;
        const committed = try owner.inventories.set(at[free], contents[free].revision, .{ .item = food.item, .count = 1 });
        assert(committed);
        // CampfireBlockEntity.markUpdated: clients see the food.
        var stacks: [slots]?inventories.Stack = undefined;
        for (&stacks, contents) |*stack, value| stack.* = value.stack;
        stacks[free] = .{ .item = food.item, .count = 1 };
        var tag: [data_max]u8 = undefined;
        try self.deps.world_blocks.setData(key.world, &.{.{ .position = key.position, .bytes = try updateTag(&tag, owner.inventory.deps.items, stacks) }});
        try self.deps.held_items.consume(request.player, if (hit.hand == 0) .main else .off);
        return .applied;
    }

    /// CampfireBlock.updateShape: the signal fire follows the block below.
    fn shape(self: *Campfires, reaction: reactions.Reaction) !void {
        if (reaction.direction != .down) return;
        var properties = self.layout.propertiesOf(reaction.state);
        const signal = self.smokes(reaction.other);
        if (properties.signal_fire == signal) return;
        properties.signal_fire = signal;
        // Block.updateOrDestroy sets the new state with the shape's flags, drops allowed.
        var flags = reaction.flags;
        flags.suppress_drops = false;
        try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = self.layout.stateOf(self.layout.kindOf(reaction.state).?, properties) }}, flags, reaction.limit);
    }
};

test "campfire records keep every counter and refuse what cannot be" {
    const original: State = .{ .progress = .{ 0, 599, 30, 0 }, .time = .{ 600, 600, 30, 0 } };
    var bytes: [encoded_bytes]u8 = undefined;
    try std.testing.expectEqualDeep(original, try State.decode(original.encode(&bytes)));
    bytes[1] = 0xff;
    bytes[2] = 0xff;
    try std.testing.expectError(error.CorruptCampfire, State.decode(&bytes));
    bytes[0] = 3;
    try std.testing.expectError(error.CorruptCampfire, State.decode(&bytes));
}
