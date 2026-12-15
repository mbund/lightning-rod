const std = @import("std");
const lightning_rod = @import("lightning_rod");
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;

/// Level.random: one for the server, which the weather, every kind and every block draw from as
/// vanilla's level does. Vanilla seeds it anew every start, which no player sees: it is saved, so
/// a restart draws on as a run that never stopped.
pub const LevelRandom = struct {
    pub const id = "minecraft:level_random";
    pub const Configuration = struct { seed: u64 = 0x6d6f6273 };
    pub const Dependencies = struct { generators: *lightning_rod.Generators };

    random: JavaRandom,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*LevelRandom {
        const self = try allocator.create(LevelRandom);
        self.* = .{ .random = .init(@bitCast(config.seed)) };
        try deps.generators.keep(id ++ ".random", self.random.generator());
        return self;
    }
};
