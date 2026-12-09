//! The chest's block states: which way it faces, which half of a double chest it is, and whether
//! it is waterlogged.
const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const Direction = @import("vanilla_blocks").direction.Direction;

/// ChestType.
pub const Side = enum(u2) { single, left, right };

pub const Info = packed struct(u8) { facing: Direction, side: Side, waterlogged: bool, padding: u2 = 0 };

pub const ChestStates = struct {
    /// By horizontal index of its facing, side, and waterlogged.
    states: [4][3][2]u16,
    minimum: u16,
    info: [24]Info,

    pub fn init() !ChestStates {
        var self: ChestStates = undefined;
        const block = game_data.registry.blocks[game_data.registry.block_state_to_block[game_data.registry.block_chest_default_state]];
        if (block.max_state - block.min_state + 1 != self.info.len) return error.InvalidChestStates;
        self.minimum = @intCast(block.min_state);
        var buffer: [128]u8 = undefined;
        for (0..4) |index| {
            const way = Direction.fromHorizontalIndex(@intCast(index));
            inline for (std.meta.tags(Side)) |half| for (0..2) |water| {
                const name = try std.fmt.bufPrint(&buffer, "minecraft:chest[facing={s},type={s},waterlogged={s}]", .{ way.name(), @tagName(half), if (water == 0) "false" else "true" });
                const state: u16 = @intCast(game_data.registry.blockStateId(name) orelse return error.MissingChestState);
                self.states[index][@backingInt(half)][water] = state;
                self.info[state - self.minimum] = .{ .facing = way, .side = half, .waterlogged = water != 0 };
            };
        }
        return self;
    }

    /// The dry single chest facing a way.
    pub fn of(self: *const ChestStates, way: Direction) u16 {
        return self.states[way.horizontalIndex()][@backingInt(Side.single)][0];
    }

    pub fn is(self: *const ChestStates, state: u16) bool {
        return state >= self.minimum and state - self.minimum < self.info.len;
    }

    pub fn facing(self: *const ChestStates, state: u16) Direction {
        return self.infoOf(state).facing;
    }

    pub fn side(self: *const ChestStates, state: u16) Side {
        return self.infoOf(state).side;
    }

    /// The same chest as another side.
    pub fn chest(self: *const ChestStates, state: u16, to: Side) u16 {
        const info = self.infoOf(state);
        return self.states[info.facing.horizontalIndex()][@backingInt(to)][@intFromBool(info.waterlogged)];
    }

    /// Where the other half of a double chest is: to the right of its facing for the left half.
    pub fn partner(self: *const ChestStates, state: u16, position: chunks.Position) ?chunks.Position {
        const info = self.infoOf(state);
        if (info.side == .single) return null;
        const right = info.facing.clockwise().step();
        const sign: i32 = if (info.side == .left) 1 else -1;
        return .{ .x = position.x + right[0] * sign, .y = position.y, .z = position.z + right[2] * sign };
    }

    fn infoOf(self: *const ChestStates, state: u16) Info {
        std.debug.assert(self.is(state));
        return self.info[state - self.minimum];
    }
};

test "chest states pair to the right of their facing" {
    const states: ChestStates = try .init();
    const north = states.of(.north);
    try std.testing.expect(states.is(north) and states.facing(north) == .north and states.side(north) == .single);
    try std.testing.expectEqual(@as(?chunks.Position, null), states.partner(north, .{ .x = 0, .y = 0, .z = 0 }));
    const left = states.chest(north, .left);
    try std.testing.expectEqual(Side.left, states.side(left));
    // Facing north, its right is east.
    try std.testing.expectEqual(chunks.Position{ .x = 1, .y = 0, .z = 0 }, states.partner(left, .{ .x = 0, .y = 0, .z = 0 }).?);
    try std.testing.expectEqual(chunks.Position{ .x = -1, .y = 0, .z = 0 }, states.partner(states.chest(north, .right), .{ .x = 0, .y = 0, .z = 0 }).?);
    try std.testing.expect(!states.is(@intCast(game_data.registry.block_crafting_table_default_state)));
}
