//! One digest of all the simulation's state, made of the parts plugins register: two runs given
//! the same inputs agree on it every tick, and a checkpoint leaves it as it was.

const std = @import("std");

pub const Digests = struct {
    /// What a plugin's state hashes to, under a name that says where two runs part.
    pub const Part = struct {
        name: []const u8,
        context: *anyopaque,
        digest: *const fn (*anyopaque) anyerror!u64,

        pub fn init(comptime Context: type, context: *Context, name: []const u8, comptime hash: fn (*Context) anyerror!u64) Part {
            const Adapter = struct {
                fn run(raw: *anyopaque) anyerror!u64 {
                    return hash(@ptrCast(@alignCast(raw)));
                }
            };
            return .{ .name = name, .context = context, .digest = Adapter.run };
        }
    };

    pub const parts_max = 64;
    /// Each part's digest, in the order the parts registered.
    pub const Snapshot = [parts_max]u64;

    parts: [parts_max]Part = undefined,
    count: usize = 0,

    /// Startup only: a plugin's part, registered as it starts.
    pub fn register(self: *Digests, part: Part) !void {
        for (self.parts[0..self.count]) |other| if (std.mem.eql(u8, other.name, part.name)) return error.DuplicateDigest;
        if (self.count == parts_max) return error.TooManyDigests;
        self.parts[self.count] = part;
        self.count += 1;
    }

    pub fn registered(self: *const Digests) []const Part {
        return self.parts[0..self.count];
    }

    /// Takes each part's digest.
    pub fn take(self: *const Digests, snapshot: *Snapshot) !void {
        for (self.parts[0..self.count], snapshot[0..self.count]) |part, *value| value.* = try part.digest(part.context);
    }

    /// The parts of a snapshot together.
    pub fn combine(self: *const Digests, snapshot: *const Snapshot) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (self.parts[0..self.count], snapshot[0..self.count]) |part, value| {
            hasher.update(part.name);
            hasher.update(std.mem.asBytes(&value));
        }
        return hasher.final();
    }

    /// The whole state's digest.
    pub fn digest(self: *const Digests) !u64 {
        var snapshot: Snapshot = undefined;
        try self.take(&snapshot);
        return self.combine(&snapshot);
    }

    /// The first part whose digest is no longer what the snapshot took.
    pub fn differing(self: *const Digests, snapshot: *const Snapshot) !?[]const u8 {
        for (self.parts[0..self.count], snapshot[0..self.count]) |part, value| {
            if (try part.digest(part.context) != value) return part.name;
        }
        return null;
    }
};

test "the digest names the part that moved" {
    const Counter = struct {
        value: u64 = 0,
        fn digest(self: *@This()) anyerror!u64 {
            return self.value;
        }
    };
    var first: Counter = .{};
    var second: Counter = .{};
    var digests: Digests = .{};
    try digests.register(.init(Counter, &first, "first", Counter.digest));
    try digests.register(.init(Counter, &second, "second", Counter.digest));
    try std.testing.expectError(error.DuplicateDigest, digests.register(.init(Counter, &first, "first", Counter.digest)));
    var before: Digests.Snapshot = undefined;
    try digests.take(&before);
    const whole = try digests.digest();
    try std.testing.expectEqual(null, try digests.differing(&before));
    second.value = 3;
    try std.testing.expectEqualStrings("second", (try digests.differing(&before)).?);
    try std.testing.expect(whole != try digests.digest());
}
