//! Vanilla difficulty: the world's, what clients are told of it, /difficulty, and the local
//! difficulty mobs roll their equipment and abilities by.
const std = @import("std");

pub const difficulty = @import("difficulty.zig");
pub const difficulty_commands = @import("difficulty_commands.zig");
pub const local_difficulty = @import("local_difficulty.zig");

pub const Level = difficulty.Level;
pub const Difficulty = difficulty.Difficulty;
pub const DifficultyCommands = difficulty_commands.DifficultyCommands;
pub const LocalDifficulty = local_difficulty.LocalDifficulty;
pub const Local = local_difficulty.Local;

test {
    std.testing.refAllDecls(@This());
}
