const fuel = @import("vanilla_crafting").fuel;
const Blocks = @import("vanilla_content").blocks.Blocks;
const Furnaces = @import("vanilla_crafting").furnaces.Furnaces;
const CampfireRecipes = @import("campfire_recipes.zig").CampfireRecipes;
const recipes = @import("vanilla_crafting").recipes;
const recipe_placement = @import("vanilla_crafting").recipe_placement;
const std = @import("std");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Event = @import("world_blocks").block_events.Event;
const reactions = @import("world_blocks").reactions;
const ticks = @import("ticks").ticks;
const lightning_rod = @import("lightning_rod");
const storage = @import("storage");
const records = @import("records");
const chunks = @import("chunks");
const inventories = @import("inventories");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const minecraft = @import("minecraft_model");
const game_data = @import("game_data");
const wire = @import("wire_1_21_5");
const Domains = @import("domains").domains.Domains;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
const placement = @import("vanilla_blocks").placement;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const menu_click = @import("vanilla_inventory").menu_click;
const blocks = @import("vanilla_content").container_blocks;
const furnace = @import("furnace.zig");
const campfires = @import("campfires.zig");
const metrics = @import("metrics");
const Experience = @import("vanilla_survival").experience.Experience;
const Levels = @import("vanilla_bodies").levels.Levels;

const assert = std.debug.assert;

pub const Key = struct {
    world: u32,
    position: chunks.Position,

    pub fn encode(self: Key) [16]u8 {
        var bytes: [16]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], self.world, .big);
        std.mem.writeInt(i32, bytes[4..8], self.position.x, .big);
        std.mem.writeInt(i32, bytes[8..12], self.position.y, .big);
        std.mem.writeInt(i32, bytes[12..16], self.position.z, .big);
        return bytes;
    }

    /// The key as one number, its world, then x, y and z.
    pub fn place(self: Key) u128 {
        return std.mem.readInt(u128, &self.encode(), .big);
    }

    pub fn decode(bytes: []const u8) !Key {
        if (bytes.len != 16) return error.CorruptContainer;
        return .{ .world = std.mem.readInt(u32, bytes[0..4], .big), .position = .{
            .x = std.mem.readInt(i32, bytes[4..8], .big),
            .y = std.mem.readInt(i32, bytes[8..12], .big),
            .z = std.mem.readInt(i32, bytes[12..16], .big),
        } };
    }

    pub fn owner(self: Key) u128 {
        var hash = std.crypto.hash.Blake3.init(.{});
        hash.update("lightning-rod:block-container");
        hash.update(&self.encode());
        var uuid: [16]u8 = undefined;
        hash.final(&uuid);
        uuid[6] = (uuid[6] & 15) | 0x80;
        uuid[8] = (uuid[8] & 63) | 0x80;
        return std.mem.readInt(u128, &uuid, .big);
    }
};

const chest_block = game_data.registry.block_state_to_block[game_data.registry.block_chest_default_state];

pub const Containers = struct {
    pub const id = "minecraft:containers";
    pub const minimum_inventory_cache_slots = menu_click.maximum_slots;
    /// Slots a chest holds, the most a container holds.
    pub const chest_slots = 27;
    const furnace_slots = 3;
    pub const Configuration = struct {
        /// Memory lit furnaces live in, an owner's budget (about 600 a page of 64 KB): past it a
        /// furnace being lit waits, its menu refusing the move, until another goes out.
        furnace_memory: usize = 4 * 1024 * 1024,
        reward_records: usize = 64,
    };
    pub const Pages = lightning_rod.system.Pages(64 * 1024);
    pub const Dependencies = struct {
        definitions: *Blocks,
        furnaces: *Furnaces,
        campfire_recipes: *CampfireRecipes,
        experience: *Experience,
        metrics: *metrics.Registry,
        players: *Players,
        domains: *Domains,
        player_states: *PlayerStates,
        inventory: *PlayerInventory,
        inventories: *inventories.Inventories,
        chunks: *chunks.Chunks,
        world_blocks: *WorldBlocks,
        ticks: *ticks.Ticks,
        actions: *BlockActions,
        dropped: *ItemEntities,
        levels: *Levels,
        sessions: *sessions.Service,
        packets: *packets.Packets,
        storage: storage.Space,
        record_workspaces: *records.Workspaces,
    };
    /// A container an entity carries, as a chest boat's chest: whose slots it holds, what the
    /// menu is called, and whether a player may still use it, as ContainerEntity asks the entity.
    pub const EntityContainer = struct {
        context: *anyopaque,
        entity: u64,
        world: u32,
        owner: u128,
        /// The translation key of the entity's name, which titles the menu.
        title: []const u8,
        still_valid: *const fn (context: *anyopaque, entity: u64, player: usize) anyerror!bool,

        /// The owner of the slots of an entity's container, by its uuid.
        pub fn ownerOf(uuid: u128) u128 {
            var hash = std.crypto.hash.Blake3.init(.{});
            hash.update("lightning-rod:entity-container");
            var bytes: [16]u8 = undefined;
            std.mem.writeInt(u128, &bytes, uuid, .big);
            hash.update(&bytes);
            var owner: [16]u8 = undefined;
            hash.final(&owner);
            owner[6] = (owner[6] & 15) | 0x80;
            owner[8] = (owner[8] & 63) | 0x80;
            return std.mem.readInt(u128, &owner, .big);
        }
    };

    pub const View = struct {
        generation: u32 = 0,
        life: u32 = 0,
        window: i32 = 0,
        revision: i32 = 0,
        kind: blocks.Kind = .chest,
        key: Key = undefined,
        /// The entity whose container is open, when it is not a block's.
        entity: ?EntityContainer = null,
        partner: ?chunks.Position = null,
        owners: [2]u128 = @splat(0),
        container_slots: usize = 0,
        watches: [3]usize = undefined,
        watch_count: usize = 0,
        drag: menu_click.Drag = .{},
        opened: bool = false,
        initial: bool = true,
        dirty: bool = true,
        presentation: u64 = 0,
        preview: ?inventories.Stack = null,
        revisions: [menu_click.maximum_slots]u64 = @splat(std.math.maxInt(u64)),
        properties: [4]i32 = @splat(-1),
    };
    const Watch = struct { owner: u128 = 0, slots: [54]u16 = undefined, dirty: u64 = 0, users: usize = 0 };

    /// A block entity with work to do: a lit furnace or a campfire with food, in the order they
    /// began, as vanilla's block entity tickers are. One done stays where it is until the tick's
    /// end closes the gap.
    pub const Resident = struct { key: Key, state: Ticking, gone: bool = false };
    pub const Ticking = union(enum) { furnace: furnace.State, campfire: campfires.State };

    allocator: std.mem.Allocator,
    /// The furnace item, which the book shows furnace recipes made at.
    furnace_station: u32,
    content_memory: std.heap.ArenaAllocator,
    deps: Dependencies,
    /// Reads block sections from the simulation budget, at most 32 at once.
    states: blocks.States,
    table: records.Table,
    rewards: records.Cache,
    reward_amounts: []i32,
    reward_ids: [][32]u8,
    /// The rewards by the id each name hashes to.
    reward_index: lightning_rod.system.Lookup([32]u8) = .{},
    reward_epoch: u64 = 0,
    furnace_pool: Pages.Pool,
    active: Pages.Array(Resident),
    /// Lit furnaces, not counting those gone out this tick.
    active_count: usize = 0,
    /// Where each lit furnace is in `active`, by its place.
    active_index: lightning_rod.system.Sorted(Pages, u128, u32),
    views: []View,
    opened: lightning_rod.system.IndexSet,
    watches: []Watch,
    chest_tick: ticks.Kind = undefined,
    campfire_layout: campfires.Layout,
    observer: *inventories.Inventories.Observer,
    furnace_menu: furnace.Menu,

    fn fuelProperties(self: *Containers, key: Key, stacks: [3]?inventories.Stack) !fuel.Properties {
        self.deps.inventory.scratch.reset();
        return self.deps.furnaces.fuelProperties(self.deps.inventory.deps.items, .{
            .phase = .burn,
            .location = .{ .world = key.world, .position = .{ .x = key.position.x, .y = key.position.y, .z = key.position.z } },
            .stacks = stacks,
        }, &self.deps.inventory.scratch);
    }

    fn definitionsChanged(self: *Containers) !void {
        for (self.deps.furnaces.table.fuels) |properties| {
            if (properties.callback != null and self.deps.inventories.items.entries.len < fuel.minimum_cache_items) return error.InventoryCacheTooSmall;
        }
        for (self.deps.furnaces.table.recipes) |entry| if (entry) |recipe| try PlayerInventory.validateResult(self.deps.inventory.deps.items, self.deps.inventories, .{ .kind = recipe.output, .count = recipe.count, .components = recipe.components });
        var memory = std.heap.ArenaAllocator.init(self.allocator);
        errdefer memory.deinit();
        const allocator = memory.allocator();
        const amounts = try allocator.alloc(i32, self.deps.furnaces.table.cooking_names.len + 1);
        const ids = try allocator.alloc([32]u8, self.deps.furnaces.table.cooking_names.len);
        var index = try lightning_rod.system.Lookup([32]u8).init(allocator, ids.len);
        for (self.deps.furnaces.table.cooking_names, ids, 0..) |name, *identity, at| {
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

    pub fn allocate(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies) !*Containers {
        if (config.furnace_memory < 2 * Pages.page_bytes or config.reward_records == 0) return error.InvalidConfiguration;
        assert(deps.inventories.cache.entries.len >= minimum_inventory_cache_slots);
        if (deps.inventories.cache.entries.len < minimum_inventory_cache_slots) return error.InventoryCacheTooSmall;
        const self = try allocator.create(Containers);
        self.* = .{
            .allocator = allocator,
            .furnace_station = @intCast(game_data.registry.itemId("minecraft:furnace") orelse return error.UnknownItem),
            .content_memory = .init(allocator),
            .deps = deps,
            .states = try .init(),
            .table = .{ .space = deps.storage, .root_offset = 8, .resources = deps.record_workspaces.resources },
            .rewards = try records.Cache.init(allocator, io, .{ .space = deps.storage, .root_offset = 16, .resources = deps.record_workspaces.resources }, .{
                .slots = config.reward_records,
                .key_bytes = 48,
                .value_bytes = 16,
                .scan_batch = 16,
                .metrics = deps.metrics,
                .metrics_namespace = "containers.rewards",
            }),
            .reward_amounts = &.{},
            .reward_ids = &.{},
            .furnace_pool = undefined,
            .campfire_layout = try .init(),
            .active = undefined,
            .active_index = undefined,
            .views = try allocator.alloc(View, deps.players.records.len),
            .opened = try lightning_rod.system.IndexSet.init(allocator, deps.players.records.len),
            .watches = try allocator.alloc(Watch, try std.math.mul(usize, deps.players.records.len, 3)),
            .observer = try deps.inventories.observe(allocator, try std.math.mul(usize, deps.players.records.len, 3)),
            .furnace_menu = .{ .furnaces = deps.furnaces },
        };
        try self.definitionsChanged();
        try deps.furnaces.registry.onChange(self, definitionsChanged);
        @memset(self.views, .{});
        @memset(self.watches, .{});
        self.furnace_pool = try .init(allocator, config.furnace_memory);
        self.active = try .init(allocator, &self.furnace_pool);
        self.active_index = try .init(allocator, &self.furnace_pool);
        self.chest_tick = try deps.ticks.register("minecraft:chest", .block, .init(Containers, self, recheckOpeners));
        try deps.world_blocks.onEvent(chest_block, .init(Containers, self, lidMoved));
        for ([_]u16{ self.states.chests[0][0][0], self.states.furnaces[0][0], self.states.crafting }) |state| {
            const block = game_data.registry.blocks[game_data.registry.block_state_to_block[state]];
            try deps.actions.register(BlockActions.Handler.init(self, @intCast(block.min_state), @intCast(block.max_state), applyBlock));
        }
        var chests: [self.states.chest_info.len]u16 = undefined;
        for (&chests, 0..) |*state, at| state.* = self.states.chest_minimum + @as(u16, @intCast(at));
        var furnaces: [self.states.furnace_info.len]u16 = undefined;
        for (&furnaces, 0..) |*state, at| state.* = self.states.furnace_minimum + @as(u16, @intCast(at));
        for ([_][]const u16{ &chests, &furnaces, &.{self.states.crafting} }) |states| try deps.world_blocks.on(.block_entity_removed, states, .init(Containers, self, blockEntityRemoved));
        for (self.campfire_layout.first) |first| for (first..first + 32) |state| try deps.world_blocks.on(.block_entity_removed, &.{@intCast(state)}, .init(Containers, self, blockEntityRemoved));
        try deps.world_blocks.on(.shape, &chests, .init(Containers, self, chestShape));
        return self;
    }

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies) !*Containers {
        const self = try allocate(allocator, io, config, deps);
        const persisted = try Persistence.init(deps.storage, deps.record_workspaces);
        self.table.directory = persisted.states.directory;
        self.rewards.backend.directory = persisted.rewards.directory;
        var after: [16]u8 = undefined;
        var cursor: records.ScanCursor = .{ .after = &after };
        var keys: [16][16]u8 = undefined;
        var values: [16][furnace.encoded_bytes]u8 = undefined;
        var entries: [16]records.ScanEntry = undefined;
        for (&entries, &keys, &values) |*entry, *key, *value| entry.* = .{ .key = key, .value = value };
        while (true) {
            const batch = try self.table.scan(&cursor, &entries);
            for (entries[0..batch.count]) |entry| {
                const key = try Key.decode(entry.key[0..entry.key_len]);
                const bytes = entry.value[0..entry.value_len];
                const value: Ticking = if (bytes.len > 0 and bytes[0] == 4) .{ .campfire = try campfires.State.decode(bytes) } else .{ .furnace = try furnace.State.decode(bytes) };
                assert(self.active_index.get(key.place()) == null);
                if (!try self.admit(key, value)) return error.FurnaceMemory;
            }
            if (!batch.more) break;
        }
        return self;
    }

    pub fn slot(world: u32, position: chunks.Position, index: u16) inventories.Slot {
        assert(index < 27);
        return .{ .owner = (Key{ .world = world, .position = position }).owner(), .index = index };
    }

    pub fn furnaceState(self: *const Containers, world: u32, position: chunks.Position) furnace.State {
        const key: Key = .{ .world = world, .position = position };
        const index = @constCast(&self.active_index).get(key.place()) orelse return .{};
        return switch (self.active.at(index.*).state) {
            .furnace => |state| state,
            .campfire => .{},
        };
    }

    pub fn isLit(self: *Containers, key: Key) bool {
        return self.active_index.get(key.place()) != null;
    }

    /// Whether memory holds one more lit furnace, its place and its entry in the index.
    fn furnaceRoom(self: *const Containers) bool {
        return self.furnace_pool.freeCount() >= 2;
    }

    /// Lights a furnace at the end of the list, false when memory holds no more.
    pub fn activate(self: *Containers, key: Key) !bool {
        return self.admit(key, .{ .furnace = .{ .active = true } });
    }

    /// A campfire's counters, which tick from now on if they did not, null when memory holds no
    /// more.
    pub fn campfire(self: *Containers, key: Key) !?*campfires.State {
        if (!try self.admit(key, .{ .campfire = .{} })) return null;
        return &self.active.at(self.active_index.get(key.place()).?.*).state.campfire;
    }

    /// A block entity starts ticking at the end of the list, false when memory holds no more.
    fn admit(self: *Containers, key: Key, state: Ticking) !bool {
        if (self.active_index.get(key.place())) |index| {
            assert(std.meta.activeTag(self.active.at(index.*).state) == std.meta.activeTag(state));
            return true;
        }
        if (!self.furnaceRoom()) return false;
        const index = try self.active.append(.{ .key = key, .state = state });
        assert(try self.active_index.add(key.place(), @intCast(index)));
        self.active_count += 1;
        return true;
    }

    /// A furnace goes out, or a campfire runs out of food: its record goes, and its place in the list once the tick ends.
    pub fn deactivate(self: *Containers, key: Key) !void {
        const index = self.active_index.remove(key.place()) orelse return;
        self.active.at(index).gone = true;
        self.active_count -= 1;
        var encoded = key.encode();
        try self.table.put(&encoded, null);
    }

    /// Closes the gaps furnaces gone out left, the rest keeping their order.
    pub fn compactFurnaces(self: *Containers) void {
        if (self.active_count == self.active.len) return;
        var kept: usize = 0;
        for (0..self.active.len) |index| {
            const resident = self.active.at(index).*;
            if (resident.gone) continue;
            if (kept != index) {
                self.active.at(kept).* = resident;
                self.active_index.get(resident.key.place()).?.* = @intCast(kept);
            }
            kept += 1;
        }
        assert(kept == self.active_count);
        self.active.shrink(kept);
    }

    pub const Reward = struct {
        amounts: []const i32,
        random: std.Random.Xoshiro256,
        epoch: u64,
    };

    pub fn recordRecipe(self: *Containers, key: Key, recipe: u32) !void {
        try self.recordCooking(key, recipe, null);
    }

    pub fn recordCooking(self: *Containers, key: Key, recipe: u32, experience: ?f32) !void {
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

    fn reward(self: *Containers, key: Key) !Reward {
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

    fn claim(self: *Containers, key: Key, position: [3]f64, plan: Reward) !void {
        assert(plan.epoch == self.reward_epoch and plan.amounts.ptr == self.reward_amounts.ptr);
        assert(self.deps.experience.canAwardMany(plan.amounts));
        errdefer self.deps.storage.fail();
        try self.forgetRewards(key);
        self.deps.experience.random.source = plan.random;
        for (plan.amounts) |amount| if (amount > 0) try self.deps.experience.award(key.world, position, amount);
    }

    /// The recipes a furnace used, forgotten.
    fn forgetRewards(self: *Containers, key: Key) !void {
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

    /// Containers.dropContents: the first `count` slots of `owner` dropped as Containers
    /// .dropItemStack drops each from the level's random, near the block `at` is in, then
    /// emptied. An empty slot draws where it would drop too.
    pub fn dropContents(self: *Containers, world: u32, at: [3]f64, owner: u128, count: usize) !void {
        assert(count <= chest_slots);
        var contents: [chest_slots]inventories.Contents = undefined;
        try self.empty(owner, contents[0..count]);
        var stacks: [chest_slots]?inventories.Stack = undefined;
        for (contents[0..count], stacks[0..count]) |value, *stack| stack.* = value.stack;
        try self.dropStacks(world, at, stacks[0..count]);
    }

    /// Containers.dropItemStack of each stack, in order, near the block `at` is in.
    pub fn dropStacks(self: *Containers, world: u32, at: [3]f64, stacks: []const ?inventories.Stack) !void {
        const random = self.deps.levels.random;
        // EntityType.ITEM's width.
        const width: f64 = @as(f32, 0.25);
        var spawns: [64]ItemEntities.Spawn = undefined;
        var made: [64]u64 = undefined;
        var pieces: usize = 0;
        for (stacks) |held| {
            const x = @floor(at[0]) + random.nextDouble() * (1.0 - width) + width / 2.0;
            const y = @floor(at[1]) + random.nextDouble() * (1.0 - width);
            const z = @floor(at[2]) + random.nextDouble() * (1.0 - width) + width / 2.0;
            var stack = held orelse continue;
            while (stack.count > 0) {
                const piece: u16 = @intCast(@min(stack.count, random.nextIntBounded(21) + 10));
                stack.count -= piece;
                // ItemEntity's own push, which the throw below replaces.
                _ = random.nextDouble();
                _ = random.nextDouble();
                const velocity: [3]f64 = .{ random.triangle(0, 0.11485000171139836), random.triangle(0.2, 0.11485000171139836), random.triangle(0, 0.11485000171139836) };
                spawns[pieces] = .{ .world = world, .position = .{ x, y, z }, .velocity = velocity, .stack = .{ .item = stack.item, .count = piece } };
                pieces += 1;
                if (pieces == spawns.len) {
                    try self.deps.dropped.createMany(&spawns, &made);
                    pieces = 0;
                }
            }
        }
        if (pieces != 0) try self.deps.dropped.createMany(spawns[0..pieces], made[0..pieces]);
    }

    /// The first `contents.len` slots of `owner`, read into `contents`, then emptied.
    fn empty(self: *Containers, owner: u128, contents: []inventories.Contents) !void {
        assert(contents.len <= chest_slots);
        var slots: [chest_slots]inventories.Slot = undefined;
        var edits: [chest_slots]inventories.Edit = undefined;
        for (slots[0..contents.len], 0..) |*slot_at, index| slot_at.* = .{ .owner = owner, .index = @intCast(index) };
        try self.deps.inventories.getMany(slots[0..contents.len], contents);
        var emptied: usize = 0;
        for (slots[0..contents.len], contents) |slot_at, value| if (value.stack != null) {
            edits[emptied] = .{ .slot = slot_at, .revision = value.revision, .stack = null };
            emptied += 1;
        };
        if (emptied == 0) return;
        const committed = try self.deps.inventories.editMany(edits[0..emptied]);
        assert(committed);
    }

    /// A container block's block entity goes, whatever took its place: BlockEntity
    /// .preRemoveSideEffects drops a chest's or a furnace's contents, then a furnace's experience
    /// at its centre, unless the set skips block entities, and removeBlockEntity forgets the rest.
    /// Menus at it close, as their stillValid finds it gone, the crafting table's too.
    fn blockEntityRemoved(self: *Containers, reaction: reactions.Reaction) !void {
        const key: Key = .{ .world = reaction.world, .position = reaction.position };
        // CampfireBlockEntity.preRemoveSideEffects drops its food.
        if (self.campfire_layout.kindOf(reaction.state) != null) {
            var contents: [campfires.slots]inventories.Contents = undefined;
            if (reaction.flags.skip_block_entity) try self.empty(key.owner(), &contents) else {
                try self.dropContents(key.world, .{ @floatFromInt(key.position.x), @floatFromInt(key.position.y), @floatFromInt(key.position.z) }, key.owner(), campfires.slots);
            }
            try self.deactivate(key);
            return;
        }
        const kind = self.states.kind(reaction.state).?;
        try self.closeAt(key);
        if (kind == .crafting) return;
        const count: usize = if (kind == .chest) chest_slots else furnace_slots;
        const corner: [3]f64 = .{ @floatFromInt(key.position.x), @floatFromInt(key.position.y), @floatFromInt(key.position.z) };
        if (reaction.flags.skip_block_entity) {
            var contents: [chest_slots]inventories.Contents = undefined;
            try self.empty(key.owner(), contents[0..count]);
            if (kind == .furnace) try self.forgetRewards(key);
        } else {
            try self.dropContents(key.world, corner, key.owner(), count);
            if (kind == .furnace) try self.claim(key, .{ corner[0] + 0.5, corner[1] + 0.5, corner[2] + 0.5 }, try self.reward(key));
        }
        if (kind == .furnace) try self.deactivate(key);
    }

    /// ChestBlock.updateShape: a single chest joins a neighbour that joined it, and one whose
    /// partner is no longer a chest is single again.
    fn chestShape(self: *Containers, reaction: reactions.Reaction) !void {
        const state = reaction.state;
        const neighbour = reaction.other;
        const horizontal = reaction.direction != .up and reaction.direction != .down;
        var changed = state;
        if (self.states.kind(neighbour) == .chest and horizontal) {
            const side = self.states.chestType(neighbour);
            if (self.states.chestType(state) == .single and side != .single and self.states.facing(state) == self.states.facing(neighbour) and self.connectedDirection(neighbour) == reaction.direction.opposite()) {
                changed = self.states.chest(state, if (side == .left) .right else .left);
            }
        } else if (self.connectedDirection(state) == reaction.direction) changed = self.states.chest(state, .single);
        if (changed == state) return;
        var flags = reaction.flags;
        flags.suppress_drops = false;
        try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = changed }}, flags, reaction.limit);
    }

    /// ChestBlock.getConnectedDirection: clockwise of its facing for the left half, else
    /// counter-clockwise, a single chest's too.
    fn connectedDirection(self: *const Containers, state: u16) reactions.Direction {
        const clockwise = self.states.chestType(state) == .left;
        return switch (self.states.facing(state)) {
            .north => if (clockwise) .east else .west,
            .east => if (clockwise) .south else .north,
            .south => if (clockwise) .west else .east,
            .west => if (clockwise) .north else .south,
        };
    }

    /// The watch of an owner, if one is used: the few there are, each looked at.
    pub fn watchOf(self: *const Containers, owner: u128) ?usize {
        for (self.watches, 0..) |entry, index| if (entry.users != 0 and entry.owner == owner) return index;
        return null;
    }

    fn watch(self: *Containers, owner: u128, player: bool, count: usize) usize {
        if (self.watchOf(owner)) |index| {
            self.watches[index].users += 1;
            return index;
        }
        for (self.watches, 0..) |*entry, index| {
            if (entry.users != 0) continue;
            entry.* = .{ .owner = owner, .users = 1 };
            const length: usize = if (player) 47 else count;
            for (entry.slots[0..length], 0..) |*destination, at| destination.* = if (!player) @intCast(at) else if (at < 36) @intCast(at + 9) else if (at == 36) 45 else if (at == 37) std.math.maxInt(u16) else @intCast(PlayerInventory.table_grid_first + at - 38);
            self.observer.watch(owner, entry.slots[0..length], .{ .dirty = &entry.dirty });
            return index;
        }
        unreachable;
    }

    fn unwatch(self: *Containers, index: usize) void {
        const entry = &self.watches[index];
        assert(entry.users > 0);
        entry.users -= 1;
        if (entry.users != 0) return;
        self.observer.unwatch(entry.owner);
    }

    fn applyBlock(self: *Containers, request: BlockActions.Request) !BlockActions.Result {
        const kind = self.states.kind(request.state).?;
        const key: Key = .{ .world = request.player.world, .position = request.position };
        switch (request.action) {
            .place => {
                if (kind == .crafting) return .pass;
                const face = blocks.placedFacing(request.player.rotation.yaw);
                var state = if (kind == .chest) self.states.chests[@backingInt(face)][0][0] else self.states.furnaces[@backingInt(face)][0];
                if (kind == .chest and !request.player.flags.sneaking) {
                    // ChestBlock.getStateForPlacement: a single chest facing the same way clockwise
                    // makes this the left half, else one counter-clockwise the right. The partner
                    // takes its side in ChestBlock.updateShape as the set tells it.
                    const right = blocks.rightOf(face);
                    for ([_]i32{ 1, -1 }) |sign| {
                        const neighbor: chunks.Position = .{ .x = key.position.x + sign * right[0], .y = key.position.y, .z = key.position.z + sign * right[1] };
                        const other = (try self.deps.world_blocks.read(1, key.world, .{neighbor}))[0];
                        if (self.states.kind(other) != .chest or self.states.chestType(other) != .single or self.states.facing(other) != face) continue;
                        state = self.states.chest(state, if (sign == 1) .left else .right);
                        break;
                    }
                }
                if (placement.obstructed(self.deps.players, self.deps.player_states, key.world, key.position, state)) return .denied;
                try self.deps.world_blocks.set(key.world, &.{.{ .position = key.position, .state = state }}, .{});
                return .applied;
            },
            .use => {
                if (kind == .chest) {
                    var above = key.position;
                    above.y += 1;
                    if (self.blocksLid((try self.deps.world_blocks.read(1, key.world, .{above}))[0])) return .denied;
                }
                try self.open(request.player.handle.?.index, key, request.state);
                return .applied;
            },
            // What it held drops as the block goes, in the reaction its removal tells.
            .remove => return .pass,
        }
    }

    fn blocksLid(self: *Containers, state: u16) bool {
        if (self.deps.definitions.transparent[state]) return false;
        const shape = game_data.registry.block_state_collision_shape[state];
        const face = game_data.registry.collisionLightFace(shape, 2);
        return std.mem.allEqual(u64, &face, std.math.maxInt(u64));
    }

    fn open(self: *Containers, index: usize, key: Key, state: u16) !void {
        if (self.opened.contains(index) and !try self.close(index, true)) return;
        try self.deps.inventory.closeMenu(index);
        if (self.deps.inventory.states[index].close) return;
        const player = self.deps.players.records[index];
        const view = &self.views[index];
        const window = @mod(view.window, 100) + 1;
        view.* = .{ .generation = player.handle.?.generation, .life = player.life, .window = window, .key = key, .kind = self.states.kind(state).? };
        view.container_slots = switch (view.kind) {
            .chest => 27,
            .furnace => 3,
            .crafting => 10,
        };
        view.owners[0] = if (view.kind == .crafting) player.uuid else key.owner();
        if (view.kind == .chest) if (self.states.partner(state, key.position)) |partner| {
            const other = (try self.deps.world_blocks.read(1, key.world, .{partner}))[0];
            if (self.states.kind(other) != .chest or self.states.facing(other) != self.states.facing(state)) return;
            var above = partner;
            above.y += 1;
            if (self.blocksLid((try self.deps.world_blocks.read(1, key.world, .{above}))[0])) return;
            const partner_owner = (Key{ .world = key.world, .position = partner }).owner();
            view.owners = if (self.states.chestType(state) == .right) .{ key.owner(), partner_owner } else .{ partner_owner, key.owner() };
            view.container_slots = 54;
            view.partner = partner;
        };
        view.watches[0] = self.watch(player.uuid, true, 0);
        view.watch_count = 1;
        if (view.kind != .crafting) {
            view.watches[1] = self.watch(view.owners[0], false, @min(view.container_slots, 27));
            view.watch_count = 2;
            if (view.container_slots == 54) {
                view.watches[2] = self.watch(view.owners[1], false, 27);
                view.watch_count = 3;
            }
        }
        self.deps.inventory.states[index].external = true;
        self.opened.insert(index);
        if (view.kind == .chest) try self.moveLids(view.*);
    }

    /// Player.openMenu for a container an entity carries, a chest of 27 slots without a lid.
    pub fn openEntity(self: *Containers, index: usize, container: EntityContainer) !void {
        if (self.opened.contains(index) and !try self.close(index, true)) return;
        try self.deps.inventory.closeMenu(index);
        if (self.deps.inventory.states[index].close) return;
        const player = self.deps.players.records[index];
        const view = &self.views[index];
        const window = @mod(view.window, 100) + 1;
        view.* = .{ .generation = player.handle.?.generation, .life = player.life, .window = window, .key = .{ .world = container.world, .position = .{ .x = 0, .y = 0, .z = 0 } }, .kind = .chest, .entity = container, .container_slots = 27 };
        view.owners[0] = container.owner;
        view.watches[0] = self.watch(player.uuid, true, 0);
        view.watches[1] = self.watch(container.owner, false, 27);
        view.watch_count = 2;
        self.deps.inventory.states[index].external = true;
        self.opened.insert(index);
    }

    fn closeAt(self: *Containers, key: Key) !void {
        var offset: usize = 0;
        while (offset < self.opened.values().len) {
            const index = self.opened.values()[offset];
            const view = self.views[index];
            if ((view.entity == null and std.meta.eql(view.key, key)) or view.owners[0] == key.owner() or view.owners[1] == key.owner()) {
                if (!try self.close(index, true)) offset += 1;
            } else offset += 1;
        }
    }

    fn close(self: *Containers, index: usize, notify: bool) !bool {
        const view = &self.views[index];
        if (notify and self.deps.players.records[index].handle != null and self.deps.players.records[index].handle.?.generation == view.generation) if (self.deps.players.records[index].handle) |handle| {
            self.deps.packets.sendPacket(writeClose, self.deps.players.records[index].protocol, handle, .{view.window}, 16) catch |err| switch (err) {
                error.Closed => {},
                else => return err,
            };
        };
        for (view.watches[0..view.watch_count]) |watched| self.unwatch(watched);
        view.watch_count = 0;
        self.opened.remove(index);
        if (view.kind == .chest and view.entity == null) try self.moveLids(view.*);
        const state = &self.deps.inventory.states[index];
        if (state.generation == view.generation and state.life == view.life) {
            // Return cursor and crafting inputs after block drops have been allocated.
            state.external = false;
            state.close = true;
            state.drag = .{};
        }
        return true;
    }

    fn load(self: *Containers, index: usize, slots: []inventories.Slot, contents: []inventories.Contents) !void {
        const view = self.views[index];
        const player = self.deps.players.records[index];
        assert(slots.len == view.container_slots + 38 and contents.len == slots.len);
        for (slots, 0..) |*destination, at| {
            destination.* = if (at < view.container_slots) .{
                .owner = if (view.kind == .crafting) player.uuid else view.owners[@intFromBool(at >= 27)],
                .index = if (view.kind == .crafting) @intCast(if (at == 0) 0 else PlayerInventory.table_grid_first + at - 1) else @intCast(at % 27),
            } else .{ .owner = player.uuid, .index = if (at == view.container_slots + 36) std.math.maxInt(u16) else if (at == view.container_slots + 37) 45 else @intCast(9 + at - view.container_slots) };
        }
        try self.deps.inventories.getMany(slots, contents);
        if (view.kind == .crafting) {
            assert(contents[0].stack == null);
            var next: [menu_click.maximum_slots]?inventories.Stack = undefined;
            for (contents, next[0..contents.len]) |value, *stack| stack.* = value.stack;
            var drag: menu_click.Drag = .{};
            const menu: menu_click.Menu = .{ .inventory = self.deps.inventory, .player = player.uuid, .location = .{ .block = .{ .world = view.key.world, .position = .{ .x = view.key.position.x, .y = view.key.position.y, .z = view.key.position.z } } }, .rules = menu_click.crafting_rules, .container_slots = 10, .stacks = next[0..contents.len], .drag = &drag, .creative = self.deps.player_states.of(&player).gamemode == .creative };
            try menu.refresh();
            contents[0].stack = next[0];
        }
    }

    pub fn closeWindow(self: *Containers, handle: sessions.Handle, window: i32) !void {
        if (self.opened.contains(handle.index) and self.views[handle.index].generation == handle.generation and self.views[handle.index].window == window) _ = try self.close(handle.index, false);
    }

    pub fn click(self: *Containers, handle: sessions.Handle, action: minecraft.InventoryClick) !void {
        const window = action.window_id;
        if (!self.opened.contains(handle.index)) return;
        const index = handle.index;
        const view = &self.views[index];
        const player = self.deps.players.records[index];
        if (window != view.window or view.generation != handle.generation or !view.opened or !try self.valid(index)) return;
        view.dirty = true;
        const status = self.deps.player_states.of(&player);
        if (status.gamemode == .spectator or status.health <= 0) return;
        const count = view.container_slots + 38;
        var slots: [menu_click.maximum_slots]inventories.Slot = undefined;
        var contents: [menu_click.maximum_slots]inventories.Contents = undefined;
        var next: [menu_click.maximum_slots]?inventories.Stack = undefined;
        try self.load(index, slots[0..count], contents[0..count]);
        for (contents[0..count], next[0..count]) |value, *stack| stack.* = value.stack;
        const previous = view.drag;
        const menu: menu_click.Menu = .{ .inventory = self.deps.inventory, .player = player.uuid, .location = .{ .block = .{ .world = view.key.world, .position = .{ .x = view.key.position.x, .y = view.key.position.y, .z = view.key.position.z } } }, .rules = switch (view.kind) {
            .chest => menu_click.container_rules,
            .furnace => self.furnace_menu.rules(),
            .crafting => menu_click.crafting_rules,
        }, .container_slots = view.container_slots, .stacks = next[0..count], .drag = &view.drag, .creative = status.gamemode == .creative };
        const result = try menu.apply(action);
        try menu.refresh();
        if (result.craft_batch) |batch| if (!self.deps.inventory.validateCraft(batch)) {
            view.drag = previous;
            return;
        };
        if (view.kind == .furnace) if (next[1]) |stack| {
            const old = contents[1].stack;
            const inserted = old == null or !inventories.Stack.sameItem(old.?, stack) or stack.count > old.?.count;
            if (inserted) {
                self.deps.inventory.scratch.reset();
                const prepared = try self.deps.furnaces.insertFuel(self.deps.inventory.deps.items, .{
                    .phase = .insertion,
                    .player = player.uuid,
                    .location = .{ .world = view.key.world, .position = .{ .x = view.key.position.x, .y = view.key.position.y, .z = view.key.position.z } },
                    .stacks = next[0..3].*,
                    .previous = old,
                }, &self.deps.inventory.scratch) orelse {
                    view.drag = previous;
                    return;
                };
                next[1] = prepared.remaining;
            }
        };
        var wake = false;
        if (view.kind == .furnace and !self.isLit(view.key) and next[0] != null and next[1] != null) {
            const source_kind = try self.deps.inventory.deps.items.kind(next[0].?);
            wake = self.deps.furnaces.table.recipes[source_kind] != null and (try self.fuelProperties(view.key, next[0..3].*)).ticks != 0;
            if (wake and !self.furnaceRoom()) {
                view.drag = previous;
                return;
            }
        }
        const output_taken = view.kind == .furnace and contents[2].stack != null and (next[2] == null or next[2].?.count < contents[2].stack.?.count);
        const reward_plan: ?Reward = if (output_taken) try self.reward(view.key) else null;
        if (reward_plan) |plan| if (!self.deps.experience.canAwardMany(plan.amounts)) {
            view.drag = previous;
            return;
        };
        errdefer self.deps.storage.fail();
        const dropped = try self.deps.inventory.dropMany(player, result.drops[0..result.count]);
        assert(dropped);
        var edits: [menu_click.maximum_slots]inventories.Edit = undefined;
        var edited: usize = 0;
        for (slots[0..count], contents[0..count], next[0..count], 0..) |destination, value, stack, at| {
            if ((view.kind == .crafting and at == 0) or std.meta.eql(value.stack, stack)) continue;
            edits[edited] = .{ .slot = destination, .revision = value.revision, .stack = stack };
            edited += 1;
        }
        const committed = try self.deps.inventories.editMany(edits[0..edited]);
        assert(committed);
        if (result.craft_batch) |batch| self.deps.inventory.completeCraft(batch);
        self.deps.inventory.changed(index);
        if (reward_plan) |plan| try self.claim(view.key, .{ player.position.x, player.position.y, player.position.z }, plan);
        if (wake) {
            const activated = try self.activate(view.key);
            assert(activated);
        }
    }

    pub fn placeRecipe(self: *Containers, handle: sessions.Handle, window: i32, table: *const recipes.BookTable, recipe: *const recipes.BookEntry, all: bool) !recipe_placement.Result {
        const index = handle.index;
        const view = &self.views[index];
        const player = self.deps.players.records[index];
        if (!view.opened or view.window != window or !try self.valid(index) or self.deps.player_states.of(&player).gamemode == .spectator or
            (view.kind == .furnace and recipe.station != self.furnace_station) or (view.kind == .crafting and recipe.layout != .grid) or (view.kind != .furnace and view.kind != .crafting)) return .blocked;
        const count = view.container_slots + 38;
        var slots: [menu_click.maximum_slots]inventories.Slot = undefined;
        var contents: [menu_click.maximum_slots]inventories.Contents = undefined;
        var next: [menu_click.maximum_slots]?inventories.Stack = undefined;
        try self.load(index, slots[0..count], contents[0..count]);
        for (contents[0..count], next[0..count]) |value, *stack| stack.* = value.stack;
        const grid: []const usize = if (recipe.layout == .cooking) &.{0} else &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9 };
        const result = try recipe_placement.place(self.deps.inventory.deps.items, table, recipe, next[0..count], grid, if (recipe.layout == .cooking) 1 else 3, view.container_slots, all);
        if (result == .blocked) return result;
        var wake = false;
        if (recipe.layout == .cooking and next[0] != null and next[1] != null and !self.isLit(view.key)) {
            const input = try self.deps.inventory.deps.items.kind(next[0].?);
            wake = self.deps.furnaces.table.recipes[input] != null and (try self.fuelProperties(view.key, next[0..3].*)).ticks != 0;
            if (wake and !self.furnaceRoom()) return .blocked;
        }
        var edits: [menu_click.maximum_slots]inventories.Edit = undefined;
        var changed: usize = 0;
        for (slots[0..count], contents[0..count], next[0..count], 0..) |destination, value, stack, at| {
            if ((recipe.layout == .grid and at == 0) or std.meta.eql(value.stack, stack)) continue;
            edits[changed] = .{ .slot = destination, .revision = value.revision, .stack = stack };
            changed += 1;
        }
        if (!try self.deps.inventories.editMany(edits[0..changed])) return .blocked;
        if (wake) {
            const activated = try self.activate(view.key);
            assert(activated);
        }
        view.dirty = true;
        self.deps.inventory.changed(index);
        return result;
    }

    fn valid(self: *Containers, index: usize) !bool {
        const player = self.deps.players.records[index];
        const view = self.views[index];
        // A teleport within the world keeps a menu open, as vanilla's does. Respawning closes it.
        if (player.handle == null or player.handle.?.generation != view.generation or player.life != view.life or player.world != view.key.world or !player.inPlay() or player.stage == .respawn) return false;
        if (view.entity) |held| return try held.still_valid(held.context, held.entity, index);
        const dx = player.position.x - (@as(f64, @floatFromInt(view.key.position.x)) + 0.5);
        const dy = player.position.y - (@as(f64, @floatFromInt(view.key.position.y)) + 0.5);
        const dz = player.position.z - (@as(f64, @floatFromInt(view.key.position.z)) + 0.5);
        return dx * dx + dy * dy + dz * dz <= 64;
    }

    /// Menus, as each player's turn has them. Furnaces tick in `FurnaceTicks`, after entities.
    pub fn tick(self: *Containers) !void {
        var offset: usize = 0;
        while (offset < self.opened.values().len) {
            const index = self.opened.values()[offset];
            if (!try self.valid(index)) {
                if (!try self.close(index, true)) offset += 1;
                continue;
            }
            try self.synchronize(index);
            offset += 1;
        }
        for (self.watches) |*watched| if (watched.users != 0) {
            watched.dirty = 0;
        };
    }

    /// ContainerOpenersCounter: a chest's lid follows how many look into it, each half's its own.
    fn moveLids(self: *Containers, view: View) !void {
        const keys = [_]Key{ view.key, .{ .world = view.key.world, .position = view.partner orelse view.key.position } };
        for (keys[0..if (view.partner == null) @as(usize, 1) else 2]) |key| try self.moveLid(key);
    }

    fn moveLid(self: *Containers, key: Key) !void {
        const count: usize = if (self.watchOf(key.owner())) |watched| self.watches[watched].users else 0;
        try self.deps.world_blocks.addEvents(&.{.{ .world = key.world, .position = key.position, .block = chest_block, .a = 1, .b = @intCast(@min(count, 127)) }});
        if (count > 0) try self.deps.ticks.schedule(.{ .world = key.world, .position = .{ .x = key.position.x, .y = key.position.y, .z = key.position.z }, .kind = self.chest_tick }, 5);
    }

    /// ContainerOpenersCounter.recheckOpeners: told again while anyone looks in, changed or not, so
    /// the lid is right for whoever was sent the chest since.
    fn recheckOpeners(self: *Containers, event: ticks.Event) !void {
        const key: Key = .{ .world = event.world, .position = .{ .x = event.position.x, .y = event.position.y, .z = event.position.z } };
        const state = (try self.deps.world_blocks.read(1, key.world, .{key.position}))[0];
        if (game_data.registry.block_state_to_block[state] == chest_block) try self.moveLid(key);
    }

    /// ChestBlockEntity.triggerEvent.
    fn lidMoved(_: *Containers, event: Event) !bool {
        return event.a == 1;
    }

    fn synchronize(self: *Containers, index: usize) !void {
        const view = &self.views[index];
        const player = self.deps.players.records[index];
        const handle = player.handle.?;
        if (!view.opened) {
            const definition = try self.deps.packets.definition(player.protocol);
            const name: []const u8 = switch (view.kind) {
                .chest => if (view.container_slots == 54) "minecraft:generic_9x6" else "minecraft:generic_9x3",
                .furnace => "minecraft:furnace",
                .crafting => "minecraft:crafting",
            };
            const title: []const u8 = switch (view.kind) {
                .chest => if (view.entity) |held| held.title else if (view.container_slots == 54) "container.chestDouble" else "container.chest",
                .furnace => "container.furnace",
                .crafting => "container.crafting",
            };
            self.deps.packets.sendPacket(writeOpen, player.protocol, handle, .{ view.window, try definition.registryId("minecraft:menu", name), title }, 128) catch |err| switch (err) {
                error.Closed => {
                    view.dirty = true;
                    return;
                },
                else => return err,
            };
            view.opened = true;
        }
        var dirty = view.dirty or view.initial or view.presentation != self.deps.inventory.deps.items.components.revision;
        for (view.watches[0..view.watch_count]) |watched| dirty = dirty or self.watches[watched].dirty != 0;
        if (dirty) {
            errdefer view.dirty = true;
            const count = view.container_slots + 38;
            const visible = count - 2;
            var slots: [menu_click.maximum_slots]inventories.Slot = undefined;
            var contents: [menu_click.maximum_slots]inventories.Contents = undefined;
            try self.load(index, slots[0..count], contents[0..count]);
            const revision = (view.revision + 1) & 32767;
            if (view.initial or view.dirty or view.presentation != self.deps.inventory.deps.items.components.revision) {
                self.deps.packets.sendPacket(PlayerInventory.writeContents, player.protocol, handle, .{ self.deps.inventory.deps.items, view.window, revision, contents[0..visible], contents[visible], player.uuid }, self.deps.sessions.config.page_bytes) catch |err| switch (err) {
                    error.Closed => {
                        view.dirty = true;
                        return;
                    },
                    else => return err,
                };
                for (contents[0 .. visible + 1], view.revisions[0 .. visible + 1]) |value, *seen| seen.* = value.revision;
            } else {
                for (contents[0 .. visible + 1], 0..) |value, at| {
                    const virtual = view.kind == .crafting and at == 0;
                    if (virtual) {
                        if (std.meta.eql(view.preview, value.stack)) continue;
                    } else if (view.revisions[at] == value.revision) continue;
                    const prepared = if (value.stack) |stack| try self.deps.inventory.deps.items.acquire(stack) else null;
                    defer if (prepared) |held| held.release();
                    const item_view = if (prepared) |held| held.view else null;
                    if (at == visible) {
                        self.deps.packets.sendPacket(PlayerInventory.writeCursor, player.protocol, handle, .{ self.deps.inventory.deps.items, value.stack, player.uuid, item_view }, self.deps.sessions.config.page_bytes) catch |err| switch (err) {
                            error.Closed => {
                                view.dirty = true;
                                return;
                            },
                            else => return err,
                        };
                    } else {
                        self.deps.packets.sendPacket(PlayerInventory.writeWindowSlot, player.protocol, handle, .{ self.deps.inventory.deps.items, view.window, revision, @as(i16, @intCast(at)), value.stack, player.uuid, item_view }, self.deps.sessions.config.page_bytes) catch |err| switch (err) {
                            error.Closed => {
                                view.dirty = true;
                                return;
                            },
                            else => return err,
                        };
                    }
                    view.revisions[at] = value.revision;
                }
            }
            view.preview = contents[0].stack;
            view.revision = revision;
            view.dirty = false;
            view.initial = false;
            view.presentation = self.deps.inventory.deps.items.components.revision;
        }
        if (view.kind == .furnace) {
            const value = self.furnaceState(view.key.world, view.key.position);
            const properties = [_]u32{ value.burn_left, value.burn_total, value.cook, value.duration };
            for (properties, 0..) |property, at| {
                const number: i32 = @intCast(@min(property, std.math.maxInt(i16)));
                if (number == view.properties[at]) continue;
                self.deps.packets.sendPacket(writeProperty, player.protocol, handle, .{ view.window, @as(i16, @intCast(at)), @as(i16, @intCast(number)) }, 32) catch |err| switch (err) {
                    error.Closed => {
                        view.dirty = true;
                        return;
                    },
                    else => return err,
                };
                view.properties[at] = number;
            }
        }
    }

    pub fn checkpoint(self: *Containers, _: storage.Space) !void {
        comptime assert(campfires.encoded_bytes <= furnace.encoded_bytes);
        try self.rewards.flush();
        var keys: [records.Table.write_batch_size][16]u8 = undefined;
        var values: [records.Table.write_batch_size][furnace.encoded_bytes]u8 = undefined;
        var writes: [records.Table.write_batch_size]records.Write = undefined;
        var count: usize = 0;
        errdefer self.deps.storage.fail();
        for (0..self.active.len) |index| {
            const entry = self.active.at(index).*;
            if (entry.gone) continue;
            keys[count] = entry.key.encode();
            const value: []const u8 = switch (entry.state) {
                .furnace => |state| encoded: {
                    state.encode(&values[count]);
                    break :encoded values[count][0..furnace.encoded_bytes];
                },
                .campfire => |state| state.encode(&values[count]),
            };
            writes[count] = .{ .key = &keys[count], .value = value };
            count += 1;
            if (count == writes.len) {
                try self.table.putBatch(writes[0..count]);
                count = 0;
            }
        }
        if (count != 0) try self.table.putBatch(writes[0..count]);
    }
};

fn writeOpen(packet: wire.play.toClient.packet_open_screen.Writer, window: i32, kind: i32, title: []const u8) ![]u8 {
    var bytes: [96]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try writer.writeAll(&.{ 10, 8, 0, 9 });
    try writer.writeAll("translate");
    try writer.writeInt(u16, @intCast(title.len), .big);
    try writer.writeAll(title);
    try writer.writeByte(0);
    return (try (try (try packet.containerId(window)).type(kind)).title(writer.buffered())).finish();
}

fn writeClose(packet: wire.play.toClient.packet_container_close.Writer, window: i32) ![]u8 {
    return (try packet.containerId(window)).finish();
}

fn writeProperty(packet: wire.play.toClient.packet_container_set_data.Writer, window: i32, property: i16, value: i16) ![]u8 {
    return (try (try (try packet.containerId(window)).id(property)).value(value)).finish();
}

pub const Persistence = struct {
    states: records.Table,
    rewards: records.Table,

    pub fn init(space: storage.Space, workspaces: *records.Workspaces) !Persistence {
        const root = try space.getRoot() orelse blk: {
            var allocated: [1]storage.PageId = undefined;
            try space.allocatePages(&allocated);
            var page: storage.Page = @splat(0);
            @memcpy(page[0..8], "LRCNTR03");
            try space.writePages(&.{.{ .id = allocated[0], .source = &page }});
            try space.setRoot(allocated[0]);
            break :blk allocated[0];
        };
        var header: [8]u8 = undefined;
        try space.readPages(&.{.{ .id = root, .destination = &header }});
        if (!std.mem.eql(u8, &header, "LRCNTR03")) return error.CorruptFurnace;
        return .{
            .states = .{ .space = space, .directory = root, .root_offset = 8, .resources = workspaces.resources },
            .rewards = .{ .space = space, .directory = root, .root_offset = 16, .resources = workspaces.resources },
        };
    }
};

/// Lit furnaces, as vanilla ticks block entities: after entities, in the order they were lit.
pub const FurnaceTicks = struct {
    pub const id = "minecraft:furnace_ticks";
    pub const Configuration = struct {};
    pub const Dependencies = struct { containers: *Containers };

    containers: *Containers,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*FurnaceTicks {
        const self = try allocator.create(FurnaceTicks);
        self.* = .{ .containers = deps.containers };
        return self;
    }

    pub fn tick(self: *FurnaceTicks) !void {
        try furnace.tick(self.containers);
    }
};
