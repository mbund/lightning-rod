//! The furnace's block states: which way it faces and whether it is lit.
const std = @import("std");
const game_data = @import("game_data");
const Direction = @import("vanilla_blocks").direction.Direction;

pub const Info = packed struct(u8) { facing: Direction, lit: bool, padding: u4 = 0 };

pub const FurnaceStates = struct {
    /// By horizontal index of its facing, and lit.
    states: [4][2]u16,
    minimum: u16,
    info: [8]Info,

    pub fn init() !FurnaceStates {
        var self: FurnaceStates = undefined;
        const block = game_data.registry.blocks[game_data.registry.block_state_to_block[game_data.registry.block_furnace_default_state]];
        if (block.max_state - block.min_state + 1 != self.info.len) return error.InvalidFurnaceStates;
        self.minimum = @intCast(block.min_state);
        var buffer: [128]u8 = undefined;
        for (0..4) |index| {
            const facing = Direction.fromHorizontalIndex(@intCast(index));
            for (0..2) |lit| {
                const name = try std.fmt.bufPrint(&buffer, "minecraft:furnace[facing={s},lit={s}]", .{ facing.name(), if (lit == 0) "false" else "true" });
                const state: u16 = @intCast(game_data.registry.blockStateId(name) orelse return error.MissingFurnaceState);
                self.states[index][lit] = state;
                self.info[state - self.minimum] = .{ .facing = facing, .lit = lit != 0 };
            }
        }
        return self;
    }

    pub fn of(self: *const FurnaceStates, facing: Direction, lit: bool) u16 {
        return self.states[facing.horizontalIndex()][@intFromBool(lit)];
    }

    pub fn is(self: *const FurnaceStates, state: u16) bool {
        return state >= self.minimum and state - self.minimum < self.info.len;
    }

    pub fn infoOf(self: *const FurnaceStates, state: u16) Info {
        std.debug.assert(self.is(state));
        return self.info[state - self.minimum];
    }
};

test "furnace states by facing and lit" {
    const states: FurnaceStates = try .init();
    for ([_]Direction{ .north, .south, .west, .east }) |facing| for ([_]bool{ false, true }) |lit| {
        const state = states.of(facing, lit);
        try std.testing.expect(states.is(state));
        try std.testing.expectEqual(Info{ .facing = facing, .lit = lit }, states.infoOf(state));
    };
    try std.testing.expect(!states.is(@intCast(game_data.registry.block_crafting_table_default_state)));
}
