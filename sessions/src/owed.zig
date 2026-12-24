//! What connections behind are still to be given: for each its packets' places in the output log, in
//! order. A network thread's own, in runs of a machine page that go from one connection to another.

const std = @import("std");
const system = @import("system");
const output_log = @import("output_log.zig");

const assert = std.debug.assert;
const Reserved = system.Reserved;
const Short = output_log.Short;

pub const Owed = struct {
    const none = std.math.maxInt(u32);
    const Run = extern struct {
        const room = 4096 / @sizeOf(Short) - 1;
        next: u32,
        places: [room]Short,
    };
    /// Its first run and its last, how much of the one was given and how much of the other is used, and
    /// how many runs it has.
    const Queue = struct { first: u32 = none, last: u32 = none, given: u32 = 0, used: u32 = Run.room, runs: u32 = 0 };

    /// Never written past the most used at once.
    runs: []Run,
    used: u32 = 0,
    /// Given back, chained.
    spare: u32 = none,
    queues: []Queue,

    /// For each connection room for as many of the smallest packets as the log keeps memory for it
    /// to be behind by. One owed more has what others leave.
    pub fn init(allocator: std.mem.Allocator, connections: usize, packet_max: usize) !Owed {
        const each = std.math.divCeil(usize, packet_max / output_log.packet_bytes_min, Run.room) catch unreachable;
        const queues = try allocator.alloc(Queue, connections);
        errdefer allocator.free(queues);
        @memset(queues, .{});
        return .{ .queues = queues, .runs = try Reserved(Run).places(allocator, try std.math.mul(usize, connections, each + 1)) };
    }

    pub fn deinit(self: *Owed, allocator: std.mem.Allocator) void {
        Reserved(Run).release(allocator, self.runs);
        allocator.free(self.queues);
        self.* = undefined;
    }

    pub fn memoryBytes(self: *const Owed) usize {
        return std.mem.sliceAsBytes(self.runs).len + std.mem.sliceAsBytes(self.queues).len;
    }

    /// One more, or false with no room for it.
    pub fn add(self: *Owed, connection: usize, place: Short) bool {
        const queue = &self.queues[connection];
        if (queue.used == Run.room) {
            const run = self.take() orelse return false;
            if (queue.first == none) queue.first = run else self.runs[queue.last].next = run;
            queue.last = run;
            queue.runs += 1;
            queue.used = 0;
        }
        self.runs[queue.last].places[queue.used] = place;
        queue.used += 1;
        return true;
    }

    /// Whoever is owed the most, in runs.
    pub fn most(self: *const Owed) usize {
        var found: usize = 0;
        for (self.queues, 0..) |*queue, connection| {
            if (queue.runs > self.queues[found].runs) found = connection;
        }
        return found;
    }

    /// The oldest.
    pub fn first(self: *const Owed, connection: usize) ?Short {
        const queue = &self.queues[connection];
        return if (queue.first == none) null else self.runs[queue.first].places[queue.given];
    }

    /// The oldest was given.
    pub fn drop(self: *Owed, connection: usize) void {
        const queue = &self.queues[connection];
        assert(queue.first != none);
        queue.given += 1;
        if (queue.first == queue.last and queue.given == queue.used) return self.clear(connection);
        if (queue.given < Run.room) return;
        const run = queue.first;
        queue.first = self.runs[run].next;
        queue.runs -= 1;
        queue.given = 0;
        self.give(run);
    }

    pub fn clear(self: *Owed, connection: usize) void {
        const queue = &self.queues[connection];
        while (queue.first != none) {
            const run = queue.first;
            queue.first = if (run == queue.last) none else self.runs[run].next;
            self.give(run);
        }
        queue.* = .{};
    }

    fn take(self: *Owed) ?u32 {
        if (self.spare != none) {
            const run = self.spare;
            self.spare = self.runs[run].next;
            return run;
        }
        if (self.used == self.runs.len) return null;
        self.used += 1;
        return self.used - 1;
    }

    fn give(self: *Owed, run: u32) void {
        self.runs[run].next = self.spare;
        self.spare = run;
    }
};

test "each connection is owed its own in order, and what is given makes room for others" {
    const allocator = std.testing.allocator;
    const connections = 5;
    var owed: Owed = try .init(allocator, connections, 3 * 1023 * output_log.packet_bytes_min);
    defer owed.deinit(allocator);
    try std.testing.expectEqual(connections * 4, owed.runs.len);
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var added: [connections]u32 = @splat(0);
    var given: [connections]u32 = @splat(0);
    var refused: usize = 0;
    for (0..4000) |_| {
        const connection = random.uintLessThan(usize, connections);
        for (0..random.uintLessThan(usize, 700)) |_| {
            if (!owed.add(connection, added[connection])) {
                refused += 1;
                for (owed.queues) |*queue| try std.testing.expect(queue.runs <= owed.queues[owed.most()].runs);
                break;
            }
            added[connection] += 1;
        }
        const reader = random.uintLessThan(usize, connections);
        for (0..random.uintLessThan(usize, 700)) |_| {
            const place = owed.first(reader) orelse break;
            try std.testing.expectEqual(given[reader], place);
            owed.drop(reader);
            given[reader] += 1;
        } else continue;
        try std.testing.expectEqual(added[reader], given[reader]);
        // Now and then one goes with what it was owed.
        if (random.uintLessThan(u8, 20) == 0) {
            owed.clear(connection);
            given[connection] = added[connection];
        }
    }
    try std.testing.expect(refused > 0);
    for (0..connections) |connection| owed.clear(connection);
    // Every run is there again.
    var spare: usize = 0;
    var run = owed.spare;
    while (run != Owed.none) : (run = owed.runs[run].next) spare += 1;
    try std.testing.expectEqual(owed.used, spare);
}
