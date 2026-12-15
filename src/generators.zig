//! The random generators plugins draw from, kept by the simulation: written at each checkpoint
//! and read back as it starts, so a restart draws where the last run left off. Vanilla seeds its
//! own anew at each start, which no player sees, and a replay needs them as they were.

const std = @import("std");
const storage = @import("storage");
const records = @import("records");

const assert = std.debug.assert;

pub const Generators = struct {
    /// A generator's state as it is saved: its words little endian, the rest zero.
    pub const State = [32]u8;

    /// How a generator's state is read and set again.
    pub const Generator = struct {
        context: *anyopaque,
        save: *const fn (*anyopaque) State,
        load: *const fn (*anyopaque, *const State) error{CorruptGenerator}!void,

        pub fn init(comptime Context: type, context: *Context, comptime read: fn (*const Context) State, comptime set: fn (*Context, *const State) error{CorruptGenerator}!void) Generator {
            const Adapter = struct {
                fn saving(raw: *anyopaque) State {
                    return read(@ptrCast(@alignCast(raw)));
                }
                fn loading(raw: *anyopaque, state: *const State) error{CorruptGenerator}!void {
                    return set(@ptrCast(@alignCast(raw)), state);
                }
            };
            return .{ .context = context, .save = Adapter.saving, .load = Adapter.loading };
        }

        /// std.Random.DefaultPrng.
        pub fn xoshiro(generator: *std.Random.Xoshiro256) Generator {
            return .init(std.Random.Xoshiro256, generator, saveXoshiro, loadXoshiro);
        }

        fn saveXoshiro(generator: *const std.Random.Xoshiro256) State {
            var state: State = undefined;
            for (generator.s, 0..) |word, index| std.mem.writeInt(u64, state[index * 8 ..][0..8], word, .little);
            return state;
        }

        fn loadXoshiro(generator: *std.Random.Xoshiro256, state: *const State) error{CorruptGenerator}!void {
            for (&generator.s, 0..) |*word, index| word.* = std.mem.readInt(u64, state[index * 8 ..][0..8], .little);
            if (generator.s[0] | generator.s[1] | generator.s[2] | generator.s[3] == 0) return error.CorruptGenerator;
        }
    };

    pub const name_max = 64;
    const kept_max = 64;
    /// Each generator's name, its length first, then its state.
    const record_max = kept_max * (1 + name_max + @sizeOf(State));

    const Kept = struct { name: []const u8, generator: Generator };
    const Entry = struct { name: []const u8, state: *const State };

    kept: [kept_max]Kept = undefined,
    count: usize = 0,
    /// What was read as the simulation started, then what the last checkpoint wrote.
    record: [record_max]u8 = undefined,
    record_len: usize = 0,

    /// Reads what the last checkpoint wrote, before any generator is kept.
    pub fn load(self: *Generators, space: storage.Space) !void {
        assert(self.count == 0);
        self.record_len = try records.Value.init(space).read(&self.record) orelse 0;
        var walk: Walk = .{ .record = self.record[0..self.record_len] };
        while (try walk.next()) |_| {}
    }

    /// Keeps a generator: set to where it was saved under its name, if it was, and saved from here.
    pub fn keep(self: *Generators, name: []const u8, generator: Generator) !void {
        if (name.len == 0 or name.len > name_max) return error.InvalidGeneratorName;
        for (self.kept[0..self.count]) |kept| if (std.mem.eql(u8, kept.name, name)) return error.DuplicateGenerator;
        if (self.count == kept_max) return error.TooManyGenerators;
        var walk: Walk = .{ .record = self.record[0..self.record_len] };
        while (try walk.next()) |entry| if (std.mem.eql(u8, entry.name, name)) try generator.load(generator.context, entry.state);
        self.kept[self.count] = .{ .name = name, .generator = generator };
        self.count += 1;
    }

    /// Writes every generator kept, unless none moved since the last write.
    pub fn checkpoint(self: *Generators, space: storage.Space) !void {
        var record: [record_max]u8 = undefined;
        var length: usize = 0;
        for (self.kept[0..self.count]) |kept| {
            record[length] = @intCast(kept.name.len);
            @memcpy(record[length + 1 ..][0..kept.name.len], kept.name);
            length += 1 + kept.name.len;
            record[length..][0..@sizeOf(State)].* = kept.generator.save(kept.generator.context);
            length += @sizeOf(State);
        }
        if (std.mem.eql(u8, record[0..length], self.record[0..self.record_len])) return;
        try records.Value.init(space).write(record[0..length]);
        @memcpy(self.record[0..length], record[0..length]);
        self.record_len = length;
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

    const Walk = struct {
        record: []const u8,
        at: usize = 0,

        fn next(self: *Walk) !?Entry {
            if (self.at == self.record.len) return null;
            const length = self.record[self.at];
            if (length == 0 or length > name_max or self.record.len - self.at < 1 + length + @sizeOf(State)) return error.CorruptGenerator;
            const entry: Entry = .{ .name = self.record[self.at + 1 ..][0..length], .state = self.record[self.at + 1 + length ..][0..@sizeOf(State)] };
            self.at += 1 + length + @sizeOf(State);
            return entry;
        }
    };
};

test "generators resume where the last checkpoint left them" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/generators", .{directory.sub_path});
    const options: storage.Store.Options = .{ .path = path, .maximum_wal_pages = 128 };
    var expected: [8]u64 = undefined;
    {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, options);
        defer store.deinit();
        const space = try store.openSpace("generators");
        var generators: Generators = .{};
        try generators.load(space);
        var random: std.Random.DefaultPrng = .init(42);
        try generators.keep("test.random", .xoshiro(&random));
        try std.testing.expectError(error.DuplicateGenerator, generators.keep("test.random", .xoshiro(&random)));
        for (0..25) |_| _ = random.random().int(u64);
        try generators.checkpoint(space);
        try store.waitDurable(try store.commit(1));
        try generators.checkpoint(space);
        try std.testing.expect(!store.hasWrites());
        for (&expected) |*value| value.* = random.random().int(u64);
    }
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, options);
    defer store.deinit();
    var generators: Generators = .{};
    try generators.load(try store.openSpace("generators"));
    var resumed: std.Random.DefaultPrng = .init(0);
    try generators.keep("test.random", .xoshiro(&resumed));
    for (expected) |value| try std.testing.expectEqual(value, resumed.random().int(u64));
}
