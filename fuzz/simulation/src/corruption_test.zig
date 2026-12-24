//! A world stopped cleanly, then one byte flipped inside a checksummed block of one of its files.
//! Damage to what the world is made of stops the server: opening fails, names the file and writes
//! nothing, for the operator to restore it from a backup. A derived file is made again instead.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const lightning_rod = @import("lightning_rod");
const Server = fuzz.Server;
const server = fuzz.server;
const vanilla = fuzz.vanilla;
const storage = lightning_rod.storage;
const DeterministicIo = storage.system.DeterministicIo;

const directory = "corrupt";
const path = directory ++ "/world";
const header_bytes = 64;
const frame_bytes = 32 + 4096;
/// The world's files, with room for more than the four a clean stop leaves.
const files_max = 8;

/// The crash fuzzer's server, one thread, the keeper stepped after each tick.
fn setup(damage: ?*storage.Damage) server.Setup {
    return .{ .view_distance = 8, .simulation_distance = 7, .stream = true, .stepped = true, .damage = damage };
}

fn tick(running: *Server, counters: *[3]u64, index: usize) !void {
    const chunks = running.simulation.get(vanilla.WorldBlocks).deps.chunks;
    while (try chunks.generation.processBatch(running.io) != 0) try chunks.poll();
    try chunks.poll();
    try server.advance(running.simulation, running.service, running.handles[0..1], running.payloads[index % 2], .idle, &counters[0], &counters[1], &counters[2]);
    try running.terrain.poll();
    while (running.keeper.step(64)) {}
    try running.keeper.check();
}

/// Every byte of every file in the world's directory, by name.
const Files = struct {
    names: [files_max][storage.system.SimulatedDisk.name_bytes_max]u8 = undefined,
    name_lens: [files_max]usize = @splat(0),
    contents: [files_max][]u8 = @splat(&.{}),
    count: usize = 0,

    fn read(allocator: std.mem.Allocator, io: std.Io) !Files {
        var self: Files = .{};
        errdefer self.deinit(allocator);
        const dir = try std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (self.count == files_max) return error.TooManyFiles;
            const file = try dir.openFile(io, entry.name, .{});
            defer file.close(io);
            const size: usize = @intCast((try file.stat(io)).size);
            const bytes = try allocator.alloc(u8, size);
            self.contents[self.count] = bytes;
            @memcpy(self.names[self.count][0..entry.name.len], entry.name);
            self.name_lens[self.count] = entry.name.len;
            self.count += 1;
            try std.testing.expectEqual(size, try file.readPositionalAll(io, bytes, 0));
        }
        return self;
    }

    fn deinit(self: *Files, allocator: std.mem.Allocator) void {
        for (self.contents[0..self.count]) |bytes| allocator.free(bytes);
        self.* = undefined;
    }

    fn name(self: *const Files, index: usize) []const u8 {
        return self.names[index][0..self.name_lens[index]];
    }

    fn find(self: *const Files, wanted: []const u8) ?[]const u8 {
        for (0..self.count) |index| if (std.mem.eql(u8, self.name(index), wanted)) return self.contents[index];
        return null;
    }

    /// The log's one segment, which an opening leaves alone after it.
    fn segment(self: *const Files) []const u8 {
        var found: ?[]const u8 = null;
        for (0..self.count) |index| if (std.mem.startsWith(u8, self.name(index), "world.log.")) {
            std.debug.assert(found == null);
            found = self.name(index);
        };
        return found.?;
    }

    fn expectEqual(self: *const Files, other: *const Files) !void {
        try std.testing.expectEqual(self.count, other.count);
        for (0..self.count) |index| try std.testing.expectEqualSlices(u8, self.contents[index], other.find(self.name(index)) orelse return error.FileGone);
    }
};

fn flip(io: std.Io, file: []const u8, offset: u64) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const opened = try std.Io.Dir.cwd().openFile(io, try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ directory, file }), .{ .mode = .read_write });
    defer opened.close(io);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try opened.readPositionalAll(io, &byte, offset));
    byte[0] ^= 0xff;
    try opened.writePositionalAll(io, &byte, offset);
}

/// After a log segment, the one a roll begins: of the same run, numbered next, beginning where it
/// ends, its header alone as a roll leaves it until the next commit.
fn follow(io: std.Io, segment: []const u8) !void {
    const prefix = "world.log.";
    const number = try std.fmt.parseInt(u64, segment[prefix.len..], 10);
    const dir = try std.Io.Dir.cwd().openDir(io, directory, .{});
    defer dir.close(io);
    var header: [header_bytes]u8 = undefined;
    const size = size: {
        const file = try dir.openFile(io, segment, .{});
        defer file.close(io);
        try std.testing.expectEqual(@as(usize, header_bytes), try file.readPositionalAll(io, &header, 0));
        break :size (try file.stat(io)).size;
    };
    const start = std.mem.readInt(u64, header[40..48], .little);
    std.mem.writeInt(u64, header[32..40], number + 1, .little);
    std.mem.writeInt(u64, header[40..48], start + size - header_bytes, .little);
    std.mem.writeInt(u64, header[56..64], std.hash.Wyhash.hash(0, header[0..56]), .little);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const file = try dir.createFile(io, try std.fmt.bufPrint(&buffer, "{s}{d:0>12}", .{ prefix, number + 1 }), .{});
    defer file.close(io);
    try file.writePositionalAll(io, &header, 0);
}

/// On a copy of the disk, its files as the stop left them, synced or not, as a restart without a
/// power cut finds them, a byte of a file flipped, after a roll begun past the log segment
/// `followed` if one is named: the server refuses to start, with the file named and every byte on
/// the disk as it was after the flip.
fn expectRefused(allocator: std.mem.Allocator, disk: *storage.system.SimulatedDisk, file: []const u8, offset: u64, blamed: []const u8, followed: ?[]const u8) !void {
    var copy: DeterministicIo = try .init(allocator, .{ .seed = 2, .disk = disk.image(.{ .mode = .persist, .power = false }) });
    defer copy.deinit();
    const io = copy.io();
    if (followed) |segment| try follow(io, segment);
    try flip(io, file, offset);
    var before = try Files.read(allocator, io);
    defer before.deinit(allocator);
    var damage: storage.Damage = .{};
    var running: Server = undefined;
    if (running.open(allocator, io, setup(&damage), 1, .idle, path, .fresh, false)) |_| {
        running.close();
        std.debug.print("{s} at {d}: the server started\n", .{ file, offset });
        return error.TestUnexpectedStart;
    } else |err| try std.testing.expectEqual(error.Corrupt, err);
    try std.testing.expectEqualStrings(blamed, damage.name() orelse return error.TestNothingNamed);
    var after = try Files.read(allocator, io);
    defer after.deinit(allocator);
    try before.expectEqual(&after);
}

test "a damaged world file stops the server, named, with nothing written, and a damaged cache is made again" {
    const allocator = std.testing.allocator;
    var deterministic: DeterministicIo = try .init(allocator, .{ .seed = 1 });
    defer deterministic.deinit();
    const io = deterministic.io();
    var counters: [3]u64 = @splat(0);
    {
        var running: Server = undefined;
        try running.open(allocator, io, setup(null), 1, .idle, path, .fresh, false);
        defer running.close();
        for (0..40) |index| try tick(&running, &counters, index);
    }
    var stopped = try Files.read(allocator, io);
    defer stopped.deinit(allocator);
    const wal = stopped.find("world.wal").?;
    const frames = (wal.len - header_bytes) / frame_bytes;
    try std.testing.expect(header_bytes + frames * frame_bytes == wal.len);
    // A clean stop leaves the world in the WAL: the database holds its header page alone.
    try std.testing.expectEqual(@as(usize, 4096), stopped.find("world").?.len);
    // The keeper's commit as it started, then its last as it stopped, which named the log segment
    // a stop leaves: the keeper is the last to write.
    var markers: [2]u64 = @splat(0);
    var commits: usize = 0;
    for (0..frames) |index| {
        const at = header_bytes + index * frame_bytes;
        if (!std.mem.eql(u8, wal[at..][0..8], "LRCOMMIT")) continue;
        markers = .{ markers[1], at };
        commits += 1;
    }
    try std.testing.expect(commits >= 3 and markers[0] > header_bytes);

    // The WAL's header, read first: its base commit, under its checksum.
    try expectRefused(allocator, deterministic.disk, "world.wal", 24, "world.wal", null);
    // A page in the WAL's first frame, read by recovery: what follows it looks torn, and the log
    // shows a keeper ran on what the store no longer holds.
    try expectRefused(allocator, deterministic.disk, "world.wal", header_bytes + 64 + 100, "world.wal", null);
    // The marker of the keeper's last commit: the store goes back to a commit whose log segment
    // was cut after it.
    try expectRefused(allocator, deterministic.disk, "world.wal", markers[0] + 64 + 100, "world.wal", null);
    // The marker of the last commit, the keeper's as it stopped: the store goes back to the commit
    // before, whose log segment the stop cut.
    try expectRefused(allocator, deterministic.disk, "world.wal", markers[1] + 64 + 100, "world.wal", null);

    // The cache is derived: damaged, it is replaced and the server starts.
    {
        var copy: DeterministicIo = try .init(allocator, .{ .seed = 2, .disk = deterministic.disk.image(.{ .mode = .persist, .power = false }) });
        defer copy.deinit();
        const copy_io = copy.io();
        try flip(copy_io, "world.cache", 100);
        var damage: storage.Damage = .{};
        {
            var running: Server = undefined;
            try running.open(allocator, copy_io, setup(&damage), 1, .idle, path, .fresh, false);
            defer running.close();
            for (0..4) |index| try tick(&running, &counters, index);
        }
        try std.testing.expectEqual(null, damage.name());
        var replaced = try Files.read(allocator, copy_io);
        defer replaced.deinit(allocator);
        // Made again from its header page on.
        const cache = replaced.find("world.cache").?;
        var flipped: [4096]u8 = stopped.find("world.cache").?[0..4096].*;
        flipped[100] ^= 0xff;
        try std.testing.expect(cache.len >= 4096 and !std.mem.eql(u8, cache[0..4096], &flipped));
        try std.testing.expectEqualStrings("LRPG", cache[0..4]);
    }

    // After a crash the log holds ticks the store does not, in the segment the store's control
    // names. A clean stop leaves it empty and unneeded.
    {
        var crashed: DeterministicIo = try .init(allocator, .{ .seed = 3, .disk = deterministic.disk.image(.{ .mode = .persist, .power = false }) });
        defer crashed.deinit();
        {
            var running: Server = undefined;
            try running.open(allocator, crashed.io(), setup(null), 1, .idle, path, .fresh, false);
            for (0..4) |index| tick(&running, &counters, index) catch |err| {
                running.crash();
                return err;
            };
            running.crash();
        }
        var files = try Files.read(allocator, crashed.io());
        defer files.deinit(allocator);
        const segment = files.segment();
        try std.testing.expect(files.find(segment).?.len > header_bytes);
        // Its header, read before any replay.
        try expectRefused(allocator, crashed.disk, segment, 40, segment, null);
        // A commit in it, with a segment of its run after it: the log rolled, which syncs the
        // segment whole before the next begins, so this is damage and not a tail a crash tore.
        try expectRefused(allocator, crashed.disk, segment, header_bytes + 8 + 2, segment, segment);
    }

    // Folded into the database, the WAL left with its header alone, the world is read from the
    // database's pages.
    var control: u64 = undefined;
    // The first bytes of a stored chunk group.
    var group: [64]u8 = undefined;
    var group_len: usize = 0;
    {
        var store = try storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard, .checkpoint_bytes = header_bytes });
        defer store.deinit();
        var rounds: usize = 0;
        while (try store.pollMaintenance(store.maintenanceBudget()) != .idle or store.end != header_bytes) : (rounds += 1) {
            if (rounds == 10_000) return error.TestCheckpointNeverEnded;
        }
        const space = try store.openSpace(lightning_rod.records.Keeper.space_name);
        control = @backingInt((try space.getRoot()).?);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const records = lightning_rod.records;
        const chunks = try store.openSpace("lightning_rod:chunks");
        // The chunk store's groups are the first table of its directory page, past the page's name.
        const groups: records.Table = .{ .space = chunks, .directory = (try chunks.getRoot()).?, .root_offset = 8, .resources = try records.Resources.init(arena.allocator(), io, .{ .readers = 1, .writers = 1 }) };
        var key: [64]u8 = undefined;
        var after: [64]u8 = undefined;
        var cursor: records.ScanCursor = .{ .after = &after };
        var first: [1]records.ScanEntry = .{.{ .key = &key, .value = try arena.allocator().alloc(u8, 1 << 20) }};
        try std.testing.expectEqual(@as(usize, 1), (try groups.scan(&cursor, &first)).count);
        group_len = @min(group.len, first[0].value_len);
        @memcpy(group[0..group_len], first[0].value[0..group_len]);
    }
    var folded = try Files.read(allocator, io);
    defer folded.deinit(allocator);
    try std.testing.expectEqual(@as(usize, header_bytes), folded.find("world.wal").?.len);
    try std.testing.expect(folded.find("world").?.len > (control + 1) * 4096 - 1);
    // The database's header page, the commit the WAL begins after.
    try expectRefused(allocator, deterministic.disk, "world", 60, "world", null);
    // The keeper's control page, the first page of a table opening reads.
    try expectRefused(allocator, deterministic.disk, "world", control * 4096 + 64, "world", null);

    // A chunk group's page, which opening does not read: the server starts, and stops with the file
    // named once terrain reads the group, which without its cache it does for the player's view.
    {
        const at = std.mem.indexOf(u8, folded.find("world").?, group[0..group_len]) orelse return error.GroupNotFound;
        var copy: DeterministicIo = try .init(allocator, .{ .seed = 4, .disk = deterministic.disk.image(.{ .mode = .persist, .power = false }) });
        defer copy.deinit();
        try flip(copy.io(), "world", at);
        try flip(copy.io(), "world.cache", 100);
        var damage: storage.Damage = .{};
        var running: Server = undefined;
        try running.open(allocator, copy.io(), setup(&damage), 1, .idle, path, .fresh, false);
        defer running.crash();
        const failed = for (0..40) |index| {
            tick(&running, &counters, index) catch |err| break err;
        } else return error.TestNothingFailed;
        try std.testing.expectEqual(error.Corrupt, running.keeper.causeOf(failed));
        try std.testing.expectEqualStrings("world", damage.name() orelse return error.TestNothingNamed);
    }
}
