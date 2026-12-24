//! The log: every row written, in order, in files beside the world. A marker ends each commit, and
//! what is before a marker that was synced is durable. Rows are whole values, so applying one
//! twice does no harm, and whoever has the rows since a place can bring a copy up to date.
//!
//! The files are segments, each begun at a commit with everything needed to read it alone. A run is
//! one opening of the log. Positions only rise and runs only rise, so what a crash took back is
//! never mistaken for what came after.
//!
//! An entry is a length, a kind and its bytes. The hash in a marker covers every byte since the
//! marker before it.

const std = @import("std");
const storage = @import("storage");
const metrics = @import("metrics");

const assert = std.debug.assert;

pub const Position = u64;

pub const header_bytes = 64;
pub const entry_header_bytes = 8;
const magic = "LRLOG001";

pub const Kind = enum(u32) { define = 1, rows = 2, commit = 3, _ };

/// Names a table in the entries after it: where in the store its rows live.
pub const Definition = extern struct {
    number: u32,
    space: u32,
    /// The scope the space is under, none while zero.
    root_space: u32,
    root_offset: u32,
    root_page: u64,
    directory: u64,
    offset: u32,
    /// Keeps the bytes defined.
    padding: u32 = 0,
};

pub const Commit = extern struct { tick: u64, run: u64, hash: u64 };

pub const default_buffer_bytes = 256 * 1024;

pub const Log = struct {
    io: std.Io,
    directory: std.Io.Dir,
    /// The world's file name, which segments' names begin with.
    name: []const u8,
    identity: [16]u8,
    run: u64,
    file: std.Io.File,
    /// The number of the segment written, and the oldest kept.
    segment: u64,
    oldest: u64,
    /// Where the segment begins and how much of it is written, the buffer not counted.
    start: Position,
    written: u64,
    buffer: []u8,
    buffered: usize = 0,
    hash: std.hash.Wyhash = .init(0),
    /// The segment written before the next began, open until it is synced whole and the next
    /// takes its name.
    ended: ?std.Io.File = null,
    /// Bytes of each kind of entry appended, headers counted, and files synced.
    counters: Counters = .{},

    pub const Counters = struct { define: metrics.Counter = .{}, rows: metrics.Counter = .{}, commit: metrics.Counter = .{}, fsyncs: metrics.Counter = .{} };

    const name_max = std.fs.max_path_bytes;

    fn segmentName(buffer: []u8, name: []const u8, number: u64) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}.log.{d:0>12}", .{ name, number }) catch unreachable;
    }

    /// The next segment's name until the one before it is whole: no reader takes it for one.
    fn nextName(buffer: []u8, name: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}.log.next", .{name}) catch unreachable;
    }

    /// The name of the file written now: the next segment's until it takes its own.
    pub fn fileName(self: *const Log, buffer: []u8) []const u8 {
        if (self.ended != null) return nextName(buffer, self.name);
        return segmentName(buffer, self.name, self.segment);
    }

    /// The name the next segment has until the one before is whole.
    pub fn nextFileName(self: *const Log, buffer: []u8) []const u8 {
        return nextName(buffer, self.name);
    }

    /// The name of the segment before the one written now.
    pub fn endedFileName(self: *const Log, buffer: []u8) []const u8 {
        return segmentName(buffer, self.name, self.segment - 1);
    }

    /// A new segment for a new run, after whatever is there. Its header is synced before it
    /// returns, so what is written after can be found.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, directory: std.Io.Dir, name: []const u8, identity: [16]u8, run: u64, number: u64, start: Position, buffer_bytes: usize) !Log {
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        const buffer = try allocator.alloc(u8, buffer_bytes);
        errdefer allocator.free(buffer);
        var self: Log = .{
            .io = io,
            .directory = directory,
            .name = owned_name,
            .identity = identity,
            .run = run,
            .file = undefined,
            .segment = number,
            .oldest = number,
            .start = start,
            .written = 0,
            .buffer = buffer,
        };
        // A next segment a crash left unnamed holds nothing recovery reads.
        var next: [name_max]u8 = undefined;
        directory.deleteFile(io, nextName(&next, name)) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        try self.begin();
        return self;
    }

    pub fn deinit(self: *Log, allocator: std.mem.Allocator) void {
        if (self.ended) |file| file.close(self.io);
        self.file.close(self.io);
        allocator.free(self.buffer);
        allocator.free(self.name);
        self.* = undefined;
    }

    fn begin(self: *Log) !void {
        var buffer: [name_max]u8 = undefined;
        const file = try self.directory.createFile(self.io, segmentName(&buffer, self.name, self.segment), .{ .read = true, .truncate = true });
        errdefer file.close(self.io);
        const header = encodeHeader(self.identity, self.run, self.segment, self.start);
        try file.writePositionalAll(self.io, &header, 0);
        try file.sync(self.io);
        try syncDirectory(self.io, self.directory);
        self.counters.fsyncs.add(2);
        self.file = file;
        self.written = header_bytes;
        self.buffered = 0;
        self.hash = .init(0);
    }

    /// Where the next byte goes.
    pub fn end(self: *const Log) Position {
        return self.start + self.written + self.buffered;
    }

    /// The segment ends, synced, and the next begins: a segment followed by one of its run is
    /// whole on the disk, so damage in it is never taken for a tail a crash tore. The ended one is
    /// closed once the next began: a roll that fails, as on a full disk, leaves the log with the
    /// segment it had, which its deinit closes, and no handle closed twice.
    pub fn roll(self: *Log) !void {
        assert(self.ended == null);
        try self.flush();
        try self.file.sync(self.io);
        self.counters.fsyncs.add(1);
        const ended = self.file;
        const segment = self.segment;
        const started = self.start;
        self.start = self.end();
        self.segment += 1;
        errdefer {
            self.segment = segment;
            self.start = started;
        }
        try self.begin();
        ended.close(self.io);
    }

    /// The roll's work with nothing waited on, between two commits: the next segment begins under
    /// a name no reader takes for one, and what is appended goes to it from here. It takes its
    /// name in `nameNext`, once the one that ended was synced whole, so a crash never finds a
    /// segment of a run after a torn one, as `roll` keeps it.
    pub fn beginNext(self: *Log) !void {
        assert(self.ended == null and self.buffered == 0);
        var buffer: [name_max]u8 = undefined;
        const file = try self.directory.createFile(self.io, nextName(&buffer, self.name), .{ .read = true, .truncate = true });
        errdefer file.close(self.io);
        const start = self.end();
        const header = encodeHeader(self.identity, self.run, self.segment + 1, start);
        try file.writePositionalAll(self.io, &header, 0);
        self.ended = self.file;
        self.file = file;
        self.segment += 1;
        self.start = start;
        self.written = header_bytes;
        self.hash = .init(0);
    }

    /// The segment that ended was synced whole: the next takes its name, and the ended one is
    /// closed. The name and the next's header are durable once that segment and the directory are
    /// synced, which the caller asks for.
    pub fn nameNext(self: *Log) !void {
        var from: [name_max]u8 = undefined;
        var to: [name_max]u8 = undefined;
        try self.directory.rename(nextName(&from, self.name), self.directory, segmentName(&to, self.name, self.segment), self.io);
        self.ended.?.close(self.io);
        self.ended = null;
    }

    /// The directory the segments are in, as a file to sync.
    pub fn directoryFile(self: *const Log) std.Io.File {
        return .{ .handle = self.directory.handle, .flags = .{ .nonblocking = false } };
    }

    /// Segments before one go: what they held is in the store, synced.
    pub fn cut(self: *Log, before: u64) !void {
        assert(before <= self.segment);
        while (self.oldest < before) : (self.oldest += 1) {
            var buffer: [name_max]u8 = undefined;
            self.directory.deleteFile(self.io, segmentName(&buffer, self.name, self.oldest)) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
    }

    /// Appends an entry whose bytes are in pieces.
    pub fn append(self: *Log, kind: Kind, pieces: []const []const u8) !void {
        var length: usize = 0;
        for (pieces) |piece| length += piece.len;
        var header: [entry_header_bytes]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], @intCast(length), .little);
        std.mem.writeInt(u32, header[4..8], @backingInt(kind), .little);
        switch (kind) {
            .define => self.counters.define.add(entry_header_bytes + length),
            .rows => self.counters.rows.add(entry_header_bytes + length),
            .commit => self.counters.commit.add(entry_header_bytes + length),
            _ => {},
        }
        try self.bytes(&header);
        for (pieces) |piece| try self.bytes(piece);
    }

    fn bytes(self: *Log, value: []const u8) !void {
        self.hash.update(value);
        var rest = value;
        while (rest.len > 0) {
            if (self.buffered == self.buffer.len) try self.flush();
            const count = @min(rest.len, self.buffer.len - self.buffered);
            @memcpy(self.buffer[self.buffered..][0..count], rest[0..count]);
            self.buffered += count;
            rest = rest[count..];
        }
    }

    /// Ends a commit: everything appended since the last belongs to it.
    pub fn commit(self: *Log, tick: u64) !void {
        const marker: Commit = .{ .tick = tick, .run = self.run, .hash = self.hash.final() };
        try self.append(.commit, &.{std.mem.asBytes(&marker)});
        self.hash = .init(0);
        try self.flush();
    }

    /// What is buffered goes to the file, not synced.
    pub fn flush(self: *Log) !void {
        if (self.buffered == 0) return;
        try self.file.writePositionalAll(self.io, self.buffer[0..self.buffered], self.written);
        self.written += self.buffered;
        self.buffered = 0;
    }
};

fn syncDirectory(io: std.Io, directory: std.Io.Dir) !void {
    const file: std.Io.File = .{ .handle = directory.handle, .flags = .{ .nonblocking = false } };
    try file.sync(io);
}

fn encodeHeader(identity: [16]u8, run: u64, number: u64, start: Position) [header_bytes]u8 {
    var header: [header_bytes]u8 = @splat(0);
    @memcpy(header[0..8], magic);
    @memcpy(header[8..24], &identity);
    std.mem.writeInt(u64, header[24..32], run, .little);
    std.mem.writeInt(u64, header[32..40], number, .little);
    std.mem.writeInt(u64, header[40..48], start, .little);
    std.mem.writeInt(u64, header[56..64], std.hash.Wyhash.hash(0, header[0..56]), .little);
    return header;
}

/// What a log on disk holds, read one segment at a time, from the oldest.
pub const Recovery = struct {
    io: std.Io,
    directory: std.Io.Dir,
    name: []const u8,
    identity: [16]u8,
    allocator: std.mem.Allocator,
    /// The next segment to read, and where it should begin once one was read.
    next: u64,
    expected: ?Position = null,
    /// The run of the last whole commit read, the last segment found, and where it ended.
    run: u64 = 0,
    /// The run in the header of the last segment read, none before one is.
    header_run: ?u64 = null,
    last: u64 = 0,
    end: Position = 0,
    found: bool = false,
    /// Anything was written into some segment past its header.
    written: bool = false,
    /// The next segment is the one a store's control names, and must be there, sound.
    named: bool = false,
    /// Where the control says reading begins.
    position: Position = 0,
    damage: ?*storage.Damage = null,
    lost: ?[]const u8 = null,

    /// Segments there are, by number, and any file that looks like one.
    pub fn open(allocator: std.mem.Allocator, io: std.Io, directory: std.Io.Dir, name: []const u8, identity: [16]u8) !Recovery {
        var least: ?u64 = null;
        var written = false;
        var iterator = directory.iterate();
        while (try iterator.next(io)) |entry| {
            const number = numberOf(entry.name, name) orelse continue;
            least = if (least) |before| @min(before, number) else number;
            const file = try directory.openFile(io, entry.name, .{});
            defer file.close(io);
            written = written or (try file.stat(io)).size > header_bytes;
        }
        return .{ .io = io, .directory = directory, .name = name, .identity = identity, .allocator = allocator, .next = least orelse 0, .found = least != null, .written = written };
    }

    /// Reading begins at the segment a store's control names: what is before it is in the store.
    /// Its header was synced before the control naming it was. Missing, the store lost the commits
    /// the log was cut after, and `lost` names the store's file whose tail it took for torn, if
    /// any. Unsound, the segment itself was damaged. Either way nothing may be replayed. A segment
    /// named at its end goes once the next is named and synced, which then begins where the
    /// control says and is read from instead.
    pub fn from(self: *Recovery, number: u64, position: Position, damage: ?*storage.Damage, lost: ?[]const u8) void {
        assert(number != 0);
        self.next = number;
        self.position = position;
        self.found = true;
        self.named = true;
        self.damage = damage;
        self.lost = lost;
    }

    /// Some sound segment of this world begins past the start of the log or holds more than its
    /// header: a keeper ran. Every segment begun before one first opened the store is its header
    /// alone, at zero.
    pub fn logged(self: *const Recovery) !bool {
        var iterator = self.directory.iterate();
        while (try iterator.next(self.io)) |entry| {
            const number = numberOf(entry.name, self.name) orelse continue;
            const file = try self.directory.openFile(self.io, entry.name, .{});
            defer file.close(self.io);
            var header: [header_bytes]u8 = undefined;
            if (try file.readPositionalAll(self.io, &header, 0) != header.len) continue;
            if (self.sound(&header, number) and (std.mem.readInt(u64, header[40..48], .little) != 0 or (try file.stat(self.io)).size > header_bytes)) return true;
        }
        return false;
    }

    fn numberOf(file: []const u8, name: []const u8) ?u64 {
        if (!std.mem.startsWith(u8, file, name)) return null;
        const rest = file[name.len..];
        if (!std.mem.startsWith(u8, rest, ".log.")) return null;
        return std.fmt.parseInt(u64, rest[".log.".len..], 10) catch null;
    }

    pub const Segment = struct { number: u64, start: Position, bytes: []u8, commits: usize };

    /// The next segment's whole commits, or null past the last one that continues the one before.
    /// The bytes are the caller's to free. Reading stops at damage only where no segment of the
    /// same run follows: a segment is synced before the next of its run begins, so one following
    /// shows the damage came after it was whole, and that stops the server.
    pub fn segment(self: *Recovery) !?Segment {
        if (!self.found) return null;
        // The segment named went after the next was named, which holds all from the control on.
        if (self.named and try self.replaced(self.next)) self.next += 1;
        var buffer: [Log.name_max]u8 = undefined;
        const file_name = Log.segmentName(&buffer, self.name, self.next);
        const named = self.named;
        self.named = false;
        const file = self.directory.openFile(self.io, file_name, .{}) catch |err| switch (err) {
            error.FileNotFound => return if (named) storage.Damage.found(self.damage, self.lost orelse file_name) else null,
            else => return err,
        };
        defer file.close(self.io);
        const size: usize = @intCast((try file.stat(self.io)).size);
        if (size < header_bytes) {
            if (named or try self.followed(self.next, self.header_run)) return storage.Damage.found(self.damage, file_name);
            return null;
        }
        const bytes = try self.allocator.alloc(u8, size);
        errdefer self.allocator.free(bytes);
        if (try file.readPositionalAll(self.io, bytes, 0) != size) return error.Corrupt;
        const header = bytes[0..header_bytes];
        const start = std.mem.readInt(u64, header[40..48], .little);
        const run = std.mem.readInt(u64, header[24..32], .little);
        const whole_header = self.sound(header, self.next);
        // One that does not go on from the one before was begun after a crash lost what is
        // between, or is another world's: nothing from it on is part of this. Of the same run as
        // the one before, that one lost its end after it was synced.
        if (!whole_header or (self.expected != null and self.expected.? != start)) {
            if (named) return storage.Damage.found(self.damage, file_name);
            if (!whole_header and try self.followed(self.next, self.header_run)) return storage.Damage.found(self.damage, file_name);
            if (whole_header and self.header_run == run) {
                assert(self.next > 1);
                var before: [Log.name_max]u8 = undefined;
                return storage.Damage.found(self.damage, Log.segmentName(&before, self.name, self.next - 1));
            }
            self.allocator.free(bytes);
            return null;
        }
        const whole = wholeCommits(bytes);
        // A torn segment is the last of it, whatever files follow, unless one of its run does.
        if (whole.end != size and whole.damaged and try self.followed(self.next, run)) return storage.Damage.found(self.damage, file_name);
        self.last = self.next;
        self.end = start + whole.end;
        self.expected = if (whole.end == size) self.end else null;
        if (whole.end != size) self.found = false;
        if (whole.run) |marked| self.run = @max(self.run, marked);
        self.run = @max(self.run, run);
        self.header_run = run;
        self.next += 1;
        return .{ .number = self.last, .start = start, .bytes = bytes[0..size], .commits = whole.end };
    }

    /// The segment of that number is gone, and a sound one after it begins by where reading does:
    /// nothing the one gone held is read.
    fn replaced(self: *const Recovery, number: u64) !bool {
        var buffer: [Log.name_max]u8 = undefined;
        if (self.directory.openFile(self.io, Log.segmentName(&buffer, self.name, number), .{})) |file| {
            file.close(self.io);
            return false;
        } else |err| if (err != error.FileNotFound) return err;
        const file = self.directory.openFile(self.io, Log.segmentName(&buffer, self.name, number + 1), .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer file.close(self.io);
        var header: [header_bytes]u8 = undefined;
        if (try file.readPositionalAll(self.io, &header, 0) != header.len) return false;
        return self.sound(&header, number + 1) and std.mem.readInt(u64, header[40..48], .little) <= self.position;
    }

    /// A header that is this world's, as written, for the segment of that number.
    fn sound(self: *const Recovery, header: *const [header_bytes]u8, number: u64) bool {
        return std.mem.eql(u8, header[0..8], magic) and std.mem.eql(u8, header[8..24], &self.identity) and
            std.mem.readInt(u64, header[56..64], .little) == std.hash.Wyhash.hash(0, header[0..56]) and
            std.mem.readInt(u64, header[32..40], .little) == number;
    }

    /// Some sound segment numbered past `after` is of `run`, none if the run is not known.
    fn followed(self: *const Recovery, after: u64, run: ?u64) !bool {
        const wanted = run orelse return false;
        var iterator = self.directory.iterate();
        while (try iterator.next(self.io)) |entry| {
            const number = numberOf(entry.name, self.name) orelse continue;
            if (number <= after) continue;
            const file = try self.directory.openFile(self.io, entry.name, .{});
            defer file.close(self.io);
            var header: [header_bytes]u8 = undefined;
            if (try file.readPositionalAll(self.io, &header, 0) != header.len) continue;
            if (self.sound(&header, number) and std.mem.readInt(u64, header[24..32], .little) == wanted) return true;
        }
        return false;
    }

    /// How far whole commits reach, and whether what is past them is damaged rather than entries
    /// of a commit not ended, whole to the end of the file.
    fn wholeCommits(bytes: []const u8) struct { end: usize, run: ?u64, damaged: bool } {
        var entries: Entries = .{ .bytes = bytes };
        var hash: std.hash.Wyhash = .init(0);
        var end: usize = header_bytes;
        var run: ?u64 = null;
        while (entries.next()) |entry| {
            if (entry.kind == .commit) {
                if (entry.bytes.len != @sizeOf(Commit)) return .{ .end = end, .run = run, .damaged = true };
                const marker = std.mem.bytesToValue(Commit, entry.bytes[0..@sizeOf(Commit)]);
                if (marker.hash != hash.final()) return .{ .end = end, .run = run, .damaged = true };
                hash = .init(0);
                end = entries.at;
                run = marker.run;
            } else hash.update(entry.whole);
        }
        return .{ .end = end, .run = run, .damaged = entries.at != bytes.len };
    }

    /// Every segment after the last sound one goes, so a run begun now is not followed by what
    /// was lost, all but the one kept.
    pub fn discardAfter(self: *Recovery, kept: ?u64) !void {
        var iterator = self.directory.iterate();
        while (try iterator.next(self.io)) |entry| {
            const number = numberOf(entry.name, self.name) orelse continue;
            if (number <= self.last and self.last != 0) continue;
            if (number == kept) continue;
            try self.directory.deleteFile(self.io, entry.name);
        }
    }
};

pub const Entries = struct {
    bytes: []const u8,
    at: usize = header_bytes,

    pub const Entry = struct { kind: Kind, bytes: []const u8, whole: []const u8 };

    pub fn next(self: *Entries) ?Entry {
        if (self.bytes.len - self.at < entry_header_bytes) return null;
        const length = std.mem.readInt(u32, self.bytes[self.at..][0..4], .little);
        const kind = std.mem.readInt(u32, self.bytes[self.at + 4 ..][0..4], .little);
        const begin = self.at + entry_header_bytes;
        if (length > self.bytes.len - begin or kind == 0 or kind > 3) return null;
        const entry: Entry = .{ .kind = @fromBackingInt(kind), .bytes = self.bytes[begin..][0..length], .whole = self.bytes[self.at..][0 .. entry_header_bytes + length] };
        self.at = begin + length;
        return entry;
    }
};

/// Rows within an entry: the table's number, then each row's key, its value if any.
pub const Rows = struct {
    bytes: []const u8,
    at: usize,
    table: u32,

    pub const none = std.math.maxInt(u32);
    pub const row_header_bytes = 5;

    pub fn init(bytes: []const u8) ?Rows {
        if (bytes.len < 4) return null;
        return .{ .bytes = bytes, .at = 4, .table = std.mem.readInt(u32, bytes[0..4], .little) };
    }

    pub const Row = struct { key: []const u8, value: ?[]const u8 };

    pub fn next(self: *Rows) error{Corrupt}!?Row {
        if (self.at == self.bytes.len) return null;
        if (self.bytes.len - self.at < row_header_bytes) return error.Corrupt;
        const key_len: usize = self.bytes[self.at];
        const value_len = std.mem.readInt(u32, self.bytes[self.at + 1 ..][0..4], .little);
        const begin = self.at + row_header_bytes;
        const held: usize = if (value_len == none) 0 else value_len;
        if (key_len == 0 or key_len + held > self.bytes.len - begin) return error.Corrupt;
        self.at = begin + key_len + held;
        return .{ .key = self.bytes[begin..][0..key_len], .value = if (value_len == none) null else self.bytes[begin + key_len ..][0..held] };
    }

    /// The bytes a row takes.
    pub fn size(key: []const u8, value: ?[]const u8) usize {
        return row_header_bytes + key.len + if (value) |bytes| bytes.len else 0;
    }

    pub fn write(output: []u8, key: []const u8, value: ?[]const u8) usize {
        output[0] = @intCast(key.len);
        std.mem.writeInt(u32, output[1..5], if (value) |bytes| @intCast(bytes.len) else none, .little);
        @memcpy(output[row_header_bytes..][0..key.len], key);
        if (value) |bytes| @memcpy(output[row_header_bytes + key.len ..][0..bytes.len], bytes);
        return size(key, value);
    }
};

const testing = std.testing;

test "whole commits are read back, and a torn one is as if never written" {
    var deterministic: storage.system.DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const directory = std.Io.Dir.cwd();
    const identity: [16]u8 = @splat(7);
    var log = try Log.create(testing.allocator, io, directory, "world", identity, 3, 1, 0, 64);
    var rows: [64]u8 = undefined;
    std.mem.writeInt(u32, rows[0..4], 9, .little);
    const used = 4 + Rows.write(rows[4..], "key", "value");
    for (1..4) |tick| {
        try log.append(.rows, &.{rows[0..used]});
        try log.commit(tick);
    }
    // A commit begun and never ended.
    try log.append(.rows, &.{rows[0..used]});
    try log.flush();
    const end = log.end();
    log.deinit(testing.allocator);

    var recovery = try Recovery.open(testing.allocator, io, directory, "world", identity);
    const segment = (try recovery.segment()).?;
    defer testing.allocator.free(segment.bytes);
    try testing.expect(segment.start + segment.commits < end);
    var entries: Entries = .{ .bytes = segment.bytes[0..segment.commits] };
    var commits: usize = 0;
    while (entries.next()) |entry| switch (entry.kind) {
        .rows => {
            var read = Rows.init(entry.bytes).?;
            try testing.expectEqual(@as(u32, 9), read.table);
            const row = (try read.next()).?;
            try testing.expectEqualStrings("key", row.key);
            try testing.expectEqualStrings("value", row.value.?);
            try testing.expectEqual(null, try read.next());
        },
        .commit => {
            commits += 1;
            try testing.expectEqual(commits, std.mem.bytesToValue(Commit, entry.bytes[0..@sizeOf(Commit)]).tick);
        },
        else => unreachable,
    };
    try testing.expectEqual(@as(usize, 3), commits);
    try testing.expectEqual(@as(u64, 3), recovery.run);
    try testing.expectEqual(null, try recovery.segment());
    // Another world's log is no log of this one.
    var other = try Recovery.open(testing.allocator, io, directory, "world", @splat(8));
    try testing.expectEqual(null, try other.segment());
}

/// Three segments of one run, each with a commit, and the one the last roll began.
fn rolled(io: std.Io, directory: std.Io.Dir, name: []const u8, identity: [16]u8) !void {
    var log = try Log.create(testing.allocator, io, directory, name, identity, 1, 1, 0, 64);
    defer log.deinit(testing.allocator);
    for (0..3) |part| {
        try log.append(.rows, &.{"\x01\x00\x00\x00"});
        try log.commit(part + 1);
        try log.roll();
    }
}

fn readAll(recovery: *Recovery) !usize {
    var count: usize = 0;
    while (try recovery.segment()) |segment| {
        testing.allocator.free(segment.bytes);
        count += 1;
    }
    return count;
}

test "segments follow each other, one a crash left behind follows nothing, and damage followed by its run stops" {
    var deterministic: storage.system.DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const directory = std.Io.Dir.cwd();
    const identity: [16]u8 = @splat(1);
    // The third segment, the last written, loses its end in a crash, and a new run begins after it.
    try rolled(io, directory, "w", identity);
    {
        const file = try directory.openFile(io, "w.log.000000000003", .{ .mode = .read_write });
        defer file.close(io);
        try file.setLength(io, (try file.stat(io)).size - 1);
        try directory.deleteFile(io, "w.log.000000000004");
        var log = try Log.create(testing.allocator, io, directory, "w", identity, 2, 4, 1000, 64);
        log.deinit(testing.allocator);
    }
    var recovery = try Recovery.open(testing.allocator, io, directory, "w", identity);
    try testing.expectEqual(@as(usize, 3), try readAll(&recovery));
    try testing.expectEqual(@as(u64, 3), recovery.last);
    try recovery.discardAfter(null);
    try testing.expectError(error.FileNotFound, directory.openFile(io, "w.log.000000000004", .{}));

    // The second loses its end with the third of its run after it: it was synced whole before the
    // third began, so this is damage, named, not a tail.
    try rolled(io, directory, "d", identity);
    {
        const file = try directory.openFile(io, "d.log.000000000002", .{ .mode = .read_write });
        defer file.close(io);
        try file.setLength(io, (try file.stat(io)).size - 1);
    }
    var damage: storage.Damage = .{};
    var damaged = try Recovery.open(testing.allocator, io, directory, "d", identity);
    damaged.damage = &damage;
    try testing.expectError(error.Corrupt, readAll(&damaged));
    try testing.expectEqualStrings("d.log.000000000002", damage.name().?);
}

test "a roll the disk has no room for fails, and the log closes the segment it had once" {
    var deterministic: storage.system.DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const directory = std.Io.Dir.cwd();
    var log = try Log.create(testing.allocator, io, directory, "full", @splat(1), 1, 1, 0, 64);
    defer log.deinit(testing.allocator);
    try log.append(.rows, &.{"\x01\x00\x00\x00"});
    try log.commit(1);
    const end = log.end();
    deterministic.disk.fill();
    try testing.expectError(error.NoSpaceLeft, log.roll());
    try testing.expectEqual(@as(u64, 1), log.segment);
    try testing.expectEqual(end, log.end());
}
