//! What clients are sent of block entities, in memory as the store holds it for every column loaded,
//! so that whoever reads one in a tick waits for nothing. It comes with its column and goes with it.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const chunks = @import("chunks");
const system = lightning_rod.system;
const Arrivals = lightning_rod.records.Arrivals;
const Columns = @import("domains").columns.Columns;
const Domains = @import("domains").domains.Domains;
const Column = @import("domains").domains.Column;
const Blobs = @import("entities").extras.Blobs;

const assert = std.debug.assert;

pub const EntityData = struct {
    pub const Pages = system.Pages(64 * 1024);
    /// What is kept for it of the pages it shares.
    const guaranteed = 1024 * 1024;

    columns: *Columns,
    rows: lightning_rod.records.Arriving,
    pool: Pages.Pool,
    /// The blob of each block entity that has data, by its place.
    places: system.Sorted(Pages, u128, u32),
    blobs: Blobs,

    pub fn init(allocator: std.mem.Allocator, terrain: *chunks.Chunks, columns: *Columns, memory: ?*lightning_rod.Memory) !*EntityData {
        const self = try allocator.create(EntityData);
        self.* = .{ .columns = columns, .rows = try terrain.bringBlockEntities(columns.arrivals), .pool = undefined, .places = undefined, .blobs = undefined };
        try self.pool.begin(allocator, .{ .name = "block_entity_data", .fixed = null, .shared = if (memory) |of| try of.pages() else null, .guaranteed = guaranteed });
        errdefer self.pool.leave();
        self.places = try .init(allocator, &self.pool);
        self.blobs = try .init(allocator, &self.pool);
        try columns.follow(.init(EntityData, self, left, came));
        return self;
    }

    pub fn close(self: *EntityData) void {
        self.pool.leave();
    }

    fn left(self: *EntityData, changes: []const Domains.View.Change) !void {
        for (changes) |change| {
            const from = Columns.subject(change.column) << 32;
            while (self.places.first(from)) |held| {
                if (held.key >> 32 != from >> 32) break;
                self.remove(held.key);
            }
        }
    }

    fn came(self: *EntityData, columns: []const Column) !void {
        for (columns) |column| {
            var rows = self.rows.rows(Columns.subject(column), 0);
            while (rows.next()) |row| {
                if (row.key.len != 16) return error.CorruptBlockEntity;
                assert(try self.places.add(std.mem.readInt(u128, row.key[0..16], .big), try self.blobs.create(row.value)));
            }
        }
    }

    fn remove(self: *EntityData, place: u128) void {
        self.blobs.free(self.places.remove(place) orelse return);
    }

    /// Whether what a place holds is known here: null in a column not loaded.
    fn placeOf(self: *const EntityData, world: u32, position: chunks.Position) ?u128 {
        if (!self.columns.loaded(.{ .world = world, .x = position.x >> 4, .z = position.z >> 4 })) return null;
        return Arrivals.place(world, position.x, position.y, position.z);
    }

    /// As the store is written: null removes it.
    pub fn set(self: *EntityData, world: u32, position: chunks.Position, bytes: ?[]const u8) !void {
        const place = self.placeOf(world, position) orelse return;
        self.remove(place);
        if (bytes) |value| assert(try self.places.add(place, try self.blobs.create(value)));
    }

    pub const Found = union(enum) { away, none, larger, bytes: []const u8 };

    /// What a block entity holds, read into `out` unless it is larger.
    pub fn read(self: *EntityData, world: u32, position: chunks.Position, out: []u8) Found {
        const place = self.placeOf(world, position) orelse return .away;
        const blob = (self.places.get(place) orelse return .none).*;
        const length = self.blobs.len(blob);
        if (length > out.len) return .larger;
        self.blobs.read(blob, 0, out[0..length]);
        return .{ .bytes = out[0..length] };
    }
};
