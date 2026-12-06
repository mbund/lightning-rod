const std = @import("std");
const lightning_rod = @import("lightning_rod");
const inventories = @import("inventories");
const wire = @import("wire_1_21_5");
const packets = @import("minecraft_packets");
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const Items = @import("items.zig").Items;
const Enchantments = @import("enchantments.zig").Enchantments;
const EnchantmentRegistry = @import("enchantment_registry.zig").EnchantmentRegistry;
const ClientRegistries = @import("vanilla_content").client_registries.ClientRegistries;
const Registries = @import("vanilla_content").content_registries.Registries;
const custom_data = @import("vanilla_content").custom_data;
const effects = @import("enchantment_effects.zig");
const game_data = @import("game_data");
const assert = std.debug.assert;

pub const EquipmentAttributes = struct {
    pub const id = "minecraft:equipment_attributes";
    pub const Base = struct { name: []const u8, value: f64 };
    pub const Configuration = struct { bases: []const Base = &.{} };
    pub const Dependencies = struct { players: *Players, player_states: *PlayerStates, items: *Items, enchantments: *EnchantmentRegistry, client: *ClientRegistries };
    const Range = struct { base: f64, client_base: f64, minimum: f64, maximum: f64 };
    const State = struct {
        owner: ?u128 = null,
        generation: u32 = 0,
        life: u32 = 0,
        selected: u4 = 0,
        slots: [6]u16 = undefined,
        invalid: u64 = 63,
        pending: bool = false,
    };
    const Key = struct { attribute: u32, slot: u3, id: []const u8 };
    const Sum = struct { add: f64 = 0, base: f64 = 0, total: f64 = 1 };
    const Modifier = struct { amount: f64, operation: effects.Operation };
    const ItemModifier = struct { attribute: u32, slots: effects.Slots, id: []const u8, modifier: Modifier };
    /// A modifier where it applies, which a later one of the same key replaces.
    const Applied = struct { key: Key, modifier: Modifier };
    const Property = struct { id: u32, value: f64 };
    deps: Dependencies,
    allocator: std.mem.Allocator,
    registry: *const Registries.Registry,
    ranges: []Range,
    states: []State,
    desired: []f64,
    sent: []f64,
    sums: []Sum,
    properties: []Property,
    /// Every item's default modifiers with their attributes resolved, flat by item: those of item
    /// `k` are `item_modifiers[item_offsets[k]..item_offsets[k + 1]]`.
    item_modifiers: []ItemModifier,
    item_offsets: []u32,
    /// The most default modifiers one item has.
    item_modifiers_max: usize,
    /// The modifiers of one player's equipment while they are summed: a few dozen at most.
    /// Each player's status effects as their modifiers need them: the amplifier plus one, by
    /// effect, zero for none. Kept apart from `states`, as their owner keeps them.
    effect_levels: []u16,
    /// How many modifiers all effects have together.
    effect_modifier_count: usize,
    modifiers: []Applied = &.{},
    modifier_count: usize = 0,
    actors: lightning_rod.system.IndexSet,
    observer: *inventories.Inventories.Observer,

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*EquipmentAttributes {
        const registry = deps.client.client.get("minecraft:attribute") orelse return error.MissingAttributeRegistry;
        if (deps.items.deps.inventories.config.cache_items < 6) return error.ItemCacheTooSmall;
        const self = try allocator.create(EquipmentAttributes);
        self.* = .{
            .deps = deps,
            .allocator = allocator,
            .registry = registry,
            .ranges = try allocator.alloc(Range, registry.entries.len),
            .states = try allocator.alloc(State, deps.players.records.len),
            .desired = try allocator.alloc(f64, try std.math.mul(usize, registry.entries.len, deps.players.records.len)),
            .sent = try allocator.alloc(f64, try std.math.mul(usize, registry.entries.len, deps.players.records.len)),
            .sums = try allocator.alloc(Sum, registry.entries.len),
            .properties = try allocator.alloc(Property, registry.entries.len),
            .actors = try .init(allocator, deps.players.records.len),
            .observer = try deps.items.deps.inventories.observe(allocator, deps.players.records.len),
            .item_modifiers = undefined,
            .item_offsets = try allocator.alloc(u32, game_data.physics.item_count + 1),
            .item_modifiers_max = 0,
            .effect_levels = try allocator.alloc(u16, try std.math.mul(usize, game_data.physics.effect_count, deps.players.records.len)),
            .effect_modifier_count = effect_modifier_count: {
                var total: usize = 0;
                for (0..game_data.physics.effect_count) |effect| total += game_data.physics.effect(@intCast(effect)).modifierCount();
                break :effect_modifier_count total;
            },
        };
        var item_modifier_count: usize = 0;
        for (0..game_data.physics.item_count) |kind| {
            const count = game_data.physics.itemModifierCount(@intCast(kind));
            item_modifier_count += count;
            self.item_modifiers_max = @max(self.item_modifiers_max, count);
        }
        self.item_modifiers = try allocator.alloc(ItemModifier, item_modifier_count);
        @memset(self.states, .{});
        @memset(self.effect_levels, 0);
        @memset(self.sent, std.math.nan(f64));
        for (registry.entries, self.ranges) |entry, *range| {
            const data = try custom_data.Compound.init(entry.nbt);
            const initial = try data.getDouble("player_base") orelse return error.MissingAttributeDefault;
            range.* = .{ .base = initial, .client_base = initial, .minimum = try data.getDouble("minimum") orelse return error.MissingAttributeDefault, .maximum = try data.getDouble("maximum") orelse return error.MissingAttributeDefault };
            if (!std.math.isFinite(range.base) or !std.math.isFinite(range.minimum) or !std.math.isFinite(range.maximum) or range.minimum > range.base or range.base > range.maximum) return error.InvalidAttributeDefault;
        }
        for (configuration.bases) |base| {
            const index = registry.id(base.name) orelse return error.UnknownAttribute;
            if (!std.math.isFinite(base.value) or base.value < self.ranges[index].minimum or base.value > self.ranges[index].maximum) return error.InvalidAttributeBase;
            self.ranges[index].base = base.value;
        }
        try self.refresh();
        try deps.enchantments.registry.onChange(self, refresh);
        try deps.client.registry.onChange(self, refresh);
        return self;
    }

    fn refresh(self: *EquipmentAttributes) !void {
        self.registry = self.deps.client.client.get("minecraft:attribute").?;
        std.debug.assert(self.registry.entries.len == self.ranges.len);
        self.modifier_count = 0;
        // Six equipped slots, each with its item's own modifiers and its enchantments', and every
        // effect's.
        const capacity = try std.math.add(usize, try std.math.mul(usize, 6, try std.math.add(usize, self.item_modifiers_max, self.deps.enchantments.effects.attribute_count)), self.effect_modifier_count);
        if (capacity > self.modifiers.len) {
            self.allocator.free(self.modifiers);
            self.modifiers = try self.allocator.alloc(Applied, capacity);
        }
        for (self.deps.enchantments.effects.values) |definition| for (definition.attributes) |attribute| {
            if (self.registry.id(attribute.attribute) == null) return error.UnknownAttribute;
        };
        for (0..game_data.physics.effect_count) |effect| {
            const definition = game_data.physics.effect(@intCast(effect));
            for (0..definition.modifierCount()) |index| if (self.registry.id(definition.modifier(index).attribute) == null) return error.UnknownAttribute;
        }
        try self.resolveItemModifiers();
        for (self.states) |*state| state.invalid = 63;
    }

    /// Resolves every item's default modifiers to this registry's attributes, once for each
    /// version of the registry rather than once for each equipment change.
    fn resolveItemModifiers(self: *EquipmentAttributes) !void {
        var at: u32 = 0;
        for (0..game_data.physics.item_count) |kind| {
            self.item_offsets[kind] = at;
            for (0..game_data.physics.itemModifierCount(@intCast(kind))) |index| {
                const modifier = game_data.physics.itemModifier(@intCast(kind), @intCast(index));
                self.item_modifiers[at] = .{
                    .attribute = self.registry.id(modifier.attribute) orelse return error.UnknownAttribute,
                    .slots = slotsOf(modifier.slot),
                    .id = modifier.id,
                    .modifier = .{ .amount = modifier.amount, .operation = switch (modifier.operation) {
                        .add_value => .add_value,
                        .add_multiplied_base => .add_multiplied_base,
                        .add_multiplied_total => .add_multiplied_total,
                    } },
                };
                at += 1;
            }
        }
        self.item_offsets[game_data.physics.item_count] = at;
        assert(at == self.item_modifiers.len);
    }

    /// The equipped slots a slot group names, in the order equipment is gathered: main hand, off
    /// hand, head, chest, legs, feet. A player has no body or saddle slot.
    fn slotsOf(group: game_data.physics_data.SlotGroup) effects.Slots {
        return switch (group) {
            .any => .{ .mainhand = true, .offhand = true, .head = true, .chest = true, .legs = true, .feet = true },
            .mainhand => .{ .mainhand = true },
            .offhand => .{ .offhand = true },
            .hand => .{ .mainhand = true, .offhand = true },
            .head => .{ .head = true },
            .chest => .{ .chest = true },
            .legs => .{ .legs = true },
            .feet => .{ .feet = true },
            .armor => .{ .head = true, .chest = true, .legs = true, .feet = true },
            .body, .saddle => .{},
        };
    }

    /// The player slot a uuid has state in, if any: asked only as a player's state is begun.
    fn ownerIndex(self: *const EquipmentAttributes, uuid: u128) ?usize {
        for (self.states, 0..) |state, index| if (state.owner == uuid) return index;
        return null;
    }

    /// One more modifier: a later one of the same attribute, slot and id replaces the earlier.
    fn apply(self: *EquipmentAttributes, key: Key, modifier: Modifier) void {
        for (self.modifiers[0..self.modifier_count]) |*held| {
            if (held.key.attribute == key.attribute and held.key.slot == key.slot and std.mem.eql(u8, held.key.id, key.id)) {
                held.modifier = modifier;
                return;
            }
        }
        self.modifiers[self.modifier_count] = .{ .key = key, .modifier = modifier };
        self.modifier_count += 1;
    }

    fn ensure(self: *EquipmentAttributes, index: usize) !void {
        const player = &self.deps.players.records[index];
        const handle = player.handle orelse return error.PlayerNotConnected;
        const state = &self.states[index];
        const desired = self.desired[index * self.ranges.len ..][0..self.ranges.len];
        const sent = self.sent[index * self.ranges.len ..][0..self.ranges.len];
        const selected = self.deps.player_states.of(player).selected_slot;
        if (state.owner != player.uuid or state.generation != handle.generation or state.life != player.life) {
            if (state.owner != null) self.retire(index);
            if (self.ownerIndex(player.uuid)) |previous| {
                std.debug.assert(previous != index);
                self.retire(previous);
            }
            state.* = .{ .owner = player.uuid, .generation = handle.generation, .life = player.life, .selected = selected, .slots = .{ 36 + @as(u16, selected), 45, 5, 6, 7, 8 } };
            self.observer.watch(player.uuid, &state.slots, .{ .dirty = &state.invalid });
            self.actors.insert(index);
            @memset(sent, std.math.nan(f64));
        }
        if (state.selected != selected) {
            state.slots[0] = 36 + @as(u16, selected);
            state.selected = selected;
            state.invalid |= 1;
        }
        if (state.invalid == 0) return;
        var slots: [6]inventories.Slot = undefined;
        for (state.slots, &slots) |at, *slot| slot.* = .{ .owner = player.uuid, .index = at };
        var contents: [6]inventories.Contents = undefined;
        try self.deps.items.deps.inventories.getMany(&slots, &contents);
        var stacks: [6]inventories.Stack = undefined;
        var equipped: [6]u3 = undefined;
        var count: usize = 0;
        for (contents, 0..) |entry, at| if (entry.stack) |stack| {
            stacks[count] = stack;
            equipped[count] = @intCast(at);
            count += 1;
        };
        var pinned: [6]Items.Prepared = undefined;
        try self.deps.items.acquireMany(stacks[0..count], pinned[0..count]);
        defer for (pinned[0..count]) |item| item.release();
        self.modifier_count = 0;
        for (pinned[0..count], equipped[0..count]) |item, slot| {
            // The item's own modifiers for the slot it is in, as ItemStack.forEachModifier gives them.
            assert(item.view.kind < game_data.physics.item_count);
            for (self.item_modifiers[self.item_offsets[item.view.kind]..self.item_offsets[item.view.kind + 1]]) |own| {
                if (!own.slots.contains(slot)) continue;
                self.apply(.{ .attribute = own.attribute, .slot = slot, .id = own.id }, own.modifier);
            }
            var entries = try Enchantments.Iterator.init(item.view.value(.enchantments) orelse continue);
            while (try entries.next()) |entry| {
                const enchantment_index = self.deps.enchantments.effects.registry.id(entry.name) orelse continue;
                const definition = self.deps.enchantments.effects.values[enchantment_index];
                if (entry.level == 0 or !definition.slots.contains(slot)) continue;
                for (definition.attributes) |modifier| {
                    const attribute = self.registry.id(modifier.attribute).?;
                    const amount = modifier.amount.evaluate(entry.level);
                    if (!std.math.isFinite(amount)) return error.InvalidEnchantmentEffect;
                    self.apply(.{ .attribute = attribute, .slot = slot, .id = modifier.id }, .{ .amount = amount, .operation = modifier.operation });
                }
            }
        }
        // MobEffect.addAttributeModifiers of each effect the player has, amplifier plus one times
        // its modifiers.
        for (self.effect_levels[index * game_data.physics.effect_count ..][0..game_data.physics.effect_count], 0..) |level, effect| {
            if (level == 0) continue;
            const definition = game_data.physics.effect(@intCast(effect));
            for (0..definition.modifierCount()) |at| {
                const modifier = definition.modifier(at);
                self.apply(.{ .attribute = self.registry.id(modifier.attribute).?, .slot = effect_slot, .id = modifier.id }, .{ .amount = modifier.amount * @as(f64, @floatFromInt(level)), .operation = switch (modifier.operation) {
                    .add_value => .add_value,
                    .add_multiplied_base => .add_multiplied_base,
                    .add_multiplied_total => .add_multiplied_total,
                } });
            }
        }
        @memset(self.sums, .{});
        for (self.modifiers[0..self.modifier_count]) |entry| {
            const sum = &self.sums[entry.key.attribute];
            switch (entry.modifier.operation) {
                .add_value => sum.add += entry.modifier.amount,
                .add_multiplied_base => sum.base += entry.modifier.amount,
                .add_multiplied_total => sum.total *= 1 + entry.modifier.amount,
            }
        }
        for (self.ranges, self.sums, desired) |range, sum, *actual| {
            actual.* = std.math.clamp((range.base + sum.add) * (1 + sum.base) * sum.total, range.minimum, range.maximum);
            if (!std.math.isFinite(actual.*)) return error.InvalidAttributeValue;
        }
        state.invalid = 0;
        state.pending = true;
    }

    /// The slot effect modifiers are kept under, which no equipment takes.
    const effect_slot: u3 = 7;

    /// LivingEntity.onEffectAdded, onEffectUpdated and onEffectsRemoved for the attributes: the
    /// modifiers of an effect at an amplifier, or none.
    pub fn setEffect(self: *EquipmentAttributes, player_index: usize, effect: u8, amplifier: ?u8) void {
        assert(effect < game_data.physics.effect_count);
        const level = &self.effect_levels[player_index * game_data.physics.effect_count + effect];
        const next: u16 = if (amplifier) |given| @as(u16, given) + 1 else 0;
        if (level.* == next) return;
        level.* = next;
        if (game_data.physics.effect(effect).modifierCount() > 0) self.states[player_index].invalid |= 64;
    }

    /// A player's effects all gone from its attributes, as a new player has none.
    pub fn clearEffects(self: *EquipmentAttributes, player_index: usize) void {
        @memset(self.effect_levels[player_index * game_data.physics.effect_count ..][0..game_data.physics.effect_count], 0);
        self.states[player_index].invalid |= 64;
    }

    pub fn value(self: *EquipmentAttributes, player_index: usize, name: []const u8) !f64 {
        try self.ensure(player_index);
        const attribute = self.registry.id(name) orelse return error.UnknownAttribute;
        return self.desired[player_index * self.ranges.len + attribute];
    }

    pub fn tick(self: *EquipmentAttributes) !void {
        for (self.deps.players.activeSlots()) |index| {
            const player = self.deps.players.records[index];
            if (player.stage != .ready or !player.inWorld()) continue;
            try self.ensure(index);
            const state = &self.states[index];
            if (!state.pending) continue;
            const desired = self.desired[index * self.ranges.len ..][0..self.ranges.len];
            const sent = self.sent[index * self.ranges.len ..][0..self.ranges.len];
            var count: usize = 0;
            for (desired, sent, self.ranges, 0..) |current, previous, range, at| {
                if (current == previous or (std.math.isNan(previous) and current == range.client_base)) continue;
                self.properties[count] = .{ .id = @intCast(at), .value = current };
                count += 1;
            }
            if (count == 0) {
                state.pending = false;
                continue;
            }
            if (self.deps.players.sendPacket(write, player.protocol, player.handle.?, .{ @as(i32, @intCast(index + 1)), self.properties[0..count] })) {
                for (self.properties[0..count]) |property| sent[property.id] = property.value;
                state.pending = false;
            }
        }
        var at: usize = 0;
        while (at < self.actors.count) {
            const index = self.actors.indices[at];
            const player = self.deps.players.records[index];
            if (player.inWorld()) {
                at += 1;
                continue;
            }
            self.retire(index);
        }
    }

    fn retire(self: *EquipmentAttributes, index: usize) void {
        const state = &self.states[index];
        const owner = state.owner.?;
        std.debug.assert(self.actors.contains(index));
        self.observer.unwatch(owner);
        self.actors.remove(index);
        state.* = .{};
    }

    fn write(packet: wire.play.toClient.packet_entity_update_attributes.Writer, registry: packets.Registry, entity: i32, properties: []const Property) ![]u8 {
        var entries = try (try packet.entityId(entity)).properties(properties.len);
        for (properties) |property| {
            const entry = (try entries.next()).?;
            const modifiers = try (try (try entry.key(try registry.attributeId(@intCast(property.id)))).value(property.value)).modifiers(0);
            try entries.advance(try modifiers.finish());
        }
        return (try entries.finish()).finish();
    }
};
