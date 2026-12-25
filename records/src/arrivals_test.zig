const std = @import("std");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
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
        resources.arrivals[0] = &self.arrivals;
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

/// What a row is: its length and the byte it is made of.
const Value = struct { length: usize, byte: u8 };
fn valueOf(bytes: []const u8) !Value {
    const byte = if (bytes.len == 0) 0 else bytes[0];
    try std.testing.expect(std.mem.allEqual(u8, bytes, byte));
    return .{ .length = bytes.len, .byte = byte };
}

test "what arrives is what the table holds as it is taken, whatever is written, asked and let go of meanwhile" {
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
        var model: [subjects][lasts]?Value = @splat(@splat(null));
        var led: [subjects][2]?Value = @splat(@splat(null));
        const Asked = struct { number: u64, subject: usize };
        var asked: std.ArrayList(Asked) = .empty;
        const allocator = world.arena.allocator();
        const bytes = try allocator.alloc(u8, 9000);
        var next: usize = 0;
        for (0..400) |_| {
            for (0..random.uintLessThan(usize, 12)) |_| {
                const subject = random.uintLessThan(usize, subjects);
                const last = random.uintLessThan(usize, lasts);
                // Neighbours in the key, so that prefixes share pages and end between them.
                const uuid: u128 = subject + 1;
                if (random.uintLessThan(u8, 4) == 0) {
                    const lead = random.uintLessThan(usize, 2);
                    const byte = random.int(u8);
                    led[subject][lead] = .{ .length = 1, .byte = byte };
                    try world.led.put(&ledKey(([2]u8{ 1, 7 })[lead], uuid), &.{byte});
                } else if (random.uintLessThan(u8, 5) == 0) {
                    model[subject][last] = null;
                    try world.plain.put(&plainKey(uuid, @intCast(last)), null);
                } else {
                    // Some past what a page holds, kept in pages of their own.
                    const length = if (random.uintLessThan(u8, 20) == 0) random.uintLessThan(usize, bytes.len) else random.uintLessThan(usize, 60);
                    @memset(bytes[0..length], random.int(u8));
                    model[subject][last] = try valueOf(bytes[0..length]);
                    try world.plain.put(&plainKey(uuid, @intCast(last)), bytes[0..length]);
                }
            }
            for (0..random.uintLessThan(usize, 4)) |_| {
                const subject = random.uintLessThan(usize, subjects);
                const number = world.arrivals.ask(subject + 1) orelse break;
                try asked.append(allocator, .{ .number = number, .subject = subject });
            }
            try world.arrivals.send();
            for (0..random.uintLessThan(usize, 20)) |_| _ = world.keeper.?.step(1);
            try world.keeper.?.check();

            world.arrivals.take();
            const first = next;
            while (next < asked.items.len and world.arrivals.arrived(asked.items[next].number)) next += 1;
            for (asked.items[first..next]) |expected| {
                const uuid: u128 = expected.subject + 1;
                var rows = world.rows.rows(uuid, 0);
                var row = rows.next();
                for (model[expected.subject], 0..) |value, last| {
                    const wanted = value orelse continue;
                    try std.testing.expectEqualSlices(u8, &plainKey(uuid, @intCast(last)), row.?.key);
                    try std.testing.expectEqual(wanted, try valueOf(row.?.value));
                    row = rows.next();
                }
                try std.testing.expectEqual(null, row);
                for (led[expected.subject], 0..) |value, lead| {
                    const found = world.led_rows.row(uuid, lead);
                    try std.testing.expectEqual(value, if (found) |held| try valueOf(held) else null);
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

fn expectLateRowsStayBehind(world: *World, arriving: records.Arriving, subject: u128, keys: [3][]const u8) !void {
    // The keeper has taken none of it as the last is written: it puts each older row in with the
    // newer one already known to the answer on its way.
    try world.plain.put(keys[0], "older");
    try world.plain.put(keys[1], "older");
    try world.plain.put(keys[2], null);
    const number = world.arrivals.ask(subject).?;
    try world.arrivals.send();
    try world.plain.put(keys[0], "newer");
    try world.plain.put(keys[1], null);
    try world.plain.put(keys[2], "newer");
    // Taken as soon as it is answered, when the keeper has put in the older rows and not the newer.
    while (true) {
        try std.testing.expect(world.keeper.?.step(1));
        try world.keeper.?.check();
        world.arrivals.take();
        if (world.arrivals.arrived(number)) break;
        world.arrivals.release();
    }
    var rows = arriving.rows(subject, 0);
    for ([_][]const u8{ keys[0], keys[2] }) |key| {
        const row = rows.next().?;
        try std.testing.expectEqualSlices(u8, key, row.key);
        try std.testing.expectEqualStrings("newer", row.value);
    }
    try std.testing.expectEqual(null, rows.next());
    world.arrivals.release();
}

test "a player's row the keeper puts in late never covers one written after it" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var world: World = undefined;
    try world.init(io, 64 * 1024);
    defer world.deinit();
    try world.start(io);
    try expectLateRowsStayBehind(&world, world.rows, 5, .{ &plainKey(5, 0), &plainKey(5, 1), &plainKey(5, 2) });
}

test "a column's row the keeper puts in late never covers one written after it" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var world: World = undefined;
    try world.init(io, 64 * 1024);
    defer world.deinit();
    const columns = try world.arrivals.bring(world.plain, .column, &.{null});
    try world.start(io);
    const key = Arrivals.columnKey(1, -3, 5);
    try expectLateRowsStayBehind(&world, columns, Arrivals.column(1, -3, 5), .{ &(key ++ .{0}), &(key ++ .{1}), &(key ++ .{2}) });
}

test "a column written every tick while it is asked for comes as soon as a quiet one, with the last of it" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 3 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var world: World = undefined;
    try world.init(io, 64 * 1024);
    defer world.deinit();
    const columns = try world.arrivals.bring(world.plain, .column, &.{null});
    try world.start(io);
    const at = Arrivals.column(1, -3, 5);
    const quiet = Arrivals.column(1, -3, 6);
    _ = world.arrivals.ask(at).?;
    const last = world.arrivals.ask(quiet).?;
    try world.arrivals.send();
    try std.testing.expect(world.arrivals.coming(at) and !world.arrivals.coming(Arrivals.column(1, 5, -3)));
    for (0..200) |tick| {
        world.arrivals.take();
        try std.testing.expect(!world.arrivals.arrived(last));
        world.arrivals.release();
        // Its own rows, one of them removed again, and those of a column nobody asked for.
        for ([_][12]u8{ Arrivals.columnKey(1, -3, 5), Arrivals.columnKey(1, 5, -3) }) |column| {
            try world.plain.put(&(column ++ .{1}), &.{@intCast(tick)});
            try world.plain.put(&(column ++ .{2}), &.{9});
            try world.plain.put(&(column ++ .{2}), null);
        }
    }
    try world.step();
    world.arrivals.take();
    try std.testing.expect(world.arrivals.arrived(last) and !world.arrivals.coming(at));
    try std.testing.expectEqual(@as(@TypeOf(world.arrivals.columnOf(last)), .{ .world = 1, .x = -3, .z = 6 }), world.arrivals.columnOf(last));
    var rows = columns.rows(at, 0);
    try std.testing.expectEqualSlices(u8, &.{199}, rows.next().?.value);
    try std.testing.expectEqual(null, rows.next());
    var none = columns.rows(quiet, 0);
    try std.testing.expectEqual(null, none.next());
}

test "a pass over many tables reads each level of all their trees together" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 4 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var registry = try metrics.Registry.init(allocator, io, .{ .capacity = 64 });
    defer registry.deinit();
    // Hardly a page stays in memory, so what a pass goes to is read.
    const pages = try storage.Resources.init(allocator, io, .{ .cache_pages = 2, .io_mode = .standard });
    defer pages.deinit();
    var store: storage.Store = try .init(allocator, io, .{ .path = "pass", .io_mode = .standard, .resources = pages, .metrics = &registry });
    defer store.deinit();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var arrivals: Arrivals = try .init(arena.allocator(), 64, 8 * 1024 * 1024);
    const resources = try records.Resources.init(arena.allocator(), io, .{});
    resources.arrivals[0] = &arrivals;

    // Most subjects are not asked for, so that each one asked for lies in a leaf of its own.
    const Rows = struct {
        const between = 40;
        const asked = 64;

        fn count(table: usize, subject: usize) usize {
            // One has rows over many leaves, and every seventh none.
            if (subject == 5 * between and table == 3) return 400;
            return if (subject % (7 * between) == 0) 0 else 1 + (table + subject) % 2;
        }

        fn length(table: usize, subject: usize, row: usize) usize {
            // A few in pages of their own.
            return if (subject % (9 * between) == 0 and row == 0) 9000 + table else 40 + row % 90;
        }
    };
    var tables: [15]Table = undefined;
    var arriving: [tables.len]records.Arriving = undefined;
    const value = try arena.allocator().alloc(u8, 10000);
    var writes: std.ArrayList(records.Write) = .empty;
    for (&tables, &arriving, 0..) |*table, *rows, number| {
        var name: [16]u8 = undefined;
        table.* = .init(try store.openSpace(try std.fmt.bufPrint(&name, "table{d}", .{number})), resources);
        rows.* = try arrivals.bring(table.*, .uuid_big, &.{null});
        @memset(value, @intCast(number + 1));
        writes.clearRetainingCapacity();
        for (0..Rows.asked * Rows.between) |subject| for (0..Rows.count(number, subject)) |row| {
            const key = plainKey(subject, @intCast(row));
            try writes.append(arena.allocator(), .{ .key = try arena.allocator().dupe(u8, &key), .value = value[0..Rows.length(number, subject, row)] });
        };
        try table.putBatch(writes.items);
    }

    for (0..Rows.asked) |at| _ = arrivals.ask(at * Rows.between).?;
    const batches = store.read_batches.value();
    const read = store.read_pages.value();
    try arrivals.send();
    const submitted = store.read_batches.value() - batches;
    const wanted = store.read_pages.value() - read;
    // A level ends with a submission that may not be full, as do values in pages of their own.
    const levels = 4;
    try std.testing.expect(wanted > 64 * 8);
    try std.testing.expect(submitted <= wanted / storage.batch_size + levels);

    arrivals.take();
    for (arriving, 0..) |rows, number| for (0..Rows.asked) |at| {
        const subject = at * Rows.between;
        var each = rows.rows(subject, 0);
        for (0..Rows.count(number, subject)) |row| {
            const found = each.next().?;
            try std.testing.expectEqualSlices(u8, &plainKey(subject, @intCast(row)), found.key);
            try std.testing.expectEqual(Value{ .length = Rows.length(number, subject, row), .byte = @intCast(number + 1) }, try valueOf(found.value));
        }
        try std.testing.expectEqual(null, each.next());
    };
    arrivals.release();
}
