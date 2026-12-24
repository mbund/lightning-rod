const std = @import("std");
const storage = @import("storage");
const records = @import("records");
const DeterministicIo = storage.system.DeterministicIo;
const Arrivals = records.Arrivals;
const Table = records.Table;

/// A store whose keeper the test steps, and two tables whose rows come with a player.
const World = struct {
    arena: std.heap.ArenaAllocator,
    store: storage.Store,
    keeper: ?*records.Keeper = null,
    arrivals: Arrivals,
    plain: Table,
    led: Table,
    rows: records.Arriving,
    led_rows: records.Arriving,

    fn init(self: *World, io: std.Io, bytes: usize) !void {
        self.* = .{
            .arena = .init(std.testing.allocator),
            .store = try .init(std.testing.allocator, io, .{ .path = "arrivals", .io_mode = .standard }),
            .arrivals = undefined,
            .plain = undefined,
            .led = undefined,
            .rows = undefined,
            .led_rows = undefined,
        };
        const allocator = self.arena.allocator();
        self.arrivals = try .init(allocator, 256, bytes);
        const resources = try records.Resources.init(allocator, io, .{});
        self.plain = .init(try self.store.openSpace("plain"), resources);
        self.led = .init(try self.store.openSpace("led"), resources);
        self.rows = try self.arrivals.bring(self.plain, .uuid_big, &.{null});
        self.led_rows = try self.arrivals.bring(self.led, .uuid_little, &.{ 1, 7 });
    }

    fn start(self: *World, io: std.Io) !void {
        self.keeper = try .open(self.arena.allocator(), io, &self.store, .{ .ring_bytes = 1024 * 1024 });
        try self.keeper.?.start();
    }

    fn deinit(self: *World) void {
        if (self.keeper) |keeper| {
            keeper.stop();
            keeper.close();
        }
        self.store.deinit();
        self.arena.deinit();
    }

    /// Everything the keeper can do now.
    fn step(self: *World) !void {
        while (self.keeper.?.step(1)) {}
        try self.keeper.?.check();
    }
};

fn plainKey(subject: u128, last: u16) [18]u8 {
    var key: [18]u8 = undefined;
    std.mem.writeInt(u128, key[0..16], subject, .big);
    std.mem.writeInt(u16, key[16..18], last, .big);
    return key;
}

fn ledKey(lead: u8, subject: u128) [17]u8 {
    var key: [17]u8 = undefined;
    key[0] = lead;
    std.mem.writeInt(u128, key[1..17], subject, .little);
    return key;
}

/// What a row was at a time, none for one that is not there: its length and the byte it is made of.
const Value = struct { length: usize, byte: u8 };
const History = struct {
    values: std.ArrayList(struct { time: usize, value: ?Value }) = .empty,

    fn add(self: *History, allocator: std.mem.Allocator, time: usize, value: ?Value) !void {
        try self.values.append(allocator, .{ .time = time, .value = value });
    }

    /// Whether the row was this at some time since `from`.
    fn was(self: *const History, value: ?Value, from: usize) bool {
        var index = self.values.items.len;
        while (index > 0) {
            index -= 1;
            const then = self.values.items[index];
            if (std.meta.eql(then.value, value)) return true;
            if (then.time <= from) return false;
        }
        return value == null;
    }
};

fn valueOf(bytes: []const u8) !Value {
    const byte = if (bytes.len == 0) 0 else bytes[0];
    try std.testing.expect(std.mem.allEqual(u8, bytes, byte));
    return .{ .length = bytes.len, .byte = byte };
}

test "what arrives holds all that was written before the ask, whatever is written, asked and let go of meanwhile" {
    for (0..24) |seed| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = seed });
        defer deterministic.deinit();
        const io = deterministic.io();
        var world: World = undefined;
        // Room for a few subjects at once, so that answers wait for ticks to end and the ring goes round.
        try world.init(io, 64 * 1024);
        defer world.deinit();
        try world.start(io);
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();

        const subjects = 24;
        const lasts = 40;
        var model: [subjects][lasts]History = @splat(@splat(.{}));
        var led: [subjects][2]History = @splat(@splat(.{}));
        const Asked = struct { number: u64, subject: usize, time: usize };
        var asked: std.ArrayList(Asked) = .empty;
        const allocator = world.arena.allocator();
        const bytes = try allocator.alloc(u8, 9000);
        var next: usize = 0;
        for (1..400) |time| {
            for (0..random.uintLessThan(usize, 12)) |_| {
                const subject = random.uintLessThan(usize, subjects);
                const last = random.uintLessThan(usize, lasts);
                // Neighbours in the key, so that prefixes share pages and end between them.
                const uuid: u128 = subject + 1;
                if (random.uintLessThan(u8, 4) == 0) {
                    const lead = random.uintLessThan(usize, 2);
                    const byte = random.int(u8);
                    try led[subject][lead].add(allocator, time, .{ .length = 1, .byte = byte });
                    try world.led.put(&ledKey(([2]u8{ 1, 7 })[lead], uuid), &.{byte});
                } else if (random.uintLessThan(u8, 5) == 0) {
                    try model[subject][last].add(allocator, time, null);
                    try world.plain.put(&plainKey(uuid, @intCast(last)), null);
                } else {
                    // Some past what a page holds, kept in pages of their own.
                    const length = if (random.uintLessThan(u8, 20) == 0) random.uintLessThan(usize, bytes.len) else random.uintLessThan(usize, 60);
                    @memset(bytes[0..length], random.int(u8));
                    try model[subject][last].add(allocator, time, try valueOf(bytes[0..length]));
                    try world.plain.put(&plainKey(uuid, @intCast(last)), bytes[0..length]);
                }
            }
            for (0..random.uintLessThan(usize, 4)) |_| {
                const subject = random.uintLessThan(usize, subjects);
                const number = world.arrivals.ask(subject + 1) orelse break;
                try asked.append(allocator, .{ .number = number, .subject = subject, .time = time });
            }
            try world.arrivals.send();
            for (0..random.uintLessThan(usize, 20)) |_| _ = world.keeper.?.step(1);
            try world.keeper.?.check();

            world.arrivals.take();
            const first = next;
            while (next < asked.items.len and world.arrivals.arrived(asked.items[next].number)) next += 1;
            // The last ask for a subject is the one read.
            for (asked.items[first..next], first..) |expected, at| {
                const later = for (asked.items[at + 1 .. next]) |other| {
                    if (other.subject == expected.subject) break true;
                } else false;
                if (later) continue;
                const uuid: u128 = expected.subject + 1;
                var rows = world.rows.rows(uuid, 0);
                var row = rows.next();
                for (&model[expected.subject], 0..) |*history, last| {
                    const here = if (row) |found| std.mem.eql(u8, found.key, &plainKey(uuid, @intCast(last))) else false;
                    try std.testing.expect(history.was(if (here) try valueOf(row.?.value) else null, expected.time));
                    if (here) row = rows.next();
                }
                try std.testing.expectEqual(null, row);
                for (&led[expected.subject], 0..) |*history, lead| {
                    const found = world.led_rows.row(uuid, lead);
                    try std.testing.expect(history.was(if (found) |value| try valueOf(value) else null, expected.time));
                }
            }
            world.arrivals.release();
        }
        // All that was asked for comes, as ticks end.
        while (next < asked.items.len) {
            try world.step();
            world.arrivals.take();
            const before = next;
            while (next < asked.items.len and world.arrivals.arrived(asked.items[next].number)) next += 1;
            try std.testing.expect(next > before);
            world.arrivals.release();
        }
    }
}

test "a tick asks for no more than there is room for, and what waits comes as ticks end" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 1 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var world: World = undefined;
    try world.init(io, 64 * 1024);
    defer world.deinit();
    try world.start(io);
    const value: [2000]u8 = @splat(3);
    for (0..300) |subject| try world.plain.put(&plainKey(subject, 0), &value);
    for (0..256) |subject| try std.testing.expectEqual(subject, world.arrivals.ask(subject).?);
    try std.testing.expectEqual(null, world.arrivals.ask(256));
    try world.arrivals.send();
    var ticks: usize = 0;
    while (!world.arrivals.arrived(255)) : (ticks += 1) {
        try world.step();
        world.arrivals.take();
        world.arrivals.release();
    }
    // 32 of them fill the ring, and a full pass is read while there is room for half of one.
    try std.testing.expect(ticks >= 8 and ticks <= 16);
    try std.testing.expect(world.arrivals.ask(256) != null);
}

test "a server that starts has the rows of any number of subjects at once" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 3 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var world: World = undefined;
    try world.init(io, 16 * 1024);
    defer world.deinit();
    var subjects: [1000]u128 = undefined;
    for (&subjects, 0..) |*subject, at| {
        subject.* = 1000 - at;
        const value: [1000]u8 = @splat(@truncate(at));
        try world.plain.put(&plainKey(subject.*, 0), &value);
    }
    try world.arrivals.askAtStart(&subjects);
    try world.start(io);
    world.arrivals.take();
    try std.testing.expect(world.arrivals.arrived(999));
    for (subjects, 0..) |subject, at| {
        const value: [1000]u8 = @splat(@truncate(at));
        var rows = world.rows.rows(subject, 0);
        try std.testing.expectEqualSlices(u8, &value, rows.next().?.value);
        try std.testing.expectEqual(null, rows.next());
    }
    world.arrivals.release();
    // From then on it goes on as ever.
    const number = world.arrivals.ask(7).?;
    try world.arrivals.send();
    try world.step();
    world.arrivals.take();
    try std.testing.expect(world.arrivals.arrived(number));
}

test "a subject with more rows than there is room for stops the server" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 2 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var world: World = undefined;
    try world.init(io, 16 * 1024);
    defer world.deinit();
    const value: [6000]u8 = @splat(3);
    for (0..3) |last| try world.plain.put(&plainKey(5, @intCast(last)), &value);
    // With no keeper, an ask is answered at once.
    try world.arrivals.now(4);
    var none = world.rows.rows(4, 0);
    try std.testing.expectEqual(null, none.next());
    world.arrivals.release();
    std.testing.log_level = .err;
    try std.testing.expectError(error.NoSpace, world.arrivals.now(5));
}
