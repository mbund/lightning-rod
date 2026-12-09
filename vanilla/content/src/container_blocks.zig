const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const BlockProperties = @import("block_properties").BlockProperties;

pub const Kind = enum { chest, furnace, crafting };
pub const Facing = enum(u2) { north, south, west, east };
pub const ChestType = enum(u2) { single, left, right };

pub const ChestInfo = packed struct(u8) { facing: Facing, side: ChestType, waterlogged: bool, padding: u3 = 0 };
pub const FurnaceInfo = packed struct(u8) { facing: Facing, lit: bool, padding: u5 = 0 };

pub const States = struct {
    chests: [4][3][2]u16,
    furnaces: [4][2]u16,
    crafting: u16,
    chest_minimum: u16,
    furnace_minimum: u16,
    chest_info: [24]ChestInfo,
    furnace_info: [8]FurnaceInfo,

    pub fn init() !States {
        var self: States = undefined;
        const chest_block = game_data.registry.blocks[game_data.registry.block_state_to_block[game_data.registry.block_chest_default_state]];
        const furnace_block = game_data.registry.blocks[game_data.registry.block_state_to_block[game_data.registry.block_furnace_default_state]];
        if (chest_block.max_state - chest_block.min_state + 1 != self.chest_info.len or furnace_block.max_state - furnace_block.min_state + 1 != self.furnace_info.len) return error.InvalidContainerStates;
        self.chest_minimum = @intCast(chest_block.min_state);
        self.furnace_minimum = @intCast(furnace_block.min_state);
        var buffer: [128]u8 = undefined;
        inline for (std.meta.tags(Facing)) |direction| {
            inline for (std.meta.tags(ChestType)) |side| for (0..2) |water| {
                const name = try std.fmt.bufPrint(&buffer, "minecraft:chest[facing={s},type={s},waterlogged={s}]", .{ @tagName(direction), @tagName(side), if (water == 0) "false" else "true" });
                const state: u16 = @intCast(game_data.registry.blockStateId(name) orelse return error.MissingChestState);
                self.chests[@backingInt(direction)][@backingInt(side)][water] = state;
                self.chest_info[state - self.chest_minimum] = .{ .facing = direction, .side = side, .waterlogged = water != 0 };
            };
            for (0..2) |lit| {
                const name = try std.fmt.bufPrint(&buffer, "minecraft:furnace[facing={s},lit={s}]", .{ @tagName(direction), if (lit == 0) "false" else "true" });
                const state: u16 = @intCast(game_data.registry.blockStateId(name) orelse return error.MissingFurnaceState);
                self.furnaces[@backingInt(direction)][lit] = state;
                self.furnace_info[state - self.furnace_minimum] = .{ .facing = direction, .lit = lit != 0 };
            }
        }
        self.crafting = @intCast(game_data.registry.block_crafting_table_default_state);
        return self;
    }

    pub fn kind(self: *const States, state: u16) ?Kind {
        const block = game_data.registry.block_state_to_block[state];
        if (block == game_data.registry.block_state_to_block[self.chests[0][0][0]]) return .chest;
        if (block == game_data.registry.block_state_to_block[self.furnaces[0][0]]) return .furnace;
        if (state == self.crafting) return .crafting;
        return null;
    }

    pub fn facing(self: *const States, state: u16) Facing {
        if (self.kind(state) == .furnace) return self.furnaceInfo(state).facing;
        std.debug.assert(self.kind(state) == .chest);
        return self.chest_info[state - self.chest_minimum].facing;
    }

    pub fn furnaceInfo(self: *const States, state: u16) FurnaceInfo {
        std.debug.assert(self.kind(state) == .furnace);
        return self.furnace_info[state - self.furnace_minimum];
    }

    pub fn chestType(self: *const States, state: u16) ChestType {
        std.debug.assert(self.kind(state) == .chest);
        return self.chest_info[state - self.chest_minimum].side;
    }

    pub fn waterlogged(self: *const States, state: u16) bool {
        std.debug.assert(self.kind(state) == .chest);
        return self.chest_info[state - self.chest_minimum].waterlogged;
    }

    pub fn chest(self: *const States, state: u16, side: ChestType) u16 {
        return self.chests[@backingInt(self.facing(state))][@backingInt(side)][@intFromBool(self.waterlogged(state))];
    }

    pub fn partner(self: *const States, state: u16, position: chunks.Position) ?chunks.Position {
        const side = self.chestType(state);
        if (side == .single) return null;
        const right = rightOf(self.facing(state));
        const sign: i32 = if (side == .left) 1 else -1;
        return .{ .x = position.x + right[0] * sign, .y = position.y, .z = position.z + right[1] * sign };
    }
};

pub fn placedFacing(yaw: f32) Facing {
    const direction: usize = @intFromFloat(@mod(@floor(yaw / 90.0 + 0.5), 4));
    return ([_]Facing{ .north, .east, .south, .west })[direction];
}

pub fn rightOf(facing: Facing) [2]i32 {
    return switch (facing) {
        .north => .{ 1, 0 },
        .south => .{ -1, 0 },
        .west => .{ 0, -1 },
        .east => .{ 0, 1 },
    };
}

test "containers face the placing player in every quadrant" {
    for ([_]f32{ 0, 90, 180, -90 }, [_]Facing{ .north, .east, .south, .west }) |yaw, facing| try std.testing.expectEqual(facing, placedFacing(yaw));
}

/// The longest item name, which a slot's id is at most.
const item_name_max = longest: {
    @setEvalBranchQuota(1 << 20);
    var length: usize = 0;
    for (game_data.registry.item_names) |name| length = @max(length, name.len);
    break :longest length;
};
/// A campfire slot in its tag: its Slot byte, id string and count int, then its end.
const campfire_slot_max = (3 + 4 + 1) + (3 + 2 + 2 + item_name_max) + (3 + 5 + 4) + 1;
/// The most CampfireBlockEntity.getUpdateTag takes: the root, the Items list with all four slots,
/// the end.
pub const campfire_data_max = 1 + (3 + 5 + 1 + 4) + 4 * campfire_slot_max + 1;

/// A sign line's component, as a list element: at most what a line a player can type takes as a
/// string, readUtf(384) of three bytes a character, and the compound that wraps it in a list of
/// mixed elements. Imported lines larger than that are made plain.
pub const sign_line_max = (2 + 384 * 3) + (1 + 2 + 1);
/// A side of a sign in its tag: its four messages, colour and glow, then its end. Filtered
/// messages are never kept, as no text filter runs.
const sign_side_max = (3 + 8 + 1 + 4 + 4 * sign_line_max) + (3 + 5 + 2 + "light_gray".len) + (3 + 16 + 1) + 1;
/// The most SignBlockEntity.getUpdateTag takes: the root, both sides, whether it is waxed, the end.
pub const sign_data_max = 1 + (3 + "front_text".len + sign_side_max) + (3 + "back_text".len + sign_side_max) + (3 + 8 + 1) + 1;

/// The block entity types the engine names in chunk data, and the most data each sends clients of
/// itself.
pub const entity_types = [_]BlockProperties.EntityType{
    .{ .name = "minecraft:chest" },
    .{ .name = "minecraft:furnace" },
    .{ .name = "minecraft:campfire", .data_max = campfire_data_max },
    .{ .name = "minecraft:sign", .data_max = sign_data_max },
    .{ .name = "minecraft:hanging_sign", .data_max = sign_data_max },
};

/// Whether a block is a sign of some kind, and whether it hangs: BlockEntityType.SIGN covers
/// standing and wall signs, HANGING_SIGN ceiling and wall hanging ones.
fn signType(name: []const u8) ?u8 {
    if (!std.mem.startsWith(u8, name, "minecraft:") or !std.mem.endsWith(u8, name, "_sign")) return null;
    return if (std.mem.endsWith(u8, name, "_hanging_sign")) 4 else 3;
}

/// Which of `entity_types` a state carries.
pub fn entityType(state: u16) ?u8 {
    const block = game_data.registry.block_state_to_block[state];
    if (block == game_data.registry.block_state_to_block[game_data.registry.block_chest_default_state]) return 0;
    if (block == game_data.registry.block_state_to_block[game_data.registry.block_furnace_default_state]) return 1;
    if (block == game_data.registry.block_state_to_block[game_data.registry.block_campfire_default_state] or block == game_data.registry.block_state_to_block[game_data.registry.block_soul_campfire_default_state]) return 2;
    const name = game_data.registry.blockStateName(state).?;
    return signType(name[0 .. std.mem.indexOfScalar(u8, name, '[') orelse name.len]);
}

test "every sign carries its kind's block entity, and nothing else named like one does" {
    var signs: usize = 0;
    var hanging: usize = 0;
    for (0..game_data.registry.block_state_names.len) |state| {
        const kind = entityType(@intCast(state)) orelse continue;
        signs += @intFromBool(kind == 3);
        hanging += @intFromBool(kind == 4);
    }
    // Twelve woods: a standing sign of sixteen turns, a wall sign of four, either in water or not,
    // and a ceiling sign of sixteen turns that hangs attached or not.
    try std.testing.expectEqual(@as(usize, 12 * (32 + 8)), signs);
    try std.testing.expectEqual(@as(usize, 12 * (64 + 8)), hanging);
}
