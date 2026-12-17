//! What game data alone decides about each block state for mobs: identities, classes, properties
//! and method results, and the collision class. The build derives it once (`derive`) and a
//! server reads what the build wrote. What tags and plugins decide comes at start, in mob_blocks.

const std = @import("std");
const game_data = @import("game_data");
const shape_classes = @import("shape_classes.zig");

const registry = game_data.registry;
const assert = std.debug.assert;

/// PathType, in vanilla's order: getPathTypeOfMob walks the types a mob's box touches in this
/// order, so it decides which of equal maluses wins.
pub const PathType = enum(u8) {
    blocked,
    open,
    walkable,
    walkable_door,
    trapdoor,
    powder_snow,
    danger_powder_snow,
    fence,
    lava,
    water,
    water_border,
    rail,
    unpassable_rail,
    danger_fire,
    damage_fire,
    danger_other,
    damage_other,
    door_open,
    door_wood_closed,
    door_iron_closed,
    breach,
    leaves,
    sticky_honey,
    cocoa,
    damage_cautious,
    danger_trapdoor,

    pub const count = @typeInfo(PathType).@"enum".field_names.len;

    /// PathType.getMalus, what a mob pays to step on the type unless it overrides it.
    pub fn malus(self: PathType) f32 {
        return switch (self) {
            .blocked, .powder_snow, .fence, .lava, .unpassable_rail, .damage_other, .door_wood_closed, .door_iron_closed, .leaves => -1,
            .open, .walkable, .walkable_door, .trapdoor, .danger_powder_snow, .rail, .door_open, .cocoa, .damage_cautious, .danger_trapdoor => 0,
            .water, .water_border, .danger_fire, .danger_other, .sticky_honey => 8,
            .breach => 4,
            .damage_fire => 16,
        };
    }
};

/// Blocks whose identity vanilla tests, by block name.
pub const Kind = enum(u8) {
    other,
    lily_pad,
    big_dripleaf,
    powder_snow,
    cactus,
    sweet_berry_bush,
    honey_block,
    cocoa,
    wither_rose,
    pointed_dripstone,
    lava,
    water,
    bubble_column,
    magma_block,
    lava_cauldron,
    grass_block,
    ladder,
    scaffolding,
    slime_block,
    farmland,
    hay_block,
    turtle_egg,
    soul_sand,
    moving_piston,
};

pub const Facing = enum(u3) { none, north, south, west, east, up, down };

pub const Flags = packed struct(u32) {
    air: bool = false,
    solid: bool = false,
    solid_render: bool = false,
    suffocating: bool = false,
    pathfindable_land: bool = false,
    climbable: bool = false,
    fence: bool = false,
    wall: bool = false,
    fence_gate: bool = false,
    door: bool = false,
    trapdoor: bool = false,
    cauldron: bool = false,
    fall_damage_resetting: bool = false,
    fire: bool = false,
    lit_campfire: bool = false,
    bed: bool = false,
    animals_spawnable_on: bool = false,
    open: bool = false,
    /// The top half, for trapdoors and slabs.
    top: bool = false,
    /// Bubble columns that pull down.
    drag: bool = false,
    /// BlockState.hasLargeCollisionShape: a collision shape reaching past its block, as fences do.
    large_shape: bool = false,
    /// An age property above zero, as grown sweet berry bushes have.
    aged: bool = false,
    /// A cauldron's fill level, 1 to 3.
    level: u2 = 0,
    padding: u8 = 0,
};

/// A state whose block registered no behaviour.
pub const no_behaviour: u8 = std.math.maxInt(u8);

pub const State = struct {
    kind: Kind = .other,
    /// The behaviour the block registered (`MobBlocks.register`), an index into `behaviours`.
    behaviour: u8 = no_behaviour,
    facing: Facing = .none,
    flags: Flags = .{},
    path: PathType = .open,
    /// The space its collision shape covers, by shape_classes: an edit between two states of
    /// one class changes no collision.
    collision: u16 = shape_classes.empty,
};

/// A state as the build writes it: what `fixed` gives and its collision class.
const Packed = packed struct(u64) { kind: Kind, facing: Facing, flags: Flags, collision: u16, padding: u5 = 0 };

pub fn pack(entry: State) u64 {
    return @bitCast(Packed{ .kind = entry.kind, .facing = entry.facing, .flags = entry.flags, .collision = entry.collision });
}

pub fn unpack(word: u64) State {
    const fields: Packed = @bitCast(word);
    assert(fields.padding == 0);
    return .{ .kind = fields.kind, .facing = fields.facing, .flags = fields.flags, .collision = fields.collision };
}

/// What game data alone decides for each state with its collision class, a little-endian word by
/// `pack` for each: what the build writes and a server reads.
pub fn derive(allocator: std.mem.Allocator) ![]u8 {
    const count = registry.block_state_names.len;
    const classes = try allocator.alloc(u16, count);
    defer allocator.free(classes);
    try shape_classes.classify(allocator, classes);
    const bytes = try allocator.alloc(u8, count * @sizeOf(u64));
    for (classes, 0..) |class, index| {
        var entry = fixed(@intCast(index));
        entry.collision = class;
        std.mem.writeInt(u64, bytes[index * @sizeOf(u64) ..][0..@sizeOf(u64)], pack(entry), .little);
    }
    return bytes;
}

/// What does not change with tags: identities, classes, properties and method results.
fn fixed(state: u16) State {
    const name = registry.blockStateName(state).?;
    const physics = game_data.physics.get(state);
    const mob = game_data.physics.mobState(state);
    var entry: State = .{
        .kind = kindOf(blockName(name)),
        .facing = facingOf(property(name, "facing")),
        .flags = .{
            .air = physics.air,
            .solid = mob.solid,
            .solid_render = mob.solid_render,
            .suffocating = mob.suffocating,
            .pathfindable_land = mob.pathfindable_land,
            .fence_gate = mob.fence_gate,
            .trapdoor = mob.trapdoor,
            .open = std.mem.eql(u8, property(name, "open") orelse "", "true"),
            .top = std.mem.eql(u8, property(name, "half") orelse "", "top") or std.mem.eql(u8, property(name, "type") orelse "", "top"),
            .drag = std.mem.eql(u8, property(name, "drag") orelse "", "true"),
            .large_shape = largeShape(state),
            .aged = !std.mem.eql(u8, property(name, "age") orelse "0", "0"),
            .level = if (property(name, "level")) |value| (if (value.len == 1 and value[0] >= '1' and value[0] <= '3') @as(u2, @intCast(value[0] - '0')) else 0) else 0,
        },
    };
    if (entry.kind == .moving_piston) entry.flags.large_shape = true;
    return entry;
}

fn blockName(state_name: []const u8) []const u8 {
    return state_name[0 .. std.mem.indexOfScalar(u8, state_name, '[') orelse state_name.len];
}

pub fn property(name: []const u8, key: []const u8) ?[]const u8 {
    const begin = std.mem.indexOfScalar(u8, name, '[') orelse return null;
    var properties = std.mem.splitScalar(u8, name[begin + 1 .. name.len - 1], ',');
    while (properties.next()) |entry| {
        const separator = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (std.mem.eql(u8, entry[0..separator], key)) return entry[separator + 1 ..];
    }
    return null;
}

fn facingOf(value: ?[]const u8) Facing {
    const name = value orelse return .none;
    inline for (@typeInfo(Facing).@"enum".field_names) |field| {
        if (std.mem.eql(u8, name, field)) return @field(Facing, field);
    }
    return .none;
}

fn kindOf(name: []const u8) Kind {
    const prefix = "minecraft:";
    if (!std.mem.startsWith(u8, name, prefix)) return .other;
    const path = name[prefix.len..];
    inline for (@typeInfo(Kind).@"enum".field_names) |field| {
        if (comptime !std.mem.eql(u8, field, "other")) {
            if (std.mem.eql(u8, path, field)) return @field(Kind, field);
        }
    }
    return .other;
}

fn largeShape(state: u16) bool {
    const boxes = game_data.physics.spawnCollision(state, 0, 0, 0);
    for (0..boxes.count) |index| {
        const value = boxes.get(index);
        if (value[0] < 0 or value[1] < 0 or value[2] < 0 or value[3] > 1 or value[4] > 1 or value[5] > 1) return true;
    }
    return false;
}
