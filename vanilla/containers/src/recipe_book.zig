const Progress = @import("vanilla_crafting").recipe_book_progress.Progress;
const protocols = @import("minecraft_packets").protocols;
const std = @import("std");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const lightning_rod = @import("lightning_rod");
const storage = @import("storage");
const records = @import("records");
const inventories = @import("inventories");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const game_data = @import("game_data");
/// Sections of crafting tables a tick reads at once.
const chunks = @import("chunks");
const wire = @import("wire_1_21_5");
const RecipeBookRegistry = @import("vanilla_crafting").recipe_book_registry.RecipeBookRegistry;
const Players = @import("players").players.Players;
const Items = @import("vanilla_items").items.Items;
const Input = @import("players").input.Input;
const InventoryMenus = @import("inventory_menus.zig").InventoryMenus;
const book_packets = @import("vanilla_crafting").recipe_book_packets;
const unlocks = @import("vanilla_crafting").recipe_unlocks;
const assert = std.debug.assert;

pub const RecipeBook = struct {
    pub const SavedProgress = Progress;
    pub const Registry = RecipeBookRegistry;
    pub const id = "minecraft:recipe_book";
    pub const Configuration = struct { packet_bytes: usize = 64 * 1024, state_bytes: usize = 256 * 1024 };
    pub const Dependencies = struct {
        definitions: *Registry,
        players: *Players,
        inventory: *InventoryMenus,
        inventories: *inventories.Inventories,
        items: *Items,
        world_blocks: *WorldBlocks,
        input: *Input,
        packets: *packets.Packets,
        storage: storage.Space,
        record_workspaces: *records.Workspaces,
    };
    pub const Kind = enum(u2) { crafting, furnace, blast_furnace, smoker };
    pub const Setting = struct { open: bool = false, craftable: bool = false };
    const State = struct {
        uuid: u128 = 0,
        loaded: bool = false,
        watching: bool = false,
        generation: u32 = 0,
        dirty: bool = false,
        progress_dirty: bool = true,
        network_dirty: bool = true,
        settings_dirty: bool = true,
        inventory_dirty: u64 = 0,
        settings: u8 = 0,
        phase: u8 = 0,
        block_pending: bool = false,
        /// The block it stood in as last looked at, for which nothing is new while it is the same.
        block: ?u16 = null,
    };
    const held_slots: [41]u16 = block: {
        var values: [41]u16 = undefined;
        for (&values, 0..) |*value, index| value.* = @intCast(index + 5);
        break :block values;
    };
    const learned: u8 = Progress.learned;
    const highlighted: u8 = Progress.highlighted;
    const sent: u8 = 4;
    const notification: u8 = 8;
    allocator: std.mem.Allocator,
    content_memory: std.heap.ArenaAllocator,
    deps: Dependencies,
    config: Configuration,
    states: []State,
    flags: []u8,
    progress: []bool,
    awarded: []bool,
    candidate: []bool,
    active: lightning_rod.system.IndexSet,
    observer: *inventories.Inventories.Observer,
    table: records.Table,
    /// Each player's row, here as it joins.
    saved: records.Arriving,
    state_bytes: []u8,
    displays: []const book_packets.Display,
    available: [protocols.implementations.len][]bool,
    availability_ready: bool = false,
    names: lightning_rod.system.Lookup([]const u8) = .{},
    identities: [][32]u8,
    identity_index: lightning_rod.system.Lookup([32]u8) = .{},
    criterion_index: lightning_rod.system.Lookup([32]u8) = .{},
    rule_index: lightning_rod.system.Lookup([32]u8) = .{},

    pub const allocate = init;

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*RecipeBook {
        if (config.packet_bytes < 64) return error.InvalidRecipeBookCapacity;
        const self = try allocator.create(RecipeBook);
        const players = deps.players.records.len;
        self.* = .{
            .allocator = allocator,
            .content_memory = .init(allocator),
            .deps = deps,
            .config = config,
            .states = try allocator.alloc(State, players),
            .flags = &.{},
            .progress = &.{},
            .awarded = &.{},
            .candidate = &.{},
            .active = try .init(allocator, players),
            .observer = try deps.inventories.observe(allocator, players),
            .table = records.Table.init(deps.storage, deps.record_workspaces.resources),
            .saved = try deps.record_workspaces.players.bring(.init(deps.storage, deps.record_workspaces.resources), .uuid_big, &.{null}),
            .state_bytes = try allocator.alloc(u8, config.state_bytes),
            .displays = &.{},
            .identities = &.{},
            .available = @splat(&.{}),
        };
        @memset(self.states, .{});
        try self.definitionsChanged();
        try deps.definitions.registry.onChange(self, definitionsChanged);
        try deps.definitions.registry.checkWith(self, validate);
        try deps.players.observePresence(RecipeBook, self, onPresence);
        try deps.input.on(.place_recipe, self, onPlace);
        try deps.input.on(.recipe_book_change_settings, self, onSettings);
        try deps.input.on(.recipe_book_seen_recipe, self, onDisplayed);
        return self;
    }

    fn definitionsChanged(self: *RecipeBook) !void {
        for (self.states) |state| assert(!state.loaded);
        var memory = std.heap.ArenaAllocator.init(self.allocator);
        errdefer memory.deinit();
        const allocator = memory.allocator();
        const recipes = self.deps.definitions.table.book;
        const rules = self.deps.definitions.unlocks;
        const maximum_state = try std.math.add(usize, 32 + try std.math.mul(usize, recipes.len, 33), try std.math.mul(usize, rules.criteria.len + rules.rules.len, 32));
        if (self.config.state_bytes < maximum_state) return error.InvalidRecipeBookCapacity;
        var next = self.*;
        next.availability_ready = false;
        next.flags = try allocator.alloc(u8, try std.math.mul(usize, self.states.len, recipes.len));
        next.progress = try allocator.alloc(bool, try std.math.mul(usize, self.states.len, rules.criteria.len));
        next.awarded = try allocator.alloc(bool, try std.math.mul(usize, self.states.len, rules.rules.len));
        next.candidate = try allocator.alloc(bool, rules.criteria.len);
        next.displays = try book_packets.prepare(allocator, &self.deps.definitions.table, self.deps.items);
        next.identities = try allocator.alloc([32]u8, recipes.len);
        @memset(next.flags, 0);
        @memset(next.progress, false);
        @memset(next.awarded, false);
        next.names = try .init(allocator, recipes.len);
        next.identity_index = try .init(allocator, recipes.len);
        next.criterion_index = try .init(allocator, rules.criteria.len);
        next.rule_index = try .init(allocator, rules.rules.len);
        for (recipes, next.identities, next.displays, 0..) |recipe, *identity, display, index| {
            if (display.base_bytes + 16 > self.config.packet_bytes) return error.RecipeDisplayTooLarge;
            next.names.put(recipe.name, @intCast(index));
            std.crypto.hash.Blake3.hash(recipe.name, identity, .{});
            next.identity_index.put(identity.*, @intCast(index));
        }
        for (rules.criteria, 0..) |criterion, index| next.criterion_index.put(criterion.identity, @intCast(index));
        for (rules.rules, 0..) |rule, index| next.rule_index.put(rule.identity, @intCast(index));
        try next.names.seal();
        try next.identity_index.seal();
        try next.criterion_index.seal();
        try next.rule_index.seal();
        for (&next.available) |*values| values.* = try allocator.alloc(bool, recipes.len);
        next.content_memory = memory;
        self.content_memory.deinit();
        self.* = next;
    }

    fn validate(self: *RecipeBook) !void {
        for (self.displays) |display| {
            const maximum = try display.maximumBytes(self.deps.items.components.extra_bytes);
            if (try std.math.add(usize, maximum, 16) > self.config.packet_bytes) return error.RecipeDisplayTooLarge;
        }
    }

    fn prepareAvailability(self: *RecipeBook) void {
        if (self.availability_ready) return;
        inline for (protocols.implementations, 0..) |Version, index| {
            for (self.deps.definitions.table.book, self.displays, self.available[index]) |recipe, display, *value| value.* = book_packets.available(display, recipe, Version.Registry.canonical_item_to_wire, self.deps.items, Version.protocol_number);
        }
        self.availability_ready = true;
    }

    fn availableFor(self: *const RecipeBook, protocol: i32) []const bool {
        assert(self.availability_ready);
        inline for (protocols.implementations, 0..) |Version, index| if (protocol == Version.protocol_number) return self.available[index];
        unreachable;
    }

    pub fn recipeId(self: *const RecipeBook, name: []const u8) ?u32 {
        return self.names.get(name);
    }
    pub fn knows(self: *RecipeBook, player: usize, recipe: u32) !bool {
        try self.bind(player);
        return self.known(player, recipe);
    }
    fn known(self: *const RecipeBook, player: usize, recipe: u32) bool {
        assert(player < self.states.len and recipe < self.deps.definitions.table.book.len);
        assert(self.states[player].loaded and self.states[player].uuid == self.deps.players.records[player].uuid);
        return self.flags[player * self.identities.len + recipe] & learned != 0;
    }
    pub fn grantMany(self: *RecipeBook, player: usize, recipes: []const u32) !void {
        try self.bind(player);
        for (recipes) |recipe| {
            assert(recipe < self.identities.len);
            self.grant(player, recipe, true);
        }
        self.propagate(player);
    }
    pub fn revokeMany(self: *RecipeBook, player: usize, recipes: []const u32) !void {
        try self.bind(player);
        const flags = self.row(player);
        for (recipes) |recipe| {
            assert(recipe < flags.len);
            if (flags[recipe] & learned == 0) continue;
            flags[recipe] &= sent;
            self.states[player].dirty = true;
            self.states[player].network_dirty = true;
        }
    }

    pub fn grantAll(self: *RecipeBook, player: usize) !void {
        try self.bind(player);
        for (0..self.identities.len) |recipe| self.grant(player, recipe, true);
        self.propagate(player);
    }

    pub fn revokeAll(self: *RecipeBook, player: usize) !void {
        try self.bind(player);
        for (self.row(player)) |*flags| {
            if (flags.* & learned == 0) continue;
            flags.* &= sent;
            self.states[player].dirty = true;
            self.states[player].network_dirty = true;
        }
    }

    pub fn setting(self: *RecipeBook, player: usize, kind: Kind) !Setting {
        try self.bind(player);
        const value = self.states[player].settings >> (@as(u3, @backingInt(kind)) * 2);
        return .{ .open = value & 1 != 0, .craftable = value & 2 != 0 };
    }

    pub fn configure(self: *RecipeBook, player: usize, kind: Kind, value: Setting) !void {
        try self.bind(player);
        const state = &self.states[player];
        const shift: u3 = @as(u3, @backingInt(kind)) * 2;
        const encoded: u8 = @intFromBool(value.open) | (@as(u8, @intFromBool(value.craftable)) << 1);
        const next = (state.settings & ~(@as(u8, 3) << shift)) | (encoded << shift);
        if (next == state.settings) return;
        state.settings = next;
        state.dirty = true;
        state.settings_dirty = true;
    }

    fn row(self: *const RecipeBook, player: usize) []u8 {
        return self.flags[player * self.identities.len ..][0..self.identities.len];
    }
    fn criteria(self: *const RecipeBook, player: usize) []bool {
        const length = self.deps.definitions.unlocks.criteria.len;
        return self.progress[player * length ..][0..length];
    }
    fn rewards(self: *const RecipeBook, player: usize) []bool {
        const length = self.deps.definitions.unlocks.rules.len;
        return self.awarded[player * length ..][0..length];
    }
    fn grant(self: *RecipeBook, player: usize, recipe: usize, notify: bool) void {
        const flags = self.row(player);
        if (flags[recipe] & learned != 0) return;
        flags[recipe] |= learned | if (notify) (highlighted | notification) else @as(u8, 0);
        self.states[player].dirty = true;
        self.states[player].progress_dirty = true;
        self.states[player].network_dirty = true;
    }

    fn onPresence(self: *RecipeBook, events: []const sessions.Event) !void {
        for (events) |event| if (event == .joined) try self.load(event.joined.handle.index, event.joined.uuid);
    }

    /// A joining player's book, from its row or as every player's begins.
    fn load(self: *RecipeBook, player: usize, uuid: u128) !void {
        const state = &self.states[player];
        // Whoever left the slot was saved as the tick it left in ended.
        assert(!state.loaded or !state.dirty);
        if (state.watching) self.observer.unwatch(state.uuid);
        state.* = .{ .uuid = uuid, .loaded = true };
        @memset(self.row(player), 0);
        @memset(self.criteria(player), false);
        @memset(self.rewards(player), false);
        if (self.saved.row(uuid, 0)) |bytes| {
            var reader = std.Io.Reader.fixed(bytes);
            if (!std.mem.eql(u8, try reader.take(8), "LRBOOK01")) return error.CorruptRecipeBook;
            state.settings = try reader.takeByte();
            const known_count = try reader.takeInt(u32, .big);
            if (known_count > reader.bufferedLen() / 33) return error.CorruptRecipeBook;
            for (0..known_count) |_| {
                const identity = (try reader.take(32))[0..32].*;
                const flags = try reader.takeByte();
                if (flags & ~@as(u8, 3) != 0 or flags & learned == 0) return error.CorruptRecipeBook;
                if (self.identity_index.get(identity)) |index| self.row(player)[index] = flags;
            }
            const progress_count = try reader.takeInt(u32, .big);
            if (progress_count > reader.bufferedLen() / 32) return error.CorruptRecipeBook;
            for (0..progress_count) |_| {
                const identity = (try reader.take(32))[0..32].*;
                if (self.criterion_index.get(identity)) |index| self.criteria(player)[index] = true;
            }
            const reward_count = try reader.takeInt(u32, .big);
            if (reward_count > reader.bufferedLen() / 32) return error.CorruptRecipeBook;
            for (0..reward_count) |_| {
                const identity = (try reader.take(32))[0..32].*;
                if (self.rule_index.get(identity)) |index| self.rewards(player)[index] = true;
            }
            if (reader.seek != reader.end) return error.CorruptRecipeBook;
        } else {
            state.dirty = true;
            for (self.deps.definitions.table.book, 0..) |recipe, index| if (recipe.initially_unlocked) self.grant(player, index, false);
        }
        const progress = self.criteria(player);
        state.block_pending = for (self.deps.definitions.unlocks.blocks) |criterion| {
            if (!progress[criterion]) break true;
        } else false;
    }

    fn bind(self: *RecipeBook, player: usize) !void {
        assert(player < self.states.len);
        const profile = &self.deps.players.records[player];
        const state = &self.states[player];
        assert(profile.handle != null and state.loaded and state.uuid == profile.uuid);
        if (!state.watching) {
            self.observer.watch(state.uuid, &held_slots, .{ .dirty = &state.inventory_dirty });
            state.watching = true;
        }
        if (profile.handle) |handle| if (state.generation != handle.generation or !self.active.contains(player)) {
            state.generation = handle.generation;
            state.phase = 0;
            state.network_dirty = true;
            for (self.row(player)) |*value| value.* &= learned | highlighted;
            self.active.insert(player);
        };
    }

    fn save(self: *RecipeBook, player: usize) !void {
        const state = &self.states[player];
        assert(state.loaded);
        var writer = std.Io.Writer.fixed(self.state_bytes);
        const progress: Progress = .{
            .settings = state.settings,
            .flags = self.row(player),
            .identities = self.identities,
            .criteria = self.criteria(player),
            .criterion_definitions = self.deps.definitions.unlocks.criteria,
            .awards = self.rewards(player),
            .rule_definitions = self.deps.definitions.unlocks.rules,
        };
        try progress.write(&writer);
        var key: [16]u8 = undefined;
        std.mem.writeInt(u128, &key, state.uuid, .big);
        try self.table.put(&key, writer.buffered());
        state.dirty = false;
    }

    pub fn checkpoint(self: *RecipeBook, _: storage.Space) !void {
        for (self.states, 0..) |state, index| if (state.loaded and state.dirty) try self.save(index);
    }

    fn validHandle(self: *const RecipeBook, handle: sessions.Handle) bool {
        assert(handle.index < self.states.len);
        const current = self.deps.players.records[handle.index].handle orelse return false;
        return std.meta.eql(current, handle);
    }

    fn onSettings(self: *RecipeBook, handle: sessions.Handle, packet: wire.play.toServer.packet_recipe_book_change_settings.Reader) !void {
        if (!self.validHandle(handle)) return;
        const book, const a = try packet.bookType();
        const open, const b = try a.isOpen();
        const filter, const done = try b.isFiltering();
        try done.finish();
        if (book < 0 or book > 3) return error.InvalidPacket;
        try self.configure(handle.index, @fromBackingInt(@intCast(book)), .{ .open = open, .craftable = filter });
    }
    fn onDisplayed(self: *RecipeBook, handle: sessions.Handle, packet: wire.play.toServer.packet_recipe_book_seen_recipe.Reader) !void {
        if (!self.validHandle(handle)) return;
        const id_recipe, const done = try packet.recipe();
        try done.finish();
        if (id_recipe < 0 or id_recipe >= self.identities.len) return;
        try self.bind(handle.index);
        const flags = &self.row(handle.index)[@intCast(id_recipe)];
        if (flags.* & highlighted != 0) {
            flags.* &= ~(highlighted | notification);
            self.states[handle.index].dirty = true;
        }
    }
    fn onPlace(self: *RecipeBook, handle: sessions.Handle, packet: wire.play.toServer.packet_place_recipe.Reader) !void {
        if (!self.validHandle(handle)) return;
        const window, const a = try packet.containerId();
        const recipe, const b = try a.recipe();
        const all, const done = try b.useMaxItems();
        try done.finish();
        if (recipe < 0 or recipe >= self.identities.len) return;
        try self.bind(handle.index);
        self.prepareAvailability();
        if (!self.known(handle.index, @intCast(recipe)) or !self.availableFor(self.deps.players.records[handle.index].protocol)[@intCast(recipe)]) return;
        const result = try self.deps.inventory.placeRecipe(handle, @intCast(window), &self.deps.definitions.table, &self.deps.definitions.table.book[@intCast(recipe)], all);
        if (result == .missing) {
            const context: book_packets.Context = .{ .table = &self.deps.definitions.table, .displays = self.displays, .items = self.deps.items, .recipient = self.states[handle.index].uuid };
            try self.deps.packets.sendPacketRetrying(book_packets.ghost, self.deps.players.records[handle.index].protocol, handle, .{ context, @as(i32, @intCast(window)), @as(usize, @intCast(recipe)) }, (try self.displays[@intCast(recipe)].maximumBytes(self.deps.items.components.extra_bytes)) + 16);
        }
    }

    pub fn tick(self: *RecipeBook) !void {
        self.prepareAvailability();
        for (self.deps.players.activeSlots()) |index| {
            const player = self.deps.players.records[index];
            if (player.handle == null or player.stage != .ready) continue;
            try self.bind(index);
        }
        var offset: usize = 0;
        while (offset < self.active.values().len) {
            const index = self.active.values()[offset];
            const player = self.deps.players.records[index];
            const state = &self.states[index];
            if (player.handle == null or player.uuid != state.uuid) {
                if (state.watching) {
                    self.observer.unwatch(state.uuid);
                    state.watching = false;
                }
                self.active.remove(index);
                continue;
            }
            offset += 1;
            if (player.stage != .ready) continue;
            const rules = &self.deps.definitions.unlocks;
            const progress = self.criteria(index);
            for (rules.ticks) |criterion| if (!progress[criterion]) {
                progress[criterion] = true;
                state.dirty = true;
                state.progress_dirty = true;
            };
            if (state.inventory_dirty != 0) try self.inventoryChanged(index);
        }
        self.updateBlocks();
        for (self.active.values()) |index| {
            if (self.deps.players.records[index].stage != .ready) continue;
            self.propagate(index);
            self.send(index) catch |err| switch (err) {
                error.Closed => {},
                else => return err,
            };
        }
    }

    /// EnterBlockTrigger: what each player stands in, looked at where blocks are in memory.
    fn updateBlocks(self: *RecipeBook) void {
        for (self.active.values()) |index| {
            const player = &self.deps.players.records[index];
            const state = &self.states[index];
            if (player.stage != .ready or !player.loaded or !state.block_pending) continue;
            const position: chunks.Position = .{ .x = @intFromFloat(@floor(player.position.x)), .y = @intFromFloat(@floor(player.position.y)), .z = @intFromFloat(@floor(player.position.z)) };
            const found = self.deps.world_blocks.get(player.world, position) orelse continue;
            if (state.block == found) continue;
            state.block = found;
            const block = game_data.registry.block_state_to_block[found];
            state.block_pending = false;
            const progress = self.criteria(index);
            for (self.deps.definitions.unlocks.blocks) |criterion| {
                if (!progress[criterion] and self.deps.definitions.unlocks.criteria[criterion].trigger.block == block) {
                    progress[criterion] = true;
                    state.dirty = true;
                    state.progress_dirty = true;
                }
                state.block_pending = state.block_pending or !progress[criterion];
            }
        }
    }

    fn inventoryChanged(self: *RecipeBook, player: usize) !void {
        const rules = &self.deps.definitions.unlocks;
        var slots: [41]inventories.Slot = undefined;
        var contents: [41]inventories.Contents = undefined;
        for (&slots, held_slots) |*slot, index| slot.* = .{ .owner = self.states[player].uuid, .index = index };
        try self.deps.inventories.getMany(&slots, &contents);
        var stacks: [41]inventories.Stack = undefined;
        var kinds: [41]u32 = undefined;
        var changed: [41]bool = undefined;
        var count: usize = 0;
        for (contents, 0..) |value, index| if (value.stack) |stack| {
            stacks[count] = stack;
            changed[count] = self.states[player].inventory_dirty & (@as(u64, 1) << @intCast(index)) != 0;
            count += 1;
        };
        var full: usize = 0;
        var offset: usize = 0;
        while (offset < count) {
            const end = offset + @min(count - offset, @min(self.deps.items.views.len, self.deps.inventories.items.entries.len));
            var prepared: [41]Items.Prepared = undefined;
            const batch = prepared[0 .. end - offset];
            try self.deps.items.acquireMany(stacks[offset..end], batch);
            defer for (batch) |item| item.release();
            for (batch, stacks[offset..end], kinds[offset..end]) |item, stack, *kind| {
                kind.* = item.view.kind;
                full += @intFromBool(stack.count >= try self.deps.items.maximum(item.view));
            }
            offset = end;
        }
        @memset(self.candidate, false);
        for (rules.inventory) |criterion| self.candidate[criterion] = true;
        for (kinds[0..count]) |kind| for (rules.by_item[kind]) |criterion| {
            self.candidate[criterion] = true;
        };
        for (self.candidate, self.criteria(player), rules.criteria) |candidate, *progress, criterion| {
            if (!candidate or progress.* or criterion.trigger != .inventory) continue;
            const condition = criterion.trigger.inventory;
            if (!condition.occupied.contains(count) or !condition.empty.contains(41 - count) or !condition.full.contains(full)) continue;
            var matches = true;
            for (condition.items) |predicate| {
                const found = for (stacks[0..count], kinds[0..count], changed[0..count]) |stack, kind, updated| {
                    if (condition.items.len == 1 and !updated) continue;
                    if (!predicate.count.contains(stack.count)) continue;
                    if (predicate.kinds) |values| if (std.mem.indexOfScalar(u32, values, kind) == null) continue;
                    if (predicate.components.len != 0) {
                        const item = try self.deps.items.acquire(stack);
                        defer item.release();
                        var valid = true;
                        for (predicate.components) |component| {
                            const value = item.view.get(component.key) orelse {
                                valid = false;
                                break;
                            };
                            if ((value.value == null) != (component.value == null)) {
                                valid = false;
                                break;
                            }
                            if (value.value) |bytes| if (!std.mem.eql(u8, bytes, component.value.?)) {
                                valid = false;
                                break;
                            };
                        }
                        if (!valid) continue;
                    }
                    break true;
                } else false;
                if (!found) {
                    matches = false;
                    break;
                }
            }
            if (matches) {
                progress.* = true;
                self.states[player].dirty = true;
                self.states[player].progress_dirty = true;
            }
        }
        self.states[player].inventory_dirty = 0;
    }

    fn propagate(self: *RecipeBook, player: usize) void {
        if (!self.states[player].progress_dirty) return;
        const rules = &self.deps.definitions.unlocks;
        const progress = self.criteria(player);
        const awarded = self.rewards(player);
        var changed = true;
        var passes: usize = 0;
        while (changed) {
            assert(passes <= rules.rules.len + 1);
            passes += 1;
            changed = false;
            for (rules.known) |criterion| if (!progress[criterion] and self.known(player, rules.criteria[criterion].trigger.recipe)) {
                progress[criterion] = true;
                self.states[player].dirty = true;
                changed = true;
            };
            for (rules.rules, awarded) |rule, *done| {
                if (done.*) continue;
                const satisfied = for (rule.requirements) |group| {
                    const any = for (group) |criterion| {
                        if (progress[criterion]) break true;
                    } else false;
                    if (!any) break false;
                } else true;
                if (!satisfied) continue;
                done.* = true;
                self.states[player].dirty = true;
                changed = true;
                for (rule.recipes) |recipe| self.grant(player, recipe, true);
            }
        }
        self.states[player].progress_dirty = false;
    }

    fn send(self: *RecipeBook, player: usize) !void {
        const profile = self.deps.players.records[player];
        const handle = profile.handle.?;
        const state = &self.states[player];
        if (state.phase == 3 and !state.network_dirty and !state.settings_dirty) return;
        const context: book_packets.Context = .{ .table = &self.deps.definitions.table, .displays = self.displays, .items = self.deps.items, .recipient = profile.uuid };
        if (state.phase == 0) {
            try self.deps.packets.sendPacket(book_packets.properties, profile.protocol, handle, .{&self.deps.definitions.table}, self.config.packet_bytes);
            state.phase = 1;
        }
        if (state.phase == 1) {
            try self.deps.packets.sendPacket(book_packets.settings, profile.protocol, handle, .{state.settings}, 16);
            state.phase = 2;
            state.settings_dirty = false;
        }
        if (state.phase == 3 and state.settings_dirty) {
            try self.deps.packets.sendPacket(book_packets.settings, profile.protocol, handle, .{state.settings}, 16);
            state.settings_dirty = false;
        }
        if (state.phase == 2) {
            try self.deps.packets.sendPacket(book_packets.add, profile.protocol, handle, .{ context, &[_]u32{}, &[_]u8{}, true }, 16);
            state.phase = 3;
        }
        var ids: [32]u32 = undefined;
        var entry_flags: [32]u8 = undefined;
        var count: usize = 0;
        var maximum_bytes: usize = 16;
        const flags = self.row(player);
        const available = self.availableFor(profile.protocol);
        for (flags, 0..) |value, index| {
            if (value & (learned | sent) != learned or !available[index]) continue;
            const size = try self.displays[index].maximumBytes(self.deps.items.components.extra_bytes);
            if (count == ids.len or size > self.config.packet_bytes - maximum_bytes) {
                try self.deps.packets.sendPacket(book_packets.add, profile.protocol, handle, .{ context, ids[0..count], entry_flags[0..count], false }, maximum_bytes);
                for (ids[0..count]) |id_recipe| flags[id_recipe] = (flags[id_recipe] | sent) & ~notification;
                count = 0;
                maximum_bytes = 16;
            }
            ids[count] = @intCast(index);
            entry_flags[count] = (value & highlighted) | @as(u8, @intFromBool(value & notification != 0));
            count += 1;
            maximum_bytes += size;
        }
        if (count != 0) {
            try self.deps.packets.sendPacket(book_packets.add, profile.protocol, handle, .{ context, ids[0..count], entry_flags[0..count], false }, maximum_bytes);
            for (ids[0..count]) |id_recipe| flags[id_recipe] = (flags[id_recipe] | sent) & ~notification;
        }
        count = 0;
        for (flags, 0..) |value, index| {
            if (value & (learned | sent) != sent) continue;
            ids[count] = @intCast(index);
            count += 1;
            if (count == ids.len) {
                try self.deps.packets.sendPacket(book_packets.remove, profile.protocol, handle, .{ids[0..count]}, 8 + count * 5);
                for (ids[0..count]) |id_recipe| flags[id_recipe] &= ~sent;
                count = 0;
            }
        }
        if (count != 0) {
            try self.deps.packets.sendPacket(book_packets.remove, profile.protocol, handle, .{ids[0..count]}, 8 + count * 5);
            for (ids[0..count]) |id_recipe| flags[id_recipe] &= ~sent;
        }
        state.network_dirty = false;
    }
};
