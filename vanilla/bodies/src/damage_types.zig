//! The damage types the server deals, and what the damage type registry's tags say of each, read
//! once each time the registries change rather than on every hurt.

const std = @import("std");
const ClientRegistries = @import("vanilla_content").client_registries.ClientRegistries;
const custom_data = @import("vanilla_content").custom_data;
const Registry = @import("vanilla_content").content_registries.Registries.Registry;

const assert = std.debug.assert;

/// The damage types the server deals, by their names in the damage_type registry: those named
/// here, which every kind of body may take, and those a plugin registers for what it deals
/// (`DamageTypes.register`).
pub const DamageType = enum(u8) {
    generic,
    fall,
    in_wall,
    drown,
    on_fire,
    in_fire,
    lava,
    cramming,
    freeze,
    player_attack,
    stalagmite,
    out_of_world,
    generic_kill,
    mob_attack,
    thorns,
    arrow,
    trident,
    mace_smash,
    outside_border,
    starve,
    magic,
    indirect_magic,
    explosion,
    player_explosion,
    wither,
    _,
};

/// DeathMessageType: how a death by the type is told.
pub const DeathMessage = enum { default, fall_variants, intentional_game_design };

/// DamageEffects: what a hurt of the type sounds like.
pub const Effects = enum {
    hurt,
    thorns,
    drowning,
    burning,
    poking,
    freezing,

    /// DamageEffects.sound, which Player.getHurtSound plays.
    pub fn sound(self: Effects) []const u8 {
        return switch (self) {
            .hurt => "minecraft:entity.player.hurt",
            .thorns => "minecraft:enchant.thorns.hit",
            .drowning => "minecraft:entity.player.hurt_drown",
            .burning => "minecraft:entity.player.hurt_on_fire",
            .poking => "minecraft:entity.player.hurt_sweet_berry_bush",
            .freezing => "minecraft:entity.player.hurt_freeze",
        };
    }
};

/// What the registry entry of a damage type says of deaths and hunger.
pub const Entry = struct {
    /// DamageType.exhaustion: what a hurt of it costs in hunger.
    exhaustion: f32 = 0,
    /// DamageType.msgId, after "death.attack.".
    message: [message_max]u8 = undefined,
    message_len: u8 = 0,
    death_message: DeathMessage = .default,
    effects: Effects = .hurt,

    pub const message_max = 48;

    pub fn messageId(self: *const Entry) []const u8 {
        return self.message[0..self.message_len];
    }
};

/// What the registry's tags say of a damage type.
pub const Flags = packed struct(u16) {
    fire: bool = false,
    bypasses_cooldown: bool = false,
    no_impact: bool = false,
    no_knockback: bool = false,
    panic: bool = false,
    bypasses_invulnerability: bool = false,
    bypasses_armor: bool = false,
    bypasses_shield: bool = false,
    bypasses_effects: bool = false,
    bypasses_resistance: bool = false,
    bypasses_enchantments: bool = false,
    damages_helmet: bool = false,
    projectile: bool = false,
    /// Hurts that make no mob angry at whoever dealt them.
    no_anger: bool = false,
    padding: u2 = 0,
};

/// The types a DamageType can name.
const types_max = std.math.maxInt(u8) + 1;
const named = @typeInfo(DamageType).@"enum".field_names.len;

pub const DamageTypes = struct {
    pub const id = "minecraft:damage_types";
    pub const Configuration = struct {};
    pub const Dependencies = struct { client: *ClientRegistries };

    deps: Dependencies,
    flags: [types_max]Flags,
    entries: [types_max]Entry,
    /// Ids in the registry players were sent, as damage packets name types.
    ids: [types_max]i32,
    /// By type, its name in the damage_type registry.
    names: [types_max][]const u8,
    count: u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*DamageTypes {
        const self = try allocator.create(DamageTypes);
        self.* = .{ .deps = deps, .flags = @splat(.{}), .entries = @splat(.{}), .ids = @splat(0), .names = undefined, .count = named };
        inline for (@typeInfo(DamageType).@"enum".field_names, 0..) |field, index| self.names[index] = "minecraft:" ++ field;
        try self.read();
        try deps.client.registry.onChange(self, read);
        return self;
    }

    pub fn flagsOf(self: *const DamageTypes, damage_type: DamageType) Flags {
        return self.flags[@backingInt(damage_type)];
    }

    pub fn entryOf(self: *const DamageTypes, damage_type: DamageType) *const Entry {
        return &self.entries[@backingInt(damage_type)];
    }

    pub fn idOf(self: *const DamageTypes, damage_type: DamageType) i32 {
        return self.ids[@backingInt(damage_type)];
    }

    pub fn name(self: *const DamageTypes, damage_type: DamageType) []const u8 {
        assert(@backingInt(damage_type) < self.count);
        return self.names[@backingInt(damage_type)];
    }

    /// A type a plugin deals, by its name in the damage_type registry, the same type for the same
    /// name however often it is asked.
    pub fn register(self: *DamageTypes, type_name: []const u8) !DamageType {
        for (self.names[0..self.count], 0..) |known, index| {
            if (std.mem.eql(u8, known, type_name)) return @fromBackingInt(@intCast(index));
        }
        if (self.count == types_max) return error.TooManyDamageTypes;
        const index = self.count;
        self.names[index] = type_name;
        self.count += 1;
        if (self.deps.client.client.get("minecraft:damage_type")) |registry| try self.readOne(registry, index);
        return @fromBackingInt(@intCast(index));
    }

    fn read(self: *DamageTypes) !void {
        self.flags = @splat(.{});
        self.entries = @splat(.{});
        self.ids = @splat(0);
        const registry = self.deps.client.client.get("minecraft:damage_type") orelse return;
        for (0..self.count) |index| try self.readOne(registry, index);
        // The client's own registry has every type the server deals.
        assert(registry.id("minecraft:player_attack") != null);
    }

    /// What the registry and its tags say of one type, nothing where the registry lacks it.
    fn readOne(self: *DamageTypes, registry: *const Registry, index: usize) !void {
        const type_id = registry.id(self.names[index]) orelse return;
        self.ids[index] = @intCast(type_id);
        self.entries[index] = try readEntry(registry.entries[type_id].nbt);
        self.flags[index] = .{};
        inline for (flag_tags) |tag| {
            if (registry.tags.find(tag.name)) |found| {
                if (registry.tags.contains(found, type_id)) @field(self.flags[index], tag.flag) = true;
            }
        }
    }
};

/// The registry's tags each flag follows.
const flag_tags = [_]struct { name: []const u8, flag: []const u8 }{
    .{ .name = "minecraft:is_fire", .flag = "fire" },
    .{ .name = "minecraft:bypasses_cooldown", .flag = "bypasses_cooldown" },
    .{ .name = "minecraft:no_impact", .flag = "no_impact" },
    .{ .name = "minecraft:no_knockback", .flag = "no_knockback" },
    .{ .name = "minecraft:panic_causes", .flag = "panic" },
    .{ .name = "minecraft:bypasses_invulnerability", .flag = "bypasses_invulnerability" },
    .{ .name = "minecraft:bypasses_armor", .flag = "bypasses_armor" },
    .{ .name = "minecraft:bypasses_shield", .flag = "bypasses_shield" },
    .{ .name = "minecraft:bypasses_effects", .flag = "bypasses_effects" },
    .{ .name = "minecraft:bypasses_resistance", .flag = "bypasses_resistance" },
    .{ .name = "minecraft:bypasses_enchantments", .flag = "bypasses_enchantments" },
    .{ .name = "minecraft:damages_helmet", .flag = "damages_helmet" },
    .{ .name = "minecraft:is_projectile", .flag = "projectile" },
    .{ .name = "minecraft:no_anger", .flag = "no_anger" },
};

/// A damage_type entry's exhaustion, message_id and death_message_type.
fn readEntry(nbt: []const u8) !Entry {
    const compound = try custom_data.Compound.init(nbt);
    var entry: Entry = .{};
    const exhaustion = try compound.get("exhaustion") orelse return error.InvalidDamageType;
    // A number of whatever tag the registry's JSON became.
    entry.exhaustion = switch (exhaustion.tag) {
        1 => if (exhaustion.payload.len == 1) @floatFromInt(@as(i8, @bitCast(exhaustion.payload[0]))) else return error.InvalidDamageType,
        2 => if (exhaustion.payload.len == 2) @floatFromInt(std.mem.readInt(i16, exhaustion.payload[0..2], .big)) else return error.InvalidDamageType,
        3 => if (exhaustion.payload.len == 4) @floatFromInt(std.mem.readInt(i32, exhaustion.payload[0..4], .big)) else return error.InvalidDamageType,
        5 => if (exhaustion.payload.len == 4) @bitCast(std.mem.readInt(u32, exhaustion.payload[0..4], .big)) else return error.InvalidDamageType,
        6 => if (exhaustion.payload.len == 8) @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, exhaustion.payload[0..8], .big)))) else return error.InvalidDamageType,
        else => return error.InvalidDamageType,
    };
    if (!std.math.isFinite(entry.exhaustion) or entry.exhaustion < 0) return error.InvalidDamageType;
    var buffer: [Entry.message_max * 3]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const message = try compound.getString("message_id", fixed.allocator()) orelse return error.InvalidDamageType;
    if (message.len > Entry.message_max) return error.InvalidDamageType;
    @memcpy(entry.message[0..message.len], message);
    entry.message_len = @intCast(message.len);
    if (try compound.getString("death_message_type", fixed.allocator())) |kind| {
        entry.death_message = std.meta.stringToEnum(DeathMessage, kind) orelse return error.InvalidDamageType;
    }
    if (try compound.getString("effects", fixed.allocator())) |kind| {
        entry.effects = std.meta.stringToEnum(Effects, kind) orelse return error.InvalidDamageType;
    }
    return entry;
}
