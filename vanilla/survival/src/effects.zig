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

pub fn toInstance(value: game_data.physics_data.EffectInstance) Instance {
    return .{ .effect = value.effect, .amplifier = value.amplifier, .duration = value.duration, .ambient = value.ambient, .visible = value.visible, .show_icon = value.show_icon };
}
