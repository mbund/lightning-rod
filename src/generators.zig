//! The random generators plugins draw from, kept by the simulation so the tick digest covers where
//! each one is. Each starts from its plugin's seed at every start, as vanilla's do: a start is a
//! fresh start from rows, and two of them from the same rows draw alike.

const std = @import("std");

pub const Generators = struct {
    /// A generator's state as the digest reads it: its words little endian, the rest zero.
    pub const State = [32]u8;

    /// How a generator's state is read.
    pub const Generator = struct {
        context: *anyopaque,
        save: *const fn (*anyopaque) State,

        pub fn init(comptime Context: type, context: *Context, comptime read: fn (*const Context) State) Generator {
            const Adapter = struct {
                fn saving(raw: *anyopaque) State {
                    return read(@ptrCast(@alignCast(raw)));
                }
            };
            return .{ .context = context, .save = Adapter.saving };
        }

        /// std.Random.DefaultPrng.
        pub fn xoshiro(generator: *std.Random.Xoshiro256) Generator {
            return .init(std.Random.Xoshiro256, generator, saveXoshiro);
        }

        fn saveXoshiro(generator: *const std.Random.Xoshiro256) State {
            var state: State = undefined;
            for (generator.s, 0..) |word, index| std.mem.writeInt(u64, state[index * 8 ..][0..8], word, .little);
            return state;
        }
    };

    pub const name_max = 64;
    const kept_max = 64;

    const Kept = struct { name: []const u8, generator: Generator };

    kept: [kept_max]Kept = undefined,
    count: usize = 0,

    /// Keeps a generator for the digest, under a name of its own.
    pub fn keep(self: *Generators, name: []const u8, generator: Generator) !void {
        if (name.len == 0 or name.len > name_max) return error.InvalidGeneratorName;
        for (self.kept[0..self.count]) |kept| if (std.mem.eql(u8, kept.name, name)) return error.DuplicateGenerator;
        if (self.count == kept_max) return error.TooManyGenerators;
        self.kept[self.count] = .{ .name = name, .generator = generator };
        self.count += 1;
    }

    /// Every generator kept, in the order they were.
    pub fn digest(self: *Generators) anyerror!u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (self.kept[0..self.count]) |kept| {
            hasher.update(kept.name);
            hasher.update(&kept.generator.save(kept.generator.context));
        }
        return hasher.final();
    }
};

test "generators are kept once under each name, and their digest follows their draws" {
    var generators: Generators = .{};
    var random: std.Random.DefaultPrng = .init(42);
    try generators.keep("test.random", .xoshiro(&random));
    try std.testing.expectError(error.DuplicateGenerator, generators.keep("test.random", .xoshiro(&random)));
    const before = try generators.digest();
    _ = random.random().int(u64);
    try std.testing.expect(before != try generators.digest());
}
