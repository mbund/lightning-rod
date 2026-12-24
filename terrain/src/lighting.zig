const deflate = @import("deflate");
const test_blocks = @import("test_blocks.zig");
const BlockProperties = @import("block_properties").BlockProperties;
const std = @import("std");
const chunk_encoding = @import("chunk_encoding.zig");
const builtin = @import("builtin");
const lighting = @import("lighting");
const game_data = @import("game_data");
const chunks = @import("chunks");
const sessions = @import("sessions");
const worlds = @import("worlds");
const wire_1_21_5 = @import("wire_1_21_5");
const wire_26_3 = @import("wire_26_3");
const support = @import("protocol_support");
const storage = @import("storage");
const metrics = @import("metrics");
const records = @import("records");
const zstandard = @import("zstandard");
const section_hull = @import("occlusion").section_hull;
const memory_light = @import("memory_light.zig");
const MemoryLight = memory_light.MemoryLight;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const assert = std.debug.assert;

const section_views = @import("lighting").section_views;
const maximum_sections = section_views.maximum_sections;
const side = section_views.side;
/// Columns a side of the storage tile light is prepared by.
pub const tile = section_views.tile;
const window_columns = section_views.window_columns;
/// Columns in the lighting workspace.
const columns = window_columns * window_columns;
const height = (maximum_sections + 2) * 16;
const Stamp = section_views.Stamp;
const Section = section_views.Section;
/// Each owner has a separate workspace. Chunk leases protect the input snapshot.
pub const Workspace = struct {
    pub const Region = struct { world: u32, x: i32, z: i32, minimum: i32, count: usize, skylight: bool };

    pub const Work = struct {
        acquired_sections: u64 = 0,
        acquisition_batches: u64 = 0,
        decoded_sections: u64 = 0,
        relights: u64 = 0,
        loaded_rows: u64 = 0,
        propagated_rows: u64 = 0,
        candidate_rows: u64 = 0,
        source_rows: u64 = 0,
    };

    const Timings = struct {
        acquire: metrics.Timer = .{},
        snapshot: metrics.Timer = .{},
        materials: metrics.Timer = .{},
        propagate: metrics.Timer = .{},
    };

    const Preparation = struct {
        previous: [columns * maximum_sections]u64 = undefined,
        positions: [columns * maximum_sections]chunks.Section = undefined,
        indices: [columns * maximum_sections]usize = undefined,
        order: [columns * maximum_sections]u16 = undefined,
        sorted_positions: [columns * maximum_sections]chunks.Section = undefined,
        sorted_indices: [columns * maximum_sections]usize = undefined,
        leases: []chunks.Lease,
        requests: []chunks.Chunks.Preparation,
        ready: []bool,
    };
    /// Reads block sections for the solver. Its budget bounds a batch.
    client: chunks.Chunks.Client,
    preparation: Preparation,
    work: Work = .{},
    timings: Timings = .{},
    engine: lighting.Engine,
    states: []u16,
    region: ?Region = null,
    pending: ?Region = null,
    watch: *chunks.Watch,
    versions: [columns * maximum_sections]u64 = @splat(0),
    copied: [columns * maximum_sections]bool = @splat(false),
    /// The column of the tile the section views, hull faces, frame and light masks are of.
    target: usize = window_columns + 1,
    coverage: u32 = 0,
    input_ready: bool = false,
    /// Only the column selected and those around it were read: nothing is solved from it.
    partial: bool = false,
    stamps: [columns * maximum_sections]Stamp = @splat(.{}),
    uniforms: [columns * maximum_sections]?u16 = @splat(null),
    section_views: [maximum_sections]Section = undefined,
    biome_values: [columns * maximum_sections][64]u16 = undefined,
    biome_present: [columns * maximum_sections]bool = @splat(false),

    pub fn init(allocator: std.mem.Allocator, client: chunks.Chunks.Client, registry: lighting.Registry) !*Workspace {
        const self = try allocator.create(Workspace);
        const terrain = client.chunks;
        const capacity = client.budget();
        self.* = .{
            .client = client,
            .watch = try chunks.Watch.init(allocator, terrain, columns * maximum_sections),
            .engine = try lighting.Engine.init(allocator, .{ .x = side, .y = height, .z = side }, registry),
            // Copied in for each snapshot before the engine reads it, so it is reserved room.
            .states = try storage.system.Reserved(u16).places(allocator, side * maximum_sections * 16 * side),
            .preparation = .{
                .leases = try allocator.alloc(chunks.Lease, capacity),
                .requests = try allocator.alloc(chunks.Chunks.Preparation, capacity),
                .ready = try allocator.alloc(bool, capacity),
            },
        };
        return self;
    }

    pub fn current(self: *const Workspace, terrain: *const chunks.Chunks, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension) bool {
        const region = self.region orelse return false;
        assert(self.watch.owner == terrain);
        for (0..columns) |column| for (0..region.count) |section| {
            const at = column * maximum_sections + section;
            if (!self.copied[at] or self.versions[at] != self.watch.revision(column * region.count + section)) return false;
        };
        return self.pending == null and
            region.world == world and region.x == tileOrigin(x) and region.z == tileOrigin(z) and region.minimum == dimension.minimumSection() and
            region.count == dimension.sectionCount() and region.skylight == dimension.skylight;
    }

    pub fn prepare(self: *Workspace, terrain: *chunks.Chunks, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, player: usize) !bool {
        if (!try self.prepareInputsMode(terrain, world, x, z, dimension, .{ .player = player }, .window)) return false;
        try self.solve(std.math.maxInt(u32));
        return true;
    }

    /// Drops copied inputs and solved light, as after a block definition change.
    pub fn forget(self: *Workspace, registry: lighting.Registry) void {
        // Content validates rules before it publishes them, and the number of states is fixed.
        self.engine.changeRegistry(registry) catch unreachable;
        self.region = null;
        self.pending = null;
        self.input_ready = false;
        self.coverage = 0;
        @memset(&self.copied, false);
    }

    /// What of the window is read: all of it, for a solve, or the column at x, z and those around
    /// it, for a frame made from light kept elsewhere.
    pub const Extent = enum { window, around };

    fn prepareInputsMode(self: *Workspace, terrain: *chunks.Chunks, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, priority: chunks.GenerationPriority, extent: Extent) !bool {
        assert(terrain == self.client.chunks);
        const count = dimension.sectionCount();
        if (count == 0 or count > maximum_sections) return error.UnsupportedLightingHeight;
        const region: Region = .{ .world = world, .x = tileOrigin(x), .z = tileOrigin(z), .minimum = dimension.minimumSection(), .count = count, .skylight = dimension.skylight };
        assert(self.watch.owner == terrain);
        const same = if (self.region) |previous| std.meta.eql(previous, region) else false;
        if (same and self.current(terrain, world, x, z, dimension)) {
            self.partial = false;
            self.select(x, z);
            return true;
        }
        const continuing = if (self.pending) |previous| std.meta.eql(previous, region) else same;
        if (!continuing) {
            self.input_ready = false;
            const watched: chunks.Watch.Region = .{
                .world = world,
                .minimum = .{ .x = try std.math.sub(i32, region.x, 1), .y = region.minimum, .z = try std.math.sub(i32, region.z, 1) },
                .maximum = .{ .x = try std.math.add(i32, region.x, tile), .y = try std.math.add(i32, region.minimum, @as(i32, @intCast(count)) - 1), .z = try std.math.add(i32, region.z, tile) },
            };
            self.watch.configure(watched, &self.preparation.previous);
            @memset(&self.copied, false);
            @memset(&self.versions, 0);
            @memset(&self.stamps, .{});
            @memset(&self.uniforms, null);
            @memset(&self.biome_present, false);
            self.region = null;
        }
        const reuse = self.region != null;
        self.input_ready = false;
        self.pending = region;
        const positions = &self.preparation.positions;
        const indices = &self.preparation.indices;
        const read = Read{ .extent = extent, .x = x - region.x + 1, .z = z - region.z + 1 };
        var needed: usize = 0;
        for (0..columns) |column| {
            if (!read.includes(column)) continue;
            const cx = try std.math.add(i32, region.x, @as(i32, @intCast(column % window_columns)) - 1);
            const cz = try std.math.add(i32, region.z, @as(i32, @intCast(column / window_columns)) - 1);
            for (0..count) |section| {
                const at = column * maximum_sections + section;
                if (self.versions[at] != self.watch.revision(column * count + section)) self.copied[at] = false;
                if (self.copied[at]) continue;
                indices[needed] = at;
                positions[needed] = .{ .world = world, .x = cx, .y = region.minimum + @as(i32, @intCast(section)), .z = cz };
                needed += 1;
            }
        }
        self.groupOrder(terrain, needed);
        const capacity = self.client.budget();
        var begin: usize = 0;
        while (begin < needed) {
            const end = begin + @min(needed - begin, capacity);
            const leases = self.preparation.leases;
            var held: usize = 0;
            defer terrain.releaseMany(leases[0..held]);
            self.work.acquisition_batches += 1;
            {
                const timing = self.timings.acquire.start();
                defer timing.end();
                const requests = self.preparation.requests;
                const ready = self.preparation.ready;
                for (requests[0 .. end - begin], 0..) |*request, index| request.* = .{
                    .sections = positions[begin + index ..][0..1],
                    .leases = leases[index..][0..1],
                    .priority = priority,
                };
                try self.client.prepareMany(requests[0 .. end - begin], ready[0 .. end - begin]);
                for (ready[0 .. end - begin], 0..) |complete, index| if (complete) {
                    leases[held] = leases[index];
                    indices[begin + held] = indices[begin + index];
                    held += 1;
                };
            }
            self.capture(count, reuse, leases[0..held], indices[begin..][0..held]);
            begin = end;
        }
        var complete = true;
        for (0..columns) |column| for (0..count) |section| {
            if (!read.includes(column)) continue;
            const at = column * maximum_sections + section;
            if (self.versions[at] != self.watch.revision(column * count + section)) self.copied[at] = false;
            complete = complete and self.copied[at];
        };
        if (!complete) return false;
        self.input_ready = true;
        self.partial = extent == .around;
        self.select(x, z);
        return true;
    }

    /// Whether no block the target's frame is made from changed since it was copied: the target's
    /// and those around it, as light reaches no further, whether the window was solved or the
    /// light was kept elsewhere.
    fn copiesCurrent(self: *const Workspace) bool {
        assert(self.input_ready);
        const count = (self.pending orelse self.region.?).count;
        const read: Read = .{ .extent = .around, .x = @intCast(self.target % window_columns), .z = @intCast(self.target / window_columns) };
        for (0..columns) |column| for (0..count) |section| {
            if (!read.includes(column)) continue;
            const at = column * maximum_sections + section;
            assert(self.copied[at]);
            if (self.versions[at] != self.watch.revision(column * count + section)) return false;
        };
        return true;
    }

    /// The window columns a preparation reads.
    const Read = struct {
        extent: Extent,
        x: i32,
        z: i32,

        fn includes(self: Read, column: usize) bool {
            if (self.extent == .window) return true;
            const dx = @as(i32, @intCast(column % window_columns)) - self.x;
            const dz = @as(i32, @intCast(column / window_columns)) - self.z;
            return @abs(dx) <= 1 and @abs(dz) <= 1;
        }
    };

    /// Orders the sections to read a storage group at a time, so each group is decompressed
    /// once for the window and not again for a later batch.
    fn groupOrder(self: *Workspace, terrain: *const chunks.Chunks, needed: usize) void {
        const preparation = &self.preparation;
        const Order = struct {
            terrain: *const chunks.Chunks,
            positions: []const chunks.Section,

            fn less(order: @This(), a: u16, b: u16) bool {
                const first = order.terrain.storageGroup(order.positions[a]).minimum;
                const second = order.terrain.storageGroup(order.positions[b]).minimum;
                if (first.y != second.y) return first.y < second.y;
                if (first.z != second.z) return first.z < second.z;
                if (first.x != second.x) return first.x < second.x;
                return a < b;
            }
        };
        const order = preparation.order[0..needed];
        for (order, 0..) |*at, index| at.* = @intCast(index);
        std.sort.pdq(u16, order, Order{ .terrain = terrain, .positions = preparation.positions[0..needed] }, Order.less);
        for (order, preparation.sorted_positions[0..needed], preparation.sorted_indices[0..needed]) |from, *position, *index| {
            position.* = preparation.positions[from];
            index.* = preparation.indices[from];
        }
        @memcpy(preparation.positions[0..needed], preparation.sorted_positions[0..needed]);
        @memcpy(preparation.indices[0..needed], preparation.sorted_indices[0..needed]);
    }

    fn tileOrigin(coordinate: i32) i32 {
        return @divFloor(coordinate, tile) * tile;
    }

    /// Points the workspace at a column of its tile, whose inputs are ready.
    pub fn select(self: *Workspace, x: i32, z: i32) void {
        assert(self.input_ready);
        const region = self.pending orelse self.region.?;
        assert(tileOrigin(x) == region.x and tileOrigin(z) == region.z);
        self.target = @as(usize, @intCast(z - region.z + 1)) * window_columns + @as(usize, @intCast(x - region.x + 1));
        for (self.section_views[0..region.count], 0..) |*section, y| {
            const at = self.target * maximum_sections + y;
            section.* = .{ .stamp = self.stamps[at], .biomes = if (self.biome_present[at]) .{ .values = &self.biome_values[at] } else null, .view = if (self.uniforms[at]) |state| .{ .uniform = state } else .{ .rows = self.states[snapshotIndex(self.target, y, 0)..] } };
        }
    }

    /// The window column of a neighbour of the target, neighbours numbered z * 3 + x around it.
    pub fn around(self: *const Workspace, neighbor: usize) usize {
        assert(neighbor < 9);
        return self.target + neighbor / 3 * window_columns + neighbor % 3 - window_columns - 1;
    }

    /// Where the target column is in the world.
    pub fn targetColumn(self: *const Workspace) struct { x: i32, z: i32 } {
        const region = self.pending orelse self.region.?;
        return .{ .x = region.x - 1 + @as(i32, @intCast(self.target % window_columns)), .z = region.z - 1 + @as(i32, @intCast(self.target / window_columns)) };
    }

    /// A section of the target column in the engine's sections, one of padding below.
    pub fn targetSection(self: *const Workspace, section: usize) [3]usize {
        return .{ self.target % window_columns, section, self.target / window_columns };
    }

    fn solve(self: *Workspace, selection: u32) !void {
        assert(self.input_ready and !self.partial);
        const region = (self.pending orelse self.region.?);
        const all = (@as(u32, 1) << @intCast(region.count)) - 1;
        const requested = selection & all;
        if (self.pending == null and self.coverage & requested == requested) return;
        const first: usize = if (requested == 0) region.count + 1 else @ctz(requested);
        const minimum_y = first * 16;
        const input: lighting.Blocks.Ring = .{ .states = self.states, .minimum_y = minimum_y, .sections = .{ .uniforms = &self.uniforms, .first = 1, .count = region.count, .stride = maximum_sections } };
        var air = true;
        for (0..columns) |column| for (0..region.count) |section| {
            air = air and self.uniforms[column * maximum_sections + section] == 0;
        };
        {
            const timing = self.timings.materials.start();
            defer timing.end();
            try self.engine.load(if (air and minimum_y == 0) .{ .uniform = 0 } else .{ .ring = input });
        }
        {
            const timing = self.timings.propagate.start();
            defer timing.end();
            self.engine.relight(region.skylight);
        }
        self.work.relights += 1;
        self.accountWork();
        self.region = region;
        self.coverage = if (requested == 0) 0 else all & (@as(u32, std.math.maxInt(u32)) << @intCast(first));
        self.pending = null;
    }

    fn capture(self: *Workspace, count: usize, reuse: bool, leases: []const chunks.Lease, indices: []const usize) void {
        const timing = self.timings.snapshot.start();
        defer timing.end();
        assert(leases.len == indices.len);
        self.work.acquired_sections += leases.len;
        for (leases, indices) |lease, at| {
            const column = at / maximum_sections;
            const section = at % maximum_sections;
            self.versions[at] = self.watch.revision(column * count + section);
            const stamp: Stamp = .{ .index = lease.record.index, .generation = lease.record.generation, .revision = lease.record.revision() };
            if (!reuse or !std.meta.eql(stamp, self.stamps[at])) {
                const view = lease.view();
                self.uniforms[at] = self.copy(column, section, view);
                self.biome_present[at] = lease.biomes() != null;
                if (lease.biomes()) |biomes| for (&self.biome_values[at], 0..) |*biome, index| {
                    biome.* = biomes.get(@intCast(index));
                };
                self.work.decoded_sections += 1;
                self.stamps[at] = stamp;
            }
            self.copied[at] = true;
        }
    }

    fn accountWork(self: *Workspace) void {
        self.work.loaded_rows += self.engine.work.loaded_rows;
        self.work.propagated_rows += self.engine.work.propagated_rows;
        self.work.candidate_rows += self.engine.work.candidate_rows;
        self.work.source_rows += self.engine.work.source_rows;
    }

    fn copy(self: *Workspace, column: usize, section: usize, view: chunks.View) ?u16 {
        if (view == .uniform) return view.uniform;
        const first: @Vector(16, u16) = @splat(view.get(0));
        var uniform = true;
        const base = snapshotIndex(column, section, 0);
        // Rows decode in pairs straight into the snapshot, reading each bit plane word once.
        for (0..128) |group| {
            const row = group * 2;
            const even = self.states[base + row / 16 * side * side + row % 16 * side ..][0..16];
            const odd = self.states[base + row / 16 * side * side + (row % 16 + 1) * side ..][0..16];
            view.pair(@intCast(group), even, odd);
            uniform = uniform and @reduce(.And, @as(@Vector(16, u16), even.*) == first) and @reduce(.And, @as(@Vector(16, u16), odd.*) == first);
        }
        return if (uniform) first[0] else null;
    }

    /// Block snapshots are available before lighting is solved and borrowed until the next prepare.
    pub fn sections(self: *const Workspace) []const Section {
        assert(self.input_ready);
        return self.section_views[0..(self.pending orelse self.region.?).count];
    }

    /// Occluder cells just outside the six faces of a center column section, laid out as
    /// `section_hull.Faces`. Uncaptured neighbours and cells outside the world stay exposed.
    pub fn hullFaces(self: *const Workspace, table: section_hull.Table, section: usize) section_hull.Faces {
        const count = (self.pending orelse self.region.?).count;
        assert(section < count);
        const level: i64 = @intCast(section);
        const north = self.around(1);
        const west = self.around(3);
        const center = self.target;
        const east = self.around(5);
        const south = self.around(7);
        const last = section_hull.side - 1;
        return .{
            self.facePlane(table, west, level, 0, last),
            self.facePlane(table, east, level, 0, 0),
            self.facePlane(table, center, level - 1, 1, last),
            self.facePlane(table, center, level + 1, 1, 0),
            self.facePlane(table, north, level, 2, last),
            self.facePlane(table, south, level, 2, 0),
        };
    }

    /// Occluders of one plane of a neighbouring section, at coordinate `at` along `axis`.
    fn facePlane(self: *const Workspace, table: section_hull.Table, column: usize, section: i64, comptime axis: usize, at: usize) [section_hull.side]u16 {
        assert(column < columns and at < section_hull.side);
        const count = (self.pending orelse self.region.?).count;
        if (section < 0 or section >= count) return @splat(0);
        const index = column * maximum_sections + @as(usize, @intCast(section));
        if (!self.copied[index]) return @splat(0);
        if (self.uniforms[index]) |state| return @splat(if (table[state] & section_hull.occluder != 0) 0xffff else 0);
        const Snapshot = struct {
            workspace: *const Workspace,
            column: usize,
            section: usize,

            pub fn get(snapshot: @This(), local: u12) u16 {
                return snapshot.workspace.states[snapshotIndex(snapshot.column, snapshot.section, local)];
            }
        };
        return section_hull.readPlane(Snapshot{ .workspace = self, .column = column, .section = @intCast(section) }, table, axis, at);
    }

    pub fn data(self: *const Workspace) Data {
        assert(self.pending == null and self.engine.lit);
        const region = self.region.?;
        var masks: [2]u32 = .{ 0, 0 };
        for (0..region.count + 2) |section| {
            inline for (.{ lighting.Layer.block, lighting.Layer.sky }, 0..) |layer, index| {
                if (self.engine.sectionNonempty(layer, self.targetSection(section))) masks[index] |= @as(u32, 1) << @intCast(section);
            }
        }
        return .{ .source = .{ .computed = &self.engine }, .column = .{ self.target % window_columns, self.target / window_columns }, .count = region.count + 2, .masks = masks, .coverage = self.coverage };
    }
};

pub const Sample = packed struct(u8) { block: u4, sky: u4 };

pub const Lighting = struct {
    pub const id = "minecraft:lighting";
    pub const Configuration = struct {
        /// Sections the solver reads at once on the terrain thread, generation it waits for included.
        chunk_sections: usize = 192,
        /// Cells of a layer one patch may change, every one a patch can reach unless said otherwise.
        patch_cells: usize = lighting.patch.cells_max,
        /// Light cells the patches of one tick may visit, an owner's budget. The columns past that wait
        /// for the next tick, as light lags in vanilla.
        patch_steps: u64 = 1 << 15,
    };
    /// Light is kept in memory for the blocks the tick has there. Without them nothing is.
    pub const Dependencies = struct { metrics: *metrics.Registry, blocks: *BlockProperties, chunks: *chunks.Chunks, worlds: *worlds.Worlds, world_blocks: ?*WorldBlocks = null };
    pub const delivery_batch_max = storage.batch_size;

    /// Hears what happened to stored light. Called on the simulation thread.
    pub const Sink = struct {
        context: *anyopaque,
        /// Patches changed these light sections of this column, by layer, since it was last
        /// taken, and these of the four columns beside it, west, east, north and south, both
        /// layers together. Their light can be read with `storedLight` until the callback returns.
        /// Answers whether they were taken: if not, the column is offered again next tick with
        /// what changed meanwhile, and no column after it is offered before. Whole, the column's
        /// light was asked for (`lightComing`), and all of it is to be sent to whoever is owed it.
        patched: *const fn (*anyopaque, u32, i32, i32, [2]u32, [4]u32, bool) bool,
        /// No patch could follow an edit of this column: the light of the nine around it is
        /// gone from memory, and whoever was sent them is owed it from the frames made for
        /// their blocks as they are now.
        unlit: *const fn (*anyopaque, u32, i32, i32) void,
    };

    pub const Delivery = struct { world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, selection: u32 = std.math.maxInt(u32) };
    const Hull = struct { table: section_hull.Table };
    const Prepared = struct {
        region: ?Workspace.Region = null,
        clean: bool = false,
        complete: bool = false,
        watch: *chunks.Watch,
        view: ?chunks.Light.View = null,
    };

    deps: Dependencies,
    /// The window tiles are prepared in, the only one light is solved in.
    tiles: *Workspace,
    /// What the window holds between the steps that make frames: a tile's blocks copied and then
    /// solved, or the blocks around a column copied to frame the light it was handed.
    held: ?Held = null,
    /// Tiles kept so far: a column that had no frame may have one once it changes. Read by the tick.
    tiles_kept: std.atomic.Value(u64) = .init(0),
    /// Tiles solved so far. Terrain thread, read once it is stopped.
    tiles_solved: u64 = 0,
    /// Solves for nothing: none of the tile's frames kept, or its frames were all still current, as
    /// no block of its window changed since they were kept. Terrain thread, read once it is stopped.
    tiles_wasted: u64 = 0,
    /// Frames made from handed light and the frame kept for the same blocks, nothing copied or baked.
    frames_spliced: u64 = 0,
    /// The tick's: light in memory, for edits and gameplay.
    memory: ?*MemoryLight = null,
    config: Configuration,
    rules: [32]u8,
    stored_workspace: chunks.Light.Workspace,
    /// Frames of a tile, kept as they are baked.
    tile_workspace: chunks.Light.Workspace,
    /// The frames last kept for the columns a frame is made again for, read first: a section whose
    /// blocks are as they were takes the bytes it had, not compressed again.
    last_workspace: chunks.Light.Workspace,
    last_frames: [tile * tile]?[]const u8 = undefined,
    /// What the splices of handed columns read, read for several at once: their columns, which
    /// of them a splice took, and their dependencies, with their last frames in `last_frames`
    /// until another read of last frames.
    splice_ahead: struct {
        count: usize = 0,
        columns: [tile * tile]chunks.Light.Column = undefined,
        taken: [tile * tile]bool = undefined,
        dependencies: [tile * tile]chunks.Light.Dependencies = undefined,
    } = .{},
    /// A section of a last frame decoded, to compare with the blocks it is made of now.
    last_words: [8192]u8 = undefined,
    last_states: [4096]u16 = undefined,
    /// Sections a frame made again took from the last one. Terrain thread.
    sections_reused: u64 = 0,
    tile_prefixes: [tile * tile][chunks.Light.Prefix.record_bytes_max]u8 = undefined,
    terrain_baker: *chunks.Prepared.Baker,
    terrain_properties: []const u8,
    delivery_generation: u64 = 0,
    stored_view: ?*const chunks.Light.View = null,
    fallback_view: chunks.Light.View = undefined,
    stored_region: ?Workspace.Region = null,
    stored_watch: *chunks.Watch,
    fallback_watch: *chunks.Watch,
    prepared: [delivery_batch_max]Prepared,
    classification: ?*const chunks.classification.Index = null,
    delivery_prepared: bool = false,
    delivery_metadata_ready: bool = false,
    delivery_active: bool = false,
    delivery_sections: [maximum_sections]Section = undefined,
    /// A section of light solved again, for `memoryExact` to compare with the one in memory.
    exact_section: [2048]u8 = undefined,
    /// Hidden blocks are replaced before terrain reaches clients.
    hull: *Hull,
    stored_hits: metrics.Counter,
    stored_decodes: metrics.Counter,
    stored_misses: metrics.Counter,
    /// Frames kept for the columns of prepared tiles.
    kept_frames: metrics.Counter,
    /// Frames made from light handed from memory, no tile solved for them.
    handed_frames: metrics.Counter,
    /// Of them, those kept with their light trailing.
    trailing_frames: metrics.Counter,
    /// Of them, those of each reason the light was handed for.
    handed_by: std.EnumArray(memory_light.Handed.Reason, metrics.Counter),

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Lighting {
        const registry = deps.blocks.light;
        const self = try allocator.create(Lighting);
        const hull = try allocator.create(Hull);
        const client = try deps.chunks.client(.{ .name = "lighting", .sections = config.chunk_sections });
        hull.* = .{ .table = try section_hull.initTable(allocator) };
        self.* = .{
            .deps = deps,
            .hull = hull,
            .tiles = undefined,
            .config = config,
            .rules = undefined,
            .stored_workspace = try chunks.Light.Workspace.init(allocator),
            .tile_workspace = try chunks.Light.Workspace.init(allocator),
            .last_workspace = try chunks.Light.Workspace.init(allocator),
            .terrain_baker = try chunks.Prepared.Baker.init(allocator),
            .terrain_properties = try chunk_encoding.materialProperties(allocator, deps.blocks),
            .stored_watch = try chunks.Watch.initInvalidation(allocator, deps.chunks),
            .fallback_watch = undefined,
            .prepared = undefined,
            .stored_hits = try deps.metrics.counter(.{ .name = "lighting.stored.hits", .description = "Chunk deliveries using persisted lighting" }),
            .stored_decodes = try deps.metrics.counter(.{ .name = "lighting.stored.decodes", .description = "Persisted lighting frames decoded" }),
            .stored_misses = try deps.metrics.counter(.{ .name = "lighting.stored.misses", .description = "Chunk deliveries requiring lighting reconstruction" }),
            .kept_frames = try deps.metrics.counter(.{ .name = "lighting.tile.kept", .description = "Frames kept for the columns of prepared tiles" }),
            .handed_frames = try deps.metrics.counter(.{ .name = "lighting.handed.kept", .description = "Frames made from light handed from memory" }),
            .trailing_frames = try deps.metrics.counter(.{ .name = "lighting.handed.trailing", .description = "Frames made from light handed from memory that an edit near changed since, kept with their light trailing" }),
            .handed_by = handed_by: {
                var counters: std.EnumArray(memory_light.Handed.Reason, metrics.Counter) = undefined;
                inline for (comptime std.enums.values(memory_light.Handed.Reason)) |reason| counters.set(reason, try deps.metrics.counter(.{ .name = "lighting.handed." ++ @tagName(reason), .description = "Frames made from light handed from memory, by why it was handed" }));
                break :handed_by counters;
            },
        };
        self.rules = rulesHash(registry, self.terrain_properties);
        self.tiles = try Workspace.init(allocator, client, registry);
        self.fallback_watch = self.stored_watch;
        for (&self.prepared) |*entry| entry.* = .{
            .watch = try chunks.Watch.initInvalidation(allocator, deps.chunks),
        };
        const timings: Workspace.Timings = .{
            .acquire = try deps.metrics.timer(.{ .name = "lighting.acquire.cpu", .description = "Acquire lighting input sections", .clock = .thread_cpu, .detailed = true }),
            .snapshot = try deps.metrics.timer(.{ .name = "lighting.snapshot.cpu", .description = "Copy and retain lighting input snapshots", .clock = .thread_cpu, .detailed = true }),
            .materials = try deps.metrics.timer(.{ .name = "lighting.materials.cpu", .description = "Prepare lighting material rows", .clock = .thread_cpu, .detailed = true }),
            .propagate = try deps.metrics.timer(.{ .name = "lighting.propagate.cpu", .description = "Propagate a fresh lighting field", .clock = .thread_cpu, .detailed = true }),
        };
        self.tiles.timings = timings;
        if (deps.world_blocks) |blocks| self.memory = try MemoryLight.init(allocator, self, blocks, config.patch_cells, config.patch_steps);
        try deps.blocks.listen(Lighting, self, definitionsChanged);
        return self;
    }

    fn definitionsChanged(self: *Lighting) void {
        self.rules = rulesHash(self.deps.blocks.light, self.terrain_properties);
        self.stored_region = null;
        self.stored_view = null;
        for (&self.prepared) |*entry| entry.region = null;
        self.tiles.forget(self.deps.blocks.light);
        if (self.held) |held| switch (held) {
            .tile => {},
            .handed => |copied| _ = self.memory.?.releaseHanded(copied.handed.stamp),
            .spliced => {},
        };
        self.held = null;
        if (self.memory) |memory| memory.changeRules();
    }

    /// Routes what happens to stored light to whoever sends light to clients.
    pub fn setSink(self: *Lighting, sink: Sink) void {
        const memory = self.memory orelse return;
        assert(memory.sink == null);
        memory.sink = sink;
    }

    fn rulesHash(registry: lighting.Registry, terrain_properties: []const u8) [32]u8 {
        var hash = std.crypto.hash.Blake3.init(.{});
        var version: [20]u8 = undefined;
        std.mem.writeInt(u32, version[0..4], chunks.Light.algorithm_version, .little);
        std.mem.writeInt(u64, version[4..12], @intCast(registry.states.len), .little);
        std.mem.writeInt(u64, version[12..20], @intCast(registry.faces), .little);
        hash.update(&version);
        hash.update(&game_data.canonical_identity);
        for (registry.states) |state| {
            var bytes: [14]u8 = undefined;
            bytes[0] = state.opacity;
            bytes[1] = state.emission;
            for (state.faces, 0..) |face, index| std.mem.writeInt(u16, bytes[2 + index * 2 ..][0..2], face, .little);
            hash.update(&bytes);
        }
        hash.update(registry.occlusion);
        // Frames list the block entities of their states, and keep what is solid.
        hash.update(terrain_properties);
        // Frames hold terrain with hidden blocks replaced.
        hash.update("lightning_rod:hull:1");
        var result: [32]u8 = undefined;
        hash.final(&result);
        return result;
    }

    pub fn releaseDelivery(self: *Lighting) void {
        self.releaseCurrent();
    }

    fn releaseCurrent(self: *Lighting) void {
        self.delivery_active = false;
        self.delivery_metadata_ready = false;
    }

    pub fn currentDelivery(self: *const Lighting, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension) bool {
        if (!self.delivery_prepared) return false;
        const region: Workspace.Region = .{ .world = world, .x = x, .z = z, .minimum = dimension.minimumSection(), .count = dimension.sectionCount(), .skylight = dimension.skylight };
        return self.stored_region != null and std.meta.eql(self.stored_region.?, region) and self.stored_watch.unchanged();
    }

    fn watchDelivery(watch: *chunks.Watch, region: Workspace.Region) !void {
        watch.observe(.{ .world = region.world, .minimum = .{ .x = try std.math.sub(i32, region.x, 1), .y = region.minimum, .z = try std.math.sub(i32, region.z, 1) }, .maximum = .{ .x = try std.math.add(i32, region.x, 1), .y = region.minimum + @as(i32, @intCast(region.count)) - 1, .z = try std.math.add(i32, region.z, 1) } });
    }

    /// Columns must be distinct. Borrowed frames remain valid until the next batch.
    /// Watches cover edits during the read.
    pub fn prepareDeliveries(self: *Lighting, deliveries: []const Delivery, cache: *chunks.Delivery.ReadBatch) !void {
        assert(deliveries.len <= delivery_batch_max and deliveries.len == cache.keys.len and !self.delivery_active);
        self.stored_region = null;
        self.stored_view = null;
        for (&self.prepared) |*entry| {
            entry.region = null;
            entry.view = null;
        }
        errdefer for (&self.prepared) |*entry| {
            entry.region = null;
        };
        if (deliveries.len == 0) {
            cache.submitted = true;
            return;
        }
        var requests: [delivery_batch_max]chunks.Light.Request = undefined;
        for (deliveries, requests[0..deliveries.len], self.prepared[0..deliveries.len], 0..) |delivery, *request, *entry, index| {
            const count = delivery.dimension.sectionCount();
            if (count == 0 or count > maximum_sections) return error.UnsupportedLightingHeight;
            const region: Workspace.Region = .{ .world = delivery.world, .x = delivery.x, .z = delivery.z, .minimum = delivery.dimension.minimumSection(), .count = count, .skylight = delivery.dimension.skylight };
            for (self.prepared[0..index]) |previous| assert(!std.meta.eql(previous.region.?, region));
            entry.region = region;
            entry.complete = false;
            entry.clean = false;
            try watchDelivery(entry.watch, region);
            request.* = .{ .column = .{ .world = region.world, .x = region.x, .z = region.z }, .minimum = region.minimum, .count = region.count };
        }
        var frames: [delivery_batch_max]?[]const u8 = undefined;
        var complete: [delivery_batch_max]bool = undefined;
        var clean: [delivery_batch_max]bool = undefined;
        var trails: [delivery_batch_max]bool = undefined;
        var batch: chunks.Light.FrameBatch = .{ .bytes = &.{}, .frames = frames[0..deliveries.len], .complete = complete[0..deliveries.len], .clean = clean[0..deliveries.len], .trails = trails[0..deliveries.len] };
        try self.deps.chunks.deliveryFrames(requests[0..deliveries.len], &batch, cache);
        for (self.prepared[0..deliveries.len], frames[0..deliveries.len], complete[0..deliveries.len], clean[0..deliveries.len], trails[0..deliveries.len]) |*entry, frame, finished, unchanged, behind| {
            entry.complete = finished;
            entry.clean = unchanged;
            if (!finished or !unchanged or !entry.watch.unchanged()) continue;
            const data = frame orelse continue;
            self.stored_decodes.add(1);
            var view = self.stored_workspace.decode(data) catch continue;
            if (!self.validStored(&view, unchanged, entry.watch, entry.region.?)) continue;
            // An edit beside the column left its light behind: it is sent as a trailing frame is,
            // and whoever is sent it is owed the light.
            if (behind) view.header.trailing = true;
            entry.view = view;
        }
    }

    /// What the batch read found of this column's stored frame.
    pub fn deliveryStored(self: *const Lighting, world: u32, x: i32, z: i32) DeliveryStatus {
        for (&self.prepared) |*entry| {
            const region = entry.region orelse continue;
            if (region.world != world or region.x != x or region.z != z) continue;
            if (!entry.complete) return .reading;
            return if (entry.view != null) .ready else .missing;
        }
        return .missing;
    }

    pub fn includeClassification(self: *Lighting, index: *const chunks.classification.Index) void {
        const codec = index.codec.?.column.?;
        assert(codec.maximum > 0 and codec.maximum <= chunks.Light.maximum_metadata);
        assert(self.classification == null or self.classification.? == index);
        self.classification = index;
    }

    /// Borrows the current frame until the next preparation.
    pub fn deliveryFrame(self: *const Lighting) ?*const chunks.Light.View {
        return if (self.delivery_prepared) self.stored_view else null;
    }

    /// Bytes of the frames the batch read found.
    pub fn deliveryBytes(self: *const Lighting) usize {
        var total: usize = 0;
        for (&self.prepared) |*entry| {
            if (entry.region != null) if (entry.view) |view| {
                total += view.bytes.len;
            };
        }
        return total;
    }

    fn validStored(self: *const Lighting, view: *const chunks.Light.View, clean: bool, watch: *const chunks.Watch, region: Workspace.Region) bool {
        return clean and watch.unchanged() and self.validFrame(view, region);
    }

    /// Whether a frame is one made now of a region: under the rules and classification frames are
    /// made under, of every section, baked whole.
    fn validFrame(self: *const Lighting, view: *const chunks.Light.View, region: Workspace.Region) bool {
        if (self.classification) |index| {
            const metadata = view.metadata orelse return false;
            if (!std.mem.eql(u8, &metadata.identity, &index.identity)) return false;
        }
        return view.header.minimum == region.minimum and view.header.count == region.count and
            view.header.skylight == region.skylight and view.header.coverage == (@as(u32, 1) << @intCast(region.count)) - 1 and
            bakedSelection(view, std.math.maxInt(u32)) and
            std.mem.eql(u8, &view.header.rules, &self.rules);
    }

    pub const DeliveryStatus = enum {
        ready,
        /// The read of its frame is still on its way.
        reading,
        /// The column has no frame kept for its blocks as they are, which its tile brings.
        missing,
    };

    pub const TileStatus = enum {
        /// Every column of the tile has its frame kept.
        kept,
        /// Its window is still loading.
        pending,
        /// Part of its window is being generated: the solver's window is better used for another
        /// tile meanwhile, and generation goes on without it.
        generating,
        /// Something near it waits to be written, so frames made now could not be kept.
        dirty,
    };

    /// Whether every column of a tile has a frame kept for what its neighbourhood holds now: one
    /// batch of prefixes, read under the revisions it has now.
    pub fn tileCurrent(self: *Lighting, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension) !bool {
        return self.framesCurrent(world, x, z, dimension.minimumSection(), dimension.sectionCount());
    }

    fn framesCurrent(self: *Lighting, world: u32, x: i32, z: i32, minimum: i32, count: usize) !bool {
        assert(@mod(x, tile) == 0 and @mod(z, tile) == 0);
        var requests: [tile * tile]chunks.Light.PrefixRequest = undefined;
        var snapshots: [tile * tile]chunks.Light.PrefixSnapshot = undefined;
        for (&requests, &self.tile_prefixes, 0..) |*request, *buffer, index| request.* = .{
            .column = .{ .world = world, .x = x + @as(i32, @intCast(index % tile)), .z = z + @as(i32, @intCast(index / tile)) },
            .minimum = minimum,
            .count = count,
            .destination = buffer,
        };
        try self.deps.chunks.lightPrefixes(&requests, &snapshots);
        for (snapshots, &self.tile_prefixes) |snapshot, *buffer| {
            if (!snapshot.clean or !snapshot.current) return false;
            const length = snapshot.length orelse return false;
            const prefix = try chunks.Light.Prefix.read(buffer[0..length]);
            if (prefix.trailing or prefix.minimum != minimum or prefix.count != count or !std.mem.eql(u8, &prefix.rules, &self.rules)) return false;
        }
        return true;
    }

    /// Whether part of a tile's window is being generated: no frame of the tile can then be current,
    /// so its prefixes need not be read.
    pub fn windowGenerating(self: *Lighting, world: u32, x: i32, z: i32) !bool {
        assert(@mod(x, tile) == 0 and @mod(z, tile) == 0);
        return self.deps.chunks.generatingIn(world, .{ x - 1, z - 1 }, .{ x + tile, z + tile });
    }

    /// What the window holds between the steps that keep frames, a tick perhaps coming between them.
    pub const Held = union(enum) {
        /// A storage tile's blocks copied, by its first column, then solved.
        tile: struct { world: u32, x: i32, z: i32, solved: bool = false },
        /// The blocks around a column copied, to frame the light it was handed as it went.
        handed: struct { handed: memory_light.Handed, light: memory_light.Sections },
        /// A frame made for handed light from the frame kept for its blocks, its light alone new:
        /// done, waiting to be published.
        spliced: struct { column: chunks.Light.Column, kept: bool },
    };

    /// What publishing what the window held ended with.
    pub const Published = union(enum) {
        tile: TileStatus,
        /// The column's handed light done with, its frame kept if the light was still of its
        /// blocks. None if something around it waits to be written: it is handed again.
        handed: ?struct { column: chunks.Light.Column, kept: bool },
    };

    /// Solves a storage tile once and keeps the frame of each of its columns, which deliveries and
    /// memory light then read: the steps the producer takes, one after another. The tile is given
    /// by its first column. Terrain thread.
    pub fn prepareTile(self: *Lighting, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, priority: chunks.GenerationPriority) !TileStatus {
        if (try self.copyTile(world, x, z, dimension, priority)) |status| return status;
        assert(try self.solveTile());
        return (try self.publishHeld()).?.tile;
    }

    /// The first step of a tile: its window's blocks copied, those generated or edited and not
    /// written yet written first. Null once they are, a status if the tile goes no further now.
    /// Terrain thread.
    pub fn copyTile(self: *Lighting, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, priority: chunks.GenerationPriority) !?TileStatus {
        const terrain = self.deps.chunks;
        assert(terrain.ownsCurrentThread() and @mod(x, tile) == 0 and @mod(z, tile) == 0 and self.held == null);
        const count = dimension.sectionCount();
        if (count == 0 or count > maximum_sections) return error.UnsupportedLightingHeight;
        if (try self.windowGenerating(world, x, z)) return .generating;
        // A frame is kept only from written blocks, so what was generated or edited in the window and
        // not written yet is written before the window is read. What is generated while it is read
        // is written at the next try.
        try terrain.writeBox(world, .{ x - 1, z - 1 }, .{ x + tile, z + tile });
        // Written, its blocks may be those its frames were kept for already: a crash rolls back the
        // blocks written and not the frames made of them, and its replay writes the same blocks again.
        if (try self.tileCurrent(world, x, z, dimension)) return .kept;
        if (!try self.tiles.prepareInputsMode(terrain, world, x, z, dimension, priority, .window)) return .pending;
        self.held = .{ .tile = .{ .world = world, .x = x, .z = z } };
        return null;
    }

    /// The second step of a tile: its copied blocks solved. Whether there was a tile to solve.
    /// Terrain thread.
    pub fn solveTile(self: *Lighting) !bool {
        const held = if (self.held) |*held| switch (held.*) {
            .tile => |*copied| copied,
            .handed, .spliced => return false,
        } else return false;
        if (held.solved) return false;
        try self.tiles.solve(std.math.maxInt(u32));
        held.solved = true;
        self.tiles_solved += 1;
        return true;
    }

    /// What the first step of a frame made from handed light did: there was none, the blocks around
    /// it are on their way, it was let go (its world gone, its light stale), or they are copied.
    pub const Copied = enum { none, waiting, dropped, copied };

    /// The first step of a frame made from light a column was handed as it went from memory, which
    /// is the light of its blocks as they are, so its tile is not solved: the blocks around it
    /// copied. Terrain thread.
    pub fn copyHanded(self: *Lighting) !Copied {
        assert(self.held == null);
        const memory = self.memory orelse return .none;
        var light: memory_light.Sections = .{};
        var let_go = false;
        const handed = while (memory.nextHanded(&light)) |next| {
            if (!next.stale or next.trails) break next;
            // An edit near it changed its light since, and the column is gone: the frame would not
            // be kept, so its blocks are not copied for it.
            _ = memory.releaseHanded(next.stamp);
            let_go = true;
        } else return if (let_go) .dropped else .none;
        const key = handed.key;
        const dimension = (self.deps.worlds.get(key.world) orelse {
            // Its world is gone: nothing is made of it.
            _ = memory.releaseHanded(handed.stamp);
            return .dropped;
        }).dimension;
        assert(std.meta.eql(memory_light.Shape.of(dimension), handed.shape));
        const terrain = self.deps.chunks;
        assert(terrain.ownsCurrentThread());
        try terrain.writeBox(key.world, .{ key.x - 1, key.z - 1 }, .{ key.x + 1, key.z + 1 });
        // Only its light changed since its frame was kept, by an edit beside: that frame is made
        // again with the light handed, its blocks neither copied nor baked.
        if (try self.spliceHanded(handed, &light, dimension)) |kept| {
            self.held = .{ .spliced = .{ .column = .{ .world = key.world, .x = key.x, .z = key.z }, .kept = kept } };
            return .copied;
        }
        if (!try self.tiles.prepareInputsMode(terrain, key.world, key.x, key.z, dimension, .{}, .around)) return .waiting;
        self.held = .{ .handed = .{ .handed = handed, .light = light } };
        return .copied;
    }

    /// The last step of what the window held: the frames made of it kept, unless a block they are
    /// made of changed since it was copied, or for handed light, an edit near changed the light.
    /// Null if nothing is held ready. Terrain thread.
    pub fn publishHeld(self: *Lighting) !?Published {
        const held = self.held orelse return null;
        const terrain = self.deps.chunks;
        assert(terrain.ownsCurrentThread());
        const workspace = self.tiles;
        switch (held) {
            .tile => |copied| {
                if (!copied.solved) return null;
                self.held = null;
                const region = workspace.region.?;
                // Its frames all kept for its blocks as they are: no block of its window changed since,
                // so it was solved for nothing.
                if (try self.framesCurrent(copied.world, copied.x, copied.z, region.minimum, region.count)) self.tiles_wasted += 1;
                // A frame is made of the blocks of its column and those around it alone, as light reaches
                // no further: one whose blocks changed since the copy is dropped, the rest are kept.
                var tile_columns: [tile * tile]chunks.Light.Column = undefined;
                for (&tile_columns, 0..) |*column, index| column.* = .{ .world = copied.world, .x = copied.x + @as(i32, @intCast(index % tile)), .z = copied.z + @as(i32, @intCast(index / tile)) };
                const last = try self.readLast(&tile_columns, region);
                var kept: usize = 0;
                for (tile_columns, last) |column, bytes| {
                    workspace.select(column.x, column.z);
                    var inputs = try self.frameDependencies(workspace);
                    if (!inputs.clean) continue;
                    const previous = self.lastView(bytes);
                    // The frame kept for these very blocks is the frame they make: it stays as kept,
                    // unless its light trails them.
                    if (previous) |*view| if (!view.header.trailing and std.mem.eql(u64, &view.header.revisions, &inputs.revisions) and self.validFrame(view, region)) {
                        kept += 1;
                        continue;
                    };
                    try self.frameMetadata(workspace, &inputs);
                    if (!inputs.clean) continue;
                    assert(try self.encodeFrame(workspace, &self.tile_workspace, self.terrain_baker, &inputs, null, if (previous) |*view| view else null));
                    const frame = try self.tile_workspace.finish();
                    if (!try terrain.putLight(column, try chunks.Light.Prefix.revisions(frame), frame)) continue;
                    self.kept_frames.add(1);
                    kept += 1;
                }
                if (kept == 0) {
                    self.tiles_wasted += 1;
                    return .{ .tile = .dirty };
                }
                self.tellKept(copied.world, copied.x, copied.z);
                return .{ .tile = .kept };
            },
            .spliced => |done| {
                self.held = null;
                return .{ .handed = .{ .column = done.column, .kept = done.kept } };
            },
            .handed => |*handed| {
                self.held = null;
                const memory = self.memory.?;
                const key = handed.handed.key;
                const column: chunks.Light.Column = .{ .world = key.world, .x = key.x, .z = key.z };
                const inputs = try self.frameInputs(workspace);
                // Something around it waits to be written: it is read again once it is.
                if (!inputs.clean) return .{ .handed = null };
                const previous = self.lastView((try self.readLast(&.{column}, workspace.pending orelse workspace.region.?))[0]);
                assert(try self.encodeFrame(workspace, &self.tile_workspace, self.terrain_baker, &inputs, &handed.light, if (previous) |*view| view else null));
                const frame = try self.tile_workspace.finish();
                // Its blocks are read, so an edit that changed its light since is known. The frame of
                // a column still in memory is kept with its light trailing, as its blocks are
                // current: the column is not held back from players by an edit beside it each tick.
                // Memory marked the column to be made again as the edit was heard.
                const released = memory.releaseHanded(handed.handed.stamp);
                if (released == .trailing) self.tile_workspace.markTrailing();
                const kept = released != .stale and try terrain.putLight(column, try chunks.Light.Prefix.revisions(frame), frame);
                if (kept) {
                    self.handedKept(handed.handed.reason);
                    if (released == .trailing) self.trailing_frames.add(1);
                    self.tellKept(key.world, key.x, key.z);
                }
                return .{ .handed = .{ .column = column, .kept = kept } };
            },
        }
    }

    /// The frame kept for a column, if it is of what its neighbourhood holds now. Borrowed until
    /// the next read or delivery. Terrain thread.
    pub fn storedFrame(self: *Lighting, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension) !?*const chunks.Light.View {
        const count = dimension.sectionCount();
        if (count == 0 or count > maximum_sections) return error.UnsupportedLightingHeight;
        assert(!self.delivery_active);
        self.stored_region = null;
        self.stored_view = null;
        return self.readFrame(.{ .world = world, .x = x, .z = z, .minimum = dimension.minimumSection(), .count = count, .skylight = dimension.skylight });
    }

    fn readFrame(self: *Lighting, region: Workspace.Region) !?*const chunks.Light.View {
        self.stored_watch = self.fallback_watch;
        try watchDelivery(self.stored_watch, region);
        var frames: [1]?[]const u8 = undefined;
        var complete: [1]bool = undefined;
        var clean: [1]bool = undefined;
        var batch: chunks.Light.FrameBatch = .{ .bytes = self.stored_workspace.raw, .frames = &frames, .complete = &complete, .clean = &clean };
        try self.deps.chunks.lightFrames(&.{.{ .column = .{ .world = region.world, .x = region.x, .z = region.z }, .minimum = region.minimum, .count = region.count }}, &batch);
        assert(complete[0]);
        const frame = frames[0] orelse return null;
        self.stored_decodes.add(1);
        self.fallback_view = self.stored_workspace.decode(frame) catch return null;
        return if (self.validStored(&self.fallback_view, clean[0], self.stored_watch, region)) &self.fallback_view else null;
    }

    /// The column's frame, which every delivery is made from: the one the batch read, or else read now.
    pub fn prepareDelivery(self: *Lighting, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension) !DeliveryStatus {
        const count = dimension.sectionCount();
        if (count == 0 or count > maximum_sections) return error.UnsupportedLightingHeight;
        if (self.delivery_active and self.currentDelivery(world, x, z, dimension)) return .ready;
        self.releaseCurrent();
        assert(self.delivery_generation < std.math.maxInt(u64));
        self.delivery_generation += 1;
        self.delivery_prepared = false;
        const region: Workspace.Region = .{ .world = world, .x = x, .z = z, .minimum = dimension.minimumSection(), .count = count, .skylight = dimension.skylight };
        var valid = self.stored_region != null and std.meta.eql(self.stored_region.?, region) and self.stored_watch.unchanged();
        if (!valid) {
            self.stored_region = null;
            self.stored_view = null;
            var prepared: ?*Prepared = null;
            for (&self.prepared) |*entry| {
                if (entry.region == null or !std.meta.eql(entry.region.?, region) or !entry.watch.unchanged()) continue;
                if (!entry.complete) return .reading;
                self.stored_watch = entry.watch;
                prepared = entry;
                break;
            }
            const found: ?*const chunks.Light.View = if (prepared) |entry| prefetched: {
                const view = if (entry.view) |*view| view else break :prefetched null;
                break :prefetched if (self.validStored(view, entry.clean, self.stored_watch, region)) view else null;
            } else try self.readFrame(region);
            if (found) |view| {
                valid = true;
                self.stored_region = region;
                self.stored_view = view;
            }
        }
        if (!valid) {
            self.stored_misses.add(1);
            return .missing;
        }
        const view = self.stored_view.?;
        var uniform = view.header.uniform;
        while (uniform != 0) : (uniform &= uniform - 1) {
            if (view.header.states[@ctz(uniform)] >= self.deps.blocks.light.states.len) return error.Corrupt;
        }
        self.delivery_prepared = true;
        self.delivery_active = true;
        self.stored_hits.add(1);
        return .ready;
    }

    pub fn validateDelivery(self: *Lighting) bool {
        assert(self.delivery_prepared and self.delivery_active and bakedSelection(self.stored_view.?, std.math.maxInt(u32)));
        if (self.stored_watch.unchanged()) return true;
        self.releaseDelivery();
        return false;
    }

    fn bakedSelection(view: *const chunks.Light.View, selection: u32) bool {
        const all = (@as(u32, 1) << @intCast(view.header.count)) - 1;
        var missing = selection & all & ~view.header.uniform;
        while (missing != 0) : (missing &= missing - 1) {
            if (view.terrain[@ctz(missing)] == null) return false;
        }
        return true;
    }

    pub fn deliveryTerrain(self: *Lighting, selection: u32) chunk_encoding.Sections {
        assert(self.delivery_prepared and self.delivery_active and bakedSelection(self.stored_view.?, selection));
        return .{ .baked = .{ .view = self.stored_view.? } };
    }

    pub fn deliveryMetadata(self: *Lighting) []const Section {
        assert(self.delivery_prepared and self.delivery_active);
        const count = self.stored_region.?.count;
        if (!self.delivery_metadata_ready) {
            const view = self.stored_view.?;
            for (self.delivery_sections[0..count], 0..) |*section, index| {
                const uniform = view.header.uniform & (@as(u32, 1) << @intCast(index)) != 0;
                const state = view.header.states[index];
                if (uniform) section.* = .{ .stamp = .{ .constant = state }, .view = .{ .uniform = state } } else section.* = .{ .stamp = .{ .generation = self.delivery_generation, .index = index, .storage = .baked }, .view = .unavailable };
                section.biomes = if (view.biome(4, index)) |biome| switch (biome) {
                    .uniform => |value| .{ .constant = value },
                    .dense => |bytes| .{ .encoded = .{ .bytes = bytes } },
                    .palette => |values| .{ .palette = values },
                } else null;
            }
            self.delivery_metadata_ready = true;
        }
        return self.delivery_sections[0..count];
    }

    pub fn deliveryBiomes(self: *const Lighting) chunk_encoding.BiomeNeighborhood.Source {
        assert(self.delivery_prepared);
        return .{ .baked = self.stored_view.? };
    }

    pub fn deliveryCoverage(self: *const Lighting) u32 {
        assert(self.delivery_prepared);
        return self.stored_view.?.header.coverage;
    }

    pub fn deliveryData(self: *const Lighting) Data {
        assert(self.delivery_prepared);
        return frameData(self.stored_view.?);
    }

    /// The light a frame holds, as updates and deliveries send it.
    pub fn frameData(view: *const chunks.Light.View) Data {
        return .{ .source = .{ .stored = view }, .count = @as(usize, view.header.count) + 2, .masks = .{ @intCast(view.masks[0]), @intCast(view.masks[1]) }, .coverage = view.header.coverage };
    }

    /// Store facts a stored frame records, read while the workspace inputs are current. Revisions
    /// say what the frame was made from only when nothing in the neighbourhood waited to be written.
    const FrameInputs = struct {
        clean: bool,
        revisions: [9]u64,
        metadata_length: usize = 0,
        metadata: [chunks.Light.maximum_metadata]u8 = undefined,
    };

    fn frameInputs(self: *Lighting, workspace: *const Workspace) !FrameInputs {
        var inputs = try self.frameDependencies(workspace);
        try self.frameMetadata(workspace, &inputs);
        return inputs;
    }

    /// The revisions a frame of the workspace's column would be made for, and whether they are of
    /// the blocks copied.
    fn frameDependencies(self: *Lighting, workspace: *const Workspace) !FrameInputs {
        assert(self.deps.chunks.ownsCurrentThread() and workspace.input_ready);
        const region = workspace.pending orelse workspace.region.?;
        const at = workspace.targetColumn();
        const column: chunks.Light.Column = .{ .world = region.world, .x = at.x, .z = at.z };
        var snapshots: [1]chunks.Light.Dependencies = undefined;
        try self.deps.chunks.lightDependencies(&.{.{ .column = column, .minimum = region.minimum, .count = region.count }}, &snapshots);
        // An edit applied and written since the blocks were copied leaves the store clean with its
        // revisions bumped, so the frame would claim blocks it was not made from. Edits are watched
        // as they are applied, before they are written, so read after the revisions the watch sees them.
        return .{ .clean = snapshots[0].clean and workspace.copiesCurrent(), .revisions = snapshots[0].revisions };
    }

    /// What the classification records of the workspace's column, which a frame carries.
    fn frameMetadata(self: *Lighting, workspace: *const Workspace, inputs: *FrameInputs) !void {
        const index = self.classification orelse return;
        const region = workspace.pending orelse workspace.region.?;
        const at = workspace.targetColumn();
        var summaries: [1]chunks.classification.ColumnSummary = undefined;
        try self.deps.chunks.summarize(&.{.{ .world = region.world, .x = at.x, .z = at.z, .minimum = region.minimum, .count = @intCast(region.count) }}, &summaries, index.properties, index.selected);
        const codec = index.codec.?.column.?;
        inputs.metadata_length = try codec.encode(&summaries[0], inputs.metadata[0..codec.maximum]);
        assert(inputs.metadata_length > 0 and inputs.metadata_length <= codec.maximum);
        // An edit applied while it was read is of other blocks than the copy.
        inputs.clean = inputs.clean and workspace.copiesCurrent();
    }

    /// Where a column's splice finds what it reads: the dependencies and last frame of the column
    /// and of the columns handed after it in the same world, read together once their blocks are
    /// written, unless they were read so already. A read each per column was most of what a splice
    /// cost. The light handed after it may change meanwhile, and the write checks the revisions.
    fn readAhead(self: *Lighting, memory: *MemoryLight, column: chunks.Light.Column, region: Workspace.Region) !usize {
        comptime assert(tile * tile <= chunks.Light.dependency_batch_max and tile * tile <= chunks.Light.frame_batch_max);
        const ahead = &self.splice_ahead;
        for (ahead.columns[0..ahead.count], ahead.taken[0..ahead.count], 0..) |known, taken, at| {
            if (!taken and std.meta.eql(known, column)) return at;
        }
        var keys: [tile * tile]memory_light.Key = undefined;
        var wanted: [tile * tile]chunks.Light.Column = undefined;
        wanted[0] = column;
        var count: usize = 1;
        for (memory.nextHandedKeys(&keys)) |key| {
            if (count == wanted.len) break;
            if (key.world != column.world or (key.x == column.x and key.z == column.z)) continue;
            try self.deps.chunks.writeBox(key.world, .{ key.x - 1, key.z - 1 }, .{ key.x + 1, key.z + 1 });
            wanted[count] = .{ .world = key.world, .x = key.x, .z = key.z };
            count += 1;
        }
        var requests: [tile * tile]chunks.Light.Request = undefined;
        for (wanted[0..count], requests[0..count]) |each, *request| request.* = .{ .column = each, .minimum = region.minimum, .count = region.count };
        try self.deps.chunks.lightDependencies(requests[0..count], ahead.dependencies[0..count]);
        _ = try self.readLast(wanted[0..count], region);
        ahead.count = count;
        @memcpy(ahead.columns[0..count], wanted[0..count]);
        @memset(ahead.taken[0..count], false);
        return 0;
    }

    /// The frames last kept for columns about to be made again, as `last_frames` holds them until
    /// the next read: whatever blocks they were made for, and none for one that did not fit.
    fn readLast(self: *Lighting, wanted: []const chunks.Light.Column, region: Workspace.Region) ![]const ?[]const u8 {
        assert(wanted.len <= tile * tile);
        self.splice_ahead.count = 0;
        var requests: [tile * tile]chunks.Light.Request = undefined;
        var complete: [tile * tile]bool = undefined;
        var clean: [tile * tile]bool = undefined;
        for (wanted, requests[0..wanted.len]) |column, *request| request.* = .{ .column = column, .minimum = region.minimum, .count = region.count };
        const frames = self.last_frames[0..wanted.len];
        var batch: chunks.Light.FrameBatch = .{ .bytes = self.last_workspace.raw, .frames = frames, .complete = complete[0..wanted.len], .clean = clean[0..wanted.len] };
        try self.deps.chunks.lastFrames(requests[0..wanted.len], &batch);
        for (frames, complete[0..wanted.len]) |*frame, whole| if (!whole) {
            frame.* = null;
        };
        return frames;
    }

    /// A last frame read, made under the rules frames are made under now, so its sections are what
    /// they would be baked from the same blocks.
    fn lastView(self: *Lighting, bytes: ?[]const u8) ?chunks.Light.View {
        const view = self.last_workspace.decode(bytes orelse return null) catch return null;
        return if (std.mem.eql(u8, &view.header.rules, &self.rules)) view else null;
    }

    /// The bytes a section had in the last frame, if its blocks with hidden ones replaced are as
    /// they were: the same blocks bake to the same bytes, so they are not baked again.
    fn lastSection(self: *Lighting, previous: ?*const chunks.Light.View, region: Workspace.Region, section: usize, states: *const [4096]u16) ?chunks.Prepared.Section.Encoded {
        const last = previous orelse return null;
        if (last.header.minimum != region.minimum or last.header.count != region.count) return null;
        const encoded = last.terrain[section] orelse return null;
        encoded.view().materialize(last.fragment_decoder.?, &self.last_words, &self.last_states) catch return null;
        return if (std.mem.eql(u16, &self.last_states, states)) encoded else null;
    }

    /// Encodes a workspace into a frame, with the light it solved, or with `light` for its centre.
    /// Its sections whose blocks are as they were in `previous` take the bytes they had there.
    fn encodeFrame(self: *Lighting, workspace: *Workspace, frame: *chunks.Light.Workspace, baker: *chunks.Prepared.Baker, inputs: *const FrameInputs, light: ?*const lighting.world_light.Sections, previous: ?*const chunks.Light.View) !bool {
        const region = workspace.pending orelse workspace.region.?;
        const all = (@as(u32, 1) << @intCast(region.count)) - 1;
        if (light == null and workspace.coverage != all) return false;
        var biomes: [9]u32 = @splat(0);
        var uniform: u32 = 0;
        var states: [chunks.Light.maximum_sections]u16 = @splat(0);
        for (0..region.count) |section| if (workspace.uniforms[workspace.target * maximum_sections + section]) |state| {
            uniform |= @as(u32, 1) << @intCast(section);
            states[section] = state;
        };
        for (0..9) |neighbor| for (0..region.count) |section| {
            if (workspace.biome_present[workspace.around(neighbor) * maximum_sections + section]) biomes[neighbor] |= @as(u32, 1) << @intCast(section);
        };
        frame.begin(.{ .rules = self.rules, .minimum = region.minimum, .count = @intCast(region.count), .skylight = region.skylight, .coverage = all, .revisions = inputs.revisions, .biomes = biomes, .uniform = uniform, .states = states });
        if (self.classification) |index| {
            assert(inputs.metadata_length > 0);
            frame.metadata(index.identity, inputs.metadata[0..inputs.metadata_length]);
        }
        for (0..9) |neighbor| for (0..region.count) |section| {
            if (biomes[neighbor] & (@as(u32, 1) << @intCast(section)) != 0) frame.biome(&workspace.biome_values[workspace.around(neighbor) * maximum_sections + section]);
        };
        var heights: [256]u16 = @splat(0);
        for (workspace.sections(), 0..) |section, index| {
            const destination = frame.terrainSection();
            const base: u16 = @intCast(index * 16);
            switch (section.view) {
                .uniform => |state| {
                    frame.commitUniformTerrain(state);
                    if (state >= self.terrain_properties.len) return error.InvalidBlockState;
                    if (self.terrain_properties[state] & 1 == 0) @memset(&heights, base + 16);
                },
                else => {
                    for (0..256) |row| baker.states[row * 16 ..][0..16].* = section.view.row(@intCast(row));
                    const faces = workspace.hullFaces(self.hull.table, index);
                    _ = section_hull.apply(&baker.states, &faces, self.hull.table);
                    if (self.lastSection(previous, region, index, &baker.states)) |encoded| {
                        @memcpy(destination[0..encoded.bytes.len], encoded.bytes);
                        frame.commitTerrain(encoded.bytes.len);
                        encoded.view().heights.decode(&baker.heights);
                        self.sections_reused += 1;
                    } else switch (try baker.encode(self.terrain_properties, destination)) {
                        .uniform => |state| frame.commitUniformTerrain(state),
                        .section => |bytes| frame.commitTerrain(bytes.len),
                    }
                    for (&heights, baker.heights) |*value, local| if (local != 0) {
                        value.* = base + local;
                    };
                },
            }
        }
        try frame.heightmap(&heights);
        if (light) |held| return try frameLight(frame, held, region.count);
        for ([_]lighting.Layer{ .block, .sky }) |layer| for (0..region.count + 2) |section| {
            workspace.engine.packSection(layer, workspace.targetSection(section), frame.section());
            try frame.commitSection();
        };
        _ = try frame.finish();
        return true;
    }

    /// Ends a frame with light held in memory, both layers.
    fn frameLight(frame: *chunks.Light.Workspace, held: *const lighting.world_light.Sections, count: usize) !bool {
        for (0..2) |index| for (0..count + 2) |section| switch (held.light[index][section]) {
            .uniform => |level| frame.uniformSection(level),
            .dense => |levels| {
                @memcpy(frame.section(), levels);
                try frame.commitSection();
            },
        };
        _ = try frame.finish();
        return true;
    }

    /// A frame made from handed light was kept.
    fn handedKept(self: *Lighting, reason: memory_light.Handed.Reason) void {
        self.handed_frames.add(1);
        self.handed_by.get(reason).add(1);
    }

    /// The frame for handed light of a column whose own blocks are those its kept frame was made
    /// of, an edit beside having changed only its light: the kept frame's bytes before its light,
    /// with the revisions of now and the light handed. Nothing is copied or baked. Null if there is
    /// no such frame, or something around it waits to be written. Terrain thread.
    fn spliceHanded(self: *Lighting, handed: memory_light.Handed, light: *const memory_light.Sections, dimension: worlds.Worlds.Dimension) !?bool {
        const memory = self.memory.?;
        const key = handed.key;
        const column: chunks.Light.Column = .{ .world = key.world, .x = key.x, .z = key.z };
        const minimum = dimension.minimumSection();
        const count = dimension.sectionCount();
        const region: Workspace.Region = .{ .world = key.world, .x = key.x, .z = key.z, .minimum = minimum, .count = count, .skylight = dimension.skylight };
        const at = try self.readAhead(memory, column, region);
        const ahead = &self.splice_ahead;
        ahead.taken[at] = true;
        const dependency = ahead.dependencies[at];
        if (!dependency.clean) return null;
        const previous = self.lastView(self.last_frames[at]) orelse return null;
        if (previous.header.revisions[4] != dependency.revisions[4] or !self.validFrame(&previous, region)) return null;
        self.tile_workspace.beginFrom(&previous, dependency.revisions);
        assert(try frameLight(&self.tile_workspace, light, count));
        const frame = try self.tile_workspace.finish();
        const released = memory.releaseHanded(handed.stamp);
        if (released == .trailing) self.tile_workspace.markTrailing();
        const kept = released != .stale and try self.deps.chunks.replaceLight(column, dependency.revisions, frame);
        if (kept) {
            self.handedKept(handed.reason);
            self.frames_spliced += 1;
            if (released == .trailing) self.trailing_frames.add(1);
            self.tellKept(column.world, column.x, column.z);
        }
        return kept;
    }

    /// Frames of the tile a column is in were kept.
    fn tellKept(self: *Lighting, world: u32, x: i32, z: i32) void {
        _ = self.tiles_kept.fetchAdd(1, .release);
        if (self.deps.world_blocks) |blocks| blocks.arrivals.framed(world, x - @mod(x, tile), z - @mod(z, tile), tile);
    }

    /// Simulation thread. Skylight is raw propagation light. Time and weather belong to the caller.
    /// Preserves input order. A position whose column has no light in memory answers null. Light is
    /// as of the tick before, as it lags in vanilla.
    pub fn sampleMany(self: *Lighting, world: u32, positions: []const chunks.Position, output: []?Sample) !void {
        assert(positions.len == output.len);
        const dimension = (self.deps.worlds.get(world) orelse return error.UnknownWorld).dimension;
        if (dimension.sectionCount() == 0 or dimension.sectionCount() > maximum_sections) return error.UnsupportedLightingHeight;
        const bottom = @as(i64, dimension.minimumSection()) * 16;
        const top = bottom + @as(i64, dimension.section_count) * 16;
        for (positions) |position| if (position.y < bottom or position.y >= top) return error.InvalidLightingPosition;
        const memory = self.memory orelse return @memset(output, null);
        memory.sample(world, .of(dimension), positions, output);
    }

    /// Simulation thread. The light of a column in memory, borrowed until the tick ends. For the
    /// sink, which copies the sections a patch changed.
    pub fn storedLight(self: *Lighting, world: u32, x: i32, z: i32, output: *memory_light.Sections) bool {
        const memory = self.memory orelse return false;
        return memory.view(.{ .world = world, .x = x, .z = z }, output);
    }

    /// A check that light is a function of the blocks: whether the light in memory of a column
    /// equals light solved again from its blocks, null while the blocks it reads are not all ready.
    /// It solves in the tiles' workspace, so only once terrain holds no tile, and a column of the
    /// tile solved last, its blocks the same, is read from that. Terrain thread.
    pub fn memoryExact(self: *Lighting, world: u32, x: i32, z: i32) !?bool {
        assert(self.held == null);
        const dimension = self.deps.worlds.get(world).?.dimension;
        var held: memory_light.Sections = .{};
        if (!self.storedLight(world, x, z, &held)) return false;
        const tiles = self.tiles;
        const solved = if (tiles.region) |region| tiles.pending == null and tiles.input_ready and !tiles.partial and region.world == world and region.x == Workspace.tileOrigin(x) and region.z == Workspace.tileOrigin(z) else false;
        if (solved) tiles.select(x, z);
        if (!solved or !tiles.copiesCurrent()) {
            if (!try tiles.prepare(self.deps.chunks, world, x, z, dimension, 0)) return null;
        }
        const truth = &self.exact_section;
        for ([_]lighting.Layer{ .block, .sky }, 0..) |layer, index| for (0..dimension.sectionCount() + 2) |section| {
            self.tiles.engine.packSection(layer, self.tiles.targetSection(section), truth);
            const same = switch (held.light[index][section]) {
                .dense => |levels| std.mem.eql(u8, truth, levels),
                .uniform => |value| std.mem.allEqual(u8, truth, @as(u8, value) * 17),
            };
            if (!same) return false;
        };
        return true;
    }

    /// Simulation thread, when a tick ends: light comes in and goes with its columns, and the
    /// tick's edits are patched. Nothing here does IO.
    pub fn finishTick(self: *Lighting) void {
        if (self.memory) |memory| memory.finishTick();
    }

    /// Whether light in memory waits for nothing. Any thread.
    pub fn memoryIdle(self: *Lighting) bool {
        return if (self.memory) |memory| memory.isIdle() else true;
    }

    /// Simulation thread, after the last tick and before the stop's commit: the light in
    /// memory whose frames edits left stale is handed for frames, a round at a time. Whether a
    /// round waits for terrain, which rings `home` once `handedOut`.
    pub fn leave(self: *Lighting, home: *@import("lightning_rod").system.loop.Bell) bool {
        return if (self.memory) |memory| memory.leave(home) else false;
    }

    /// Any thread. Whether the light handed as the server stops is all made into frames.
    pub fn handedOut(self: *Lighting) bool {
        return if (self.memory) |memory| memory.handedOut() else true;
    }

    /// Terrain thread. Reads the columns the tick asked for, and their light. Whether there was any.
    pub fn readColumns(self: *Lighting) bool {
        return if (self.deps.world_blocks) |blocks| blocks.arrivals.poll() else false;
    }

    /// Terrain thread. A read found no frame kept for this column. Whether its frame comes from light
    /// in memory by the end of the tick, which wakes the terrain thread, or its tile is to be solved.
    pub fn frameComing(self: *Lighting, world: u32, x: i32, z: i32) bool {
        const memory = self.memory orelse return false;
        return memory.askFrame(.{ .world = world, .x = x, .z = z }) == .coming;
    }

    /// Terrain thread. A column was sent from a trailing frame, whose holders are owed its light.
    /// Answers whether it comes whole through the sink from light in memory, as the next tick ends,
    /// or is to be sent from a frame its tile keeps.
    pub fn lightComing(self: *Lighting, world: u32, x: i32, z: i32) bool {
        const memory = self.memory orelse return false;
        return memory.askLight(.{ .world = world, .x = x, .z = z }) == .coming;
    }

    /// Terrain thread. Whether a column's frame is on its way from light in memory.
    pub fn frameAwaited(self: *Lighting, world: u32, x: i32, z: i32) bool {
        const memory = self.memory orelse return false;
        return memory.awaited(.{ .world = world, .x = x, .z = z });
    }

    /// Terrain thread. Every column `frameAwaited` answers yes for now, sorted, at most
    /// `framesAwaitedCapacity` of them.
    pub fn framesAwaited(self: *Lighting, out: []memory_light.Key) []memory_light.Key {
        const memory = self.memory orelse return out[0..0];
        return memory.awaitedKeys(out);
    }

    pub fn framesAwaitedCapacity(self: *const Lighting) usize {
        const memory = self.memory orelse return 0;
        return memory.awaitedCapacity();
    }

    /// Terrain thread. Whether the frame of a column of the tile at this first column is to be made
    /// from light handed from memory.
    pub fn handedIn(self: *Lighting, world: u32, x: i32, z: i32) bool {
        assert(@mod(x, tile) == 0 and @mod(z, tile) == 0);
        const memory = self.memory orelse return false;
        return memory.handedIn(world, x, z, tile);
    }

    /// Terrain thread. A tile not prepared for its blocks as they are, of a column the tick waits on
    /// for its light, the nearest first, by its first column. Those prepared since are read again.
    pub fn waitingTile(self: *Lighting) !?chunks.Light.Column {
        const memory = self.memory orelse return null;
        const arrivals = memory.blocks.arrivals;
        var last: ?chunks.Light.Column = null;
        var after: ?u32 = null;
        while (arrivals.unframedAfter(after)) |waiting| {
            const column = waiting.column;
            after = waiting.row;
            const dimension = (self.deps.worlds.get(column.world) orelse continue).dimension;
            const origin: chunks.Light.Column = .{ .world = column.world, .x = column.x - @mod(column.x, tile), .z = column.z - @mod(column.z, tile) };
            if (last != null and std.meta.eql(last.?, origin)) continue;
            last = origin;
            // Its frame comes from light handed for it.
            if (memory.handedIn(origin.world, origin.x, origin.z, tile)) continue;
            // Those behind one being generated go on without it.
            if (try self.windowGenerating(origin.world, origin.x, origin.z)) continue;
            if (!try self.tileCurrent(origin.world, origin.x, origin.z, dimension)) return origin;
            // Prepared since. Its columns leave the list, which is walked again.
            arrivals.framed(origin.world, origin.x, origin.z, tile);
            last = null;
            after = null;
        }
        return null;
    }
};

/// Where a block of the window lies in the snapshot the engine loads.
fn snapshotIndex(column: usize, section: usize, local: usize) usize {
    const x = column % window_columns * 16 + local % 16;
    const z = column / window_columns * 16 + local / 16 % 16;
    const y = section * 16 + local / 256;
    return (y * side + z) * side + x;
}

fn stateIndex(column: usize, section: usize, local: usize) usize {
    const x = column % window_columns * 16 + local % 16;
    const z = column / window_columns * 16 + local / 16 % 16;
    const y = (section + 1) * 16 + local / 256;
    return (y * side + z) * side + x;
}

/// Borrowed until the next lighting preparation. Encode before preparing more terrain.
pub const Data = struct {
    pub const Uniforms = struct {
        allocator: std.mem.Allocator,
        patterns: [16][2050]u8 = undefined,
        views: [16][]const u8 = undefined,
        baker: deflate.fragments.Baker,
        repetitions: deflate.fragments.Repetitions(512) = undefined,

        pub fn init(allocator: std.mem.Allocator) !*Uniforms {
            const self = try allocator.create(Uniforms);
            errdefer allocator.destroy(self);
            self.* = .{ .allocator = allocator, .baker = try .init(allocator) };
            errdefer self.baker.deinit();
            for (&self.patterns, &self.views, 0..) |*pattern, *view, level| {
                var writer: std.Io.Writer = .fixed(pattern);
                try varint(&writer, 2048);
                @memset(try writer.writableSlice(2048), @as(u8, @intCast(level)) * 17);
                view.* = writer.buffered();
                assert(view.len == pattern.len);
            }
            self.repetitions = try .init(allocator, &self.views, maximum_sections + 2, &self.baker);
            return self;
        }

        pub fn deinit(self: *Uniforms) void {
            const allocator = self.allocator;
            self.repetitions.deinit();
            self.baker.deinit();
            allocator.destroy(self);
        }
    };

    source: union(enum) {
        computed: *const lighting.Engine,
        stored: *const chunks.Light.View,
        /// Sections a patch changed, held by whoever sends them. Only selected sections are read.
        patched: *const memory_light.Sections,
    },
    count: usize,
    /// The column of a computed source's engine the light is of, in columns along x and z.
    column: [2]usize = .{ 1, 1 },
    masks: [2]u32,
    coverage: u32 = std.math.maxInt(u32),

    disclosure: u32 = std.math.maxInt(u32),
    // Unselected light sections retain their existing client data.
    selection: ?u32 = null,
    retained: [2]u32 = .{ 0, 0 },
    /// Sky sections left out of both masks: the top of a column, lit 15 throughout, where the
    /// client holds nothing. The vanilla client reads a sky section without data from the
    /// nearest section above that has some, or as 15 when none does, as vanilla leaves
    /// sections above the ground out. Any later change to one is selected and sent.
    implied: u32 = 0,

    pub const capacity = 64 + 2 * (maximum_sections + 2) * 2051;

    fn selected(self: Data) [2]u32 {
        const selection = self.selection orelse (@as(u32, 1) << @intCast(self.count)) - 1;
        return .{ selection & ~self.retained[0], selection & ~self.retained[1] & ~self.implied };
    }

    fn nonzero(self: Data) [2]u32 {
        const disclosure = (self.disclosure << 1) | 1 | (@as(u32, 1) << @intCast(self.count - 1));
        return .{ self.masks[0] & disclosure, self.masks[1] & disclosure };
    }

    /// Leaves the lit top of a full send to the client, where every recipient holds no sky data
    /// (`absent`), and returns the sections left out.
    pub fn leaveTop(self: *Data, absent: u32) u32 {
        if (self.selection != null) return 0;
        const top = self.fullSkyTop() & absent;
        var implied: u32 = 0;
        var section = self.count;
        while (section > 0) {
            section -= 1;
            const bit = @as(u32, 1) << @intCast(section);
            if (top & bit == 0) break;
            implied |= bit;
        }
        self.implied = implied;
        return implied;
    }

    /// Sky sections from the top of the column down that are lit 15 throughout and lie two or
    /// more sections above the highest section with blocks, the run a full send may leave to the
    /// client. Vanilla keeps sky data up to one section above the blocks, and a client that holds
    /// none for a section with blocks relights the whole column.
    fn fullSkyTop(self: Data) u32 {
        if (self.source == .patched) return 0;
        const lit = self.nonzero()[1];
        // The light engine proves 15 only in the air two sections above its highest block.
        const lowest: usize = switch (self.source) {
            .stored => |view| lowestLeft(view),
            .computed => 0,
            .patched => unreachable,
        };
        var run: u32 = 0;
        var section = self.count;
        while (section > lowest) {
            section -= 1;
            const bit = @as(u32, 1) << @intCast(section);
            const level = switch (self.source) {
                .stored => |view| view.layers[1][section].level(),
                .computed => |engine| engine.sectionUniform(.sky, .{ self.column[0], section, self.column[1] }),
                .patched => unreachable,
            };
            if (lit & bit == 0 or level != 15) break;
            run |= bit;
        }
        return run;
    }

    /// The lowest light section a full send may leave out of a stored column: two above the highest
    /// section holding a block. Light sections start one below the world.
    fn lowestLeft(view: *const chunks.Light.View) usize {
        var section: usize = view.header.count;
        while (section > 0) {
            section -= 1;
            const uniform = view.header.uniform & (@as(u32, 1) << @intCast(section)) != 0;
            if (!uniform or !isAir(view.header.states[section])) return section + 3;
        }
        return 2;
    }

    /// Exact with masks as longs. Masks as bytes are never longer.
    pub fn encodedSize(self: Data) usize {
        assert(self.count > 2 and self.count <= maximum_sections + 2);
        const selected_sections = self.selected();
        const nonzero_sections = self.nonzero();
        const layers: usize = @as(usize, @popCount(selected_sections[0] & nonzero_sections[0])) + @popCount(selected_sections[1] & nonzero_sections[1]);
        return 4 * 9 + 2 + layers * (2 + 2048);
    }

    pub fn write(self: Data, writer: *std.Io.Writer, comptime masks: Masks) !void {
        return self.writeData(writer, null, null, masks);
    }

    pub fn writeFragments(self: Data, fragments: *deflate.fragments.Stream, uniforms: *Uniforms, comptime masks: Masks) !void {
        return self.writeData(&fragments.writer, fragments, uniforms, masks);
    }

    fn writeData(self: Data, writer: *std.Io.Writer, fragments: ?*deflate.fragments.Stream, uniforms: ?*Uniforms, comptime masks: Masks) !void {
        assert(self.count > 2 and self.count <= maximum_sections + 2);
        const all = (@as(u64, 1) << @intCast(self.count)) - 1;
        assert((@as(u64, self.masks[0] | self.masks[1]) & ~all) == 0);
        switch (self.source) {
            .computed => |engine| assert(engine.dimensions.x >= 32 and engine.dimensions.z >= 32 and engine.dimensions.y >= self.count * 16),
            .stored => |view| assert(@as(usize, view.header.count) + 2 == self.count),
            .patched => {},
        }
        const selection = self.selection orelse @as(u32, @intCast(all));
        assert(@as(u64, selection) & ~all == 0);
        for (self.retained) |bits| assert(bits & ~selection == 0);
        const world = (@as(u32, 1) << @intCast(self.count - 2)) - 1;
        assert(self.disclosure & (selection >> 1) & world & ~self.coverage == 0);
        const selected_sections = self.selected();
        const nonzero_sections = self.nonzero();
        const filtered = [2]u32{ nonzero_sections[0] & selected_sections[0], nonzero_sections[1] & selected_sections[1] };
        for ([_]u32{ filtered[1], filtered[0], selected_sections[1] & ~filtered[1], selected_sections[0] & ~filtered[0] }) |bits| try writeMask(writer, bits, masks);
        inline for (.{ lighting.Layer.sky, lighting.Layer.block }, .{ 1, 0 }) |layer, index| {
            var bits = filtered[index];
            try varint(writer, @popCount(bits));
            while (bits != 0) {
                const section = @ctz(bits);
                bits &= bits - 1;
                if (fragments) |splice| if (self.source == .stored) {
                    const view = self.source.stored;
                    if (view.layers[index][section].level()) |level| {
                        var count: usize = 1;
                        while (bits != 0) {
                            const next = @ctz(bits);
                            const plane = view.layers[index][next];
                            if (plane.level() != level) break;
                            count += 1;
                            bits &= bits - 1;
                        }
                        if (try uniforms.?.repetitions.get(level, count)) |fragment| {
                            try splice.append(fragment);
                        } else {
                            try writer.splatBytesAll(uniforms.?.views[level], count);
                        }
                        continue;
                    }
                };
                try varint(writer, 2048);
                switch (self.source) {
                    .computed => |engine| {
                        const bytes = try writer.writableSlice(2048);
                        engine.packSection(layer, .{ self.column[0], section, self.column[1] }, bytes[0..2048]);
                    },
                    .stored => |view| {
                        const plane = view.layer(index, section);
                        if (fragments) |splice| switch (plane) {
                            .encoded => |value| {
                                try splice.append(value.fragment);
                                continue;
                            },
                            .uniform, .dense => {},
                        };
                        const bytes = try writer.writableSlice(2048);
                        try plane.write(bytes[0..2048]);
                    },
                    .patched => |sections| {
                        const bytes = try writer.writableSlice(2048);
                        switch (sections.light[index][section]) {
                            .uniform => |level| @memset(bytes[0..2048], @as(u8, level) * 17),
                            .dense => |levels| @memcpy(bytes[0..2048], levels),
                        }
                    },
                }
            }
        }
    }
};

/// One client column. Reset on unload, dimension changes, or a new player lifetime.
pub const Receipt = struct {
    const Layer = packed struct(u64) { present: u29 = 0, empty: u29 = 0, count: u6 = 0 };

    pub const Update = struct {
        owner: *const Receipts,
        version: ?u64,
        count: u6,
        selection: u32,
        selected: [2]u32,
        nonzero: [2]u32,
        /// Sent from a trailing frame: its holders are owed the light.
        trailing: bool = false,
    };

    revision: u64 = 0,
    layers: [2]Layer = @splat(.{}),
    /// Sky sections the client holds data for, current or not. A section it holds nothing for
    /// reads from the sections above it, so only those may be left out of a send.
    sky_held: u32 = 0,

    /// Sky sections the client holds no data for.
    fn absentSky(self: *const Receipt, update: Update) u32 {
        const all = (@as(u32, 1) << @intCast(update.count)) - 1;
        if (self.layers[1].count != update.count) return all;
        return all & ~self.sky_held;
    }

    fn retained(self: *const Receipt, update: Update) [2]u32 {
        assert(self.layers[0].count == self.layers[1].count);
        if (self.layers[0].count != update.count) return .{ 0, 0 };
        const unchanged = if (update.version) |version| self.revision == version else false;
        var result: [2]u32 = undefined;
        for (&result, self.layers, 0..) |*bits, layer, index| {
            bits.* = update.selection & ((@as(u32, layer.empty) & ~update.nonzero[index]) | (if (unchanged) @as(u32, layer.present) & update.nonzero[index] else 0));
        }
        return result;
    }

    fn apply(self: *Receipt, update: Update) void {
        assert(update.count > 2 and update.count <= maximum_sections + 2);
        const all = (@as(u32, 1) << @intCast(update.count)) - 1;
        if (self.layers[0].count != update.count) self.* = .{};
        self.sky_held |= update.selected[1];
        if (update.version) |version| {
            if (self.revision != version) for (&self.layers) |*layer| {
                layer.present = 0;
            };
            self.revision = version;
        }
        for (&self.layers, 0..) |*layer, index| {
            const selected = update.selected[index];
            assert((selected | update.nonzero[index]) & ~all == 0);
            layer.present &= ~@as(u29, @intCast(selected));
            layer.empty = @intCast((@as(u32, layer.empty) & ~selected) | (selected & ~update.nonzero[index]));
            if (update.version != null) layer.present |= @intCast(selected & update.nonzero[index]);
            layer.count = update.count;
            assert(layer.present & layer.empty == 0);
        }
    }
};

/// Rules are immutable for this bank's lifetime. A new lighting instance starts with empty receipts.
pub const Receipts = struct {
    rules: [32]u8,
    entries: []Receipt,

    pub fn init(allocator: std.mem.Allocator, count: usize, rules: [32]u8) !Receipts {
        const entries = try allocator.alloc(Receipt, count);
        @memset(entries, .{});
        return .{ .rules = rules, .entries = entries };
    }

    pub fn capture(self: *const Receipts, data: Data) Receipt.Update {
        assert(data.count > 2 and data.count <= maximum_sections + 2);
        if (data.source == .stored) {
            const header = data.source.stored.header;
            assert(std.mem.eql(u8, &header.rules, &self.rules));
            assert(@as(usize, header.count) + 2 == data.count);
            assert(header.coverage == (@as(u32, 1) << @intCast(header.count)) - 1);
        }
        const trailing = data.source == .stored and data.source.stored.header.trailing;
        return .{
            .owner = self,
            // Light that trails the blocks its revisions name is not theirs, so none of it is held
            // as theirs.
            .version = switch (data.source) {
                .stored => |view| if (trailing) null else view.header.revision(),
                .computed, .patched => null,
            },
            .trailing = trailing,
            .count = @intCast(data.count),
            .selection = data.selection orelse (@as(u32, 1) << @intCast(data.count)) - 1,
            .selected = data.selected(),
            .nonzero = data.nonzero(),
        };
    }

    pub fn absentSky(self: *const Receipts, index: usize, update: Receipt.Update) u32 {
        assert(update.owner == self);
        return self.entries[index].absentSky(update);
    }

    pub fn retained(self: *const Receipts, index: usize, update: Receipt.Update) [2]u32 {
        assert(update.owner == self);
        return self.entries[index].retained(update);
    }

    /// Commit only the masks admitted to the client's ordered output queue.
    pub fn apply(self: *Receipts, index: usize, update: Receipt.Update) void {
        assert(update.owner == self);
        self.entries[index].apply(update);
    }

    pub fn reset(self: *Receipts, begin: usize, count: usize) void {
        @memset(self.entries[begin..][0..count], .{});
    }
};

comptime {
    assert(maximum_sections + 2 <= 29);
    assert(@sizeOf(Receipt) == 32);
}

/// How a release writes the four section masks of a light payload.
pub const Masks = enum {
    /// BitSet.toLongArray, before 26.3. One long always holds them.
    longs,
    /// BitSet.toByteArray from 26.3: little endian, with no zero bytes at the end.
    bytes,
};

fn writeMask(writer: *std.Io.Writer, bits: u32, comptime masks: Masks) !void {
    switch (masks) {
        .longs => {
            try varint(writer, 1);
            try writer.writeInt(u64, bits, .big);
        },
        .bytes => {
            const length: u8 = @intCast((32 - @as(u8, @clz(bits)) + 7) / 8);
            try varint(writer, length);
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, bits, .little);
            try writer.writeAll(bytes[0..length]);
        },
    }
}

pub const writeUpdate = .{ writeUpdateLongs, writeUpdateBytes };

fn writeUpdateLongs(packet: wire_1_21_5.play.toClient.packet_light_update.Writer, x: i32, z: i32, data: Data) ![]u8 {
    return encodeUpdate(packet._cursor, x, z, data, .longs);
}

fn writeUpdateBytes(packet: wire_26_3.play.toClient.packet_light_update.Writer, x: i32, z: i32, data: Data) ![]u8 {
    return encodeUpdate(packet._cursor, x, z, data, .bytes);
}

fn encodeUpdate(cursor: support.cursor.State(.write), x: i32, z: i32, data: Data, comptime masks: Masks) ![]u8 {
    var writer: std.Io.Writer = .fixed(cursor.buffer);
    writer.end = cursor.buffer.len - cursor.rest.len;
    try varint(&writer, x);
    try varint(&writer, z);
    try data.write(&writer, masks);
    return cursor.buffer[0..writer.end];
}

fn varint(writer: *std.Io.Writer, value: i32) !void {
    var remaining: u32 = @bitCast(value);
    while (remaining >= 128) : (remaining >>= 7) try writer.writeByte(@as(u8, @truncate(remaining & 127)) | 128);
    try writer.writeByte(@intCast(remaining));
}

const DeterministicIo = storage.system.DeterministicIo;

test "retained lighting matches a client model through rejected updates reveals and unloads" {
    var view: chunks.Light.View = .{ .header = .{ .rules = @splat(1), .minimum = 0, .count = 1, .skylight = true, .coverage = 1, .revisions = @splat(0), .biomes = @splat(0) } };
    var receipt_storage: [1]Receipt = @splat(.{});
    var receipts: Receipts = .{ .entries = &receipt_storage, .rules = @splat(1) };
    var client: [2][3]?u8 = @splat(@splat(null));
    var buffer: [Data.capacity]u8 = undefined;
    for (0..512) |step| {
        if (step % 31 == 0) {
            receipts.reset(0, 1);
            client = @splat(@splat(null));
        }
        view.header.revisions[step % 9] = step + 1;
        var data: Data = .{ .source = .{ .stored = &view }, .count = 3, .masks = .{ 0, 0 }, .disclosure = @intCast(step % 2), .selection = @intCast(step % 8) };
        for (0..2) |layer| for (0..3) |section| {
            const level: u4 = @intCast((step / (layer + section + 1) * 7) % 16);
            view.layers[layer][section] = .uniform(level);
            if (level != 0) data.masks[layer] |= @as(u32, 1) << @intCast(section);
        };
        const first = receipts.capture(data);
        const accepted = step % 3 != 0;
        for (0..2) |pass| {
            data.retained = receipts.retained(0, receipts.capture(data));
            var writer: std.Io.Writer = .fixed(&buffer);
            try data.write(&writer, .longs);
            try std.testing.expectEqual(data.encodedSize(), writer.end);
            var reader = std.Io.Reader.fixed(writer.buffered());
            var masks: [4]u64 = undefined;
            for (&masks) |*mask| {
                try std.testing.expectEqual(@as(u32, 1), try reader.takeLeb128(u32));
                mask.* = try reader.takeInt(u64, .big);
            }
            var next = client;
            for ([_]usize{ 1, 0 }, 0..) |layer, order| {
                try std.testing.expectEqual(@as(u32, @popCount(masks[order])), try reader.takeLeb128(u32));
                for (0..3) |section| {
                    const bit = @as(u64, 1) << @intCast(section);
                    try std.testing.expect(masks[order] & masks[order + 2] & bit == 0);
                    if (masks[order] & bit != 0) {
                        try std.testing.expectEqual(@as(u32, 2048), try reader.takeLeb128(u32));
                        const bytes = try reader.take(2048);
                        try std.testing.expect(std.mem.allEqual(u8, bytes, bytes[0]));
                        next[layer][section] = bytes[0];
                    } else if (masks[order + 2] & bit != 0) next[layer][section] = 0;
                    if (first.selected[layer] & @as(u32, @intCast(bit)) != 0) {
                        const expected = if (first.nonzero[layer] & @as(u32, @intCast(bit)) != 0) @as(u8, view.layers[layer][section].level().?) * 17 else 0;
                        try std.testing.expectEqual(@as(?u8, expected), next[layer][section]);
                    } else try std.testing.expectEqual(client[layer][section], next[layer][section]);
                }
            }
            try std.testing.expectEqual(writer.end, reader.seek);
            if (pass == 0 and accepted) {
                receipts.apply(0, receipts.capture(data));
                client = next;
            }
        }
    }
}

test "a client that reads unsent sky above as lit sees true light through full sends and updates" {
    const count = 6;
    var view: chunks.Light.View = .{ .header = .{ .rules = @splat(1), .minimum = 0, .count = count - 2, .skylight = true, .coverage = (1 << (count - 2)) - 1, .revisions = @splat(0), .biomes = @splat(0) } };
    // Stone in the lowest world section and air above, so the top two light sections may be left out.
    view.header.uniform = (1 << (count - 2)) - 1;
    view.header.states[0] = game_data.registry.block_stone_default_state;
    var receipt_storage: [1]Receipt = @splat(.{});
    var receipts: Receipts = .{ .entries = &receipt_storage, .rules = @splat(1) };
    var truth: [2][count]u4 = @splat(@splat(0));
    // What the client holds per layer and section, null where it has no data.
    var client: [2][count]?u8 = @splat(@splat(null));
    var buffer: [Data.capacity]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(0x5ec7);
    const random = prng.random();
    var left_out: usize = 0;
    for (0..4000) |step| {
        // Only a client that holds nothing for a column gets its top left out, so columns unload often.
        if (step % 11 == 0) {
            receipts.reset(0, 1);
            client = @splat(@splat(null));
        }
        const full = client[1][0] == null or random.uintLessThan(u8, 3) == 0;
        var selection: u32 = if (full) (1 << count) - 1 else random.intRangeAtMost(u32, 1, (1 << count) - 1);
        var next = truth;
        for (0..2) |layer| for (0..count) |section| {
            if (selection & (@as(u32, 1) << @intCast(section)) == 0) continue;
            // Mostly a lit sky above a dark ground, so full sends often have a top to leave out.
            next[layer][section] = switch (random.uintLessThan(u8, 4)) {
                0 => random.int(u4),
                1 => 0,
                else => if (layer == 1 and section >= count / 2) 15 else random.int(u4),
            };
        };
        // Sky light under a section never exceeds it, and streaming selects every section whose
        // light changed.
        var below: usize = count - 1;
        while (below > 0) {
            below -= 1;
            next[1][below] = @min(next[1][below], next[1][below + 1]);
        }
        for (0..2) |layer| for (0..count) |section| {
            if (next[layer][section] != truth[layer][section]) selection |= @as(u32, 1) << @intCast(section);
        };
        truth = next;
        view.header.revisions[step % 9] = step + 1;
        var data: Data = .{ .source = .{ .stored = &view }, .count = count, .masks = .{ 0, 0 }, .selection = if (full) null else selection };
        for (0..2) |layer| for (0..count) |section| {
            view.layers[layer][section] = .uniform(truth[layer][section]);
            if (truth[layer][section] != 0) data.masks[layer] |= @as(u32, 1) << @intCast(section);
        };
        var update = receipts.capture(data);
        data.retained = receipts.retained(0, update);
        for (&update.selected, data.retained) |*selected, known| selected.* &= ~known;
        const implied = data.leaveTop(receipts.absentSky(0, update));
        update.selected[1] &= ~implied;
        if (implied != 0) left_out += 1;

        var writer: std.Io.Writer = .fixed(&buffer);
        try data.write(&writer, .longs);
        try std.testing.expectEqual(data.encodedSize(), writer.end);
        var reader = std.Io.Reader.fixed(writer.buffered());
        var masks: [4]u64 = undefined;
        for (&masks) |*mask| {
            try std.testing.expectEqual(@as(u32, 1), try reader.takeLeb128(u32));
            mask.* = try reader.takeInt(u64, .big);
        }
        for ([_]usize{ 1, 0 }, 0..) |layer, order| {
            try std.testing.expectEqual(@as(u32, @popCount(masks[order])), try reader.takeLeb128(u32));
            for (0..count) |section| {
                const bit = @as(u64, 1) << @intCast(section);
                if (masks[order] & bit != 0) {
                    try std.testing.expectEqual(@as(u32, 2048), try reader.takeLeb128(u32));
                    client[layer][section] = (try reader.take(2048))[0];
                } else if (masks[order + 2] & bit != 0) client[layer][section] = 0;
            }
        }
        try std.testing.expectEqual(writer.end, reader.seek);
        receipts.apply(0, update);

        for (0..2) |layer| for (0..count) |section| {
            // The vanilla client: a sky section without data reads the nearest one above that
            // has some, or 15 when none does. A block section without data reads 0.
            var seen: u8 = if (layer == 1) 15 * 17 else 0;
            var above = section;
            while (above < count) : (above += 1) if (client[layer][above]) |value| {
                seen = value;
                break;
            } else if (layer == 0) break;
            try std.testing.expectEqual(@as(u8, truth[layer][section]) * 17, seen);
        };
    }
    // The rule must actually have left sections out, or the test proves nothing.
    try std.testing.expect(left_out > 100);
}

test "terrain lighting crosses chunk boundaries and reconstructs after persistence" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "lighting";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
    defer store.deinit();
    const resources = try records.Workspaces.init(allocator, io, .{});
    const terrain = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = resources });
    const workspace = try Workspace.init(allocator, try terrain.client(.{ .name = "lighting", .sections = @min(192, terrain.unbudgeted()) }), try game_data.lighting.init(allocator));
    const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 1 };
    const glowstone: u16 = @intCast(game_data.registry.blockStateId("minecraft:glowstone").?);
    const stone: u16 = @intCast(game_data.registry.blockStateId("minecraft:stone").?);
    const position: chunks.Position = .{ .x = -1, .y = 8, .z = 8 };
    try terrain.setBlock(0, position, glowstone);
    try settle(workspace, terrain, dimension);
    const center = stateIndex(window_columns + 1, 0, 8 * 256 + 8 * 16);
    try std.testing.expectEqual(@as(u8, 14), workspace.engine.get(.block, center));
    try std.testing.expectEqual(@as(u8, 0), workspace.engine.get(.sky, center));
    var before: [2048]u8 = undefined;
    workspace.engine.packSection(.block, .{ 1, 1, 1 }, &before);
    try terrain.setBlock(0, .{ .x = 0, .y = 8, .z = 8 }, stone);
    try settle(workspace, terrain, dimension);
    try std.testing.expectEqual(@as(u8, 0), workspace.engine.get(.block, center));
    try terrain.setBlock(0, .{ .x = 0, .y = 8, .z = 8 }, 0);
    try settle(workspace, terrain, dimension);
    var after: [2048]u8 = undefined;
    workspace.engine.packSection(.block, .{ 1, 1, 1 }, &after);
    try std.testing.expectEqualSlices(u8, &before, &after);
    try terrain.checkpoint(try store.openSpace("chunks"));
    try store.waitDurable(try store.commit(1));
    const restored = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("chunks"), .record_workspaces = resources });
    const reloaded = try Workspace.init(allocator, try restored.client(.{ .name = "lighting", .sections = @min(192, restored.unbudgeted()) }), try game_data.lighting.init(allocator));
    try settle(reloaded, restored, dimension);
    reloaded.engine.packSection(.block, .{ 1, 1, 1 }, &after);
    try std.testing.expectEqualSlices(u8, &before, &after);
    try restored.setBlock(0, position, 0);
    try settle(reloaded, restored, dimension);
    try std.testing.expectEqual(@as(u8, 0), reloaded.engine.get(.block, center));
    var sky_dimension = dimension;
    sky_dimension.skylight = true;
    try settle(reloaded, restored, sky_dimension);
    try std.testing.expectEqual(@as(u8, 15), reloaded.engine.get(.sky, center));

    const Source = struct {
        fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| request.result = chunks.uniform(0, request.output);
        }
    };
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    const bounded = failing.allocator();
    const asynchronous = try chunks.Chunks.init(bounded, io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 4 }, .{ .metrics = &registry, .storage = try store.openSpace("asynchronous"), .record_workspaces = resources });
    const pending = try Workspace.init(bounded, try asynchronous.client(.{ .name = "lighting", .sections = @min(192, asynchronous.unbudgeted()) }), try game_data.lighting.init(bounded));
    var source: Source = .{};
    asynchronous.setSource(chunks.Source.init(&source, Source.read));
    failing.fail_index = failing.alloc_index;
    try std.testing.expect(!try pending.prepare(asynchronous, 0, 0, 0, dimension, 0));
    try std.testing.expectEqual(@as(usize, 0), asynchronous.borrowed_count);
    try settle(pending, asynchronous, dimension);
    try asynchronous.setBlock(0, position, glowstone);
    _ = try pending.prepare(asynchronous, 0, 0, 0, dimension, 0);
    try asynchronous.setBlock(0, position, 0);
    try settle(pending, asynchronous, dimension);
    try std.testing.expectEqual(@as(u8, 0), pending.engine.get(.block, center));
    try std.testing.expect(pending.current(asynchronous, 0, 0, 0, dimension));
    try std.testing.expectEqual(@as(usize, 0), asynchronous.borrowed_count);
}

fn settle(workspace: *Workspace, terrain: *chunks.Chunks, dimension: worlds.Worlds.Dimension) !void {
    for (0..128) |_| {
        if (try workspace.prepare(terrain, 0, 0, 0, dimension, 0)) return;
        while (try terrain.generation.processOne(std.testing.io)) {}
        try terrain.poll();
    }
    return error.LightingDidNotSettle;
}

test "a frame is kept only from blocks no edit changed since they were copied" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "copied";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
    defer store.deinit();
    const space = try store.openSpace("chunks");
    const terrain = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 128 }, .{ .metrics = &registry, .storage = space, .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    const Air = struct {
        fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| request.result = chunks.uniform(0, request.output);
        }
    };
    var air: Air = .{};
    terrain.setSource(chunks.Source.init(&air, Air.read));
    const catalog = try worlds.Worlds.allocate(allocator, .{});
    const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 1, .skylight = true };
    assert(try catalog.create(.{ .name = "test:lit", .dimension = dimension }) == 0);
    const service = try Lighting.init(allocator, .{ .chunk_sections = 48 }, .{ .metrics = &registry, .blocks = try test_blocks.vanilla(allocator), .chunks = terrain, .worlds = catalog });
    const glowstone: u16 = @intCast(game_data.registry.blockStateId("minecraft:glowstone").?);
    // The tile kept once, so its window is generated and written.
    for (0..64) |_| {
        if (try service.prepareTile(0, 0, 0, dimension, .{}) == .kept) break;
        while (try terrain.generation.processOne(io)) {}
        try terrain.poll();
    } else return error.LightingDidNotSettle;
    // The terrain thread's steps, the tick between them: an edit written as the tile's window is
    // copied, then the tick edits a block of it and its checkpoint writes it, so the store is clean
    // again, its revisions those of a block the copy never saw. The tile is solved: the frames of
    // the four columns with the edit in their blocks or those around them are dropped, the other
    // twelve kept.
    try terrain.setBlock(0, .{ .x = 40, .y = 9, .z = 40 }, glowstone);
    try std.testing.expectEqual(null, try service.copyTile(0, 0, 0, dimension, .{}));
    try terrain.setBlock(0, .{ .x = 3, .y = 8, .z = 3 }, glowstone);
    try terrain.checkpoint(space);
    try std.testing.expect(try service.solveTile());
    try std.testing.expectEqual(Lighting.TileStatus.kept, (try service.publishHeld()).?.tile);
    try std.testing.expectEqual(null, try service.publishHeld());
    for (0..tile) |x| for (0..tile) |z| {
        try std.testing.expectEqual(x > 1 or z > 1, try frameKept(terrain, @intCast(x), @intCast(z)));
    };
    try std.testing.expectEqual(@as(u64, 0), service.tiles_wasted);
    // An edit in each corner column reaches the blocks around every column: nothing is kept, and the
    // solve was for nothing.
    try terrain.setBlock(0, .{ .x = 24, .y = 9, .z = 40 }, glowstone);
    try std.testing.expectEqual(null, try service.copyTile(0, 0, 0, dimension, .{}));
    for ([_][2]i32{ .{ 2, 2 }, .{ 51, 3 }, .{ 3, 51 }, .{ 51, 51 } }) |at| try terrain.setBlock(0, .{ .x = at[0], .y = 8, .z = at[1] }, glowstone);
    try terrain.checkpoint(space);
    try std.testing.expect(try service.solveTile());
    try std.testing.expectEqual(Lighting.TileStatus.dirty, (try service.publishHeld()).?.tile);
    try std.testing.expectEqual(@as(u64, 1), service.tiles_wasted);
    // Solved after those edits, it is work. Copied again with no edit since, it is kept unsolved.
    try std.testing.expectEqual(null, try service.copyTile(0, 0, 0, dimension, .{}));
    try std.testing.expect(try service.solveTile());
    try std.testing.expectEqual(Lighting.TileStatus.kept, (try service.publishHeld()).?.tile);
    try std.testing.expectEqual(@as(u64, 1), service.tiles_wasted);
    const solved = service.tiles_solved;
    try std.testing.expectEqual(@as(?Lighting.TileStatus, .kept), try service.copyTile(0, 0, 0, dimension, .{}));
    try std.testing.expectEqual(solved, service.tiles_solved);
    // Its frames kept by another solver while it is held, as when a replay writes blocks a frame
    // was kept for before a crash, its own solve is for nothing.
    try terrain.setBlock(0, .{ .x = 24, .y = 8, .z = 24 }, glowstone);
    try std.testing.expectEqual(null, try service.copyTile(0, 0, 0, dimension, .{}));
    const other = try Lighting.init(allocator, .{ .chunk_sections = 48 }, .{ .metrics = &registry, .blocks = try test_blocks.vanilla(allocator), .chunks = terrain, .worlds = catalog });
    try std.testing.expectEqual(Lighting.TileStatus.kept, try other.prepareTile(0, 0, 0, dimension, .{}));
    try std.testing.expect(try service.solveTile());
    try std.testing.expectEqual(Lighting.TileStatus.kept, (try service.publishHeld()).?.tile);
    try std.testing.expectEqual(@as(u64, 2), service.tiles_wasted);
    try std.testing.expectEqual(@as(u64, 0), other.tiles_wasted);
    const workspace = service.tiles;
    // A frame made from light handed from memory reads the blocks around its column alone.
    try std.testing.expect(try workspace.prepareInputsMode(terrain, 0, 0, 0, dimension, .{}, .around));
    try std.testing.expect((try service.frameInputs(workspace)).clean);
    try terrain.setBlock(0, .{ .x = 50, .y = 8, .z = 50 }, glowstone);
    try terrain.checkpoint(space);
    try std.testing.expect((try service.frameInputs(workspace)).clean);
    try terrain.setBlock(0, .{ .x = 20, .y = 8, .z = 3 }, glowstone);
    try terrain.checkpoint(space);
    try std.testing.expect(!(try service.frameInputs(workspace)).clean);
}

test "a frame made again takes the bytes of sections whose blocks are as they were" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
    defer registry.deinit();
    const Air = struct {
        fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| request.result = chunks.uniform(0, request.output);
        }
    };
    var air: Air = .{};
    const dimension: worlds.Worlds.Dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 2, .skylight = true };
    const catalog = try worlds.Worlds.allocate(allocator, .{});
    assert(try catalog.create(.{ .name = "test:lit", .dimension = dimension }) == 0);
    const stone: u16 = @intCast(game_data.registry.blockStateId("minecraft:stone").?);
    const glowstone: u16 = @intCast(game_data.registry.blockStateId("minecraft:glowstone").?);
    // Blocks in both sections of every column of the tile, so none is uniform.
    const placed = [_][2]u16{ .{ 3, stone }, .{ 9, glowstone }, .{ 20, stone }, .{ 27, glowstone } };
    // One store made a tile's frames, then made them again after an edit. The other made them once,
    // from the blocks as they are after the edit.
    const Side = struct { store: storage.Store, terrain: *chunks.Chunks, service: *Lighting };
    var sides: [2]Side = undefined;
    for (&sides, [_][]const u8{ "again", "once" }) |*made, path| {
        made.store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
        made.terrain = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 128 }, .{ .metrics = &registry, .storage = try made.store.openSpace("chunks"), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
        made.terrain.setSource(chunks.Source.init(&air, Air.read));
        made.service = try Lighting.init(allocator, .{ .chunk_sections = 64 }, .{ .metrics = &registry, .blocks = try test_blocks.vanilla(allocator), .chunks = made.terrain, .worlds = catalog });
        for (0..tile) |x| for (0..tile) |z| for (placed) |block| {
            try made.terrain.setBlock(0, .{ .x = @intCast(x * 16 + 5), .y = block[0], .z = @intCast(z * 16 + 7) }, block[1]);
        };
    }
    defer for (&sides) |*made| made.store.deinit();
    const edit: chunks.Position = .{ .x = 21, .y = 4, .z = 22 };
    const again = &sides[0];
    try prepareKept(again.service, again.terrain, dimension);
    try std.testing.expectEqual(@as(u64, 0), again.service.sections_reused);
    try again.terrain.setBlock(0, edit, glowstone);
    try prepareKept(again.service, again.terrain, dimension);
    // The edit is in the lower section of column (1, 1). The frames of the columns around it are
    // made again, of the sections of which all but the edited one are as they were: a section
    // beside the edit is too, as the hull hides nothing in so much air. The frames of the columns
    // further are kept for their blocks as they are already, and are not made again.
    try std.testing.expectEqual(@as(u64, 2 * 9 - 1), again.service.sections_reused);
    const once = &sides[1];
    try once.terrain.setBlock(0, edit, glowstone);
    try prepareKept(once.service, once.terrain, dimension);
    // Each frame holds the same terrain as one baked from nothing.
    var workspaces: [2]chunks.Light.Workspace = undefined;
    for (&workspaces) |*workspace| workspace.* = try chunks.Light.Workspace.init(allocator);
    for (0..tile) |x| for (0..tile) |z| {
        var views: [2]chunks.Light.View = undefined;
        for (&views, &sides, &workspaces) |*view, made, *workspace| {
            var frames: [1]?[]const u8 = undefined;
            var complete: [1]bool = undefined;
            var clean: [1]bool = undefined;
            var batch: chunks.Light.FrameBatch = .{ .bytes = workspace.raw, .frames = &frames, .complete = &complete, .clean = &clean };
            try made.terrain.lightFrames(&.{.{ .column = .{ .world = 0, .x = @intCast(x), .z = @intCast(z) }, .minimum = 0, .count = 2 }}, &batch);
            view.* = try workspace.decode(frames[0] orelse return error.TestMissingFrame);
        }
        try std.testing.expectEqual(views[0].header.uniform, views[1].header.uniform);
        for (0..2) |section| try std.testing.expectEqualSlices(u8, views[1].terrain[section].?.bytes, views[0].terrain[section].?.bytes);
    };
}

fn prepareKept(service: *Lighting, terrain: *chunks.Chunks, dimension: worlds.Worlds.Dimension) !void {
    for (0..64) |_| {
        if (try service.prepareTile(0, 0, 0, dimension, .{}) == .kept) return;
        while (try terrain.generation.processOne(std.testing.io)) {}
        try terrain.poll();
    }
    return error.LightingDidNotSettle;
}

test "persisted lighting and generated eviction fit the worker stack without runtime allocation" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    const io = deterministic.io();
    const path = "cold-stack";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var failing = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const allocator = failing.allocator();
    var registry = try metrics.Registry.init(allocator, io, .{ .enabled = false });
    defer registry.deinit();
    const resources = try records.Workspaces.init(allocator, io, .{});
    const options: storage.Store.Options = .{ .path = path, .io_mode = .standard, .maximum_wal_pages = 4096 };
    const Source = struct {
        fn read(_: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| {
                request.output[0] = 1;
                for (0..4096) |index| {
                    const state: u16 = if (request.section.y < 4 and index % 17 < 8) game_data.registry.block_stone_default_state else 0;
                    std.mem.writeInt(u16, request.output[1 + index * 2 ..][0..2], state, .little);
                }
                request.result = chunks.encoding.dense_block_bytes;
            }
        }
    };
    var store = try storage.Store.init(allocator, io, options);
    var closed = false;
    defer if (!closed) store.deinit();
    const space = try store.openSpace(chunks.Chunks.id);
    const terrain = try chunks.Chunks.init(allocator, io, .{}, .{ .metrics = &registry, .storage = space, .record_workspaces = resources });
    var source: Source = .{};
    terrain.setSource(chunks.Source.init(&source, Source.read));
    const reader = try terrain.client(.{ .name = "test", .sections = maximum_sections });
    for (0..columns) |column| {
        var sections: [maximum_sections]chunks.Section = undefined;
        var leases: [maximum_sections]chunks.Lease = undefined;
        for (&sections, 0..) |*section, index| section.* = .{ .world = 0, .x = @as(i32, @intCast(column % window_columns)) - 1, .z = @as(i32, @intCast(column / window_columns)) - 1, .y = @as(i32, @intCast(index)) - 4 };
        try reader.acquireMany(&sections, &leases);
        terrain.releaseMany(&leases);
    }
    try terrain.checkpoint(space);
    try store.waitDurable(try store.commit(1));
    store.deinit();
    closed = true;
    var reopened = try storage.Store.init(allocator, io, options);
    defer reopened.deinit();
    const restored = try chunks.Chunks.init(allocator, io, .{}, .{ .metrics = &registry, .storage = try reopened.openSpace(chunks.Chunks.id), .record_workspaces = resources });
    const restored_reader = try restored.client(.{ .name = "test", .sections = maximum_sections });
    restored.setSource(chunks.Source.init(&source, Source.read));
    var dirty_sections: [maximum_sections]chunks.Section = undefined;
    var dirty_leases: [maximum_sections]chunks.Lease = undefined;
    for (&dirty_sections, 0..) |*section, index| section.* = .{ .world = 0, .x = 32, .z = 0, .y = @as(i32, @intCast(index)) - 4 };
    try restored_reader.acquireMany(&dirty_sections, &dirty_leases);
    restored.releaseMany(&dirty_leases);
    const workspace = try Workspace.init(allocator, try restored.client(.{ .name = "lighting", .sections = @min(192, restored.unbudgeted()) }), try game_data.lighting.init(allocator));
    failing.fail_index = failing.alloc_index;
    const Actor = struct {
        workspace: *Workspace,
        terrain: *chunks.Chunks,
        result: anyerror!void = error.NotRun,

        fn run(self: *@This()) void {
            self.terrain.attach();
            defer self.terrain.stop();
            self.result = self.prepare();
        }

        fn prepare(self: *@This()) !void {
            const dimension: worlds.Worlds.Dimension = .{ .name = "test:cold", .minimum_section = -4, .section_count = maximum_sections, .skylight = true };
            for (0..columns * maximum_sections) |_| {
                if (try self.workspace.prepare(self.terrain, 0, 0, 0, dimension, 0)) return;
            }
            return error.MissingPersistedTerrain;
        }
    };
    var actor: Actor = .{ .workspace = workspace, .terrain = restored };
    // Leave 64 KiB of the terrain worker's stack for its caller frames.
    const thread = try std.Thread.spawn(.{ .stack_size = 192 * 1024 }, Actor.run, .{&actor});
    thread.join();
    try actor.result;
    try std.testing.expectEqual(@as(u64, columns * maximum_sections), workspace.work.acquired_sections);
    try std.testing.expectEqual(@as(u8, 15), workspace.engine.get(.sky, ((height - 17) * side + side / 2) * side + side / 2));
    try std.testing.expectEqual(@as(usize, 0), restored.borrowed_count);
    try std.testing.expectEqual(failing.fail_index, failing.alloc_index);
}

/// A lighting service with a light store over storage-backed terrain. The fixture plays
/// the terrain thread: it solves the columns the sink asks for and hands them back. A
/// second workspace solves from scratch to say what the light should be.
fn isAir(state: u16) bool {
    return state == game_data.registry.block_air_default_state or state == game_data.registry.block_cave_air_default_state or state == game_data.registry.block_void_air_default_state;
}

/// Whether a frame is kept for a column of a one-section world as its blocks are now.
fn frameKept(terrain: *chunks.Chunks, x: i32, z: i32) !bool {
    var bytes: [1 << 16]u8 = undefined;
    var frames: [1]?[]const u8 = undefined;
    var complete: [1]bool = undefined;
    var clean: [1]bool = undefined;
    var batch: chunks.Light.FrameBatch = .{ .bytes = &bytes, .frames = &frames, .complete = &complete, .clean = &clean };
    try terrain.lightFrames(&.{.{ .column = .{ .world = 0, .x = x, .z = z }, .minimum = 0, .count = 1 }}, &batch);
    return complete[0] and frames[0] != null;
}
