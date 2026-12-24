//! What the keeper's tests share: two tables on a store, a model of what they hold, and rows
//! written to both.
const std = @import("std");
const records = @import("records");
const storage = @import("storage");

const testing = std.testing;
const Keeper = records.Keeper;
const DeterministicIo = storage.system.DeterministicIo;
const SimulatedDisk = storage.system.SimulatedDisk;

pub const keys = 400;

/// What the tables should hold: a row's value is its key's number and a count, none while gone.
pub const Model = struct {
    values: [2][keys]?u32 = @splat(@splat(null)),
};

pub fn keyOf(buffer: *[8]u8, number: usize) []const u8 {
    std.mem.writeInt(u64, buffer, number, .big);
    return buffer;
}

pub fn valueOf(buffer: *[2048]u8, number: usize, count: u32) []const u8 {
    // Rows of every size: some in the leaf, some in pages of their own.
    const length = 8 + (number * 37 + count) % 2000;
    std.mem.writeInt(u64, buffer[0..8], number << 32 | count, .little);
    @memset(buffer[8..length], @truncate(count));
    return buffer[0..length];
}

/// Each table holds exactly the model's rows, read in one scan: nothing missing, nothing more.
pub fn expectHolds(tables: *const [2]records.Table, model: *const Model) !void {
    const batch = 16;
    var key_bytes: [batch][8]u8 = undefined;
    var value_bytes: [batch][2048]u8 = undefined;
    var entries: [batch]records.ScanEntry = undefined;
    for (&entries, &key_bytes, &value_bytes) |*entry, *key, *value| entry.* = .{ .key = key, .value = value };
    for (tables, &model.values) |table, *values| {
        var after: [8]u8 = undefined;
        var cursor: records.ScanCursor = .{ .after = &after };
        // The next key that may be in the table: those before it were seen or are gone.
        var next: usize = 0;
        while (true) {
            const result = try table.scan(&cursor, &entries);
            for (entries[0..result.count]) |entry| {
                try testing.expectEqual(8, entry.key_len);
                const number = std.mem.readInt(u64, entry.key[0..8], .big);
                try testing.expect(number >= next and number < keys);
                for (values[next..number]) |gone| try testing.expectEqual(null, gone);
                var wanted: [2048]u8 = undefined;
                const count = values[number] orelse return error.TestUnexpectedResult;
                try testing.expectEqualSlices(u8, valueOf(&wanted, number, count), entry.value[0..entry.value_len]);
                next = number + 1;
            }
            if (!result.more) break;
        }
        for (values[next..]) |gone| try testing.expectEqual(null, gone);
    }
}

/// Each file as it is now, one after another, onto another disk: as a copy made while the server
/// runs would find them.
pub fn copyFiles(from: std.Io, to: std.Io) !void {
    const directory = try std.Io.Dir.cwd().openDir(from, ".", .{ .iterate = true });
    defer directory.close(from);
    var iterator = directory.iterate();
    while (try iterator.next(from)) |entry| {
        const source = try directory.openFile(from, entry.name, .{});
        defer source.close(from);
        const bytes = try testing.allocator.alloc(u8, @intCast((try source.stat(from)).size));
        defer testing.allocator.free(bytes);
        const read = try source.readPositionalAll(from, bytes, 0);
        const copy = try std.Io.Dir.cwd().createFile(to, entry.name, .{});
        defer copy.close(to);
        try copy.writePositionalAll(to, bytes[0..read], 0);
    }
}

pub const World = struct {
    arena: std.heap.ArenaAllocator,
    store: storage.Store,
    resources: *records.Resources,
    /// The store's own, when it runs on a simulated disk.
    store_resources: ?*storage.Resources,
    keeper: *Keeper,
    tables: [2]records.Table,

    pub fn open(self: *World, io: std.Io) !void {
        return self.openSized(io, 4096, 2 * 1024 * 1024);
    }

    pub fn openSized(self: *World, io: std.Io, wal_pages: u32, checkpoint_bytes: u64) !void {
        return self.openWith(io, .{ .wal_pages = wal_pages, .checkpoint_bytes = checkpoint_bytes });
    }

    pub const Options = struct {
        wal_pages: u32,
        checkpoint_bytes: u64,
        /// The store's I/O completing on the simulated disk, as it draws, not at once.
        simulated: ?*SimulatedDisk = null,
        damage: ?*storage.Damage = null,
    };

    pub fn openWith(self: *World, io: std.Io, options: Options) !void {
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        const allocator = self.arena.allocator();
        self.store_resources = if (options.simulated) |disk| try storage.Resources.init(allocator, io, .{ .io_mode = .standard, .simulated = disk }) else null;
        errdefer if (self.store_resources) |resources| resources.deinit();
        self.store = try storage.Store.init(allocator, io, .{ .path = "world", .io_mode = .standard, .resources = self.store_resources, .maximum_wal_pages = options.wal_pages, .checkpoint_bytes = options.checkpoint_bytes, .damage = options.damage });
        errdefer self.store.deinit();
        self.keeper = try Keeper.open(allocator, io, &self.store, .{ .ring_bytes = 1024 * 1024, .buffer_bytes = 512 });
        errdefer self.keeper.close();
        self.resources = try records.Resources.init(allocator, io, .{ .readers = 2, .writers = 1 });
        self.tables = .{ records.Table.init(try self.store.openSpace("first"), self.resources), records.Table.init(try self.store.openSpace("second"), self.resources) };
    }

    pub fn close(self: *World) void {
        self.keeper.close();
        self.resources.deinit();
        self.store.deinit();
        if (self.store_resources) |resources| resources.deinit();
        self.arena.deinit();
    }
};

pub fn write(tables: *const [2]records.Table, model: *Model, random: std.Random, count: *u32) !void {
    return writeRows(tables, model, random, count, 24);
}

/// One or two rows: a disk operation or two a tick, besides the commit.
pub fn writeFew(tables: *const [2]records.Table, model: *Model, random: std.Random, count: *u32) !void {
    return writeRows(tables, model, random, count, 2);
}

fn writeRows(tables: *const [2]records.Table, model: *Model, random: std.Random, count: *u32, most: usize) !void {
    const which = random.uintLessThan(usize, 2);
    var key_bytes: [24][8]u8 = undefined;
    var value_bytes: [24][2048]u8 = undefined;
    var writes: [24]records.Write = undefined;
    const size = 1 + random.uintLessThan(usize, most);
    for (writes[0..size], key_bytes[0..size], value_bytes[0..size]) |*entry, *key, *value| {
        const number = random.uintLessThan(usize, keys);
        count.* += 1;
        const gone = random.uintLessThan(u8, 5) == 0;
        model.values[which][number] = if (gone) null else count.*;
        entry.* = .{ .key = keyOf(key, number), .value = if (gone) null else valueOf(value, number, count.*) };
    }
    try tables[which].putBatch(writes[0..size]);
}

/// A world's disk part on a thread of its own, as a server runs it.
pub const Apart = struct {
    disk: records.Disk,
    parts: [1]loop.Part,
    loops: loop.Loops,

    const loop = storage.system.loop;

    pub fn start(self: *Apart, world: *World) !void {
        self.disk = .{ .keeper = world.keeper };
        self.parts = .{self.disk.part()};
        self.loops = .{ .io = world.store.io, .parts = &self.parts };
        try self.disk.start(true);
        try self.loops.start();
    }

    /// The keeper is its caller's to step or stop.
    pub fn stop(self: *Apart) void {
        self.loops.rest(null) catch {};
    }
};
