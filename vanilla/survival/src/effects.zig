//! Status effects as vanilla's MobEffectInstance keeps them, for players and mobs alike: each
//! owner's effects a list of nodes in the entities' pool, one per effect in registry order, each
//! with the weaker but longer instances it hides until it runs out. The rules of merging, ticking
//! and the hidden chain are here, and what an effect does to its owner is the owner's.

const std = @import("std");
const game_data = @import("game_data");
const entities = @import("entities");

const assert = std.debug.assert;
const Records = entities.extras.Records;
const physics = game_data.physics;

pub const none = entities.extras.none;
/// MobEffectInstance.INFINITE_DURATION.
pub const infinite: i32 = -1;
pub const count = physics.effect_count;

/// Registry ids of the effects whose behavior the server runs.
pub const ids = struct {
    pub const speed = id("minecraft:speed");
    pub const slowness = id("minecraft:slowness");
    pub const haste = id("minecraft:haste");
    pub const mining_fatigue = id("minecraft:mining_fatigue");
    pub const instant_health = id("minecraft:instant_health");
    pub const instant_damage = id("minecraft:instant_damage");
    pub const regeneration = id("minecraft:regeneration");
    pub const resistance = id("minecraft:resistance");
    pub const fire_resistance = id("minecraft:fire_resistance");
    pub const invisibility = id("minecraft:invisibility");
    pub const hunger = id("minecraft:hunger");
    pub const poison = id("minecraft:poison");
    pub const wither = id("minecraft:wither");
    pub const absorption = id("minecraft:absorption");
    pub const saturation = id("minecraft:saturation");
    pub const glowing = id("minecraft:glowing");
    pub const levitation = id("minecraft:levitation");
    pub const slow_falling = id("minecraft:slow_falling");
    pub const conduit_power = id("minecraft:conduit_power");
    pub const jump_boost = id("minecraft:jump_boost");

    fn id(comptime name: []const u8) u8 {
        @setEvalBranchQuota(100_000);
        return physics.effectId(name) orelse @compileError("unknown effect " ++ name);
    }
};

/// A MobEffectInstance without its hidden chain.
pub const Instance = struct {
    effect: u8,
    amplifier: u8 = 0,
    duration: i32,
    ambient: bool = false,
    visible: bool = true,
    show_icon: bool = true,

    pub fn isInfinite(self: Instance) bool {
        return self.duration == infinite;
    }

    /// MobEffectInstance.isShorterDurationThan.
    fn shorterThan(self: Instance, other: Instance) bool {
        return !self.isInfinite() and (self.duration < other.duration or other.isInfinite());
    }

    fn remaining(self: Instance) bool {
        return self.isInfinite() or self.duration > 0;
    }

    /// MobEffectInstance.endsWithin.
    pub fn endsWithin(self: Instance, ticks: i32) bool {
        return !self.isInfinite() and self.duration <= ticks;
    }

    /// The flags byte the update packet carries: ambient, visible, icon, and blending for a new one.
    pub fn packetFlags(self: Instance, blend: bool) u8 {
        return @as(u8, @intFromBool(self.ambient)) | @as(u8, @intFromBool(self.visible)) << 1 | @as(u8, @intFromBool(self.show_icon)) << 2 | @as(u8, @intFromBool(blend)) << 3;
    }
};

/// MobEffect.shouldApplyEffectTickThisTick: `ticks` is the duration left, or the owner's age for
/// an infinite one.
pub fn shouldApply(effect: u8, ticks: i32, amplifier: u8) bool {
    const interval: i32 = switch (effect) {
        ids.regeneration => 50,
        ids.poison => 25,
        ids.wither => 40,
        ids.hunger, ids.absorption => return true,
        else => return physics.effect(effect).instantaneous and ticks >= 1,
    };
    const every = std.math.shr(i32, interval, amplifier);
    return every <= 0 or @mod(ticks, every) == 0;
}

const Node = struct {
    instance: Instance,
    /// The owner's next effect, by registry id.
    next: u32 = none,
    /// The instance this one hides.
    hidden: u32 = none,
};

/// How an effect changed for its owner, as LivingEntity tells of it.
pub const Change = enum {
    /// onEffectAdded: new to the owner.
    added,
    /// onEffectUpdated with attributes: a stronger, longer or downgraded instance.
    updated,
    /// onEffectUpdated without attributes: the client's duration put right every 30 seconds.
    resent,
    /// onEffectsRemoved.
    removed,
};

/// What runs effects on an owner: MobEffect.applyEffectTick, false to remove the effect, and
/// what hears an effect change.
pub const Owner = struct {
    context: *anyopaque,
    apply: *const fn (*anyopaque, owner: u32, effect: u8, amplifier: u8) anyerror!bool,
    changed: *const fn (*anyopaque, owner: u32, instance: Instance, change: Change) anyerror!void,

    pub fn init(
        comptime Context: type,
        context: *Context,
        comptime apply: fn (*Context, u32, u8, u8) anyerror!bool,
        comptime changed: fn (*Context, u32, Instance, Change) anyerror!void,
    ) Owner {
        const Adapter = struct {
            fn onApply(raw: *anyopaque, owner: u32, effect: u8, amplifier: u8) anyerror!bool {
                return apply(@ptrCast(@alignCast(raw)), owner, effect, amplifier);
            }
            fn onChanged(raw: *anyopaque, owner: u32, instance: Instance, change: Change) anyerror!void {
                return changed(@ptrCast(@alignCast(raw)), owner, instance, change);
            }
        };
        return .{ .context = context, .apply = Adapter.onApply, .changed = Adapter.onChanged };
    }
};

/// The most instances one owner can hold: every effect with a hidden chain of strictly falling
/// amplifiers under it, so at most one per amplifier.
pub const max_instances_per_owner = count * 256;
/// An instance as `encode` writes it.
pub const instance_bytes = 1 + 1 + 4 + 1;
/// The longest encoding of one owner's effects: a count, then per effect its chain's length and
/// instances.
pub const max_encoded_bytes = 1 + count + max_instances_per_owner * instance_bytes;

/// Every owner's effects. An owner keeps one link, its head, `none` while it has none.
pub const Store = struct {
    nodes: Records(Node),

    pub fn init(allocator: std.mem.Allocator, pool: *entities.Pool) !Store {
        return .{ .nodes = try .init(allocator, pool) };
    }

    pub fn find(self: *const Store, head: u32, effect: u8) ?*Instance {
        var at = head;
        while (at != none) {
            const node = self.nodes.at(at);
            if (node.instance.effect == effect) return &node.instance;
            if (node.instance.effect > effect) return null;
            at = node.next;
        }
        return null;
    }

    pub fn has(self: *const Store, head: u32, effect: u8) bool {
        return self.find(head, effect) != null;
    }

    /// The amplifier of an effect the owner has.
    pub fn amplifier(self: *const Store, head: u32, effect: u8) ?u8 {
        return if (self.find(head, effect)) |found| found.amplifier else null;
    }

    /// The owner's effects in order: `first`, then `next`.
    pub fn first(head: u32) u32 {
        return head;
    }

    pub fn next(self: *const Store, node: u32) u32 {
        return self.nodes.at(node).next;
    }

    pub fn instance(self: *const Store, node: u32) Instance {
        return self.nodes.at(node).instance;
    }

    /// LivingEntity.addEffect after canBeAffected: an effect the owner lacks is added, one it has
    /// merged by MobEffectInstance.update. Null when nothing changed.
    pub fn add(self: *Store, head: *u32, value: Instance) !?Change {
        var link = head;
        while (link.* != none and self.nodes.at(link.*).instance.effect < value.effect) link = &self.nodes.at(link.*).next;
        if (link.* != none and self.nodes.at(link.*).instance.effect == value.effect) {
            return if (try self.update(link.*, value)) .updated else null;
        }
        link.* = try self.nodes.add(.{ .instance = value, .next = link.* });
        return .added;
    }

    /// MobEffectInstance.update.
    fn update(self: *Store, index: u32, other: Instance) !bool {
        var changed = false;
        const current = self.nodes.at(index).instance;
        if (other.amplifier > current.amplifier) {
            if (other.shorterThan(current)) {
                const hidden = try self.nodes.add(.{ .instance = current, .hidden = self.nodes.at(index).hidden });
                self.nodes.at(index).hidden = hidden;
            }
            self.nodes.at(index).instance.amplifier = other.amplifier;
            self.nodes.at(index).instance.duration = other.duration;
            changed = true;
        } else if (current.shorterThan(other)) {
            if (other.amplifier == current.amplifier) {
                self.nodes.at(index).instance.duration = other.duration;
                changed = true;
            } else if (self.nodes.at(index).hidden == none) {
                self.nodes.at(index).hidden = try self.nodes.add(.{ .instance = other });
            } else {
                _ = try self.update(self.nodes.at(index).hidden, other);
            }
        }
        const this = &self.nodes.at(index).instance;
        if (!other.ambient and this.ambient or changed) {
            this.ambient = other.ambient;
            changed = true;
        }
        if (other.visible != this.visible) {
            this.visible = other.visible;
            changed = true;
        }
        if (other.show_icon != this.show_icon) {
            this.show_icon = other.show_icon;
            changed = true;
        }
        return changed;
    }

    /// LivingEntity.removeEffectNoUpdate: the instance taken away, with what it hid.
    pub fn remove(self: *Store, head: *u32, effect: u8) ?Instance {
        var link = head;
        while (link.* != none) {
            const node = self.nodes.at(link.*);
            if (node.instance.effect > effect) return null;
            if (node.instance.effect == effect) {
                const removed = node.instance;
                const index = link.*;
                link.* = node.next;
                self.freeChain(index);
                return removed;
            }
            link = &node.next;
        }
        return null;
    }

    /// Every effect gone, as when the owner leaves.
    pub fn clear(self: *Store, head: *u32) void {
        while (head.* != none) {
            const index = head.*;
            head.* = self.nodes.at(index).next;
            self.freeChain(index);
        }
    }

    fn freeChain(self: *Store, index: u32) void {
        var at = index;
        while (at != none) {
            const hidden = self.nodes.at(at).hidden;
            self.nodes.remove(at);
            at = hidden;
        }
    }

    /// LivingEntity.tickEffects on the server: each effect in turn applied when its interval
    /// says, then ticked down to what it hid, and removed once it runs out or its tick says so.
    /// `age` is the owner's tickCount, which paces infinite effects. True when any effect changed.
    pub fn tick(self: *Store, head: *u32, owner_id: u32, age: i32, owner: Owner) !bool {
        var dirty = false;
        var link = head;
        while (link.* != none) {
            const index = link.*;
            if (try self.tickOne(index, owner_id, age, owner, &dirty)) {
                link = &self.nodes.at(index).next;
                continue;
            }
            const removed = self.nodes.at(index).instance;
            link.* = self.nodes.at(index).next;
            self.freeChain(index);
            dirty = true;
            try owner.changed(owner.context, owner_id, removed, .removed);
        }
        return dirty;
    }

    /// MobEffectInstance.tickServer, and the resend LivingEntity.tickEffects makes after it.
    fn tickOne(self: *Store, index: u32, owner_id: u32, age: i32, owner: Owner, dirty: *bool) !bool {
        const value = self.nodes.at(index).instance;
        if (!value.remaining()) return false;
        const ticks = if (value.isInfinite()) age else value.duration;
        if (shouldApply(value.effect, ticks, value.amplifier) and !try owner.apply(owner.context, owner_id, value.effect, value.amplifier)) return false;
        self.tickDown(index);
        const node = self.nodes.at(index);
        if (node.instance.duration == 0 and node.hidden != none) {
            // MobEffectInstance.downgradeToHiddenEffect.
            const hidden = node.hidden;
            const detail = self.nodes.at(hidden).*;
            node.instance = detail.instance;
            node.hidden = detail.hidden;
            self.nodes.remove(hidden);
            dirty.* = true;
            try owner.changed(owner.context, owner_id, node.instance, .updated);
        }
        const after = self.nodes.at(index).instance;
        if (!after.remaining()) return false;
        if (@rem(after.duration, 600) == 0) try owner.changed(owner.context, owner_id, after, .resent);
        return true;
    }

    /// MobEffectInstance.tickDownDuration: the whole chain, none past 0.
    fn tickDown(self: *Store, index: u32) void {
        var at = index;
        while (at != none) {
            const node = self.nodes.at(at);
            if (!node.instance.isInfinite() and node.instance.duration != 0) node.instance.duration -= 1;
            at = node.hidden;
        }
    }

    /// The owner's effects as bytes: a count, then per effect its chain's length and its
    /// instances from the top down.
    pub fn encode(self: *const Store, head: u32, out: []u8) []u8 {
        assert(out.len >= max_encoded_bytes);
        var at: usize = 1;
        var effects: u8 = 0;
        var node = head;
        while (node != none) : (node = self.nodes.at(node).next) {
            effects += 1;
            const length_at = at;
            at += 1;
            var length: u16 = 0;
            var link = node;
            while (link != none) : (link = self.nodes.at(link).hidden) {
                const value = self.nodes.at(link).instance;
                out[at] = value.effect;
                out[at + 1] = value.amplifier;
                std.mem.writeInt(i32, out[at + 2 ..][0..4], value.duration, .little);
                out[at + 6] = value.packetFlags(false);
                at += instance_bytes;
                length += 1;
            }
            assert(length <= 256);
            out[length_at] = @intCast(length - 1);
        }
        out[0] = effects;
        return out[0..at];
    }

    /// The owner's effects made what `bytes` holds, as `encode` wrote them.
    pub fn decode(self: *Store, head: *u32, bytes: []const u8) !void {
        self.clear(head);
        if (bytes.len == 0) return;
        var at: usize = 1;
        var link = head;
        for (0..bytes[0]) |_| {
            if (at >= bytes.len) return error.Corrupt;
            const length = @as(usize, bytes[at]) + 1;
            at += 1;
            if (at + length * instance_bytes > bytes.len) return error.Corrupt;
            var hidden_link = link;
            for (0..length) |_| {
                const entry = bytes[at..][0..instance_bytes];
                if (entry[0] >= count) return error.Corrupt;
                hidden_link.* = try self.nodes.add(.{ .instance = .{
                    .effect = entry[0],
                    .amplifier = entry[1],
                    .duration = std.mem.readInt(i32, entry[2..6], .little),
                    .ambient = entry[6] & 1 != 0,
                    .visible = entry[6] & 2 != 0,
                    .show_icon = entry[6] & 4 != 0,
                } });
                hidden_link = &self.nodes.at(hidden_link.*).hidden;
                at += instance_bytes;
            }
            link = &self.nodes.at(link.*).next;
        }
        if (at != bytes.len) return error.Corrupt;
    }

    /// LivingEntity.updateInvisibilityStatus and updateGlowingStatus read together: what the
    /// effects show of their owner.
    pub fn appearance(self: *const Store, head: u32) Appearance {
        var result: Appearance = .{};
        var all_ambient = true;
        var node = head;
        while (node != none) : (node = self.nodes.at(node).next) {
            const value = self.nodes.at(node).instance;
            if (value.effect == ids.invisibility) result.invisible = true;
            if (value.effect == ids.glowing) result.glowing = true;
            if (!value.visible) continue;
            if (result.particle_count < result.particles.len) {
                result.particles[result.particle_count] = .{ .effect = value.effect, .ambient = value.ambient };
                result.particle_count += 1;
            }
            if (!value.ambient) all_ambient = false;
        }
        result.ambient = result.particle_count > 0 and all_ambient;
        return result;
    }
};

/// What an owner's effects show: the invisible and glowing flags, the swirl's particles and
/// whether they all are ambient.
pub const Appearance = struct {
    pub const Particle = struct {
        effect: u8,
        ambient: bool,

        /// MobEffect.createParticleOptions as the wire carries it: the particle's type and, for
        /// the colored swirl, ARGB with ambient ones faint.
        pub fn color(self: Particle) u32 {
            const alpha: u32 = if (self.ambient) 38 else 255;
            return alpha << 24 | (physics.effect(self.effect).color & 0xFFFFFF);
        }
    };
    invisible: bool = false,
    glowing: bool = false,
    ambient: bool = false,
    particles: [count]Particle = undefined,
    particle_count: u8 = 0,

    pub fn eql(a: *const Appearance, b: *const Appearance) bool {
        if (a.invisible != b.invisible or a.glowing != b.glowing or a.ambient != b.ambient or a.particle_count != b.particle_count) return false;
        for (a.particles[0..a.particle_count], b.particles[0..b.particle_count]) |x, y| if (x.effect != y.effect or x.ambient != y.ambient) return false;
        return true;
    }
};

// Tests against MobEffectInstance's rules.

const Recorder = struct {
    applied: std.ArrayList(u8) = .empty,
    changes: std.ArrayList(struct { Instance, Change }) = .empty,
    refuse: ?u8 = null,

    fn apply(self: *Recorder, _: u32, effect: u8, _: u8) anyerror!bool {
        try self.applied.append(std.testing.allocator, effect);
        return self.refuse != effect;
    }
    fn changed(self: *Recorder, _: u32, value: Instance, change: Change) anyerror!void {
        try self.changes.append(std.testing.allocator, .{ value, change });
    }
    fn deinit(self: *Recorder) void {
        self.applied.deinit(std.testing.allocator);
        self.changes.deinit(std.testing.allocator);
    }
};

fn testPool() !entities.Pool {
    return .init(std.testing.allocator, 16 * 64 * 1024);
}

fn deinitStore(store: *Store, pool: *entities.Pool) void {
    store.nodes.values.deinit(std.testing.allocator);
    store.nodes.free.deinit(std.testing.allocator);
    pool.deinit(std.testing.allocator);
}

test "effect data reads as vanilla 1.21.8 defines it" {
    const speed = physics.effect(ids.speed);
    try std.testing.expectEqualStrings("minecraft:speed", speed.name);
    try std.testing.expectEqual(game_data.physics_data.EffectCategory.beneficial, speed.category);
    try std.testing.expectEqual(@as(u32, 0x33EBFF), speed.color);
    try std.testing.expectEqual(@as(usize, 1), speed.modifierCount());
    const modifier = speed.modifier(0);
    try std.testing.expectEqualStrings("minecraft:movement_speed", modifier.attribute);
    try std.testing.expectEqualStrings("minecraft:effect.speed", modifier.id);
    try std.testing.expectEqual(@as(f64, @as(f32, 0.2)), modifier.amount);
    try std.testing.expect(physics.effect(ids.instant_health).instantaneous);
    try std.testing.expect(physics.effect(ids.saturation).instantaneous);
    try std.testing.expect(!physics.effect(ids.regeneration).instantaneous);
    try std.testing.expectEqualStrings("minecraft:entity_effect", physics.effect(ids.poison).particle);
    const health_boost = physics.effect(physics.effectId("minecraft:health_boost").?).modifier(0);
    try std.testing.expectEqualStrings("minecraft:max_health", health_boost.attribute);
    try std.testing.expectEqual(@as(f64, 4), health_boost.amount);

    // A golden apple gives regeneration II for 5 seconds and absorption for 2 minutes.
    const apple = physics.itemConsumable(@intCast(game_data.registry.itemId("minecraft:golden_apple").?)).?;
    var effects = apple.effects.iterator();
    const given = effects.next().?.apply;
    try std.testing.expectEqual(@as(f32, 1), given.probability);
    try std.testing.expectEqual(@as(usize, 2), given.effects.count());
    try std.testing.expectEqual(Instance{ .effect = ids.regeneration, .amplifier = 1, .duration = 100 }, toInstance(given.effects.get(0)));
    try std.testing.expectEqual(Instance{ .effect = ids.absorption, .amplifier = 0, .duration = 2400 }, toInstance(given.effects.get(1)));
    try std.testing.expectEqual(@as(?game_data.physics_data.ConsumeEffect, null), effects.next());
    // Milk clears everything, honey takes poison, chorus fruit teleports.
    const milk = physics.itemConsumable(@intCast(game_data.registry.itemId("minecraft:milk_bucket").?)).?;
    var milk_effects = milk.effects.iterator();
    try std.testing.expect(milk_effects.next().? == .clear_all);
    const honey = physics.itemConsumable(@intCast(game_data.registry.itemId("minecraft:honey_bottle").?)).?;
    var honey_effects = honey.effects.iterator();
    try std.testing.expectEqualSlices(u8, &.{ids.poison}, honey_effects.next().?.remove);
    const chorus = physics.itemConsumable(@intCast(game_data.registry.itemId("minecraft:chorus_fruit").?)).?;
    var chorus_effects = chorus.effects.iterator();
    try std.testing.expectEqual(@as(f32, 16), chorus_effects.next().?.teleport);
    // Rotten flesh gives hunger four times in five.
    const flesh = physics.itemConsumable(@intCast(game_data.registry.itemId("minecraft:rotten_flesh").?)).?;
    var flesh_effects = flesh.effects.iterator();
    try std.testing.expectEqual(@as(f32, 0.8), flesh_effects.next().?.apply.probability);
    // A potion holds its contents, and strong healing heals twice.
    const potion = physics.itemConsumeListeners(@intCast(game_data.registry.itemId("minecraft:potion").?));
    try std.testing.expect(potion.potion_contents);
    var strong_healing: ?u16 = null;
    for (0..physics.potion_count) |at| {
        const listed = physics.potionEffects(@intCast(at));
        if (listed.count() == 1 and listed.get(0).effect == ids.instant_health and listed.get(0).amplifier == 1) strong_healing = @intCast(at);
    }
    try std.testing.expect(strong_healing != null);
    const ominous = physics.itemConsumeListeners(@intCast(game_data.registry.itemId("minecraft:ominous_bottle").?));
    try std.testing.expectEqual(@as(?u8, 0), ominous.ominous);
}

pub fn toInstance(value: game_data.physics_data.EffectInstance) Instance {
    return .{ .effect = value.effect, .amplifier = value.amplifier, .duration = value.duration, .ambient = value.ambient, .visible = value.visible, .show_icon = value.show_icon };
}

test "intervals follow each effect's tick" {
    // Regeneration I every 50 ticks, II every 25, and every tick from VI on.
    try std.testing.expect(shouldApply(ids.regeneration, 100, 0));
    try std.testing.expect(!shouldApply(ids.regeneration, 99, 0));
    try std.testing.expect(shouldApply(ids.regeneration, 75, 1));
    try std.testing.expect(shouldApply(ids.regeneration, 77, 6));
    try std.testing.expect(shouldApply(ids.poison, 50, 0));
    try std.testing.expect(!shouldApply(ids.poison, 49, 0));
    try std.testing.expect(shouldApply(ids.wither, 80, 0));
    try std.testing.expect(shouldApply(ids.hunger, 3, 0));
    // Instant effects apply while any duration is left, others not at all.
    try std.testing.expect(shouldApply(ids.instant_health, 1, 0));
    try std.testing.expect(!shouldApply(ids.instant_health, 0, 0));
    try std.testing.expect(shouldApply(ids.saturation, 7, 0));
    try std.testing.expect(!shouldApply(ids.speed, 20, 0));
}

test "merging keeps the stronger and hides the longer weaker one" {
    var pool = try testPool();
    var store = try Store.init(std.testing.allocator, &pool);
    defer deinitStore(&store, &pool);
    var head: u32 = none;
    try std.testing.expectEqual(@as(?Change, .added), try store.add(&head, .{ .effect = ids.speed, .duration = 200 }));
    // Stronger and shorter: it takes over, the old one hidden.
    try std.testing.expectEqual(@as(?Change, .updated), try store.add(&head, .{ .effect = ids.speed, .amplifier = 2, .duration = 50 }));
    try std.testing.expectEqual(Instance{ .effect = ids.speed, .amplifier = 2, .duration = 50 }, store.find(head, ids.speed).?.*);
    // Weaker and longer goes under, as the hidden one's own update, unchanged above.
    try std.testing.expectEqual(@as(?Change, null), try store.add(&head, .{ .effect = ids.speed, .amplifier = 1, .duration = 100 }));
    try std.testing.expectEqual(@as(?Change, null), try store.add(&head, .{ .effect = ids.speed, .amplifier = 0, .duration = 300 }));
    // Same strength and longer only lengthens.
    try std.testing.expectEqual(@as(?Change, .updated), try store.add(&head, .{ .effect = ids.speed, .amplifier = 2, .duration = 60 }));
    // Weaker and shorter does nothing, ambient may only be lost.
    try std.testing.expectEqual(@as(?Change, null), try store.add(&head, .{ .effect = ids.speed, .duration = 10 }));
    try std.testing.expectEqual(@as(?Change, .updated), try store.add(&head, .{ .effect = ids.speed, .duration = 10, .visible = false }));
    // Infinite outlasts anything.
    try std.testing.expectEqual(@as(?Change, .updated), try store.add(&head, .{ .effect = ids.speed, .amplifier = 2, .duration = infinite, .visible = false }));
    try std.testing.expectEqual(@as(?Change, null), try store.add(&head, .{ .effect = ids.speed, .amplifier = 2, .duration = 10000, .visible = false }));

    // Effects keep registry order whatever order they come in.
    _ = try store.add(&head, .{ .effect = ids.poison, .duration = 10 });
    _ = try store.add(&head, .{ .effect = ids.haste, .duration = 10 });
    var order: [3]u8 = undefined;
    var at = Store.first(head);
    for (&order) |*effect| {
        effect.* = store.instance(at).effect;
        at = store.next(at);
    }
    try std.testing.expectEqual(none, at);
    try std.testing.expect(order[0] < order[1] and order[1] < order[2]);

    var buffer: [max_encoded_bytes]u8 = undefined;
    const bytes = store.encode(head, &buffer);
    var copy: u32 = none;
    try store.decode(&copy, bytes);
    var again: [max_encoded_bytes]u8 = undefined;
    try std.testing.expectEqualSlices(u8, bytes, store.encode(copy, &again));
    store.clear(&copy);
    try std.testing.expectEqual(Instance{ .effect = ids.poison, .duration = 10 }, store.remove(&head, ids.poison).?);
    try std.testing.expectEqual(@as(?Instance, null), store.remove(&head, ids.poison));
    store.clear(&head);
    try std.testing.expectEqual(@as(usize, 0), store.nodes.count);
}

test "ticking applies on the interval, falls back to what was hidden, and removes what ran out" {
    var pool = try testPool();
    var store = try Store.init(std.testing.allocator, &pool);
    defer deinitStore(&store, &pool);
    var recorder: Recorder = .{};
    defer recorder.deinit();
    const owner = Owner.init(Recorder, &recorder, Recorder.apply, Recorder.changed);
    var head: u32 = none;
    _ = try store.add(&head, .{ .effect = ids.regeneration, .amplifier = 0, .duration = 120 });
    _ = try store.add(&head, .{ .effect = ids.regeneration, .amplifier = 1, .duration = 26 });
    // Regeneration II heals at 25 left, then 1 tick on it falls back to I with 94 left.
    for (0..26) |_| _ = try store.tick(&head, 0, 0, owner);
    try std.testing.expectEqual(@as(usize, 1), recorder.applied.items.len);
    try std.testing.expectEqual(@as(usize, 1), recorder.changes.items.len);
    try std.testing.expectEqual(Change.updated, recorder.changes.items[0][1]);
    try std.testing.expectEqual(Instance{ .effect = ids.regeneration, .amplifier = 0, .duration = 94 }, store.find(head, ids.regeneration).?.*);
    // I heals at 50, then runs out.
    for (0..94) |_| _ = try store.tick(&head, 0, 0, owner);
    try std.testing.expectEqual(@as(usize, 2), recorder.applied.items.len);
    try std.testing.expectEqual(Change.removed, recorder.changes.items[1][1]);
    try std.testing.expectEqual(none, head);

    // A tick that refuses removes the effect, as absorption with none left does.
    _ = try store.add(&head, .{ .effect = ids.absorption, .duration = 100 });
    recorder.refuse = ids.absorption;
    try std.testing.expect(try store.tick(&head, 0, 0, owner));
    try std.testing.expectEqual(none, head);

    // Every 30 seconds left the client's duration is put right.
    recorder.changes.clearRetainingCapacity();
    _ = try store.add(&head, .{ .effect = ids.speed, .duration = 601 });
    try std.testing.expect(!try store.tick(&head, 0, 0, owner));
    try std.testing.expectEqual(Change.resent, recorder.changes.items[0][1]);
    // Infinite ones never run out.
    _ = try store.add(&head, .{ .effect = ids.haste, .duration = infinite });
    for (0..1000) |_| _ = try store.tick(&head, 0, 0, owner);
    try std.testing.expectEqual(infinite, store.find(head, ids.haste).?.duration);
    store.clear(&head);
}

test "appearance shows visible effects' swirl and the invisible and glowing flags" {
    var pool = try testPool();
    var store = try Store.init(std.testing.allocator, &pool);
    defer deinitStore(&store, &pool);
    var head: u32 = none;
    _ = try store.add(&head, .{ .effect = ids.invisibility, .duration = 100, .ambient = true });
    _ = try store.add(&head, .{ .effect = ids.glowing, .duration = 100, .visible = false });
    const seen = store.appearance(head);
    try std.testing.expect(seen.invisible and seen.glowing and seen.ambient);
    try std.testing.expectEqual(@as(u8, 1), seen.particle_count);
    try std.testing.expectEqual(@as(u32, 38) << 24 | physics.effect(ids.invisibility).color, seen.particles[0].color());
    store.clear(&head);
}
