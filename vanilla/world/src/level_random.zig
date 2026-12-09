const std = @import("std");
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;

/// Level.random: one for the server, which the weather, every kind and every block draw from as
/// vanilla's level does. Vanilla seeds it anew every start: what is drawn of it matters, in its
/// order and kind, not the values, so it is not saved.
pub const LevelRandom = struct {
    pub const id = "minecraft:level_random";
    pub const Configuration = struct { seed: u64 = 0x6d6f6273 };

    random: JavaRandom,

    pub fn init(allocator: std.mem.Allocator, config: Configuration) !*LevelRandom {
        const self = try allocator.create(LevelRandom);
        self.* = .{ .random = .init(@bitCast(config.seed)) };
        return self;
    }
};
