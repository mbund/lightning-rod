//! CampfireBlock and SoulCampfireBlock: placed facing where the player looks, lit unless placed
//! in water, and a signal fire over a hay bale, which they keep up with as the block below changes.
//! Water filling one puts it out (fluids.zig), as do shovels (tool_actions.zig).
//!
//! CampfireBlockEntity: four slots of food, each cooking for its recipe's time while the campfire
//! burns and cooling two a tick while it is out, the cooked food dropped. Its slots are the
//! block's inventory, and it ticks among the other block entities while it holds food.

const std = @import("std");
const game_data = @import("game_data");
const state_names = @import("vanilla_content").state_names;
const hits = @import("vanilla_bodies").hits;
const Hits = hits.Hits;
const inventories = @import("inventories");
const item_data = @import("vanilla_items").item_data;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const HeldItems = @import("vanilla_inventory").held_items.HeldItems;
const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
const placement = @import("vanilla_blocks").placement;
const storage = @import("storage");
const records = @import("records");
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const Blocks = @import("vanilla_content").blocks.Blocks;
const Levels = @import("vanilla_bodies").levels.Levels;
const Touch = @import("vanilla_bodies").block_effects.Touch;
const DamageType = @import("vanilla_bodies").damage_types.DamageType;
const DamageTypes = @import("vanilla_bodies").damage_types.DamageTypes;
const CampfireRecipes = @import("campfire_recipes.zig").CampfireRecipes;
const containers = @import("vanilla_containers").containers;
const Containers = containers.Containers;
const Key = containers.Key;

const assert = std.debug.assert;

/// The slots of a campfire's inventory.
pub const slots = 4;
/// A campfire's record: format byte 4, then each slot's progress and cooking time.
pub const encoded_bytes = 1 + slots * 8;

/// Direction.from2DDataValue order, which Direction.fromYRot indexes by quarter turn.
pub const Facing = enum(u2) { south, west, north, east };
pub const Kind = enum(u1) { campfire, soul_campfire };
/// The campfire blocks, by kind.
const names = [_][]const u8{ "minecraft:campfire", "minecraft:soul_campfire" };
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

/// The longest item name, which a slot's id is at most.
const item_name_max = longest: {
    @setEvalBranchQuota(1 << 20);
    var length: usize = 0;
    for (game_data.registry.item_names) |name| length = @max(length, name.len);
    break :longest length;
};
/// A campfire slot in its tag: its Slot byte, id string and count int, then its end.
const slot_data_max = (3 + 4 + 1) + (3 + 2 + 2 + item_name_max) + (3 + 5 + 4) + 1;
/// The most CampfireBlockEntity.getUpdateTag takes: the root, the Items list with all four slots,
/// the end.
pub const data_max = 1 + (3 + 5 + 1 + 4) + slots * slot_data_max + 1;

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
fn advance(self: *Campfires, key: Key, state: *State, lit: bool, next: *[slots]?inventories.Stack) !void {
    if (!lit) {
        for (&state.progress, state.time) |*progress, time| if (progress.* > 0) {
            progress.* = @min(progress.* -| 2, time);
        };
        return;
    }
    const items = self.deps.inventory.deps.items;
    for (next, &state.progress, state.time) |*stack, *progress, time| {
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
        try self.deps.containers.dropStacks(key.world, key.corner(), &.{cooked});
        stack.* = null;
    }
}

pub const Campfires = struct {
    pub const id = "minecraft:campfires";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
        players: *Players,
        player_states: *PlayerStates,
        containers: *Containers,
        blocks: *Blocks,
        levels: *Levels,
        damage_types: *DamageTypes,
        hits: *Hits,
        campfire_recipes: *CampfireRecipes,
        inventory: *PlayerInventory,
        inventories: *inventories.Inventories,
        held_items: *HeldItems,
        storage: storage.Space,
        record_workspaces: *records.Workspaces,
    };

    deps: Dependencies,
    kind: Containers.KindId,
    layout: Layout,
    hay_block: u16,
    /// Campfires with food, by place.
    table: records.Table,
    /// What a lit campfire deals what is inside it.
    damage: DamageType,

    pub fn allocate(allocator: std.mem.Allocator, deps: Dependencies) !*Campfires {
        const self = try allocator.create(Campfires);
        self.* = .{
            .deps = deps,
            .kind = undefined,
            .layout = try .init(),
            .hay_block = game_data.registry.block_state_to_block[@intCast(game_data.registry.blockStateId("minecraft:hay_block[axis=y]").?)],
            .table = .{ .space = deps.storage, .root_offset = 8, .resources = deps.record_workspaces.resources },
            .damage = try deps.damage_types.register("minecraft:campfire"),
        };
        try deps.blocks.registerEntityData("minecraft:campfire", data_max);
        try deps.blocks.registerDouse(&names, .{ .sound = "minecraft:block.fire.extinguish", .shovel = true });
        try deps.levels.registerBehaviour(&names, .{ .context = self, .inside = inside });
        try deps.hits.registerProjectileHit(&names, .{ .context = self, .run = projectileHit });
        self.kind = try deps.containers.register(.{
            .name = id,
            .context = self,
            .ticker = .{ .slots = slots, .accepts = accepts, .tick = tickOne, .changed = changed, .forget = forget },
        });
        try deps.actions.register(&names, .init(self, apply));
        for (names) |name| {
            const states = state_names.statesOf(name) orelse return error.UnknownBlock;
            try deps.world_blocks.on(.shape, states, .init(Campfires, self, shape));
            try deps.world_blocks.on(.block_entity_removed, states, .init(Campfires, self, removed));
        }
        return self;
    }

    /// CampfireBlock.entityInside: a lit campfire burns living bodies, a soul campfire twice as hard.
    fn inside(context: *anyopaque, touch: *Touch) anyerror!void {
        const self: *Campfires = @ptrCast(@alignCast(context));
        if (!touch.living) return;
        const kind = self.layout.kindOf(touch.state) orelse return;
        if (!self.layout.propertiesOf(touch.state).lit) return;
        _ = try touch.hurt(self.damage, if (kind == .soul_campfire) 2.0 else 1.0);
    }

    /// CampfireBlock.onProjectileHit: a burning projectile whose owner may change blocks there
    /// lights a campfire that is out and dry, with flags 11.
    fn projectileHit(context: *anyopaque, hit: hits.BlockHit) anyerror!void {
        const self: *Campfires = @ptrCast(@alignCast(context));
        if (!hit.burning or !hit.may_interact) return;
        const kind = self.layout.kindOf(hit.state) orelse return;
        var properties = self.layout.propertiesOf(hit.state);
        if (properties.lit or properties.waterlogged) return;
        properties.lit = true;
        try self.deps.world_blocks.set(hit.world, &.{.{ .position = hit.position, .state = self.layout.stateOf(kind, properties) }}, .{ .immediate = true });
    }

    /// Campfires with food tick again where they were, in the order their records come back.
    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Campfires {
        const self = try allocate(allocator, deps);
        self.table.directory = try directory(deps.storage);
        var after: [16]u8 = undefined;
        var cursor: records.ScanCursor = .{ .after = &after };
        var keys: [16][16]u8 = undefined;
        var values: [16][encoded_bytes]u8 = undefined;
        var entries: [16]records.ScanEntry = undefined;
        for (&entries, &keys, &values) |*entry, *key, *value| entry.* = .{ .key = key, .value = value };
        while (true) {
            const batch = try self.table.scan(&cursor, &entries);
            for (entries[0..batch.count]) |entry| {
                const key = try Key.decode(entry.key[0..entry.key_len]);
                const state = try State.decode(entry.value[0..entry.value_len]);
                assert(deps.containers.ticking(key) == null);
                _ = try deps.containers.start(self.kind, key, std.mem.asBytes(&state)) orelse return error.CampfireMemory;
            }
            if (!batch.more) break;
        }
        return self;
    }

    /// The page holding the table's root, made on first use.
    pub fn directory(space: storage.Space) !storage.PageId {
        const magic = "LRCAMP01";
        const root = try space.getRoot() orelse blk: {
            var allocated: [1]storage.PageId = undefined;
            try space.allocatePages(&allocated);
            var page: storage.Page = @splat(0);
            @memcpy(page[0..8], magic);
            try space.writePages(&.{.{ .id = allocated[0], .source = &page }});
            try space.setRoot(allocated[0]);
            break :blk allocated[0];
        };
        var header: [8]u8 = undefined;
        try space.readPages(&.{.{ .id = root, .destination = &header }});
        if (!std.mem.eql(u8, &header, magic)) return error.CorruptCampfire;
        return root;
    }

    /// A campfire's counters, if it holds food.
    pub fn campfireState(self: *Campfires, key: Key) ?State {
        const resident = self.deps.containers.ticking(key) orelse return null;
        if (resident.kind != self.kind) return null;
        return Containers.stateOf(State, &resident.state).*;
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
        const items = self.deps.inventory.deps.items;
        const recipe = self.deps.campfire_recipes.table.recipes[try items.kind(food)] orelse return .pass;
        const key: Key = .{ .world = request.player.world, .position = request.position };
        var at: [slots]inventories.Slot = undefined;
        var contents: [slots]inventories.Contents = undefined;
        for (&at, 0..) |*slot, index| slot.* = .{ .owner = key.owner(), .index = @intCast(index) };
        try self.deps.inventories.getMany(&at, &contents);
        const free = for (contents, 0..) |value, index| {
            if (value.stack == null) break index;
        } else return .applied;
        const empty: State = .{};
        const resident = (try self.deps.containers.start(self.kind, key, std.mem.asBytes(&empty))) orelse return .denied;
        const state = Containers.stateOf(State, &resident.state);
        state.time[free] = recipe.ticks;
        state.progress[free] = 0;
        const committed = try self.deps.inventories.set(at[free], contents[free].revision, .{ .item = food.item, .count = 1 });
        assert(committed);
        // CampfireBlockEntity.markUpdated: clients see the food.
        var stacks: [slots]?inventories.Stack = undefined;
        for (&stacks, contents) |*stack, value| stack.* = value.stack;
        stacks[free] = .{ .item = food.item, .count = 1 };
        try self.tell(key, &stacks);
        try self.deps.held_items.consume(request.player, if (hit.hand == 0) .main else .off);
        return .applied;
    }

    /// CampfireBlockEntity.sendBlockUpdated: what lies on it, as clients are told.
    fn tell(self: *Campfires, key: Key, stacks: *const [slots]?inventories.Stack) !void {
        var tag: [data_max]u8 = undefined;
        try self.deps.world_blocks.setData(key.world, &.{.{ .position = key.position, .bytes = try updateTag(&tag, self.deps.inventory.deps.items, stacks.*) }});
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

    /// CampfireBlockEntity.preRemoveSideEffects drops its food, unless the set skips block
    /// entities, and removeBlockEntity forgets the rest.
    fn removed(self: *Campfires, reaction: reactions.Reaction) !void {
        const key: Key = .{ .world = reaction.world, .position = reaction.position };
        if (reaction.flags.skip_block_entity) {
            var contents: [slots]inventories.Contents = undefined;
            try self.deps.containers.empty(key.owner(), &contents);
        } else try self.deps.containers.dropContents(key.world, key.corner(), key.owner(), slots);
        try self.deps.containers.stop(key);
    }

    fn accepts(context: *anyopaque, state: u16) bool {
        const self: *Campfires = @ptrCast(@alignCast(context));
        return self.layout.kindOf(state) != null;
    }

    fn tickOne(context: *anyopaque, tick: *Containers.Tick) !bool {
        const self: *Campfires = @ptrCast(@alignCast(context));
        const next = tick.next[0..slots];
        try advance(self, tick.key, Containers.stateOf(State, tick.state), self.layout.propertiesOf(tick.block).lit, next);
        for (next) |stack| if (stack != null) return true;
        return false;
    }

    /// Food that changed, as cookTick's sendBlockUpdated tells clients.
    fn changed(context: *anyopaque, key: Key, stacks: []const ?inventories.Stack) !void {
        const self: *Campfires = @ptrCast(@alignCast(context));
        try self.tell(key, stacks[0..slots]);
    }

    fn forget(context: *anyopaque, key: Key) !void {
        const self: *Campfires = @ptrCast(@alignCast(context));
        var encoded = key.encode();
        try self.table.put(&encoded, null);
    }

    pub fn checkpoint(self: *Campfires, _: storage.Space) !void {
        var keys: [records.Table.write_batch_size][16]u8 = undefined;
        var values: [records.Table.write_batch_size][encoded_bytes]u8 = undefined;
        var writes: [records.Table.write_batch_size]records.Write = undefined;
        var count: usize = 0;
        errdefer self.deps.storage.fail();
        const list = &self.deps.containers.active;
        for (0..list.len) |index| {
            const entry = list.at(index);
            if (entry.gone or entry.kind != self.kind) continue;
            keys[count] = entry.key.encode();
            writes[count] = .{ .key = &keys[count], .value = Containers.stateOf(State, &entry.state).encode(&values[count]) };
            count += 1;
            if (count == writes.len) {
                try self.table.putBatch(writes[0..count]);
                count = 0;
            }
        }
        if (count != 0) try self.table.putBatch(writes[0..count]);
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
