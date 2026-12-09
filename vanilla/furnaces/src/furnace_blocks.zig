//! FurnaceBlock and FurnaceBlockEntity: placed facing the player, opened on use, lit while it
//! burns. A lit furnace ticks among the other block entities, cooking what its recipes name with
//! what its fuel gives, and the experience of what it cooked waits until its result is taken or
//! it breaks.
const std = @import("std");
const game_data = @import("game_data");
const lightning_rod = @import("lightning_rod");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const inventories = @import("inventories");
const item_data = @import("vanilla_items").item_data;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const menu_click = @import("vanilla_inventory").menu_click;
const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
const placement = @import("vanilla_blocks").placement;
const blocks = @import("vanilla_content").container_blocks;
const fuel = @import("vanilla_crafting").fuel;
const Furnaces = @import("furnaces.zig").Furnaces;
const Experience = @import("vanilla_survival").experience.Experience;
const containers = @import("vanilla_containers").containers;
const Containers = containers.Containers;
const Key = containers.Key;

const assert = std.debug.assert;

/// A lit furnace's record: format byte 3, its counters, its source item and its recipe.
pub const encoded_bytes = 61;
/// No source: the recipe is not one whose result follows its input.
pub const no_source: inventories.Item = .{ .definition = std.math.maxInt(inventories.ItemId) };
/// The slots of a furnace: its input, its fuel and its result.
pub const slots = 3;

pub const State = struct {
    burn_left: u32 = 0,
    burn_total: u32 = 0,
    cook: u32 = 0,
    duration: u32 = 0,
    input: i32 = -1,
    active: bool = false,
    source: inventories.Item = no_source,
    recipe: [32]u8 = @splat(0),

    pub fn decode(raw: ?[]const u8) !State {
        const bytes = raw orelse return .{};
        if (bytes.len != encoded_bytes or bytes[0] != 3) return error.CorruptFurnace;
        const self: State = .{
            .burn_left = std.mem.readInt(u32, bytes[1..5], .little),
            .burn_total = std.mem.readInt(u32, bytes[5..9], .little),
            .cook = std.mem.readInt(u32, bytes[9..13], .little),
            .duration = std.mem.readInt(u32, bytes[13..17], .little),
            .input = std.mem.readInt(i32, bytes[17..21], .little),
            .active = true,
            .source = @bitCast(std.mem.readInt(u64, bytes[21..29], .little)),
            .recipe = bytes[29..61].*,
        };
        if (self.burn_left > self.burn_total or self.cook > self.duration) return error.CorruptFurnace;
        return self;
    }

    pub fn encode(self: State, bytes: []u8) void {
        assert(bytes.len >= encoded_bytes and self.burn_left <= self.burn_total and self.cook <= self.duration);
        assert(self.active);
        bytes[0] = 3;
        std.mem.writeInt(u32, bytes[1..5], self.burn_left, .little);
        std.mem.writeInt(u32, bytes[5..9], self.burn_total, .little);
        std.mem.writeInt(u32, bytes[9..13], self.cook, .little);
        std.mem.writeInt(u32, bytes[13..17], self.duration, .little);
        std.mem.writeInt(i32, bytes[17..21], self.input, .little);
        std.mem.writeInt(u64, bytes[21..29], @bitCast(self.source), .little);
        @memcpy(bytes[29..61], &self.recipe);
    }
};

/// AbstractFurnaceMenu: the result only taken, the fuel slot holding what burns, as much of it as
/// its fuel allows, and what is shift-clicked in going where it cooks or burns.
pub const Menu = struct {
    furnaces: *const Furnaces,

    pub fn rules(self: *const Menu) menu_click.Rules {
        return .{ .output = 2, .context = self, .limit = limit, .quick_move = quickMove };
    }

    fn fuelProperties(self: *const Menu, menu: menu_click.Menu, stack: inventories.Stack) !fuel.Properties {
        assert(menu.location == .block);
        menu.inventory.scratch.reset();
        return self.furnaces.fuelProperties(menu.inventory.deps.items, .{
            .phase = .admission,
            .player = menu.player,
            .location = .{ .world = menu.location.block.world, .position = menu.location.block.position },
            .stacks = .{ menu.stacks[0], stack, menu.stacks[2] },
            .previous = menu.stacks[1],
        }, &menu.inventory.scratch);
    }

    /// FurnaceFuelSlot.getMaxStackSize: a bucket alone, nothing that does not burn.
    fn limit(context: *const anyopaque, menu: menu_click.Menu, at: usize, stack: inventories.Stack) !?u16 {
        if (at != 1) return null;
        const self: *const Menu = @ptrCast(@alignCast(context));
        const properties = try self.fuelProperties(menu, stack);
        if (properties.slot_limit) |maximum| return @min(maximum, try menu.inventory.deps.items.stackLimit(stack));
        if (properties.ticks == 0) return 0;
        return null;
    }

    /// AbstractFurnaceMenu.quickMoveStack: what cooks to the input, what burns to the fuel.
    fn quickMove(context: *const anyopaque, menu: menu_click.Menu, stack: inventories.Stack) !?menu_click.Range {
        const self: *const Menu = @ptrCast(@alignCast(context));
        if (self.furnaces.table.recipes[try menu.inventory.deps.items.kind(stack)] != null) return .{ .begin = 0, .end = 1 };
        if ((try self.fuelProperties(menu, stack)).ticks != 0) return .{ .begin = 1, .end = 2 };
        return null;
    }
};

pub const FurnaceBlocks = struct {
    pub const id = "minecraft:furnace_blocks";
    pub const Configuration = struct {
        reward_records: usize = 64,
    };
    pub const Dependencies = struct {
        containers: *Containers,
        furnaces: *Furnaces,
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
        players: *Players,
        player_states: *PlayerStates,
        inventory: *PlayerInventory,
        inventories: *inventories.Inventories,
        experience: *Experience,
        metrics: *metrics.Registry,
        storage: storage.Space,
        record_workspaces: *records.Workspaces,
    };

    pub const Reward = struct {
        amounts: []const i32,
        random: std.Random.Xoshiro256,
        epoch: u64,
    };

    deps: Dependencies,
    kind: Containers.KindId,
    states: blocks.States,
    menu: Menu,
    /// The furnace item, which the book shows furnace recipes made at.
    station: u32,
    /// Lit furnaces' records, by place.
    table: records.Table,
    rewards: records.Cache,
    content_memory: std.heap.ArenaAllocator,
    reward_amounts: []i32,
    reward_ids: [][32]u8,
    /// The rewards by the id each name hashes to.
    reward_index: lightning_rod.system.Lookup([32]u8) = .{},
    reward_epoch: u64 = 0,
    /// What a click that was let through does once it is kept.
    pending_wake: bool = false,
    pending_reward: ?Reward = null,

    pub fn allocate(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies) !*FurnaceBlocks {
        if (config.reward_records == 0) return error.InvalidConfiguration;
        const self = try allocator.create(FurnaceBlocks);
        self.* = .{
            .deps = deps,
            .kind = undefined,
            .states = try .init(),
            .menu = .{ .furnaces = deps.furnaces },
            .station = @intCast(game_data.registry.itemId("minecraft:furnace") orelse return error.UnknownItem),
            .table = .{ .space = deps.storage, .root_offset = 8, .resources = deps.record_workspaces.resources },
            .rewards = try records.Cache.init(allocator, io, .{ .space = deps.storage, .root_offset = 16, .resources = deps.record_workspaces.resources }, .{
                .slots = config.reward_records,
                .key_bytes = 48,
                .value_bytes = 16,
                .scan_batch = 16,
                .metrics = deps.metrics,
                .metrics_namespace = "furnaces.rewards",
            }),
            .content_memory = .init(allocator),
            .reward_amounts = &.{},
            .reward_ids = &.{},
        };
        try self.definitionsChanged();
        try deps.furnaces.registry.onChange(self, definitionsChanged);
        self.kind = try deps.containers.register(.{
            .name = id,
            .context = self,
            .menu = .{
                .rules = self.menu.rules(),
                .properties = properties,
                .prepare = prepare,
                .commit = commit,
                .book = .{ .station = self.station, .grid = &.{0}, .width = 1 },
            },
            .ticker = .{ .slots = slots, .accepts = accepts, .tick = tickOne, .forget = forget },
        });
        const block = game_data.registry.blocks[game_data.registry.block_state_to_block[self.states.furnaces[0][0]]];
        try deps.actions.register(BlockActions.Handler.init(self, @intCast(block.min_state), @intCast(block.max_state), apply));
        var furnaces: [self.states.furnace_info.len]u16 = undefined;
        for (&furnaces, 0..) |*state, at| state.* = self.states.furnace_minimum + @as(u16, @intCast(at));
        try deps.world_blocks.on(.block_entity_removed, &furnaces, .init(FurnaceBlocks, self, removed));
        return self;
    }

    /// Lit furnaces tick again where they were, in the order their records come back.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies) !*FurnaceBlocks {
        const self = try allocate(allocator, io, config, deps);
        const persisted = try Persistence.init(deps.storage, deps.record_workspaces);
        self.table.directory = persisted.states.directory;
        self.rewards.backend.directory = persisted.rewards.directory;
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
                _ = try deps.containers.start(self.kind, key, std.mem.asBytes(&state)) orelse return error.FurnaceMemory;
            }
            if (!batch.more) break;
        }
        return self;
    }

    fn definitionsChanged(self: *FurnaceBlocks) !void {
        for (self.deps.furnaces.table.fuels) |entry| {
            if (entry.callback != null and self.deps.inventories.items.entries.len < fuel.minimum_cache_items) return error.InventoryCacheTooSmall;
        }
        for (self.deps.furnaces.table.recipes) |entry| if (entry) |recipe| try PlayerInventory.validateResult(self.deps.inventory.deps.items, self.deps.inventories, .{ .kind = recipe.output, .count = recipe.count, .components = recipe.components });
        var memory = std.heap.ArenaAllocator.init(self.content_memory.child_allocator);
        errdefer memory.deinit();
        const allocator = memory.allocator();
        const names = self.deps.furnaces.table.cooking_names;
        const amounts = try allocator.alloc(i32, names.len + 1);
        const ids = try allocator.alloc([32]u8, names.len);
        var index = try lightning_rod.system.Lookup([32]u8).init(allocator, ids.len);
        for (names, ids, 0..) |name, *identity, at| {
            std.crypto.hash.Blake3.hash(name, identity, .{});
            index.put(identity.*, @intCast(at));
        }
        try index.seal();
        self.content_memory.deinit();
        self.content_memory = memory;
        self.reward_amounts = amounts;
        self.reward_ids = ids;
        self.reward_index = index;
    }

    /// A furnace's counters, those of one out when it does not tick.
    pub fn furnaceState(self: *FurnaceBlocks, world: u32, position: @import("chunks").Position) State {
        const resident = self.deps.containers.ticking(.{ .world = world, .position = position }) orelse return .{};
        if (resident.kind != self.kind) return .{};
        return Containers.stateOf(State, &resident.state).*;
    }

    pub fn isLit(self: *FurnaceBlocks, key: Key) bool {
        const resident = self.deps.containers.ticking(key) orelse return false;
        return resident.kind == self.kind;
    }

    /// Lights a furnace at the end of the list, false when memory holds no more.
    pub fn activate(self: *FurnaceBlocks, key: Key) !bool {
        const state: State = .{ .active = true };
        return try self.deps.containers.start(self.kind, key, std.mem.asBytes(&state)) != null;
    }

    fn fuelProperties(self: *FurnaceBlocks, key: Key, stacks: [3]?inventories.Stack) !fuel.Properties {
        self.deps.inventory.scratch.reset();
        return self.deps.furnaces.fuelProperties(self.deps.inventory.deps.items, .{
            .phase = .burn,
            .location = .{ .world = key.world, .position = .{ .x = key.position.x, .y = key.position.y, .z = key.position.z } },
            .stacks = stacks,
        }, &self.deps.inventory.scratch);
    }

    /// Whether a furnace out would light with what it holds: a recipe for its input and fuel
    /// that burns.
    fn wakes(self: *FurnaceBlocks, key: Key, stacks: [3]?inventories.Stack) !bool {
        if (self.isLit(key) or stacks[0] == null or stacks[1] == null) return false;
        const input = try self.deps.inventory.deps.items.kind(stacks[0].?);
        return self.deps.furnaces.table.recipes[input] != null and (try self.fuelProperties(key, stacks)).ticks != 0;
    }

    pub fn recordRecipe(self: *FurnaceBlocks, key: Key, recipe: u32) !void {
        try self.recordCooking(key, recipe, null);
    }

    pub fn recordCooking(self: *FurnaceBlocks, key: Key, recipe: u32, experience: ?f32) !void {
        assert(recipe < self.reward_ids.len);
        var encoded: [48]u8 = undefined;
        @memcpy(encoded[0..16], &key.encode());
        @memcpy(encoded[16..48], &self.reward_ids[recipe]);
        const lease = try self.rewards.acquire(&encoded);
        defer lease.release();
        const previous = lease.read();
        if (previous) |bytes| if (bytes.len != 16) return error.CorruptFurnace;
        const count = if (previous) |bytes| std.mem.readInt(u32, bytes[0..4], .little) else 0;
        const declared = if (previous) |bytes| std.mem.readInt(u32, bytes[4..8], .little) else 0;
        const earned: f64 = if (previous) |bytes| @bitCast(std.mem.readInt(u64, bytes[8..16], .little)) else 0;
        if (count >= std.math.maxInt(i32) or declared > count or !std.math.isFinite(earned) or earned < 0) return error.FurnaceRecipeCountExhausted;
        if (experience) |value| if (!std.math.isFinite(value) or value < 0) return error.InvalidSmeltingPlan;
        const total = earned + @as(f64, experience orelse 0);
        if (!std.math.isFinite(total) or total >= 2147483648) return error.FurnaceExperienceOverflow;
        const bytes = lease.edit();
        std.mem.writeInt(u32, bytes[0..4], count + 1, .little);
        std.mem.writeInt(u32, bytes[4..8], declared + @intFromBool(experience == null), .little);
        std.mem.writeInt(u64, bytes[8..16], @bitCast(total), .little);
        lease.commit(16);
    }

    fn reward(self: *FurnaceBlocks, key: Key) !Reward {
        self.reward_epoch +%= 1;
        @memset(self.reward_amounts, 0);
        var plan: Reward = .{ .amounts = self.reward_amounts, .random = self.deps.experience.random.source, .epoch = self.reward_epoch };
        const prefix = key.encode();
        var after: [48]u8 = undefined;
        @memcpy(after[0..16], &prefix);
        var cursor: records.ScanCursor = .{ .after = &after, .after_len = 16 };
        var keys: [16][48]u8 = undefined;
        var values: [16][16]u8 = undefined;
        var entries: [16]records.ScanEntry = undefined;
        for (&entries, &keys, &values) |*entry, *name, *value| entry.* = .{ .key = name, .value = value };
        scan: while (true) {
            const batch = try self.rewards.scan(&cursor, &entries);
            for (entries[0..batch.count]) |entry| {
                if (entry.key_len != 48 or entry.value_len != 16) return error.CorruptFurnace;
                if (!std.mem.eql(u8, entry.key[0..16], &prefix)) break :scan;
                const selected: ?usize = if (self.reward_index.get(entry.key[16..48].*)) |at| at else null;
                const index = selected orelse self.reward_ids.len;
                const total_count = std.mem.readInt(u32, entry.value[0..4], .little);
                const count = std.mem.readInt(u32, entry.value[4..8], .little);
                const earned: f64 = @bitCast(std.mem.readInt(u64, entry.value[8..16], .little));
                if (count > total_count or !std.math.isFinite(earned) or earned < 0) return error.CorruptFurnace;
                const declared: f32 = if (selected) |at| @as(f32, @floatFromInt(count)) * self.deps.furnaces.table.cooking_experience[at] else 0;
                const value = @as(f64, declared) + earned;
                if (!std.math.isFinite(value) or value >= 2147483648) return error.FurnaceExperienceOverflow;
                var amount: i32 = @intFromFloat(@floor(value));
                const fraction = value - @floor(value);
                if (fraction != 0 and plan.random.random().float(f64) < fraction) amount += 1;
                self.reward_amounts[index] = std.math.add(i32, self.reward_amounts[index], amount) catch return error.FurnaceExperienceOverflow;
            }
            if (!batch.more) break;
        }
        return plan;
    }

    fn claim(self: *FurnaceBlocks, key: Key, position: [3]f64, plan: Reward) !void {
        assert(plan.epoch == self.reward_epoch and plan.amounts.ptr == self.reward_amounts.ptr);
        assert(self.deps.experience.canAwardMany(plan.amounts));
        errdefer self.deps.storage.fail();
        try self.forgetRewards(key);
        self.deps.experience.random.source = plan.random;
        for (plan.amounts) |amount| if (amount > 0) try self.deps.experience.award(key.world, position, amount);
    }

    /// The recipes a furnace used, forgotten.
    fn forgetRewards(self: *FurnaceBlocks, key: Key) !void {
        const prefix = key.encode();
        var after: [48]u8 = undefined;
        @memcpy(after[0..16], &prefix);
        var cursor: records.ScanCursor = .{ .after = &after, .after_len = 16 };
        var keys: [16][48]u8 = undefined;
        var values: [16][16]u8 = undefined;
        var entries: [16]records.ScanEntry = undefined;
        for (&entries, &keys, &values) |*entry, *name, *value| entry.* = .{ .key = name, .value = value };
        scan: while (true) {
            const batch = try self.rewards.scan(&cursor, &entries);
            for (entries[0..batch.count]) |entry| {
                if (entry.key_len != 48 or entry.value_len != 16) return error.CorruptFurnace;
                if (!std.mem.eql(u8, entry.key[0..16], &prefix)) break :scan;
                const lease = try self.rewards.acquire(entry.key[0..entry.key_len]);
                lease.remove();
                lease.release();
            }
            if (!batch.more) break;
        }
    }

    /// AbstractFurnaceBlock.getStateForPlacement and useWithoutItem.
    fn apply(self: *FurnaceBlocks, request: BlockActions.Request) !BlockActions.Result {
        const key: Key = .{ .world = request.player.world, .position = request.position };
        switch (request.action) {
            .place => {
                const face = blocks.placedFacing(request.player.rotation.yaw);
                const state = self.states.furnaces[@backingInt(face)][0];
                if (placement.obstructed(self.deps.players, self.deps.player_states, key.world, key.position, state)) return .denied;
                try self.deps.world_blocks.set(key.world, &.{.{ .position = key.position, .state = state }}, .{});
                return .applied;
            },
            .use => {
                try self.deps.containers.open(request.player.handle.?.index, .{
                    .kind = self.kind,
                    .key = key,
                    .screen = "minecraft:furnace",
                    .title = "container.furnace",
                    .container_slots = slots,
                    .owners = &.{key.owner()},
                });
                return .applied;
            },
            // What it held drops as the block goes, in the reaction its removal tells.
            .remove => return .pass,
        }
    }

    /// AbstractFurnaceBlockEntity.preRemoveSideEffects: its contents drop, then its experience at
    /// its centre, unless the set skips block entities, and removeBlockEntity forgets the rest.
    /// Menus at it close, as their stillValid finds it gone.
    fn removed(self: *FurnaceBlocks, reaction: reactions.Reaction) !void {
        const key: Key = .{ .world = reaction.world, .position = reaction.position };
        try self.deps.containers.closeAt(key);
        const corner = key.corner();
        if (reaction.flags.skip_block_entity) {
            var contents: [slots]inventories.Contents = undefined;
            try self.deps.containers.empty(key.owner(), &contents);
            try self.forgetRewards(key);
        } else {
            try self.deps.containers.dropContents(key.world, corner, key.owner(), slots);
            try self.claim(key, .{ corner[0] + 0.5, corner[1] + 0.5, corner[2] + 0.5 }, try self.reward(key));
        }
        try self.deps.containers.stop(key);
    }

    fn properties(context: *anyopaque, key: Key) [Containers.property_slots]u32 {
        const self: *FurnaceBlocks = @ptrCast(@alignCast(context));
        const value = self.furnaceState(key.world, key.position);
        return .{ value.burn_left, value.burn_total, value.cook, value.duration };
    }

    /// What a click or a placed recipe may do to a furnace: fuel goes in as its fuel lets it, a
    /// furnace out lights if it can cook, and taking the result gives what it cooked.
    fn prepare(context: *anyopaque, change: *Containers.Change) !bool {
        const self: *FurnaceBlocks = @ptrCast(@alignCast(context));
        const key = change.view.key;
        const next = change.next;
        self.pending_wake = false;
        self.pending_reward = null;
        if (next[1]) |stack| {
            const old = change.before[1].stack;
            const inserted = old == null or !inventories.Stack.sameItem(old.?, stack) or stack.count > old.?.count;
            if (inserted) {
                self.deps.inventory.scratch.reset();
                const prepared = try self.deps.furnaces.insertFuel(self.deps.inventory.deps.items, .{
                    .phase = .insertion,
                    .player = change.player,
                    .location = .{ .world = key.world, .position = .{ .x = key.position.x, .y = key.position.y, .z = key.position.z } },
                    .stacks = next[0..3].*,
                    .previous = old,
                }, &self.deps.inventory.scratch) orelse return false;
                next[1] = prepared.remaining;
            }
        }
        const wake = try self.wakes(key, next[0..3].*);
        if (wake and !self.deps.containers.room()) return false;
        const output_taken = change.before[2].stack != null and (next[2] == null or next[2].?.count < change.before[2].stack.?.count);
        if (output_taken) {
            const plan = try self.reward(key);
            if (!self.deps.experience.canAwardMany(plan.amounts)) return false;
            self.pending_reward = plan;
        }
        self.pending_wake = wake;
        return true;
    }

    fn commit(context: *anyopaque, change: *const Containers.Change) !void {
        const self: *FurnaceBlocks = @ptrCast(@alignCast(context));
        errdefer self.deps.storage.fail();
        if (self.pending_reward) |plan| try self.claim(change.view.key, change.position, plan);
        if (self.pending_wake) {
            const activated = try self.activate(change.view.key);
            assert(activated);
        }
        self.pending_reward = null;
        self.pending_wake = false;
    }

    fn accepts(context: *anyopaque, state: u16) bool {
        const self: *FurnaceBlocks = @ptrCast(@alignCast(context));
        return self.states.kind(state) == .furnace;
    }

    fn forget(context: *anyopaque, key: Key) !void {
        const self: *FurnaceBlocks = @ptrCast(@alignCast(context));
        var encoded = key.encode();
        try self.table.put(&encoded, null);
    }

    /// AbstractFurnaceBlockEntity.serverTick: it burns, cooks and lights or goes out.
    fn tickOne(context: *anyopaque, tick: *Containers.Tick) !bool {
        const self: *FurnaceBlocks = @ptrCast(@alignCast(context));
        const furnace = Containers.stateOf(State, tick.state);
        var state = furnace.*;
        const next = try self.advance(tick.key, &state, tick.contents[0..slots].*);
        @memcpy(tick.next[0..slots], &next);
        const lit = state.burn_left > 0;
        const info = self.states.furnaceInfo(tick.block);
        if (info.lit != lit) tick.block_after = self.states.furnaces[@backingInt(info.facing)][@intFromBool(lit)];
        state.active = lit or state.cook != 0;
        furnace.* = state;
        return state.active;
    }

    fn advance(self: *FurnaceBlocks, key: Key, state: *State, contents: [slots]inventories.Contents) ![slots]?inventories.Stack {
        var next: [slots]?inventories.Stack = undefined;
        for (contents, &next) |value, *stack| stack.* = value.stack;
        self.deps.inventory.scratch.reset();
        const selected = try self.deps.furnaces.prepareSmelting(self.deps.inventory.deps.items, .{
            .world = key.world,
            .position = .{ .x = key.position.x, .y = key.position.y, .z = key.position.z },
        }, next, &self.deps.inventory.scratch);
        defer selected.release();
        const kind = selected.input_kind;
        const recipe = selected.recipe;
        const input_kind: i32 = if (kind) |value| @intCast(value) else -1;
        const recipe_id: [32]u8 = if (recipe) |value| self.reward_ids[value.index] else @splat(0);
        const source_id: inventories.Item = if (recipe != null and recipe.?.dynamic) next[0].?.item else no_source;
        const duration = if (recipe) |value| value.plan.ticks else 0;
        if (state.input != input_kind or !std.mem.eql(u8, &state.recipe, &recipe_id) or state.source != source_id or state.duration != duration) state.cook = 0;
        state.input = input_kind;
        state.recipe = recipe_id;
        state.source = source_id;
        state.duration = duration;
        const result: ?inventories.Stack = if (recipe) |value| value.result else null;
        var can_cook = result != null;
        if (result) |output| {
            const maximum = recipe.?.maximum;
            assert(output.count > 0 and output.count <= maximum);
            if (next[2]) |present| {
                can_cook = inventories.Stack.sameItem(output, present) and output.count <= maximum -| present.count;
            } else can_cook = output.count <= maximum;
        }
        const burning = state.burn_left > 0;
        if (burning) state.burn_left -= 1;
        if (state.burn_left == 0 and can_cook) if (next[1] != null) {
            const prepared = try self.deps.furnaces.burnFuel(self.deps.inventory.deps.items, .{
                .phase = .burn,
                .location = .{ .world = key.world, .position = .{ .x = key.position.x, .y = key.position.y, .z = key.position.z } },
                .stacks = next,
            }, &self.deps.inventory.scratch);
            if (prepared.properties.ticks != 0) {
                state.burn_left = prepared.properties.ticks;
                state.burn_total = prepared.properties.ticks;
                next[1] = prepared.remaining;
            }
        };
        if (state.burn_left > 0 and can_cook) {
            state.cook += 1;
            if (state.cook == state.duration) {
                state.cook = 0;
                try self.recordCooking(key, recipe.?.index, if (recipe.?.dynamic) recipe.?.plan.experience else null);
                const input = next[0].?;
                const output = result.?;
                const draft = recipe.?.plan.result;
                const materialized = try item_data.define(self.deps.inventories, draft.kind, draft.components);
                assert(materialized == output.item);
                switch (recipe.?.plan.input_replacement) {
                    .normal => next[0] = if (input.count == recipe.?.plan.consume) null else .{ .item = input.item, .count = input.count - recipe.?.plan.consume },
                    .clear => next[0] = null,
                    .stack => |replacement| {
                        if (replacement.count > try self.deps.inventory.deps.items.maximumDefinition(replacement.kind, replacement.components)) return error.InvalidSmeltingPlan;
                        next[0] = .{ .item = try item_data.define(self.deps.inventories, replacement.kind, replacement.components), .count = replacement.count };
                    },
                }
                const previous_count = if (next[2]) |present| present.count else @as(u16, 0);
                next[2] = .{ .item = output.item, .count = output.count + previous_count };
                if (next[1]) |held_fuel| for (0..self.deps.furnaces.table.fuel_conversions.len) |offset| {
                    const rules = self.deps.furnaces.table.fuel_conversions;
                    const rule = rules[rules.len - offset - 1];
                    if (rule.input != kind.?) continue;
                    if (rule.fuel != try self.deps.inventory.deps.items.kind(held_fuel)) continue;
                    if (rule.result) |replacement| next[1] = .{ .item = try self.deps.inventory.deps.items.defineKind(replacement), .count = 1 };
                    break;
                };
            }
        } else if (state.burn_left > 0) state.cook = 0 else state.cook -|= 2;
        return next;
    }

    pub fn checkpoint(self: *FurnaceBlocks, _: storage.Space) !void {
        try self.rewards.flush();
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
            Containers.stateOf(State, &entry.state).encode(&values[count]);
            writes[count] = .{ .key = &keys[count], .value = &values[count] };
            count += 1;
            if (count == writes.len) {
                try self.table.putBatch(writes[0..count]);
                count = 0;
            }
        }
        if (count != 0) try self.table.putBatch(writes[0..count]);
    }
};

pub const Persistence = struct {
    states: records.Table,
    rewards: records.Table,

    pub fn init(space: storage.Space, workspaces: *records.Workspaces) !Persistence {
        const root = try space.getRoot() orelse blk: {
            var allocated: [1]storage.PageId = undefined;
            try space.allocatePages(&allocated);
            var page: storage.Page = @splat(0);
            @memcpy(page[0..8], "LRFURN01");
            try space.writePages(&.{.{ .id = allocated[0], .source = &page }});
            try space.setRoot(allocated[0]);
            break :blk allocated[0];
        };
        var header: [8]u8 = undefined;
        try space.readPages(&.{.{ .id = root, .destination = &header }});
        if (!std.mem.eql(u8, &header, "LRFURN01")) return error.CorruptFurnace;
        return .{
            .states = .{ .space = space, .directory = root, .root_offset = 8, .resources = workspaces.resources },
            .rewards = .{ .space = space, .directory = root, .root_offset = 16, .resources = workspaces.resources },
        };
    }
};

test "furnace persistence preserves every counter and rejects invalid state" {
    const original: State = .{ .burn_left = 123, .burn_total = 1600, .cook = 87, .duration = 200, .input = 45, .active = true };
    var bytes: [encoded_bytes]u8 = undefined;
    original.encode(&bytes);
    try std.testing.expectEqualDeep(original, try State.decode(&bytes));
    bytes[0] = 0xff;
    try std.testing.expectError(error.CorruptFurnace, State.decode(&bytes));
}
