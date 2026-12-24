//! Where every entity is, by column and section, as vanilla's entity sections keep them: each
//! entity has the place and size a lookup reads beside the others of its kind in its column, in
//! blocks of the entities' pool, one kind to a block, so a lookup reads only the kinds it is after
//! and meets them in vanilla's order. Like vanilla's ClassInstanceMultiMap, a column keeps a run
//! of blocks for each kind it holds; each run has a revision of its own, so what one kind does
//! leaves caches of another valid.
//!
//! Each column that holds entities or ticks has a dense index of its own, found from the
//! column by a hash, and the live ones are listed for walks over them all. An entity's
//! directory entry says where in its column's blocks it is.
//!
//! Whoever needs to know what changed takes the log: each entity placed, moved or removed,
//! once a tick each.

const std = @import("std");
const pool_module = @import("pool.zig");
const directory_module = @import("directory.zig");
const extras = @import("extras.zig");
const Reserved = @import("storage").system.Reserved;

const assert = std.debug.assert;
const Array = pool_module.Array;
const Directory = directory_module.Directory;

pub const Id = u64;

pub const Column = struct { world: u32, x: i32, z: i32 };

/// The most any entity is half as wide: vanilla's widest, the ender dragon, is 16 blocks across.
/// Every kind declares its width within it, so a box spans at most two columns each way, as
/// streaming's visibility filter takes it.
pub const max_half_width: f32 = 8;

/// What a lookup needs of an entity to know whether its box meets: EntityDimensions'
/// makeBoundingBox, from half its width and its height, both floats as vanilla keeps them.
pub const Shape = struct { kind: u32, half_width: f32, height: f32 };

/// The kinds of entity a lookup is after, by their ids in the registry: every kind shares the
/// space, as vanilla's sections hold them all.
pub const Kinds = struct {
    bits: std.StaticBitSet(max_kinds) = .empty,

    pub const max_kinds = 256;
    pub const all: Kinds = .{ .bits = .full };

    pub fn of(kinds: []const u32) Kinds {
        var self: Kinds = .{};
        for (kinds) |kind| self.bits.set(kind);
        return self;
    }

    pub fn has(self: *const Kinds, kind: u32) bool {
        return self.bits.isSet(kind);
    }

    /// These kinds and those too, for a lookup after both.
    pub fn with(self: Kinds, other: Kinds) Kinds {
        var result = self;
        result.bits.setUnion(other.bits);
        return result;
    }

    /// Those of these kinds that are among those too.
    pub fn only(self: Kinds, other: Kinds) Kinds {
        var result = self;
        result.bits.setIntersection(other.bits);
        return result;
    }

    /// These kinds but none of those.
    pub fn without(self: Kinds, other: Kinds) Kinds {
        var result = self;
        result.bits.setIntersection(other.bits.complement());
        return result;
    }

    /// Each kind's bit folded onto 64: a column whose own fold shares none holds none of them.
    pub fn fold(self: *const Kinds) u64 {
        var folded: u64 = 0;
        for (self.bits.masks) |mask| folded |= mask;
        return folded;
    }
};

fn foldOf(kind: u32) u64 {
    return @as(u64, 1) << @intCast(kind % 64);
}

/// What happened to an entity's place, for whoever keeps track of what clients see.
pub const Change = struct {
    slot: u32,
    event: Event,

    pub const Event = enum(u8) { placed, moved, removed };
};

pub const Entry = struct {
    id: Id,
    /// Its directory slot.
    slot: u32 = 0,
    section: i32,
    /// When it entered its section, which orders a section's entities.
    entered: u64,
    position: [3]f64,
    shape: Shape,

    pub fn box(self: Entry) Box {
        const half: f64 = self.shape.half_width;
        const height: f64 = self.shape.height;
        return .{
            .min = .{ self.position[0] - half, self.position[1], self.position[2] - half },
            .max = .{ self.position[0] + half, self.position[1] + height, self.position[2] + half },
        };
    }
};

pub const Box = struct {
    min: [3]f64,
    max: [3]f64,

    /// AABB.intersects: overlapping, not merely touching.
    pub fn intersects(a: Box, b: Box) bool {
        return a.min[0] < b.max[0] and a.max[0] > b.min[0] and a.min[1] < b.max[1] and a.max[1] > b.min[1] and a.min[2] < b.max[2] and a.max[2] > b.min[2];
    }
};

/// Where an entity's feet may be: every point from `low` to `high`, both included.
pub const Feet = struct {
    low: [3]f64,
    high: [3]f64,

    pub fn contains(self: Feet, at: [3]f64) bool {
        for (0..3) |axis| if (at[axis] < self.low[axis] or at[axis] > self.high[axis]) return false;
        return true;
    }

    pub fn point(at: [3]f64) Feet {
        return .{ .low = at, .high = at };
    }
};

pub fn columnOf(world: u32, position: [3]f64) Column {
    return .{ .world = world, .x = coordinate(position[0]), .z = coordinate(position[2]) };
}

/// SectionPos.posToSectionCoord of a block coordinate's floor.
pub fn coordinate(value: f64) i32 {
    return @divFloor(@as(i32, @intFromFloat(@floor(value))), 16);
}

/// Whether a section could hold an entity: none is past 30 million blocks, where nothing looks,
/// nor past what a section's height packs. Its block coordinates then fit, as those of a section
/// an edit names may not.
pub fn holdsEntities(x: i32, y: i32, z: i32) bool {
    return @abs(x) <= 1_875_000 and @abs(z) <= 1_875_000 and @abs(y) < 1 << 19;
}

/// Sections in the order vanilla keeps them in a chunk: by SectionPos.asLong, whose low 20 bits
/// are y, so from 0 up and then the negative ones.
pub fn sectionOrder(section: i32) u20 {
    return @truncate(@as(u32, @bitCast(section)));
}

/// Columns of one x in the order vanilla keeps their sections: z as SectionPos.asLong's 22 bits
/// above y, so from 0 up and then the negative ones.
pub fn zOrder(z: i32) u22 {
    return @truncate(@as(u32, @bitCast(z)));
}

pub fn before(a: Entry, b: Entry) bool {
    if (a.section != b.section) return sectionOrder(a.section) < sectionOrder(b.section);
    return a.entered < b.entered;
}

fn lessThan(_: void, a: Entry, b: Entry) bool {
    return before(a, b);
}

pub const none = std.math.maxInt(u32);

/// Entities a block of a column holds.
pub const block_rows = 32;

/// Some of a column's entities of one kind, what lookups read of each side by side: each axis of
/// their feet apart, so a test over many reads only what it compares, a vector at a time.
pub const Block = struct {
    previous: u32,
    next: u32,
    count: u32,
    run: u32,
    x: [block_rows]f64,
    y: [block_rows]f64,
    z: [block_rows]f64,
    half_width: [block_rows]f32,
    height: [block_rows]f32,
    entered: [block_rows]u64,
    /// The entity's directory slot, and its id.
    slot: [block_rows]u32,
    id: [block_rows]Id,

    pub fn position(self: *const Block, row: u32) [3]f64 {
        return .{ self.x[row], self.y[row], self.z[row] };
    }
};

/// A column's entities of one kind: their blocks, how many, and when they last changed.
pub const Run = struct {
    kind: u32,
    column: u32,
    first: u32 = none,
    last: u32 = none,
    count: u32 = 0,
    /// The column's next run.
    next: u32 = none,
    revision: u64 = 0,
    /// Its cells' index among the space's `cell_heads` while it has them, none otherwise: a
    /// crowded run a lookup reads makes them, and keeps them while lookups keep reading it.
    cells: u32 = none,
    /// The widest half width of its entities since it made its cells: how far from its cell an
    /// entity's box may reach.
    max_half: f32 = 0,
    /// The lookup round it was last read in, and its place in the space's list of runs with cells.
    looked: u64 = 0,
    celled_at: u32 = none,
};

/// Blocks a side of the cells a crowded run also keeps its entities in, by where their feet are,
/// so a lookup there reads those near what it asks rather than all of them.
pub const cell_side = 1;
const cells_across = 16 / cell_side;
pub const column_cells = cells_across * cells_across;
/// Entities a run holds past which a lookup reading it makes its cells, by default: `Space.crowded`.
/// It lets them go below half as many, so one about the line does not make them again and again.
pub const crowded_default = block_rows;

/// A crowded run's cells: the first spot of each cell's entities, by `cellIn`, each linked to the
/// next by its `next`, in no order.
pub const CellHeads = struct { heads: [column_cells]u32 = @splat(none) };

/// All a lookup reads of an entity of a run with cells, in one cache line: where it is, what it
/// is and how big, when it came into its section, its slot, and its neighbours in its cell's list.
/// Its block holds the same, and every change to one is made to the other.
pub const Spot = extern struct {
    x: f64,
    y: f64,
    z: f64,
    id: Id,
    entered: u64,
    slot: u32,
    kind: u32,
    half_width: f32,
    height: f32,
    next: u32 = none,
    previous: u32 = none,

    fn position(self: *const Spot) [3]f64 {
        return .{ self.x, self.y, self.z };
    }
};

comptime {
    assert(@sizeOf(Spot) == 64);
}

/// The cell of a column a position's feet are in.
fn cellIn(position: [3]f64) usize {
    const x: usize = @intCast(@as(i32, @intFromFloat(@floor(position[0]))) & 15);
    const z: usize = @intCast(@as(i32, @intFromFloat(@floor(position[2]))) & 15);
    return x / cell_side + z / cell_side * cells_across;
}

/// The cells along one axis of a column a range reaches, the range from the column's edge, or
/// null where it misses the column.
fn cellSpan(low: f64, high: f64) ?[2]usize {
    if (!(high >= 0) or !(low < 16)) return null;
    const from: usize = if (low <= 0) 0 else @intFromFloat(@floor(low));
    const to: usize = if (high >= 15) 15 else @intFromFloat(@floor(high));
    return .{ from / cell_side, to / cell_side };
}

/// A column holding entities: its runs, how many it holds, and its revision.
pub const ColumnData = struct {
    column: Column,
    first_run: u32 = none,
    count: u32 = 0,
    /// Rises whenever the column's entities come, go or move, of any kind.
    revision: u64 = 0,
    /// Rises whenever a kind's last entity here goes, and its run with it.
    gone_revision: u64 = 0,
    /// The kinds of its runs folded, as `Kinds.fold`.
    folded: u64 = 0,
    /// The space's columns made when this one was, and 0, which none was made at, once it is let
    /// go: an index kept elsewhere is told apart from a column made again there, or from none.
    made: u64 = 0,
    /// Emptied this tick, and let go at its end unless filled again.
    emptied: bool = false,
    /// Where it is in the list of live columns.
    live_at: u32 = 0,
    /// Its tile's dense index.
    tile: u32 = none,
};

const Bucket = struct { key: u128 = 0, at: u32 = none };

/// Columns a tile spans on each axis.
pub const tile_side = 8;

/// Kinds a space can index near, each with its own column masks in every tile: kinds queried
/// far around a point, among others more numerous.
pub const max_indexed = 4;
const no_index = std.math.maxInt(u8);

/// Where a column's tile is: its world, and its columns' coordinates shifted down.
pub fn tileOf(column: Column) Column {
    return .{ .world = column.world, .x = column.x >> 3, .z = column.z >> 3 };
}

/// The bit of a column in its tile's mask.
fn tileBit(column: Column) u64 {
    return @as(u64, 1) << @intCast((column.x & 7) + (column.z & 7) * tile_side);
}

/// A tile holding live columns: which, and the kinds they held since it came, folded. A kind
/// that left stays in the fold until the tile goes: a walk then looks at a column for nothing.
pub const TileData = struct {
    tile: Column,
    columns: u64 = 0,
    folded: u64 = 0,
    /// For each kind indexed near, exactly the columns holding it.
    kind_masks: [max_indexed]u64 = @splat(0),
    live_at: u32 = 0,
};

fn keyOf(column: Column) u128 {
    const x: u32 = @bitCast(column.x);
    const z: u32 = @bitCast(column.z);
    return @as(u128, column.world) << 64 | @as(u128, x ^ 0x8000_0000) << 32 | (z ^ 0x8000_0000);
}

fn hashOf(key: u128) u64 {
    // A multiply and a fold: columns are small integers, near one another.
    const low: u64 = @truncate(key);
    const high: u64 = @truncate(key >> 64);
    const mixed = low *% 0x9e3779b97f4a7c15 ^ high *% 0xc2b2ae3d27d4eb4f;
    return mixed ^ (mixed >> 29);
}

pub const Space = struct {
    directory: *Directory,
    /// Columns by their dense indices, those live listed, and their indices by column, by hash.
    columns: extras.Records(ColumnData),
    live: Array(u32),
    buckets: Array(Bucket),
    bucket_mask: usize = 0,
    /// Tiles of `tile_side` columns a side holding live columns, those live listed, and their
    /// indices by tile, by hash: what queries far around a point walk, not every column.
    tiles: extras.Records(TileData),
    tile_live: Array(u32),
    tile_buckets: Array(Bucket),
    tile_mask: usize = 0,
    /// Each kind's place among the indexed, if it is.
    indexed: [Kinds.max_kinds]u8 = @splat(no_index),
    indexed_count: u8 = 0,
    runs: extras.Records(Run),
    blocks: extras.Records(Block),
    placed: usize = 0,
    /// Of each kind.
    kind_placed: [Kinds.max_kinds]u32 = @splat(0),
    entered: u64 = 0,
    /// Rises with every change anywhere, so a revision is never seen twice, even of a column
    /// emptied and filled again.
    changes: u64 = 0,
    /// Rises whenever a column is made: one that comes into a column that held none.
    columns_made: u64 = 0,
    /// What each lookup found, one list for each lookup asked from inside another's visit.
    found: [max_depth]Array(Entry),
    /// The order a column's finds go in, one key each: see `sortFound`.
    sort_keys: Array(u128),
    /// Since the log was last taken: each entity placed, moved or removed, by slot, while
    /// the log is kept. Whoever needs to know what changed takes it once a tick.
    log: Array(Change),
    logging: bool = false,
    /// Kinds whose moves within their column go unlogged, as whoever reads the log is told of them
    /// some other way.
    unlogged_moves: Kinds = .{},
    /// Kinds that are only somewhere and never stored, as players as subjects: a column holding
    /// only them holds nothing to store.
    unstored: Kinds = .{},
    /// Whether a change could not be logged: whoever takes the log then looks over everything.
    log_overflowed: bool = false,
    /// The log's tick each slot was last noted in, so it is noted once. Known up to the highest
    /// slot placed, as is `spot_of`.
    noted: Reserved(u32),
    log_epoch: u32 = 1,
    /// Each slot's spot while its run has cells, none otherwise.
    spot_of: Reserved(u32),
    /// The spots of the entities of runs with cells, those runs' cells, and the runs, listed for
    /// the sweep that lets go of cells no lookup read.
    spots: extras.Records(Spot),
    cell_heads: extras.Records(CellHeads),
    celled: Array(u32),
    /// Lookups since the last sweep are of this round.
    lookup_round: u64 = 1,
    /// Entities a run holds past which a lookup makes its cells, and half as many below which it
    /// lets them go.
    crowded: u32 = crowded_default,
    /// Whether lookups read the cells of crowded runs. Off, they read every block, as a check
    /// that both meet the same.
    read_cells: bool = true,
    /// Columns emptied this tick, let go at its end.
    emptied: Array(u32),
    /// The column last found, which lookups mostly ask again.
    last_key: u128 = std.math.maxInt(u128),
    last_index: u32 = none,
    depth: usize = 0,

    const max_depth = 4;
    const initial_buckets = 1024;

    pub fn init(allocator: std.mem.Allocator, pool: *pool_module.Pool, directory: *Directory) !Space {
        var self: Space = .{
            .directory = directory,
            .columns = try .init(allocator, pool),
            .live = try .init(allocator, pool),
            .buckets = try .init(allocator, pool),
            .tiles = try .init(allocator, pool),
            .tile_live = try .init(allocator, pool),
            .tile_buckets = try .init(allocator, pool),
            .runs = try .init(allocator, pool),
            .blocks = try .init(allocator, pool),
            .log = try .init(allocator, pool),
            .noted = try .init(allocator, directory.capacity()),
            .spot_of = try .init(allocator, directory.capacity()),
            .spots = try .init(allocator, pool),
            .cell_heads = try .init(allocator, pool),
            .celled = try .init(allocator, pool),
            .emptied = try .init(allocator, pool),
            .found = undefined,
            .sort_keys = undefined,
        };
        for (&self.found) |*list| list.* = try .init(allocator, pool);
        self.sort_keys = try .init(allocator, pool);
        return self;
    }

    // Cells.

    /// A spot joins the list of a cell of its run.
    fn join(self: *Space, run: *const Run, spot: u32, cell: usize) void {
        const head = &self.cell_heads.at(run.cells).heads[cell];
        const joining = self.spots.at(spot);
        joining.next = head.*;
        joining.previous = none;
        if (head.* != none) self.spots.at(head.*).previous = spot;
        head.* = spot;
    }

    /// A spot leaves the list of the cell of its run it is in.
    fn leave(self: *Space, run: *const Run, spot: u32, cell: usize) void {
        const leaving = self.spots.at(spot);
        if (leaving.previous != none) {
            self.spots.at(leaving.previous).next = leaving.next;
        } else {
            const head = &self.cell_heads.at(run.cells).heads[cell];
            assert(head.* == spot);
            head.* = leaving.next;
        }
        if (leaving.next != none) self.spots.at(leaving.next).previous = leaving.previous;
    }

    /// The entity in a block's row of a run with cells takes a spot in the cell its feet are in.
    /// Without room for it, the run lets its cells go, and lookups read its blocks.
    fn cellLink(self: *Space, run_index: u32, block: *const Block, row: u32) void {
        const run = self.runs.at(run_index);
        if (run.cells == none) return;
        const slot = block.slot[row];
        const spot = self.spots.add(.{
            .x = block.x[row],
            .y = block.y[row],
            .z = block.z[row],
            .id = block.id[row],
            .entered = block.entered[row],
            .slot = slot,
            .kind = run.kind,
            .half_width = block.half_width[row],
            .height = block.height[row],
        }) catch return self.dropCells(run_index);
        self.spot_of.at(slot).* = spot;
        run.max_half = @max(run.max_half, block.half_width[row]);
        self.join(run, spot, cellIn(block.position(row)));
    }

    /// A slot leaves its spot, as it leaves its run.
    fn cellUnlink(self: *Space, run: *const Run, slot: u32) void {
        const spot = self.spot_of.at(slot).*;
        if (spot == none) return;
        self.leave(run, spot, cellIn(self.spots.at(spot).position()));
        self.spots.remove(spot);
        self.spot_of.at(slot).* = none;
    }

    /// A crowded run a lookup reads makes its cells from its blocks. Without room for them,
    /// lookups read its blocks as before.
    fn makeCells(self: *Space, run_index: u32) void {
        const cells = self.cell_heads.add(.{}) catch return;
        const listed = self.celled.append(run_index) catch {
            self.cell_heads.remove(cells);
            return;
        };
        const run = self.runs.at(run_index);
        run.cells = cells;
        run.celled_at = @intCast(listed);
        run.max_half = 0;
        var at = run.first;
        while (at != none) {
            const block = self.blocks.at(at);
            for (0..block.count) |row| {
                self.cellLink(run_index, block, @intCast(row));
                if (run.cells == none) return;
            }
            at = block.next;
        }
    }

    /// A run no longer crowded, or no longer read, lets its cells go, and each of its entities its
    /// spot.
    fn dropCells(self: *Space, run_index: u32) void {
        const run = self.runs.at(run_index);
        if (run.cells == none) return;
        var at = run.first;
        while (at != none) {
            const block = self.blocks.at(at);
            for (block.slot[0..block.count]) |slot| {
                const spot = self.spot_of.at(slot).*;
                if (spot == none) continue;
                self.spots.remove(spot);
                self.spot_of.at(slot).* = none;
            }
            at = block.next;
        }
        self.cell_heads.remove(run.cells);
        run.cells = none;
        // The last run listed takes its place in the list.
        const last = self.celled.at(self.celled.len - 1).*;
        self.celled.at(run.celled_at).* = last;
        self.runs.at(last).celled_at = run.celled_at;
        self.celled.len -= 1;
        run.celled_at = none;
    }

    /// Once a tick: runs no lookup read since the last sweep let their cells go, so only runs that
    /// are looked into pay to keep them as their entities move.
    fn sweepCells(self: *Space) void {
        // From the end, as a run letting go moves the last listed into its place.
        var at = self.celled.len;
        while (at > 0) {
            at -= 1;
            const run_index = self.celled.at(at).*;
            if (self.runs.at(run_index).looked != self.lookup_round) self.dropCells(run_index);
        }
        self.lookup_round += 1;
    }

    /// How many of some kinds are placed.
    pub fn countOf(self: *const Space, kinds: Kinds) usize {
        var total: usize = 0;
        var set = kinds.bits.iterator(.{});
        while (set.next()) |kind| total += self.kind_placed[kind];
        return total;
    }

    pub fn count(self: *const Space) usize {
        return self.placed;
    }

    // Columns.

    /// The bucket holding a key, or the empty one it would go in.
    fn bucketOf(self: *const Space, key: u128) usize {
        var at: usize = @as(usize, @truncate(hashOf(key))) & self.bucket_mask;
        while (true) : (at = (at + 1) & self.bucket_mask) {
            const bucket = self.buckets.at(at);
            if (bucket.at == none or bucket.key == key) return at;
        }
    }

    fn lookup(self: *const Space, key: u128) ?u32 {
        if (key == self.last_key) return self.last_index;
        if (self.buckets.len == 0) return null;
        const bucket = self.buckets.at(self.bucketOf(key));
        if (bucket.at == none) return null;
        const held = @constCast(self);
        held.last_key = key;
        held.last_index = bucket.at;
        return bucket.at;
    }

    /// The buckets made afresh, twice as many as the columns need at least.
    fn rehash(self: *Space, wanted: usize) !void {
        self.buckets.clear();
        const capacity = try std.math.ceilPowerOfTwo(usize, @max(initial_buckets, wanted * 2));
        try self.buckets.ensureFilled(capacity, .{});
        self.bucket_mask = capacity - 1;
        for (0..self.live.len) |at| {
            const index = self.live.at(at).*;
            const key = keyOf(self.columns.at(index).column);
            self.buckets.at(self.bucketOf(key)).* = .{ .key = key, .at = index };
        }
    }

    /// A key's bucket emptied, those after it in its probe moved up so every key stays found.
    fn unhash(self: *Space, key: u128) void {
        var hole = self.bucketOf(key);
        assert(self.buckets.at(hole).at != none);
        var at = hole;
        while (true) {
            at = (at + 1) & self.bucket_mask;
            const bucket = self.buckets.at(at);
            if (bucket.at == none) break;
            const home = @as(usize, @truncate(hashOf(bucket.key))) & self.bucket_mask;
            // Stays where it is when its home lies after the hole, cyclically, up to it.
            const stays = if (hole <= at) (home > hole and home <= at) else (home > hole or home <= at);
            if (stays) continue;
            self.buckets.at(hole).* = bucket.*;
            hole = at;
        }
        self.buckets.at(hole).* = .{};
    }

    // Tiles, found as columns are: their own buckets, in the same way.

    fn tileBucketOf(self: *const Space, key: u128) usize {
        var at: usize = @as(usize, @truncate(hashOf(key))) & self.tile_mask;
        while (true) : (at = (at + 1) & self.tile_mask) {
            const bucket = self.tile_buckets.at(at);
            if (bucket.at == none or bucket.key == key) return at;
        }
    }

    /// A tile's dense index, if it holds live columns.
    pub fn tileIndex(self: *const Space, tile: Column) ?u32 {
        if (self.tile_buckets.len == 0) return null;
        const bucket = self.tile_buckets.at(self.tileBucketOf(keyOf(tile)));
        return if (bucket.at == none) null else bucket.at;
    }

    pub fn tileData(self: *const Space, index: u32) *TileData {
        return self.tiles.at(index);
    }

    fn tileRehash(self: *Space, wanted: usize) !void {
        self.tile_buckets.clear();
        const capacity = try std.math.ceilPowerOfTwo(usize, @max(initial_buckets, wanted * 2));
        try self.tile_buckets.ensureFilled(capacity, .{});
        self.tile_mask = capacity - 1;
        for (0..self.tile_live.len) |at| {
            const index = self.tile_live.at(at).*;
            const key = keyOf(self.tiles.at(index).tile);
            self.tile_buckets.at(self.tileBucketOf(key)).* = .{ .key = key, .at = index };
        }
    }

    /// The tile of a column, made if it had none.
    fn ensureTile(self: *Space, column: Column) !u32 {
        const tile = tileOf(column);
        if (self.tileIndex(tile)) |index| return index;
        if ((self.tile_live.len + 1) * 2 > self.tile_buckets.len) try self.tileRehash(self.tile_live.len + 1);
        try self.tile_live.ensure(self.tile_live.len + 1);
        const index = try self.tiles.add(.{ .tile = tile, .live_at = @intCast(self.tile_live.len - 1) });
        self.tile_live.at(self.tile_live.len - 1).* = index;
        self.tile_buckets.at(self.tileBucketOf(keyOf(tile))).* = .{ .key = keyOf(tile), .at = index };
        return index;
    }

    /// A column left its tile: the tile goes with its last.
    fn leaveTile(self: *Space, index: u32, column: Column) void {
        const held = self.tiles.at(index);
        held.columns &= ~tileBit(column);
        if (held.columns != 0) return;
        const last = self.tile_live.at(self.tile_live.len - 1).*;
        self.tile_live.at(held.live_at).* = last;
        self.tiles.at(last).live_at = held.live_at;
        self.tile_live.pop();
        var hole = self.tileBucketOf(keyOf(held.tile));
        assert(self.tile_buckets.at(hole).at == index);
        var at = hole;
        while (true) {
            at = (at + 1) & self.tile_mask;
            const bucket = self.tile_buckets.at(at);
            if (bucket.at == none) break;
            const home = @as(usize, @truncate(hashOf(bucket.key))) & self.tile_mask;
            const stays = if (hole <= at) (home > hole and home <= at) else (home > hole or home <= at);
            if (stays) continue;
            self.tile_buckets.at(hole).* = bucket.*;
            hole = at;
        }
        self.tile_buckets.at(hole).* = .{};
        self.tiles.remove(index);
    }

    /// A column's dense index, if it holds entities or ticks.
    pub fn indexOf(self: *const Space, column: Column) ?u32 {
        return self.lookup(keyOf(column));
    }

    pub fn data(self: *const Space, index: u32) *ColumnData {
        return self.columns.at(index);
    }

    /// A column's dense index, made if it had none.
    pub fn ensureColumn(self: *Space, column: Column) !u32 {
        const key = keyOf(column);
        if (self.lookup(key)) |index| return index;
        if ((self.live.len + 1) * 2 > self.buckets.len) try self.rehash(self.live.len + 1);
        try self.live.ensure(self.live.len + 1);
        self.columns_made += 1;
        const index = try self.columns.add(.{ .column = column, .made = self.columns_made, .live_at = @intCast(self.live.len - 1) });
        self.live.at(self.live.len - 1).* = index;
        self.buckets.at(self.bucketOf(key)).* = .{ .key = key, .at = index };
        return index;
    }

    /// A column that holds no entities lets its index go.
    pub fn releaseColumn(self: *Space, index: u32) void {
        const held = self.columns.at(index);
        // Listed as emptied, it goes when the list is.
        if (held.count != 0 or held.emptied) return;
        const key = keyOf(held.column);
        // The last live column takes its place in the list.
        const last = self.live.at(self.live.len - 1).*;
        self.live.at(held.live_at).* = last;
        self.columns.at(last).live_at = held.live_at;
        self.live.pop();
        self.unhash(key);
        assert(held.tile == none);
        if (self.last_key == key) {
            self.last_key = std.math.maxInt(u128);
            self.last_index = none;
        }
        // A released build leaves the bytes of what is let go, which still name when it was made.
        held.made = 0;
        self.columns.remove(index);
    }

    /// A column left with nothing waits for the tick's end to be let go: one emptied and filled
    /// again within a tick keeps its index.
    fn letGo(self: *Space, index: u32) void {
        const held = self.columns.at(index);
        if (held.count != 0 or held.emptied) return;
        _ = self.emptied.append(index) catch return self.releaseColumn(index);
        held.emptied = true;
    }

    /// The columns emptied this tick that are empty still are let go.
    pub fn releaseEmptied(self: *Space) void {
        self.sweepCells();
        for (0..self.emptied.len) |at| {
            const index = self.emptied.at(at).*;
            self.columns.at(index).emptied = false;
            self.releaseColumn(index);
        }
        self.emptied.reset();
    }

    /// Every column with an index, in no order: `columnCount` of them, the `at`th by `columnAt`.
    /// Walks that go in an order sort what they find.
    pub fn columnCount(self: *const Space) usize {
        return self.live.len;
    }

    pub fn columnAt(self: *const Space, at: usize) *ColumnData {
        return self.columns.at(self.live.at(at).*);
    }

    /// Whether a column holds entities of a kind that is stored.
    pub fn holdsStored(self: *const Space, held: *const ColumnData) bool {
        var at = held.first_run;
        while (at != none) {
            const run = self.runs.at(at);
            if (!self.unstored.has(run.kind)) return true;
            at = run.next;
        }
        return false;
    }

    /// Entities of every kind in a column.
    pub fn countIn(self: *const Space, column: Column) usize {
        return if (self.indexOf(column)) |index| self.columns.at(index).count else 0;
    }

    /// Rises whenever the column's entities come, go or move; zero for a column with none.
    pub fn revision(self: *const Space, column: Column) u64 {
        const index = self.indexOf(column) orelse return 0;
        const held = self.columns.at(index);
        return if (held.count == 0) 0 else held.revision;
    }

    /// Rises whenever the column's entities of some kinds come, go or move, and whenever a kind's
    /// last one here goes; zero for a column with none of them. What other kinds do leaves it.
    pub fn revisionOf(self: *const Space, column: Column, kinds: Kinds) u64 {
        const index = self.indexOf(column) orelse return 0;
        const held = self.columns.at(index);
        var latest: u64 = 0;
        if (held.folded & kinds.fold() != 0) {
            var at = held.first_run;
            while (at != none) {
                const run = self.runs.at(at);
                if (kinds.has(run.kind)) latest = @max(latest, run.revision);
                at = run.next;
            }
        }
        if (latest == 0) return 0;
        return @max(latest, held.gone_revision);
    }

    // Entities.

    fn placeOf(self: *const Space, entity: Id) ?*directory_module.Entry {
        const slot = self.directory.slotOf(entity) orelse return null;
        const entry = self.directory.entry(slot);
        return if (entry.space_column == none) null else entry;
    }

    pub fn contains(self: *const Space, entity: Id) bool {
        return self.placeOf(entity) != null;
    }

    fn entryAt(self: *const Space, block: *const Block, row: u32) Entry {
        return .{
            .id = block.id[row],
            .slot = block.slot[row],
            .section = coordinate(block.y[row]),
            .entered = block.entered[row],
            .position = block.position(row),
            .shape = .{ .kind = self.runs.at(block.run).kind, .half_width = block.half_width[row], .height = block.height[row] },
        };
    }

    pub const Placed = struct { entry: Entry, world: u32 };

    /// The entity in a slot, and its world, where it is placed.
    pub fn atSlot(self: *const Space, slot: u32) ?Placed {
        if (slot >= self.directory.high()) return null;
        const place = self.directory.entry(slot);
        if (place.space_column == none) return null;
        const block = self.blocks.at(place.space_block);
        const row = place.space_row;
        // The kind as its directory entry has it, which is in hand.
        return .{ .entry = .{
            .id = block.id[row],
            .slot = slot,
            .section = coordinate(block.y[row]),
            .entered = block.entered[row],
            .position = block.position(row),
            .shape = .{ .kind = place.kind, .half_width = block.half_width[row], .height = block.height[row] },
        }, .world = self.columns.at(place.space_column).column.world };
    }

    pub fn get(self: *const Space, entity: Id) ?Entry {
        const entry = self.placeOf(entity) orelse return null;
        return self.entryAt(self.blocks.at(entry.space_block), entry.space_row);
    }

    pub fn columnHolding(self: *const Space, entity: Id) ?Column {
        const entry = self.placeOf(entity) orelse return null;
        return self.columns.at(entry.space_column).column;
    }

    /// The runs of a column, to read their blocks.
    pub fn runAt(self: *const Space, index: u32) *const Run {
        return self.runs.at(index);
    }

    pub fn blockAt(self: *const Space, index: u32) *const Block {
        return self.blocks.at(index);
    }

    /// The entities of the kinds of the column at a dense index, in no order.
    pub fn entriesAt(self: *const Space, index: u32, kinds: Kinds) Entries {
        const held = self.columns.at(index);
        return .{ .space = self, .run = if (held.folded & kinds.fold() == 0) none else held.first_run, .kinds = kinds };
    }

    pub fn entries(self: *const Space, column: Column, kinds: Kinds) Entries {
        const index = self.indexOf(column) orelse return .{ .space = self, .run = none, .kinds = kinds };
        return self.entriesAt(index, kinds);
    }

    /// The entities of some kinds of a column that may have their feet in a box, in no order: a
    /// run with cells gives only those of the cells the box reaches, any other all of its own.
    fn candidates(self: *const Space, column: Column, kinds: Kinds, within: ?Feet) Candidates {
        const index = self.indexOf(column) orelse return .{ .space = self, .run = none, .kinds = kinds, .within = within };
        const held = self.columns.at(index);
        return .{
            .space = self,
            .run = if (held.folded & kinds.fold() == 0) none else held.first_run,
            .kinds = kinds,
            .within = within,
            .base = .{ @floatFromInt(@as(i64, column.x) * 16), @floatFromInt(@as(i64, column.z) * 16) },
        };
    }

    const Candidates = struct {
        space: *const Space,
        run: u32,
        kinds: Kinds,
        within: ?Feet,
        base: [2]f64 = .{ 0, 0 },
        /// The run's blocks, walked row by row, or its cells, walked list by list.
        block: u32 = none,
        row: u32 = 0,
        cells: u32 = none,
        xs: [2]usize = .{ 0, 0 },
        zs: [2]usize = .{ 0, 0 },
        cx: usize = 0,
        cz: usize = 0,
        spot: u32 = none,

        fn next(self: *Candidates) ?Entry {
            const space = self.space;
            while (true) {
                if (self.block != none) {
                    const block = space.blocks.at(self.block);
                    if (self.row < block.count) {
                        const row = self.row;
                        self.row += 1;
                        return space.entryAt(block, row);
                    }
                    self.block = block.next;
                    self.row = 0;
                    continue;
                }
                if (self.cells != none) {
                    if (self.spot != none) {
                        const spot = space.spots.at(self.spot);
                        self.spot = spot.next;
                        return .{
                            .id = spot.id,
                            .slot = spot.slot,
                            .section = coordinate(spot.y),
                            .entered = spot.entered,
                            .position = spot.position(),
                            .shape = .{ .kind = spot.kind, .half_width = spot.half_width, .height = spot.height },
                        };
                    }
                    // The next cell the box reaches, or the next run once none is left.
                    if (self.cx < self.xs[1]) {
                        self.cx += 1;
                    } else if (self.cz < self.zs[1]) {
                        self.cz += 1;
                        self.cx = self.xs[0];
                    } else {
                        self.cells = none;
                        continue;
                    }
                    self.spot = space.cell_heads.at(self.cells).heads[self.cx + self.cz * cells_across];
                    continue;
                }
                if (self.run == none) return null;
                const run = space.runs.at(self.run);
                self.run = run.next;
                if (!self.kinds.has(run.kind)) continue;
                const feet = self.within orelse {
                    self.block = run.first;
                    continue;
                };
                if (run.cells == none) {
                    self.block = run.first;
                    continue;
                }
                // Feet are in the cell they are in: a thousandth of a block more, so rounding
                // never leaves one out.
                const xs = cellSpan(feet.low[0] - 0.001 - self.base[0], feet.high[0] + 0.001 - self.base[0]) orelse continue;
                const zs = cellSpan(feet.low[2] - 0.001 - self.base[1], feet.high[2] + 0.001 - self.base[1]) orelse continue;
                self.cells = run.cells;
                self.xs = xs;
                self.zs = zs;
                self.cx = xs[0];
                self.cz = zs[0];
                self.spot = space.cell_heads.at(run.cells).heads[xs[0] + zs[0] * cells_across];
            }
        }
    };

    pub const Entries = struct {
        space: *const Space,
        run: u32,
        block: u32 = none,
        row: u32 = 0,
        kinds: Kinds,

        pub fn next(self: *Entries) ?Entry {
            while (true) {
                if (self.block != none) {
                    const block = self.space.blocks.at(self.block);
                    if (self.row < block.count) {
                        const row = self.row;
                        self.row += 1;
                        return self.space.entryAt(block, row);
                    }
                    self.block = block.next;
                    self.row = 0;
                    continue;
                }
                if (self.run == none) return null;
                const run = self.space.runs.at(self.run);
                self.run = run.next;
                if (self.kinds.has(run.kind)) self.block = run.first;
            }
        }
    };

    /// The runs of the kinds of the column at a dense index: each run's blocks are the entities
    /// of its kind there, to read a vector at a time.
    pub fn runsAt(self: *const Space, index: u32, kinds: Kinds) Runs {
        const held = self.columns.at(index);
        return .{ .space = self, .at = if (held.folded & kinds.fold() == 0) none else held.first_run, .kinds = kinds };
    }

    pub const Runs = struct {
        space: *const Space,
        at: u32,
        kinds: Kinds,

        pub fn next(self: *Runs) ?*const Run {
            while (self.at != none) {
                const run = self.space.runs.at(self.at);
                self.at = run.next;
                if (self.kinds.has(run.kind)) return run;
            }
            return null;
        }
    };

    /// The entities of some kinds in the column at a dense index whose horizontal distance from
    /// `a` is within `a_reach` and from `b` is not, or the other way round: those a circle that
    /// moved from one place to the other passed over. Only those are made entries and visited.
    pub fn eachCrossing(self: *const Space, index: u32, kinds: Kinds, a: [2]f64, a_reach: f64, b: [2]f64, b_reach: f64, context: anytype, comptime visit: fn (@TypeOf(context), Entry) anyerror!void) !void {
        const a_squared = a_reach * a_reach;
        const b_squared = b_reach * b_reach;
        var runs = self.runsAt(index, kinds);
        while (runs.next()) |run| {
            var at = run.first;
            while (at != none) {
                const block = self.blocks.at(at);
                for (0..block.count) |row| {
                    const ax = block.x[row] - a[0];
                    const az = block.z[row] - a[1];
                    const bx = block.x[row] - b[0];
                    const bz = block.z[row] - b[1];
                    if ((ax * ax + az * az <= a_squared) == (bx * bx + bz * bz <= b_squared)) continue;
                    try visit(context, self.entryAt(block, @intCast(row)));
                }
                at = block.next;
            }
        }
    }

    fn changed(self: *Space, held: *ColumnData, run: *Run) void {
        self.changes += 1;
        held.revision = self.changes;
        run.revision = self.changes;
    }

    /// The run of a kind in a column, made if it had none.
    fn runOf(self: *Space, index: u32, kind: u32) !u32 {
        const held = self.columns.at(index);
        var at = held.first_run;
        while (at != none) {
            const run = self.runs.at(at);
            if (run.kind == kind) return at;
            at = run.next;
        }
        // Its first run puts it in its tile, where queries far around a point look.
        if (held.first_run == none) {
            const tile = try self.ensureTile(held.column);
            self.tiles.at(tile).columns |= tileBit(held.column);
            held.tile = tile;
        }
        const made = try self.runs.add(.{ .kind = kind, .column = index, .next = held.first_run });
        held.first_run = made;
        held.folded |= foldOf(kind);
        self.tiles.at(held.tile).folded |= foldOf(kind);
        if (self.indexed[kind] != no_index) self.tiles.at(held.tile).kind_masks[self.indexed[kind]] |= tileBit(held.column);
        return made;
    }

    /// A run with nothing left goes, and the column says a kind went.
    fn dropRun(self: *Space, index: u32, dropped: u32) void {
        // Its cells go with it.
        self.dropCells(dropped);
        const held = self.columns.at(index);
        const kind = self.runs.at(dropped).kind;
        if (self.indexed[kind] != no_index) self.tiles.at(held.tile).kind_masks[self.indexed[kind]] &= ~tileBit(held.column);
        var link = &held.first_run;
        while (link.* != dropped) link = &self.runs.at(link.*).next;
        link.* = self.runs.at(dropped).next;
        self.runs.remove(dropped);
        // Its last run gone, it leaves its tile: it is found by its column alone.
        if (held.first_run == none) {
            self.leaveTile(held.tile, held.column);
            held.tile = none;
        }
        self.changes += 1;
        held.gone_revision = self.changes;
        held.folded = 0;
        var at = held.first_run;
        while (at != none) {
            const run = self.runs.at(at);
            held.folded |= foldOf(run.kind);
            at = run.next;
        }
    }

    /// An entity comes into the world: last of its section.
    pub fn insert(self: *Space, entity: Id, world: u32, position: [3]f64, shape: Shape) !void {
        assert(shape.half_width <= max_half_width);
        const slot = self.directory.slotOf(entity) orelse return error.NotInMemory;
        // Below the directory's capacity, which is the room of each.
        self.noted.fillTo(slot + 1, 0) catch unreachable;
        self.spot_of.fillTo(slot + 1, none) catch unreachable;
        const at = try self.reserve(slot);
        errdefer self.unreserve(slot, at);
        try self.putPlace(entity, world, position, shape);
        self.fill(at, slot, .placed);
    }

    fn putPlace(self: *Space, entity: Id, world: u32, position: [3]f64, shape: Shape) !void {
        const slot = self.directory.slotOf(entity) orelse return error.NotInMemory;
        return self.putPlaceSlot(slot, entity, world, position, shape);
    }

    fn putPlaceSlot(self: *Space, slot: u32, entity: Id, world: u32, position: [3]f64, shape: Shape) !void {
        assert(shape.kind < Kinds.max_kinds);
        const entry = self.directory.entry(slot);
        if (entry.space_column != none) return error.AlreadyPlaced;
        const index = try self.ensureColumn(columnOf(world, position));
        errdefer self.releaseColumn(index);
        const run_index = try self.runOf(index, shape.kind);
        const run = self.runs.at(run_index);
        errdefer if (run.count == 0) self.dropRun(index, run_index);
        if (run.last == none or self.blocks.at(run.last).count == block_rows) {
            const fresh = try self.blocks.add(undefined);
            const block = self.blocks.at(fresh);
            block.previous = run.last;
            block.next = none;
            block.count = 0;
            block.run = run_index;
            if (run.last == none) run.first = fresh else self.blocks.at(run.last).next = fresh;
            run.last = fresh;
        }
        const block = self.blocks.at(run.last);
        const row = block.count;
        block.count += 1;
        block.x[row] = position[0];
        block.y[row] = position[1];
        block.z[row] = position[2];
        block.half_width[row] = shape.half_width;
        block.height[row] = shape.height;
        block.entered[row] = self.entered;
        block.slot[row] = slot;
        block.id[row] = entity;
        entry.space_column = index;
        entry.space_block = run.last;
        entry.space_row = @intCast(row);
        self.cellLink(run_index, block, @intCast(row));
        const held = self.columns.at(index);
        held.count += 1;
        run.count += 1;
        self.placed += 1;
        self.kind_placed[shape.kind] += 1;
        self.entered += 1;
        self.changed(held, run);
    }

    // The log.

    /// Room in the log for the change about to be made, taken before making it so a change is
    /// never made unlogged.
    /// Once a tick for a slot: whoever takes the log looks at the slot as it then is.
    fn reserve(self: *Space, slot: u32) !?usize {
        if (!self.logging or self.noted.at(slot).* == self.log_epoch) return null;
        const at = try self.log.grow();
        self.noted.at(slot).* = self.log_epoch;
        return at;
    }

    fn unreserve(self: *Space, slot: u32, at: ?usize) void {
        if (at) |index| {
            assert(index + 1 == self.log.len);
            self.log.pop();
            self.noted.at(slot).* = 0;
        }
    }

    fn fill(self: *Space, at: ?usize, slot: u32, event: Change.Event) void {
        if (at) |index| self.log.at(index).* = .{ .slot = slot, .event = event };
    }

    /// Takes the log: what changed since it was last taken. Good until the next change.
    pub fn logged(self: *const Space) Array(Change) {
        return self.log;
    }

    /// Notes a change that may not fail: past room, whoever takes the log looks over everything.
    fn note(self: *Space, slot: u32, event: Change.Event) void {
        const at = self.reserve(slot) catch {
            self.log_overflowed = true;
            return;
        };
        self.fill(at, slot, event);
    }

    pub fn clearLog(self: *Space) void {
        self.log.reset();
        self.log_epoch +%= 1;
        if (self.log_epoch == 0) {
            @memset(self.noted.valid(), 0);
            self.log_epoch = 1;
        }
        self.log_overflowed = false;
    }

    pub fn remove(self: *Space, entity: Id) void {
        const slot = self.directory.slotOf(entity) orelse return;
        if (self.directory.entry(slot).space_column == none) return;
        // A log that cannot grow is where vanilla runs out of heap: the removal still stands,
        // and whoever takes the log looks over everything.
        const at = self.reserve(slot) catch {
            self.log_overflowed = true;
            self.unplace(slot);
            return;
        };
        self.unplace(slot);
        self.fill(at, slot, .removed);
    }

    fn unplace(self: *Space, slot: u32) void {
        const entry = self.directory.entry(slot);
        if (entry.space_column == none) return;
        const index = entry.space_column;
        const held = self.columns.at(index);
        const hole = self.blocks.at(entry.space_block);
        const hole_row = entry.space_row;
        const run_index = hole.run;
        const run = self.runs.at(run_index);
        self.kind_placed[run.kind] -= 1;
        self.cellUnlink(run, slot);
        // The run's last entity fills the hole.
        const last = self.blocks.at(run.last);
        const last_row = last.count - 1;
        if (hole != last or hole_row != last_row) {
            hole.x[hole_row] = last.x[last_row];
            hole.y[hole_row] = last.y[last_row];
            hole.z[hole_row] = last.z[last_row];
            hole.half_width[hole_row] = last.half_width[last_row];
            hole.height[hole_row] = last.height[last_row];
            hole.entered[hole_row] = last.entered[last_row];
            hole.slot[hole_row] = last.slot[last_row];
            hole.id[hole_row] = last.id[last_row];
            const moved = self.directory.entry(last.slot[last_row]);
            moved.space_block = entry.space_block;
            moved.space_row = hole_row;
        }
        last.count -= 1;
        if (last.count == 0) {
            const emptied = run.last;
            run.last = last.previous;
            if (run.last == none) run.first = none else self.blocks.at(run.last).next = none;
            self.blocks.remove(emptied);
        }
        entry.space_column = none;
        held.count -= 1;
        run.count -= 1;
        if (run.cells != none and run.count * 2 < self.crowded) self.dropCells(run_index);
        self.placed -= 1;
        self.changed(held, run);
        if (run.count == 0) self.dropRun(index, run_index);
        self.letGo(index);
    }

    /// An entity moved: into another column or section it comes last there; within its section
    /// it keeps its turn.
    pub fn moveById(self: *Space, entity: Id, world: u32, position: [3]f64) !void {
        const slot = self.directory.slotOf(entity) orelse return error.NotPlaced;
        return self.move(slot, world, position);
    }

    /// The entity in a slot moved, as `move`.
    pub fn move(self: *Space, slot: u32, world: u32, position: [3]f64) !void {
        const entry = self.directory.entry(slot);
        if (entry.space_column == none) return error.NotPlaced;
        const entity = entry.id;
        const held = self.columns.at(entry.space_column);
        const block = self.blocks.at(entry.space_block);
        const row = entry.space_row;
        assert(block.slot[row] == slot);
        if (std.meta.eql(held.column, columnOf(world, position))) {
            if (block.x[row] == position[0] and block.y[row] == position[1] and block.z[row] == position[2]) return;
            const at = if (self.unlogged_moves.has(self.runs.at(block.run).kind)) null else try self.reserve(slot);
            if (coordinate(position[1]) != coordinate(block.y[row])) {
                block.entered[row] = self.entered;
                self.entered += 1;
            }
            block.x[row] = position[0];
            block.y[row] = position[1];
            block.z[row] = position[2];
            // Its spot moves with it, into another cell's list if it came into another cell.
            const spot = self.spot_of.at(slot).*;
            if (spot != none) {
                const moved = self.spots.at(spot);
                const from = cellIn(moved.position());
                moved.x = position[0];
                moved.y = position[1];
                moved.z = position[2];
                moved.entered = block.entered[row];
                const to = cellIn(position);
                if (from != to) {
                    const run = self.runs.at(block.run);
                    self.leave(run, spot, from);
                    self.join(run, spot, to);
                }
            }
            self.changed(held, self.runs.at(block.run));
            self.fill(at, slot, .moved);
            return;
        }
        const shape: Shape = .{ .kind = self.runs.at(block.run).kind, .half_width = block.half_width[row], .height = block.height[row] };
        const at = try self.reserve(slot);
        errdefer self.unreserve(slot, at);
        self.unplace(slot);
        try self.putPlaceSlot(slot, entity, world, position, shape);
        self.fill(at, slot, .moved);
    }

    /// Something of an entity other than its place or its box changed that those asking after
    /// its column's changes must see, as an item's stack: its column's revision moves as a move's
    /// would, and the entity stays where it is.
    pub fn touch(self: *Space, slot: u32) void {
        const entry = self.directory.entry(slot);
        if (entry.space_column == none) return;
        const block = self.blocks.at(entry.space_block);
        self.changed(self.columns.at(entry.space_column), self.runs.at(block.run));
    }

    /// A new size, as a baby grows up: its box changes, and its turn does not. Its kind stays.
    pub fn reshape(self: *Space, entity: Id, shape: Shape) void {
        const entry = self.placeOf(entity) orelse return;
        const block = self.blocks.at(entry.space_block);
        assert(self.runs.at(block.run).kind == shape.kind);
        assert(shape.half_width <= max_half_width);
        block.half_width[entry.space_row] = shape.half_width;
        block.height[entry.space_row] = shape.height;
        const run = self.runs.at(block.run);
        const spot = self.spot_of.at(block.slot[entry.space_row]).*;
        if (spot != none) {
            self.spots.at(spot).half_width = shape.half_width;
            self.spots.at(spot).height = shape.height;
            run.max_half = @max(run.max_half, shape.half_width);
        }
        self.changed(self.columns.at(entry.space_column), run);
    }

    /// Columns along one axis a range reaches, or null where it is not finite or too far out.
    fn columnRange(low: f64, high: f64) ?[2]i32 {
        if (!std.math.isFinite(low) or !std.math.isFinite(high) or @abs(low) > 3e7 or @abs(high) > 3e7) return null;
        return .{ coordinate(low), coordinate(high) };
    }

    // Lookups.

    /// Whether a column may hold some of the kinds whose fold is `fold`, as `Kinds.fold`: one
    /// lookup, for whoever would walk it, and false only where none is.
    pub fn holdsAny(self: *const Space, column: Column, fold: u64) bool {
        const index = self.indexOf(column) orelse return false;
        return self.columns.at(index).folded & fold != 0;
    }

    /// The revisions of some kinds in the columns within `reach` of a point, summed: revisions
    /// only rise, so the same sum is the same entities there, and what other kinds do leaves it.
    /// What a query asks before looking again at what it saw last time.
    pub fn revisionAround(self: *const Space, world: u32, position: [3]f64, reach: f64, kinds: Kinds) u64 {
        var sum: u64 = 0;
        var x = coordinate(position[0] - reach);
        while (x <= coordinate(position[0] + reach)) : (x += 1) {
            var z = coordinate(position[2] - reach);
            while (z <= coordinate(position[2] + reach)) : (z += 1) sum += self.revisionOf(.{ .world = world, .x = x, .z = z }, kinds);
        }
        return sum;
    }

    /// A kind queried far around a point among more numerous others: its own column masks in
    /// every tile, so `near` walks only the columns it is in. Before any is placed.
    pub fn indexNear(self: *Space, kind: u32) !void {
        if (self.indexed[kind] != no_index) return;
        if (self.indexed_count == max_indexed) return error.TooManyIndexedKinds;
        assert(self.kind_placed[kind] == 0);
        self.indexed[kind] = self.indexed_count;
        self.indexed_count += 1;
    }

    /// Entities of some kinds in the columns at most `radius` from a column on both axes, a tile
    /// at a time: a query far around a point walks the tiles there, not every column.
    pub fn near(self: *const Space, center: Column, radius: i32, kinds: Kinds) Near {
        assert(radius >= 0);
        const low: [2]i32 = .{ center.x -| radius, center.z -| radius };
        const high: [2]i32 = .{ center.x +| radius, center.z +| radius };
        // One kind indexed near walks only the columns its masks say hold it.
        const only: ?u8 = if (kinds.bits.count() == 1) indexed: {
            const index = self.indexed[kinds.bits.findFirstSet().?];
            break :indexed if (index == no_index) null else index;
        } else null;
        return .{ .space = self, .world = center.world, .low = low, .high = high, .kinds = kinds, .fold = kinds.fold(), .mask = only, .tile_low = .{ low[0] >> 3, low[1] >> 3 }, .tile_high = .{ high[0] >> 3, high[1] >> 3 }, .tile = .{ low[0] >> 3, low[1] >> 3 } };
    }

    pub const Near = struct {
        space: *const Space,
        world: u32,
        low: [2]i32,
        high: [2]i32,
        kinds: Kinds,
        fold: u64,
        /// The masks of the one kind asked, if it is indexed near.
        mask: ?u8,
        tile_low: [2]i32,
        tile_high: [2]i32,
        /// The tile looked at next, and the columns of the one at hand left to walk.
        tile: [2]i32,
        columns: u64 = 0,
        origin: [2]i32 = .{ 0, 0 },
        walk: ?Entries = null,
        done: bool = false,
        pub fn next(self: *Near) ?Entry {
            while (true) {
                if (self.walk) |*walk| {
                    if (walk.next()) |entry| return entry;
                    self.walk = null;
                }
                if (self.columns != 0) {
                    const bit: u6 = @intCast(@ctz(self.columns));
                    self.columns &= self.columns - 1;
                    const column: Column = .{ .world = self.world, .x = self.origin[0] + (bit & 7), .z = self.origin[1] + (bit >> 3) };
                    const index = self.space.indexOf(column) orelse continue;
                    self.walk = self.space.entriesAt(index, self.kinds);
                    continue;
                }
                if (!self.nextTile()) return null;
            }
        }

        /// The next tile of the range holding some of the kinds: its columns within the range.
        fn nextTile(self: *Near) bool {
            while (!self.done) {
                const at = self.tile;
                if (at[1] < self.tile_high[1]) self.tile[1] += 1 else if (at[0] < self.tile_high[0]) {
                    self.tile = .{ at[0] + 1, self.tile_low[1] };
                } else self.done = true;
                const index = self.space.tileIndex(.{ .world = self.world, .x = at[0], .z = at[1] }) orelse continue;
                const held = self.space.tileData(index);
                const holding = if (self.mask) |kind| held.kind_masks[kind] else if (held.folded & self.fold != 0) held.columns else 0;
                if (holding == 0) continue;
                self.origin = .{ at[0] * tile_side, at[1] * tile_side };
                self.columns = holding & self.within();
                if (self.columns != 0) return true;
            }
            return false;
        }

        /// The columns of the tile at hand that lie in the range, as its mask has them.
        fn within(self: *const Near) u64 {
            const low_x = @max(self.low[0] - self.origin[0], 0);
            const high_x = @min(self.high[0] - self.origin[0], tile_side - 1);
            const low_z = @max(self.low[1] - self.origin[1], 0);
            const high_z = @min(self.high[1] - self.origin[1], tile_side - 1);
            if (low_x > high_x or low_z > high_z) return 0;
            const row: u64 = ((@as(u64, 1) << @intCast(high_x - low_x + 1)) - 1) << @intCast(low_x);
            var mask: u64 = 0;
            var z = low_z;
            while (z <= high_z) : (z += 1) mask |= row << @intCast(z * tile_side);
            return mask;
        }
    };

    /// The entities of one column whose sections lie from `low` to `high`, in vanilla's order,
    /// a round at a time into `buffer`: between rounds the space may change, and the next round
    /// takes up after the last given.
    pub fn ordered(self: *const Space, column: Column, low: i32, high: i32, kinds: Kinds, buffer: []Entry) Ordered {
        assert(buffer.len >= 2 and low <= high);
        return .{ .space = self, .column = column, .low = low, .high = high, .kinds = kinds, .buffer = buffer };
    }

    /// Whether some entity of some kinds whose feet are within a box is one `accept` takes, in no
    /// order: for a question of whether, not of which first.
    pub fn anyWithin(self: *const Space, world: u32, within: Feet, kinds: Kinds, context: anytype, comptime accept: fn (@TypeOf(context), Entry) bool) bool {
        const xs = columnRange(within.low[0], within.high[0]) orelse return false;
        const zs = columnRange(within.low[2], within.high[2]) orelse return false;
        var x = xs[0];
        while (x <= xs[1]) : (x += 1) {
            var z = zs[0];
            while (z <= zs[1]) : (z += 1) {
                var walk = self.entries(.{ .world = world, .x = x, .z = z }, kinds);
                while (walk.next()) |entry| if (within.contains(entry.position) and accept(context, entry)) return true;
            }
        }
        return false;
    }

    /// The entities of some kinds whose feet are within a box, as vanilla's level finds them: by
    /// column x up, then z as SectionPos.asLong holds it, from 0 up and then the negative ones,
    /// each column's sections by y as one, and in each section as they entered it. A column
    /// holding none of the kinds is passed over at a glance. `visit` returns whether to stop; it
    /// may change the space, a column's next round taking up after the last it gave.
    pub fn eachWithin(self: *Space, world: u32, within: Feet, kinds: Kinds, buffer: []Entry, context: anytype, comptime visit: fn (@TypeOf(context), Entry) anyerror!bool) !void {
        const fold = kinds.fold();
        const xs = columnRange(within.low[0], within.high[0]) orelse return;
        const zs = columnRange(within.low[2], within.high[2]) orelse return;
        const low = coordinate(within.low[1]);
        const high = coordinate(within.high[1]);
        var x = xs[0];
        while (x <= xs[1]) : (x += 1) {
            const spans: [2][2]i32 = .{ .{ @max(zs[0], 0), zs[1] }, .{ zs[0], @min(zs[1], -1) } };
            for (spans) |span| {
                var z = span[0];
                while (z <= span[1]) : (z += 1) {
                    const column: Column = .{ .world = world, .x = x, .z = z };
                    if (!self.holdsAny(column, fold)) continue;
                    self.readCrowded(column, kinds);
                    var walk = self.orderedWithin(column, low, high, kinds, within, buffer);
                    while (true) {
                        const found = try walk.next();
                        if (found.len == 0) break;
                        for (found) |entry| if (try visit(context, entry)) return;
                    }
                }
            }
        }
    }

    /// As `eachWithin`, in no order and with no buffer: for a visit whose effect is the same
    /// whichever comes first, which must not change the space. A crowded run is read by its cells,
    /// so a box in a crowd meets only those near it, and nothing is sorted.
    pub fn eachWithinAnyOrder(self: *Space, world: u32, within: Feet, kinds: Kinds, context: anytype, comptime visit: fn (@TypeOf(context), Entry) anyerror!void) !void {
        const fold = kinds.fold();
        const xs = columnRange(within.low[0], within.high[0]) orelse return;
        const zs = columnRange(within.low[2], within.high[2]) orelse return;
        const low = coordinate(within.low[1]);
        const high = coordinate(within.high[1]);
        var x = xs[0];
        while (x <= xs[1]) : (x += 1) {
            var z = zs[0];
            while (z <= zs[1]) : (z += 1) {
                const column: Column = .{ .world = world, .x = x, .z = z };
                if (!self.holdsAny(column, fold)) continue;
                self.readCrowded(column, kinds);
                var walk = self.candidates(column, kinds, within);
                while (walk.next()) |entry| {
                    if (entry.section < low or entry.section > high or !within.contains(entry.position)) continue;
                    try visit(context, entry);
                }
            }
        }
    }

    /// A crowded run of the kinds in a column is read by its cells, made the first time a lookup
    /// reads it crowded and kept while lookups keep reading it, as `each` reads one.
    fn readCrowded(self: *Space, column: Column, kinds: Kinds) void {
        if (!self.read_cells) return;
        const index = self.indexOf(column) orelse return;
        var run_at = self.columns.at(index).first_run;
        while (run_at != none) {
            const run_index = run_at;
            const run = self.runs.at(run_index);
            run_at = run.next;
            if (!kinds.has(run.kind) or run.count <= self.crowded) continue;
            if (run.cells == none) self.makeCells(run_index);
            run.looked = self.lookup_round;
        }
    }

    /// As `ordered`, of those whose feet are within a box only: for a caller that takes no other,
    /// the rest are passed over before they are put in order.
    pub fn orderedWithin(self: *const Space, column: Column, low: i32, high: i32, kinds: Kinds, within: Feet, buffer: []Entry) Ordered {
        var walk = self.ordered(column, low, high, kinds, buffer);
        walk.within = within;
        return walk;
    }

    pub const Ordered = struct {
        space: *const Space,
        column: Column,
        low: i32,
        high: i32,
        kinds: Kinds,
        buffer: []Entry,
        after: ?Entry = null,
        done: bool = false,
        within: ?Feet = null,

        /// Each round keeps the least past the last given, halving when the buffer fills.
        pub fn next(self: *Ordered) ![]const Entry {
            if (self.done) return &.{};
            const buffer = self.buffer;
            var held: usize = 0;
            var cutoff: ?Entry = null;
            var more = false;
            var walk = self.space.candidates(self.column, self.kinds, self.within);
            while (walk.next()) |entry| {
                if (entry.section < self.low or entry.section > self.high) continue;
                if (self.within) |feet| if (!feet.contains(entry.position)) continue;
                if (self.after) |last| if (!before(last, entry)) continue;
                if (cutoff) |limit| if (before(limit, entry)) {
                    more = true;
                    continue;
                };
                if (held == buffer.len) {
                    std.sort.pdq(Entry, buffer, {}, lessThan);
                    held = (buffer.len + 1) / 2;
                    cutoff = buffer[held - 1];
                    more = true;
                    if (before(cutoff.?, entry)) continue;
                }
                buffer[held] = entry;
                held += 1;
            }
            std.sort.pdq(Entry, buffer[0..held], {}, lessThan);
            self.done = !more or held == 0;
            if (held > 0) self.after = buffer[held - 1];
            return buffer[0..held];
        }
    };

    /// Visits the entities whose boxes meet a box, as EntitySectionStorage.getEntities finds
    /// them: in the sections from 2 blocks out of it in x and z and 4 below it, by column x up,
    /// then z as an unsigned field, then each column's sections by y as one, and in each
    /// section as they entered it. As vanilla's list, every one is found before the first is
    /// visited, so a visit may change the space and still the rest are met as found; one gone
    /// meanwhile is still met, for the visit to pass over. `visit` returns whether to stop.
    pub fn each(self: *Space, world: u32, query: Box, kinds: Kinds, context: anytype, comptime visit: fn (@TypeOf(context), Entry) anyerror!bool) !void {
        if (self.placed == 0) return;
        if (self.depth == max_depth) return error.LookupsTooDeep;
        const found = &self.found[self.depth];
        self.depth += 1;
        defer self.depth -= 1;
        var found_count: usize = 0;
        const folded = kinds.fold();
        const first: [3]i32 = .{ coordinate(query.min[0] - 2), coordinate(query.min[1] - 4), coordinate(query.min[2] - 2) };
        const last: [3]i32 = .{ coordinate(query.max[0] + 2), coordinate(query.max[1]), coordinate(query.max[2] + 2) };
        var x = first[0];
        while (x <= last[0]) : (x += 1) {
            const spans: [2][2]i32 = .{ .{ @max(first[2], 0), last[2] }, .{ first[2], @min(last[2], -1) } };
            for (spans) |span| {
                var z = span[0];
                while (z <= span[1]) : (z += 1) {
                    const index = self.indexOf(.{ .world = world, .x = x, .z = z }) orelse continue;
                    const held = self.columns.at(index);
                    if (held.folded & folded == 0) continue;
                    var finds: Finds = .{ .found = found, .count = found_count };
                    _ = try self.meetingIn(held, kinds, query, .{ first[1], last[1] }, &finds, Finds.add);
                    try self.sortFound(found, found_count, finds.count);
                    found_count = finds.count;
                }
            }
        }
        for (0..found_count) |at| if (try visit(context, found.at(at).*)) return;
    }

    /// As `each`, in no order: for a visit whose effect is the same whichever comes first, as a
    /// count up to a bound, which must not change the space. Each is visited as it is met, nothing
    /// is found ahead or sorted, and the walk ends when `visit` returns that it stops.
    pub fn eachAnyOrder(self: *Space, world: u32, query: Box, kinds: Kinds, context: anytype, comptime visit: fn (@TypeOf(context), Entry) anyerror!bool) !void {
        if (self.placed == 0) return;
        const folded = kinds.fold();
        const first: [3]i32 = .{ coordinate(query.min[0] - 2), coordinate(query.min[1] - 4), coordinate(query.min[2] - 2) };
        const last: [3]i32 = .{ coordinate(query.max[0] + 2), coordinate(query.max[1]), coordinate(query.max[2] + 2) };
        var x = first[0];
        while (x <= last[0]) : (x += 1) {
            var z = first[2];
            while (z <= last[2]) : (z += 1) {
                const index = self.indexOf(.{ .world = world, .x = x, .z = z }) orelse continue;
                const held = self.columns.at(index);
                if (held.folded & folded == 0) continue;
                if (try self.meetingIn(held, kinds, query, .{ first[1], last[1] }, context, visit)) return;
            }
        }
    }

    /// What `each` keeps of a column's finds, to sort before any is visited.
    const Finds = struct {
        found: *Array(Entry),
        count: usize,

        fn add(finds: *Finds, entry: Entry) !bool {
            try finds.found.ensure(finds.count + 1);
            finds.found.at(finds.count).* = entry;
            finds.count += 1;
            return false;
        }
    };

    /// Visits the entities of some kinds in a column whose boxes meet a query, and whose sections
    /// are within `sections`, run by run in no order. Whether `visit` stopped the walk.
    fn meetingIn(self: *Space, held: *const ColumnData, kinds: Kinds, query: Box, sections: [2]i32, context: anytype, comptime visit: fn (@TypeOf(context), Entry) anyerror!bool) !bool {
        var run_at = held.first_run;
        while (run_at != none) {
            const run_index = run_at;
            const run = self.runs.at(run_index);
            run_at = run.next;
            if (!kinds.has(run.kind)) continue;
            // A crowded run is read by the cells the query may meet entities from, made the first
            // time a lookup reads it crowded.
            if (self.read_cells and run.count > self.crowded) {
                if (run.cells == none) self.makeCells(run_index);
                if (run.cells != none) {
                    run.looked = self.lookup_round;
                    if (try self.meetingInCells(held, run, query, sections, context, visit)) return true;
                    continue;
                }
            }
            var at = run.first;
            while (at != none) {
                const block = self.blocks.at(at);
                for (0..block.count) |r| {
                    const row: u32 = @intCast(r);
                    const section = coordinate(block.y[row]);
                    if (section < sections[0] or section > sections[1]) continue;
                    const half: f64 = block.half_width[row];
                    const box_of_row: Box = .{
                        .min = .{ block.x[row] - half, block.y[row], block.z[row] - half },
                        .max = .{ block.x[row] + half, block.y[row] + block.height[row], block.z[row] + half },
                    };
                    if (!box_of_row.intersects(query)) continue;
                    if (try visit(context, self.entryAt(block, row))) return true;
                }
                at = block.next;
            }
        }
        return false;
    }

    /// As `meetingIn` for a crowded run, from the cells their feet may be in: an entity's box
    /// reaches no further from its feet than the run's widest half width. The same entities
    /// reading all its blocks meets, in another order, which `sortFound` then gives.
    fn meetingInCells(self: *Space, held: *const ColumnData, run: *const Run, query: Box, sections: [2]i32, context: anytype, comptime visit: fn (@TypeOf(context), Entry) anyerror!bool) !bool {
        // A thousandth of a block more, so rounding never leaves out a cell an entity is in.
        const reach: f64 = @as(f64, run.max_half) + 0.001;
        const base_x: f64 = @floatFromInt(@as(i64, held.column.x) * 16);
        const base_z: f64 = @floatFromInt(@as(i64, held.column.z) * 16);
        const xs = cellSpan(query.min[0] - reach - base_x, query.max[0] + reach - base_x) orelse return false;
        const zs = cellSpan(query.min[2] - reach - base_z, query.max[2] + reach - base_z) orelse return false;
        const heads = &self.cell_heads.at(run.cells).heads;
        for (zs[0]..zs[1] + 1) |cz| for (xs[0]..xs[1] + 1) |cx| {
            // Each entity a line: all that is tested, and all an entry is made of.
            var at = heads[cx + cz * cells_across];
            while (at != none) {
                const spot = self.spots.at(at);
                at = spot.next;
                const section = coordinate(spot.y);
                if (section < sections[0] or section > sections[1]) continue;
                const half: f64 = spot.half_width;
                const box_of_spot: Box = .{
                    .min = .{ spot.x - half, spot.y, spot.z - half },
                    .max = .{ spot.x + half, spot.y + spot.height, spot.z + half },
                };
                if (!box_of_spot.intersects(query)) continue;
                if (try visit(context, .{
                    .id = spot.id,
                    .slot = spot.slot,
                    .section = section,
                    .entered = spot.entered,
                    .position = spot.position(),
                    .shape = .{ .kind = spot.kind, .half_width = spot.half_width, .height = spot.height },
                })) return true;
            }
        };
        return false;
    }

    /// A column's finds in the order `before` gives. Entries never tie, so every sort gives the same
    /// order. Most finds in a column are none or a few, put in order in place. More are ordered by
    /// a key each, its order (`before`) above its place, and then moved once each to where its key
    /// went: a crowd costs a sort of integers and a move of each entry, not a sort of entries.
    fn sortFound(self: *Space, found: *Array(Entry), start: usize, end: usize) !void {
        const total = end - start;
        if (total < 2) return;
        if (total <= 16) if (found.run(start, end)) |values| return std.sort.insertion(Entry, values, {}, lessThan);
        // The place takes 32 bits, the time it entered its section 64, and its section's order 20.
        assert(total <= std.math.maxInt(u32));
        try self.sort_keys.ensure(total);
        for (0..total) |place| {
            const entry = found.at(start + place);
            self.sort_keys.at(place).* = @as(u128, sectionOrder(entry.section)) << 96 | @as(u128, entry.entered) << 32 | place;
        }
        if (self.sort_keys.run(0, total)) |keys| {
            std.sort.pdq(u128, keys, {}, std.sort.asc(u128));
        } else {
            const Keys = struct {
                keys: *Array(u128),
                pub fn lessThan(order: @This(), a: usize, b: usize) bool {
                    return order.keys.at(a).* < order.keys.at(b).*;
                }
                pub fn swap(order: @This(), a: usize, b: usize) void {
                    std.mem.swap(u128, order.keys.at(a), order.keys.at(b));
                }
            };
            std.sort.pdqContext(0, total, Keys{ .keys = &self.sort_keys });
        }
        // Each cycle of the permutation moved round once. A key whose place is its own is done.
        for (0..total) |first| {
            if (keyPlace(self.sort_keys.at(first).*) == first) continue;
            const held = found.at(start + first).*;
            var to = first;
            while (true) {
                const from = keyPlace(self.sort_keys.at(to).*);
                self.sort_keys.at(to).* = to;
                if (from == first) {
                    found.at(start + to).* = held;
                    break;
                }
                found.at(start + to).* = found.at(start + from).*;
                to = from;
            }
        }
    }

    fn keyPlace(key: u128) usize {
        return @as(u32, @truncate(key));
    }
};

const testing = std.testing;

const cow: Shape = .{ .kind = 1, .half_width = 0.45, .height = 1.4 };
const Fixture = struct {
    pool: pool_module.Pool,
    directory: Directory,
    space: Space,

    fn init(self: *Fixture, allocator: std.mem.Allocator) !void {
        self.pool = try .init(allocator, 256 * pool_module.page_bytes);
        self.directory = try .init(allocator, &self.pool, 4096);
        self.space = try .init(allocator, &self.pool, &self.directory);
    }

    fn insertAs(self: *Fixture, entity: Id, position: [3]f64, shape: Shape) !void {
        if (self.directory.slotOf(entity) == null) _ = try self.directory.add(entity, shape.kind);
        try self.space.insert(entity, 0, position, shape);
    }

    fn insert(self: *Fixture, entity: Id, position: [3]f64) !void {
        try self.insertAs(entity, position, cow);
    }
};

fn collectOf(space: *Space, query: Box, kinds: Kinds, output: []Id) ![]Id {
    var state: struct { output: []Id, count: usize = 0 } = .{ .output = output };
    try space.each(0, query, kinds, &state, struct {
        fn visit(s: *@TypeOf(state), entry: Entry) anyerror!bool {
            s.output[s.count] = entry.id;
            s.count += 1;
            return false;
        }
    }.visit);
    return output[0..state.count];
}

fn collect(space: *Space, query: Box, output: []Id) ![]Id {
    return collectOf(space, query, .all, output);
}

test "lookups meet entities in vanilla's order and pass over what does not meet" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(arena.allocator());
    const space = &fixture.space;
    // Section y 4, then 0, then -1: vanilla takes 0 first, then 4, then the negative.
    try fixture.insert(1, .{ 8, 70, 8 });
    try fixture.insert(2, .{ 8.5, 2, 8 });
    try fixture.insert(3, .{ 9, -3, 8 });
    // Another column at a negative z comes after every positive one.
    try fixture.insert(4, .{ 8, 70, -1 });
    try fixture.insert(5, .{ 9, 70, 8.5 });
    // Far, and found by no query.
    try fixture.insert(6, .{ 200, 70, 8 });
    var buffer: [8]Id = undefined;
    const all: Box = .{ .min = .{ 0, -10, -5 }, .max = .{ 15, 80, 15 } };
    try testing.expectEqualSlices(Id, &.{ 2, 1, 5, 3, 4 }, try collect(space, all, &buffer));
    // Touching is not meeting.
    try testing.expectEqualSlices(Id, &.{}, try collect(space, .{ .min = .{ 8.45, 71.4, 7 }, .max = .{ 9, 72, 9 } }, &buffer));
    // A move within its section keeps its turn; into another, it comes last there.
    try space.moveById(1, 0, .{ 8.2, 71, 8 });
    try testing.expectEqualSlices(Id, &.{ 2, 1, 5, 3, 4 }, try collect(space, all, &buffer));
    try space.moveById(2, 0, .{ 8.5, 70, 8 });
    try testing.expectEqualSlices(Id, &.{ 1, 5, 2, 3, 4 }, try collect(space, all, &buffer));
    space.remove(5);
    try testing.expectEqualSlices(Id, &.{ 1, 2, 3, 4 }, try collect(space, all, &buffer));
    try testing.expectEqual(@as(usize, 5), space.count());
    // Many in one column span blocks; holes are filled as they go.
    for (0..100) |at| try fixture.insert(100 + at, .{ 1, 64, 1 });
    for (0..100) |at| if (at % 3 == 0) space.remove(100 + at);
    var many: [128]Id = undefined;
    const in_column = try collect(space, .{ .min = .{ 0, 60, 0 }, .max = .{ 2, 70, 2 } }, &many);
    try testing.expectEqual(@as(usize, 66), in_column.len);
    for (in_column[1..], in_column[0 .. in_column.len - 1]) |later, earlier| try testing.expect(later > earlier);
}

test "a lookup in no order meets what the ordered one meets, and stops when asked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var fixture: Fixture = undefined;
    try fixture.init(arena.allocator());
    const space = &fixture.space;
    var prng: std.Random.DefaultPrng = .init(0xc0de);
    const random = prng.random();
    // A crowd in one column, read by its cells, and a few scattered around it.
    for (1..601) |at| try fixture.insert(at, .{ 4 + random.float(f64) * 8, 64 + random.float(f64) * 20, 4 + random.float(f64) * 8 });
    for (601..641) |at| try fixture.insert(at, .{ -20 + random.float(f64) * 56, 64 + random.float(f64) * 20, -20 + random.float(f64) * 56 });
    const Met = struct {
        ids: [640]Id = @splat(0),
        count: usize = 0,
        stop_at: usize = std.math.maxInt(usize),
        fn visit(met: *@This(), entry: Entry) anyerror!bool {
            met.ids[met.count] = entry.id;
            met.count += 1;
            return met.count >= met.stop_at;
        }
    };
    const ordered = try arena.allocator().alloc(Id, 640);
    for (0..200) |_| {
        const low: [3]f64 = .{ -16 + random.float(f64) * 40, 60 + random.float(f64) * 24, -16 + random.float(f64) * 40 };
        const query: Box = .{ .min = low, .max = .{ low[0] + random.float(f64) * 6, low[1] + random.float(f64) * 6, low[2] + random.float(f64) * 6 } };
        const expected = try collect(space, query, ordered);
        var met: Met = .{};
        try space.eachAnyOrder(0, query, .all, &met, Met.visit);
        std.sort.pdq(Id, expected, {}, std.sort.asc(Id));
        std.sort.pdq(Id, met.ids[0..met.count], {}, std.sort.asc(Id));
        try testing.expectEqualSlices(Id, expected, met.ids[0..met.count]);
        if (expected.len < 2) continue;
        var stopped: Met = .{ .stop_at = expected.len / 2 };
        try space.eachAnyOrder(0, query, .all, &stopped, Met.visit);
        try testing.expectEqual(expected.len / 2, stopped.count);
    }
}

test "a column's finds come out in the order sorting the entries themselves gives" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fixture: Fixture = undefined;
    try fixture.init(allocator);
    const space = &fixture.space;
    const found = &space.found[0];
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    const reference = try allocator.alloc(Entry, 9000);
    const times = try allocator.alloc(u64, 9000);
    for (0..200) |_| {
        // Finds that cross pages, keys that cross pages, finds after others, a few or a crowd, in
        // sections on both sides of zero, each with its own time.
        const start = random.uintLessThan(usize, 64);
        const count = if (random.boolean()) random.uintLessThan(usize, 24) else random.uintLessThan(usize, reference.len - 64);
        found.reset();
        try found.ensure(start + count);
        for (times[0..count], 0..) |*time, at| time.* = at * 3 + random.uintLessThan(u64, 3);
        random.shuffle(u64, times[0..count]);
        for (0..count) |at| {
            const entry: Entry = .{
                .id = at,
                .slot = @intCast(at),
                .section = random.intRangeAtMost(i32, -4, 4),
                .entered = if (random.uintLessThan(u8, 8) == 0) times[at] + (@as(u64, 1) << 40) else times[at],
                .position = .{ 0, 0, 0 },
                .shape = cow,
            };
            found.at(start + at).* = entry;
            reference[at] = entry;
        }
        try space.sortFound(found, start, start + count);
        std.sort.pdq(Entry, reference[0..count], {}, lessThan);
        for (reference[0..count], 0..) |entry, at| try testing.expectEqual(entry.id, found.at(start + at).id);
    }
}
