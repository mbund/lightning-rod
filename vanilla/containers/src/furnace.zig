const std = @import("std");
const inventories = @import("inventories");
const item_data = @import("vanilla_items").item_data;
const containers = @import("containers.zig");
const campfires = @import("campfires.zig");
const Edit = @import("world_blocks").Edit;
const menu_click = @import("vanilla_inventory").menu_click;
const fuel = @import("vanilla_crafting").fuel;
const Furnaces = @import("vanilla_crafting").furnaces.Furnaces;

/// A lit furnace's record: format byte 3, its counters, its source item and its recipe.
pub const encoded_bytes = 61;
/// No source: the recipe is not one whose result follows its input.
pub const no_source: inventories.Item = .{ .definition = std.math.maxInt(inventories.ItemId) };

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
        std.debug.assert(bytes.len >= encoded_bytes and self.burn_left <= self.burn_total and self.cook <= self.duration);
        std.debug.assert(self.active);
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

const batch_size = 32;
/// Slots read for each block entity: a campfire's four, of which a furnace uses three.
const stride = campfires.slots;

/// Lit furnaces and campfires with food, in the order they began, as vanilla's block entity
/// tickers, each where blocks tick. Those begun as this runs wait for the next tick, as vanilla's
/// pending tickers do.
/// Each campfire's tag, those of one world together, in order.
fn setTags(self: *containers.Containers, keys: []const containers.Key, tags: []const [campfires.data_max]u8, lengths: []const usize) !void {
    var entries: [batch_size]@import("world_blocks").WorldBlocks.Data = undefined;
    var start: usize = 0;
    while (start < keys.len) {
        const world = keys[start].world;
        var count: usize = 0;
        while (start + count < keys.len and keys[start + count].world == world) : (count += 1) {
            const at = start + count;
            entries[count] = .{ .position = keys[at].position, .bytes = tags[at][0..lengths[at]] };
        }
        try self.deps.world_blocks.setData(world, entries[0..count]);
        start += count;
    }
}

pub fn tick(self: *containers.Containers) !void {
    const capacity = @min(batch_size, self.deps.inventories.cache.entries.len / stride);
    std.debug.assert(capacity > 0);
    const end = self.active.len;
    var next_index: usize = 0;
    while (next_index < end) {
        var keys: [batch_size]containers.Key = undefined;
        var count: usize = 0;
        while (count < capacity and next_index < end) : (next_index += 1) {
            const resident = self.active.at(next_index).*;
            if (resident.gone) continue;
            const key = resident.key;
            if (!self.deps.domains.ticksBlocks(.{ .world = key.world, .x = key.position.x >> 4, .z = key.position.z >> 4 })) continue;
            keys[count] = key;
            count += 1;
        }
        if (count == 0) continue;
        var block_states: [batch_size]u16 = undefined;
        for (keys[0..count], block_states[0..count]) |key, *state| state.* = (try self.deps.world_blocks.read(1, key.world, .{key.position}))[0];
        var slots: [batch_size * stride]inventories.Slot = undefined;
        var contents: [batch_size * stride]inventories.Contents = undefined;
        for (keys[0..count], 0..) |key, index| {
            const owner = key.owner();
            for (slots[index * stride ..][0..stride], 0..) |*slot, at| slot.* = .{ .owner = owner, .index = @intCast(at) };
        }
        try self.deps.inventories.getMany(slots[0 .. count * stride], contents[0 .. count * stride]);
        var edits: [batch_size * stride]inventories.Edit = undefined;
        var edited: usize = 0;
        var lit_worlds: [batch_size]u32 = undefined;
        var lit_edits: [batch_size]Edit = undefined;
        var lit_count: usize = 0;
        // Campfires whose food changed tell clients, as cookTick's sendBlockUpdated.
        var tag_keys: [batch_size]containers.Key = undefined;
        var tags: [batch_size][campfires.data_max]u8 = undefined;
        var tag_lengths: [batch_size]usize = undefined;
        var tag_count: usize = 0;
        errdefer self.deps.storage.fail();
        for (0..count) |index| {
            const key = keys[index];
            const block = block_states[index];
            const resident = self.active.at(self.active_index.get(key.place()).?.*);
            const old = contents[index * stride ..][0..stride];
            switch (resident.state) {
                .furnace => |*furnace| {
                    if (self.states.kind(block) != .furnace) {
                        try self.deactivate(key);
                        continue;
                    }
                    var state = furnace.*;
                    const next = try advance(self, key, &state, old[0..3].*);
                    for (slots[index * stride ..][0..3], old[0..3], next) |slot, previous, stack| {
                        if (std.meta.eql(previous.stack, stack)) continue;
                        edits[edited] = .{ .slot = slot, .revision = previous.revision, .stack = stack };
                        edited += 1;
                    }
                    const lit = state.burn_left > 0;
                    const block_info = self.states.furnaceInfo(block);
                    if (block_info.lit != lit) {
                        const updated = self.states.furnaces[@backingInt(block_info.facing)][@intFromBool(lit)];
                        lit_worlds[lit_count] = key.world;
                        lit_edits[lit_count] = .{ .position = key.position, .state = updated };
                        lit_count += 1;
                    }
                    state.active = lit or state.cook != 0;
                    if (state.active) furnace.* = state else try self.deactivate(key);
                },
                .campfire => |*campfire| {
                    if (self.campfire_layout.kindOf(block) == null) {
                        try self.deactivate(key);
                        continue;
                    }
                    const next = try campfires.advance(self, key, campfire, self.campfire_layout.propertiesOf(block).lit, old.*);
                    var food = false;
                    var changed = false;
                    for (slots[index * stride ..][0..stride], old, next) |slot, previous, stack| {
                        food = food or stack != null;
                        if (std.meta.eql(previous.stack, stack)) continue;
                        edits[edited] = .{ .slot = slot, .revision = previous.revision, .stack = stack };
                        edited += 1;
                        changed = true;
                    }
                    if (changed) {
                        tag_keys[tag_count] = key;
                        tag_lengths[tag_count] = (try campfires.updateTag(&tags[tag_count], self.deps.inventory.deps.items, next)).len;
                        tag_count += 1;
                    }
                    if (!food) try self.deactivate(key);
                },
            }
        }
        if (edited != 0) {
            const committed = try self.deps.inventories.editMany(edits[0..edited]);
            std.debug.assert(committed);
        }
        for (lit_worlds[0..lit_count], lit_edits[0..lit_count]) |world, edit| try self.deps.world_blocks.set(world, &.{edit}, .{});
        try setTags(self, tag_keys[0..tag_count], tags[0..tag_count], tag_lengths[0..tag_count]);
    }
    self.compactFurnaces();
}

fn advance(self: *containers.Containers, key: containers.Key, state: *State, contents: [3]inventories.Contents) ![3]?inventories.Stack {
    var next: [3]?inventories.Stack = undefined;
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
        std.debug.assert(output.count > 0 and output.count <= maximum);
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
            std.debug.assert(materialized == output.item);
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

test "furnace persistence preserves every counter and rejects invalid state" {
    const original: State = .{ .burn_left = 123, .burn_total = 1600, .cook = 87, .duration = 200, .input = 45, .active = true };
    var bytes: [encoded_bytes]u8 = undefined;
    original.encode(&bytes);
    try std.testing.expectEqualDeep(original, try State.decode(&bytes));
    bytes[0] = 0xff;
    try std.testing.expectError(error.CorruptFurnace, State.decode(&bytes));
}

/// AbstractFurnaceMenu: the result only taken, the fuel slot holding what burns, as much of it as
/// its fuel allows, and what is shift-clicked in going where it cooks or burns.
pub const Menu = struct {
    furnaces: *const Furnaces,

    pub fn rules(self: *const Menu) menu_click.Rules {
        return .{ .output = 2, .context = self, .limit = limit, .quick_move = quickMove };
    }

    fn fuelProperties(self: *const Menu, menu: menu_click.Menu, stack: inventories.Stack) !fuel.Properties {
        std.debug.assert(menu.location == .block);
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
