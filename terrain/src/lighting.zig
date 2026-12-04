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
const storage = @import("storage");
const metrics = @import("metrics");
const records = @import("records");
const zstandard = @import("zstandard");
const Generation = @import("generation.zig").Generation;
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
const Biomes = section_views.Biomes;

/// Each owner has a separate workspace. Chunk leases protect the input snapshot.
pub const Workspace = struct {
    pub const Region = struct { world: u32, x: i32, z: i32, minimum: i32, count: usize, skylight: bool };

    pub const Work = struct {
        acquired_sections: u64 = 0,
        acquisition_batches: u64 = 0,
        decoded_sections: u64 = 0,
        retained_columns: u64 = 0,
        retained_sections: u64 = 0,
        relights: u64 = 0,
        updates: u64 = 0,
        scrolls: u64 = 0,
        loaded_rows: u64 = 0,
        retained_rows: u64 = 0,
        propagated_rows: u64 = 0,
        candidate_rows: u64 = 0,
        source_rows: u64 = 0,
        darkened_rows: u64 = 0,
    };

    const Timings = struct {
        acquire: metrics.Timer = .{},
        snapshot: metrics.Timer = .{},
        materials: metrics.Timer = .{},
        propagate: metrics.Timer = .{},
        scroll: metrics.Timer = .{},
    };

    /// What a window held before it moved, kept off the stack.
    const Moved = struct {
        copied: [columns * maximum_sections]bool,
        versions: [columns * maximum_sections]u64,
        stamps: [columns * maximum_sections]Stamp,
        uniforms: [columns * maximum_sections]?u16,
        biome_values: [columns * maximum_sections][64]u16,
        biome_present: [columns * maximum_sections]bool,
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
        edits: [lighting.batch_max]lighting.Edit = undefined,
    };
    /// Reads block sections for the solver. Its budget bounds a batch.
    client: chunks.Chunks.Client,
    preparation: Preparation,
    moved: *Moved,
    work: Work = .{},
    timings: Timings = .{},
    solved: ?Region = null,
    solved_stamps: [columns * maximum_sections]Stamp = undefined,
    engine: lighting.Engine,
    states: []u16,
    origin: [2]usize = .{ 0, 0 },
    region: ?Region = null,
    pending: ?Region = null,
    watch: *chunks.Watch,
    versions: [columns * maximum_sections]u64 = @splat(0),
    copied: [columns * maximum_sections]bool = @splat(false),
    /// The column of the tile the section views, hull faces, frame and light masks are of.
    target: usize = window_columns + 1,
    coverage: u32 = 0,
    input_ready: bool = false,
    stamps: [columns * maximum_sections]Stamp = @splat(.{}),
    dirty: [columns * maximum_sections]bool = @splat(false),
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
            .states = try allocator.alloc(u16, side * maximum_sections * 16 * side),
            .moved = try allocator.create(Moved),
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
        if (!try self.prepareInputsMode(terrain, world, x, z, dimension, .{ .player = player })) return false;
        try self.solve(std.math.maxInt(u32));
        return true;
    }

    /// Drops copied inputs and solved light, as after a block definition change.
    pub fn forget(self: *Workspace, registry: lighting.Registry) void {
        // Content validates rules before it publishes them, and the number of states is fixed.
        self.engine.changeRegistry(registry) catch unreachable;
        self.region = null;
        self.pending = null;
        self.solved = null;
        self.input_ready = false;
        self.coverage = 0;
        @memset(&self.copied, false);
    }

    /// Snapshots are borrowed until the next prepare. Lighting is not computed here.
    pub fn prepareInputs(self: *Workspace, terrain: *chunks.Chunks, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, player: usize) !bool {
        return self.prepareInputsMode(terrain, world, x, z, dimension, .{ .player = player });
    }

    fn prepareInputsMode(self: *Workspace, terrain: *chunks.Chunks, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, priority: chunks.GenerationPriority) !bool {
        assert(terrain == self.client.chunks);
        const count = dimension.sectionCount();
        if (count == 0 or count > maximum_sections) return error.UnsupportedLightingHeight;
        const region: Region = .{ .world = world, .x = tileOrigin(x), .z = tileOrigin(z), .minimum = dimension.minimumSection(), .count = count, .skylight = dimension.skylight };
        assert(self.watch.owner == terrain);
        const same = if (self.region) |previous| std.meta.eql(previous, region) else false;
        if (same and self.current(terrain, world, x, z, dimension)) {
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
            const previous = &self.preparation.previous;
            self.watch.configure(watched, previous);
            self.move(region, previous);
            self.region = null;
        }
        const reuse = self.region != null;
        self.input_ready = false;
        self.pending = region;
        const positions = &self.preparation.positions;
        const indices = &self.preparation.indices;
        var needed: usize = 0;
        for (0..columns) |column| {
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
            const at = column * maximum_sections + section;
            if (self.versions[at] != self.watch.revision(column * count + section)) self.copied[at] = false;
            complete = complete and self.copied[at];
        };
        if (!complete) return false;
        self.input_ready = true;
        self.select(x, z);
        return true;
    }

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
            section.* = .{ .stamp = self.stamps[at], .biomes = if (self.biome_present[at]) .{ .values = &self.biome_values[at] } else null, .view = if (self.uniforms[at]) |state| .{ .uniform = state } else .{ .rows = self.states[self.snapshotIndex(self.target, y, 0)..] } };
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
        assert(self.input_ready);
        const region = (self.pending orelse self.region.?);
        const all = (@as(u32, 1) << @intCast(region.count)) - 1;
        const requested = selection & all;
        if (self.pending == null and self.coverage & requested == requested) return;
        const delta = self.scrollOffset(region);
        var first: usize = if (requested == 0) region.count + 1 else @ctz(requested);
        if (self.solved != null and self.region != null) {
            assert(std.meta.eql(self.region.?, region));
            assert(self.engine.minimum % (side * side) == 0);
            first = @min(first, self.engine.minimum / (side * side));
        }
        const minimum_y = first * 16;
        const reuse = self.region != null and self.engine.minimum == minimum_y * (side * side / 16);
        const input: lighting.Blocks.Ring = .{ .states = self.states, .origin = self.origin, .minimum_y = minimum_y, .sections = .{ .uniforms = &self.uniforms, .first = 1, .count = region.count, .stride = maximum_sections } };
        if (!reuse and delta != null and self.engine.minimum == minimum_y * (side * side / 16)) {
            const timing = self.timings.scroll.start();
            defer timing.end();
            try self.engine.scroll(delta.?, input);
            self.work.scrolls += 1;
            self.accountWork();
        } else if (!reuse) {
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
        } else {
            const edits = &self.preparation.edits;
            var used: usize = 0;
            for (0..columns) |column| for (0..region.count) |section| {
                if (!self.dirty[column * maximum_sections + section]) continue;
                if ((section + 2) * 16 <= minimum_y) continue;
                for (0..4096) |local| {
                    const index = stateIndex(column, section, local);
                    const state = self.uniforms[column * maximum_sections + section] orelse self.states[self.snapshotIndex(column, section, local)];
                    if (self.engine.blockState(index) == state) continue;
                    edits[used] = .{ .index = index, .state = state };
                    used += 1;
                    if (used == edits.len) {
                        try self.engine.update(edits);
                        self.accountWork();
                        self.work.updates += 1;
                        used = 0;
                    }
                }
            };
            if (used != 0) {
                try self.engine.update(edits[0..used]);
                self.accountWork();
                self.work.updates += 1;
            }
        }
        @memset(&self.dirty, false);
        self.region = region;
        self.solved = region;
        self.solved_stamps = self.stamps;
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
                self.dirty[at] = true;
            }
            self.copied[at] = true;
        }
    }

    fn move(self: *Workspace, target: Region, revisions: *const [columns * maximum_sections]u64) void {
        const timing = self.timings.snapshot.start();
        defer timing.end();
        const previous = self.pending orelse self.region;
        const moved = self.moved;
        @memcpy(&moved.copied, &self.copied);
        @memcpy(&moved.versions, &self.versions);
        @memcpy(&moved.stamps, &self.stamps);
        @memcpy(&moved.uniforms, &self.uniforms);
        @memcpy(&moved.biome_values, &self.biome_values);
        @memcpy(&moved.biome_present, &self.biome_present);
        const copied = &moved.copied;
        const versions = &moved.versions;
        const stamps = &moved.stamps;
        const uniforms = &moved.uniforms;
        const biome_values = &moved.biome_values;
        const biome_present = &moved.biome_present;
        @memset(&self.copied, false);
        @memset(&self.versions, 0);
        @memset(&self.stamps, .{});
        @memset(&self.dirty, false);
        @memset(&self.uniforms, null);
        @memset(&self.biome_present, false);
        const old = previous orelse {
            self.origin = .{ 0, 0 };
            return;
        };
        const dx = @as(i64, target.x) - old.x;
        const dz = @as(i64, target.z) - old.z;
        if (old.world != target.world or old.minimum != target.minimum or old.count != target.count or old.skylight != target.skylight or @abs(dx) >= window_columns or @abs(dz) >= window_columns) {
            self.origin = .{ 0, 0 };
            return;
        }
        self.origin = .{
            @intCast(@mod(@as(i64, @intCast(self.origin[0])) + dx, window_columns)),
            @intCast(@mod(@as(i64, @intCast(self.origin[1])) + dz * 16, side)),
        };
        for (0..columns) |column| {
            const x = @as(i64, @intCast(column % window_columns)) + dx;
            const z = @as(i64, @intCast(column / window_columns)) + dz;
            if (x < 0 or x >= window_columns or z < 0 or z >= window_columns) continue;
            const from: usize = @intCast(z * window_columns + x);
            var all = true;
            for (0..target.count) |section| {
                const source = from * maximum_sections + section;
                const destination = column * maximum_sections + section;
                if (!copied[source] or versions[source] != revisions[from * old.count + section]) {
                    all = false;
                    continue;
                }
                self.copied[destination] = true;
                self.stamps[destination] = stamps[source];
                self.uniforms[destination] = uniforms[source];
                self.biome_present[destination] = biome_present[source];
                if (biome_present[source]) self.biome_values[destination] = biome_values[source];
                self.work.retained_sections += 1;
            }
            self.work.retained_columns += @intFromBool(all);
        }
    }

    fn scrollOffset(self: *const Workspace, target: Region) ?[2]i32 {
        const old = self.solved orelse return null;
        const dx = @as(i64, target.x) - old.x;
        const dz = @as(i64, target.z) - old.z;
        if (old.world != target.world or old.minimum != target.minimum or old.count != target.count or old.skylight != target.skylight or @abs(dx) >= window_columns or @abs(dz) >= window_columns or (dx == 0 and dz == 0)) return null;
        for (0..columns) |column| {
            const x = @as(i64, @intCast(column % window_columns)) + dx;
            const z = @as(i64, @intCast(column / window_columns)) + dz;
            if (x < 0 or x >= window_columns or z < 0 or z >= window_columns) continue;
            const from: usize = @intCast(z * window_columns + x);
            for (0..target.count) |section| {
                if (!std.meta.eql(self.solved_stamps[from * maximum_sections + section], self.stamps[column * maximum_sections + section])) return null;
            }
        }
        return .{ @intCast(dx * 16), @intCast(dz * 16) };
    }

    fn accountWork(self: *Workspace) void {
        self.work.loaded_rows += self.engine.work.loaded_rows;
        self.work.retained_rows += self.engine.work.retained_rows;
        self.work.propagated_rows += self.engine.work.propagated_rows;
        self.work.candidate_rows += self.engine.work.candidate_rows;
        self.work.source_rows += self.engine.work.source_rows;
        self.work.darkened_rows += self.engine.work.darkened_rows;
    }

    fn copy(self: *Workspace, column: usize, section: usize, view: chunks.View) ?u16 {
        if (view == .uniform) return view.uniform;
        const first: @Vector(16, u16) = @splat(view.get(0));
        var uniform = true;
        const base = self.snapshotIndex(column, section, 0);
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

    fn snapshotIndex(self: *const Workspace, column: usize, section: usize, local: usize) usize {
        const x = (column % window_columns + self.origin[0]) % window_columns * 16 + local % 16;
        const z = (column / window_columns * 16 + self.origin[1]) % side + local / 16 % 16;
        const y = section * 16 + local / 256;
        return (y * side + z) * side + x;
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
                return snapshot.workspace.states[snapshot.workspace.snapshotIndex(snapshot.column, snapshot.section, local)];
            }
        };
        return section_hull.readPlane(Snapshot{ .workspace = self, .column = column, .section = @intCast(section) }, table, axis, at);
    }

    pub fn columnSections(self: *const Workspace, column: usize, output: []Section) void {
        assert(self.input_ready and column < columns);
        assert(output.len == (self.pending orelse self.region.?).count);
        for (output, 0..) |*section, y| {
            const at = column * maximum_sections + y;
            section.* = .{
                .stamp = self.stamps[at],
                .biomes = if (self.biome_present[at]) .{ .values = &self.biome_values[at] } else null,
                .view = if (self.uniforms[at]) |state| .{ .uniform = state } else .{ .rows = self.states[self.snapshotIndex(column, y, 0)..] },
            };
        }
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
        /// The edits to this column were patched. These light sections changed around it,
        /// by layer and by column of the nine, the edited one being 4. Their light can be
        /// read with `storedLight` until the callback returns.
        patched: *const fn (*anyopaque, u32, i32, i32, [2][9]u32) void,
        /// The stored light of the nine columns around this one is gone, and whoever was
        /// sent them needs their light from a solve. A stamp names the solve that may
        /// bring its column back with `offer`. Zero is a column outside the world.
        unlit: *const fn (*anyopaque, u32, i32, i32, [9]u64) void,
        /// Gameplay asked for the light of this column and no stage has it. The stamp
        /// names the solve that may bring it in with `offer`.
        wanted: *const fn (*anyopaque, u32, i32, i32, u64) void,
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
    background: *Workspace,
    /// The window tiles are prepared in, kept apart from the one deliveries and edits light, so a
    /// tile half loaded is not loaded again. It reads through the same client: both run on the
    /// terrain thread one after the other, and neither holds a lease between its batches.
    tiles: *Workspace,
    /// The tick's: light in memory, for edits and gameplay.
    memory: ?*MemoryLight = null,
    config: Configuration,
    rules: [32]u8,
    stored_workspace: chunks.Light.Workspace,
    /// Frames of a tile, kept as they are baked.
    tile_workspace: chunks.Light.Workspace,
    tile_prefixes: [tile * tile][chunks.Light.prefix_bytes + 32 + chunks.Light.maximum_metadata]u8 = undefined,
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
    /// The frame prepared was baked now from a neighbourhood with nothing waiting to be written, so
    /// the revisions it records say what it was made from and it may be kept.
    delivery_storable: bool = false,
    delivery_sections: [maximum_sections]Section = undefined,
    /// Hidden blocks are replaced before terrain reaches clients.
    hull: *Hull,
    stored_hits: metrics.Counter,
    stored_decodes: metrics.Counter,
    stored_misses: metrics.Counter,
    /// Frames baked for a delivery, and those of them that could not be kept.
    baked_frames: metrics.Counter,
    unbaked_dirty: metrics.Counter,
    /// Frames kept from the light of columns that left memory.
    saved_frames: metrics.Counter,
    /// Frames kept for the columns of prepared tiles.
    kept_frames: metrics.Counter,
    bake_timers: struct { solve: metrics.Timer, frame: metrics.Timer },

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Lighting {
        const registry = deps.blocks.light;
        const self = try allocator.create(Lighting);
        const hull = try allocator.create(Hull);
        const client = try deps.chunks.client(.{ .name = "lighting", .sections = config.chunk_sections });
        hull.* = .{ .table = try section_hull.initTable(allocator) };
        self.* = .{
            .deps = deps,
            .hull = hull,
            .background = undefined,
            .tiles = undefined,
            .config = config,
            .rules = rulesHash(registry),
            .stored_workspace = try chunks.Light.Workspace.init(allocator),
            .tile_workspace = try chunks.Light.Workspace.init(allocator),
            .terrain_baker = try chunks.Prepared.Baker.init(allocator),
            .terrain_properties = try chunk_encoding.materialProperties(allocator, deps.blocks),
            .stored_watch = try chunks.Watch.initInvalidation(allocator, deps.chunks),
            .fallback_watch = undefined,
            .prepared = undefined,
            .stored_hits = try deps.metrics.counter(.{ .name = "lighting.stored.hits", .description = "Chunk deliveries using persisted lighting" }),
            .stored_decodes = try deps.metrics.counter(.{ .name = "lighting.stored.decodes", .description = "Persisted lighting frames decoded" }),
            .stored_misses = try deps.metrics.counter(.{ .name = "lighting.stored.misses", .description = "Chunk deliveries requiring lighting reconstruction" }),
            .baked_frames = try deps.metrics.counter(.{ .name = "lighting.delivery.baked", .description = "Frames baked for a delivery" }),
            .unbaked_dirty = try deps.metrics.counter(.{ .name = "lighting.delivery.unbaked_dirty", .description = "Frames baked for a delivery and not kept, their neighbourhood still being written" }),
            .saved_frames = try deps.metrics.counter(.{ .name = "lighting.memory.saved_frames", .description = "Frames kept from the light of columns that left memory" }),
            .kept_frames = try deps.metrics.counter(.{ .name = "lighting.tile.kept", .description = "Frames kept for the columns of prepared tiles" }),
            .bake_timers = .{
                .solve = try deps.metrics.timer(.{ .name = "lighting.bake.solve.cpu", .description = "Acquire and light a cold column neighbourhood", .clock = .thread_cpu, .detailed = true }),
                .frame = try deps.metrics.timer(.{ .name = "lighting.bake.frame.cpu", .description = "Encode a solved column into a stored frame", .clock = .thread_cpu, .detailed = true }),
            },
        };
        self.background = try Workspace.init(allocator, client, registry);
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
            .scroll = try deps.metrics.timer(.{ .name = "lighting.scroll.cpu", .description = "Retain settled light and propagate incoming boundaries", .clock = .thread_cpu, .detailed = true }),
        };
        self.background.timings = timings;
        self.tiles.timings = timings;
        if (deps.world_blocks) |blocks| self.memory = try MemoryLight.init(allocator, self, blocks, config.patch_cells, config.patch_steps);
        try deps.blocks.listen(Lighting, self, definitionsChanged);
        return self;
    }

    fn definitionsChanged(self: *Lighting) void {
        self.rules = rulesHash(self.deps.blocks.light);
        self.stored_region = null;
        self.stored_view = null;
        for (&self.prepared) |*entry| entry.region = null;
        self.background.forget(self.deps.blocks.light);
        self.tiles.forget(self.deps.blocks.light);
        if (self.memory) |memory| memory.changeRules();
    }

    /// Routes what happens to stored light to whoever sends light to clients.
    pub fn setSink(self: *Lighting, sink: Sink) void {
        const memory = self.memory orelse return;
        assert(memory.sink == null);
        memory.sink = sink;
    }

    fn rulesHash(registry: lighting.Registry) [32]u8 {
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
        if (!self.delivery_prepared) return self.background.current(self.deps.chunks, world, x, z, dimension);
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
        var batch: chunks.Light.FrameBatch = .{ .bytes = &.{}, .frames = frames[0..deliveries.len], .complete = complete[0..deliveries.len], .clean = clean[0..deliveries.len] };
        try self.deps.chunks.deliveryFrames(requests[0..deliveries.len], &batch, cache);
        for (self.prepared[0..deliveries.len], frames[0..deliveries.len], complete[0..deliveries.len], clean[0..deliveries.len]) |*entry, frame, finished, unchanged| {
            entry.complete = finished;
            entry.clean = unchanged;
            if (!finished or !unchanged or !entry.watch.unchanged()) continue;
            const data = frame orelse continue;
            self.stored_decodes.add(1);
            const view = self.stored_workspace.decode(data) catch continue;
            if (self.validStored(&view, unchanged, entry.watch, entry.region.?)) entry.view = view;
        }
    }

    /// Whether the batch read found a usable stored frame for this column, so delivering it
    /// needs no neighbourhood solve.
    pub fn deliveryStored(self: *const Lighting, world: u32, x: i32, z: i32) bool {
        for (&self.prepared) |*entry| {
            const region = entry.region orelse continue;
            if (region.world != world or region.x != x or region.z != z) continue;
            return entry.complete and entry.view != null;
        }
        return false;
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

    fn validStored(self: *const Lighting, view: *const chunks.Light.View, clean: bool, watch: *const chunks.Watch, region: Workspace.Region) bool {
        if (self.classification) |index| {
            const metadata = view.metadata orelse return false;
            if (!std.mem.eql(u8, &metadata.identity, &index.identity)) return false;
        }
        return clean and watch.unchanged() and view.header.minimum == region.minimum and view.header.count == region.count and
            view.header.skylight == region.skylight and view.header.coverage == (@as(u32, 1) << @intCast(region.count)) - 1 and
            bakedSelection(view, std.math.maxInt(u32)) and
            std.mem.eql(u8, &view.header.rules, &self.rules);
    }

    pub const DeliveryStatus = enum { ready, pending, deferred };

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
        assert(@mod(x, tile) == 0 and @mod(z, tile) == 0);
        var requests: [tile * tile]chunks.Light.PrefixRequest = undefined;
        var snapshots: [tile * tile]chunks.Light.PrefixSnapshot = undefined;
        for (&requests, &self.tile_prefixes, 0..) |*request, *buffer, index| request.* = .{
            .column = .{ .world = world, .x = x + @as(i32, @intCast(index % tile)), .z = z + @as(i32, @intCast(index / tile)) },
            .minimum = dimension.minimumSection(),
            .count = dimension.sectionCount(),
            .destination = buffer,
        };
        try self.deps.chunks.lightPrefixes(&requests, &snapshots);
        for (snapshots, &self.tile_prefixes) |snapshot, *buffer| {
            if (!snapshot.clean) return false;
            const length = snapshot.length orelse return false;
            const prefix = try chunks.Light.Prefix.read(buffer[0..length]);
            if (prefix.minimum != dimension.minimumSection() or prefix.count != dimension.sectionCount() or !std.mem.eql(u8, &prefix.rules, &self.rules)) return false;
        }
        return true;
    }

    /// Solves a storage tile once and keeps the frame of each of its columns, which deliveries and
    /// memory light then read. The tile is given by its first column. Terrain thread.
    pub fn prepareTile(self: *Lighting, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, priority: chunks.GenerationPriority) !TileStatus {
        const terrain = self.deps.chunks;
        assert(terrain.ownsCurrentThread() and @mod(x, tile) == 0 and @mod(z, tile) == 0);
        const count = dimension.sectionCount();
        if (count == 0 or count > maximum_sections) return error.UnsupportedLightingHeight;
        if (try terrain.generatingIn(world, .{ x - 1, z - 1 }, .{ x + tile, z + tile })) return .generating;
        const workspace = self.tiles;
        // A frame is kept only from written blocks, so what was generated or edited in the window and
        // not written yet is written before the window is read. What is generated while it is read
        // is written at the next try.
        try terrain.writeBox(world, .{ x - 1, z - 1 }, .{ x + tile, z + tile });
        if (!try workspace.prepareInputsMode(terrain, world, x, z, dimension, priority)) return .pending;
        try workspace.solve(std.math.maxInt(u32));
        for (0..tile * tile) |index| {
            const column: chunks.Light.Column = .{ .world = world, .x = x + @as(i32, @intCast(index % tile)), .z = z + @as(i32, @intCast(index / tile)) };
            workspace.select(column.x, column.z);
            const inputs = try self.frameInputs(workspace);
            if (!inputs.clean) return .dirty;
            assert(try self.encodeFrame(workspace, &self.tile_workspace, self.terrain_baker, &inputs, null));
            const frame = try self.tile_workspace.finish();
            if (!try terrain.putLight(column, try chunks.Light.Prefix.revisions(frame), frame)) return .dirty;
            self.kept_frames.add(1);
        }
        return .kept;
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

    /// The column's frame, which every delivery is made from: the one the batch read, or else baked
    /// now from its neighbourhood, solved. Pending while its inputs load or generate.
    pub fn prepareDelivery(self: *Lighting, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, priority: chunks.GenerationPriority) !DeliveryStatus {
        const count = dimension.sectionCount();
        if (count == 0 or count > maximum_sections) return error.UnsupportedLightingHeight;
        if (self.delivery_active and self.currentDelivery(world, x, z, dimension)) return .ready;
        self.releaseCurrent();
        assert(self.delivery_generation < std.math.maxInt(u64));
        self.delivery_generation += 1;
        self.delivery_prepared = false;
        self.delivery_storable = false;
        const region: Workspace.Region = .{ .world = world, .x = x, .z = z, .minimum = dimension.minimumSection(), .count = count, .skylight = dimension.skylight };
        var valid = self.stored_region != null and std.meta.eql(self.stored_region.?, region) and self.stored_watch.unchanged();
        if (!valid) {
            self.stored_region = null;
            self.stored_view = null;
            var prepared: ?*Prepared = null;
            for (&self.prepared) |*entry| {
                if (entry.region == null or !std.meta.eql(entry.region.?, region) or !entry.watch.unchanged()) continue;
                if (!entry.complete) return .deferred;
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
            return self.bakeDelivery(region, dimension, priority);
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

    /// Solves the column's neighbourhood and bakes its frame. Edits that come while it is made are
    /// told after it, as for a stored frame, so it is sent even then: only kept it is not.
    fn bakeDelivery(self: *Lighting, region: Workspace.Region, dimension: worlds.Worlds.Dimension, priority: chunks.GenerationPriority) !DeliveryStatus {
        self.stored_watch = self.fallback_watch;
        try watchDelivery(self.fallback_watch, region);
        {
            const cpu = self.bake_timers.solve.start();
            defer cpu.end();
            if (!try self.background.prepareInputsMode(self.deps.chunks, region.world, region.x, region.z, dimension, priority)) return .pending;
            try self.background.solve(std.math.maxInt(u32));
        }
        const cpu = self.bake_timers.frame.start();
        defer cpu.end();
        const inputs = try self.frameInputs(self.background);
        assert(try self.encodeFrame(self.background, &self.stored_workspace, self.terrain_baker, &inputs, null));
        self.fallback_view = try self.stored_workspace.decode(try self.stored_workspace.finish());
        self.stored_view = &self.fallback_view;
        self.stored_region = region;
        self.delivery_prepared = true;
        self.delivery_active = true;
        self.delivery_metadata_ready = false;
        self.delivery_storable = inputs.clean and self.background.current(self.deps.chunks, region.world, region.x, region.z, dimension) and self.fallback_watch.unchanged();
        self.baked_frames.add(1);
        if (!self.delivery_storable) self.unbaked_dirty.add(1);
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
        const view = self.stored_view.?;
        return .{ .source = .{ .stored = view }, .count = @as(usize, view.header.count) + 2, .masks = .{ @intCast(view.masks[0]), @intCast(view.masks[1]) }, .coverage = view.header.coverage };
    }

    pub fn bake(self: *Lighting, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension) !bool {
        if (!try self.background.prepare(self.deps.chunks, world, x, z, dimension, 0)) return false;
        return self.persistBackground();
    }

    pub const Save = enum { later, saved, dropped };

    /// Terrain thread. Keeps the frame of a column that left memory, its blocks with the light memory had
    /// for them, so it comes back without a solve. Only once nothing of its neighbourhood waits to be
    /// written are the blocks kept those the light was for, and the revisions it records say so: later
    /// until then. `watch` is on its neighbourhood from when it left: an edit there since, and its light is
    /// not of what is kept, so it is dropped.
    pub fn saveLight(self: *Lighting, world: u32, x: i32, z: i32, light: *const lighting.world_light.Sections, watch: *const chunks.Watch) !Save {
        if (!watch.unchanged()) return .dropped;
        if (self.delivery_active) return .later;
        const terrain = self.deps.chunks;
        const dimension = (self.deps.worlds.get(world) orelse return .dropped).dimension;
        const column: chunks.Light.Column = .{ .world = world, .x = x, .z = z };
        const written = terrain.writeMark();
        if (!terrain.lightClean(column, dimension.minimumSection(), dimension.sectionCount())) return .later;
        if (!try self.background.prepareInputsMode(terrain, world, x, z, dimension, .{})) return .later;
        const inputs = try self.frameInputs(self.background);
        if (!inputs.clean) return .later;
        // The frame is made where a delivery's baked one was.
        self.stored_region = null;
        self.stored_view = null;
        assert(try self.encodeFrame(self.background, &self.stored_workspace, self.terrain_baker, &inputs, light));
        const frame = try self.stored_workspace.finish();
        // A write that began meanwhile may hold blocks the light was not for, and an edit since it left
        // was made to blocks it was not for. One after this is in no revision the frame records.
        if (terrain.writeMark() != written) return .later;
        if (!watch.unchanged()) return .dropped;
        _ = try terrain.putLight(column, try chunks.Light.Prefix.revisions(frame), frame);
        self.saved_frames.add(1);
        return .saved;
    }

    pub fn persistBackground(self: *Lighting) !bool {
        if (!try self.prepareBackgroundFrame()) return false;
        const region = self.background.region.?;
        const at = self.background.targetColumn();
        const frame = try self.stored_workspace.finish();
        return self.deps.chunks.putLight(.{ .world = region.world, .x = at.x, .z = at.z }, try chunks.Light.Prefix.revisions(frame), frame);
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
        assert(self.deps.chunks.ownsCurrentThread() and workspace.input_ready);
        const region = workspace.pending orelse workspace.region.?;
        const at = workspace.targetColumn();
        const column: chunks.Light.Column = .{ .world = region.world, .x = at.x, .z = at.z };
        var snapshots: [1]chunks.Light.Dependencies = undefined;
        try self.deps.chunks.lightDependencies(&.{.{ .column = column, .minimum = region.minimum, .count = region.count }}, &snapshots);
        var inputs: FrameInputs = .{ .clean = snapshots[0].clean, .revisions = snapshots[0].revisions };
        if (self.classification) |index| {
            var summaries: [1]chunks.classification.ColumnSummary = undefined;
            try self.deps.chunks.summarize(&.{.{ .world = region.world, .x = at.x, .z = at.z, .minimum = region.minimum, .count = @intCast(region.count) }}, &summaries, index.properties, index.selected);
            const codec = index.codec.?.column.?;
            inputs.metadata_length = try codec.encode(&summaries[0], inputs.metadata[0..codec.maximum]);
            assert(inputs.metadata_length > 0 and inputs.metadata_length <= codec.maximum);
        }
        return inputs;
    }

    /// Encodes a solved workspace into a frame.
    /// Encodes a workspace into a frame, with the light it solved, or with `light` for its centre.
    fn encodeFrame(self: *const Lighting, workspace: *Workspace, frame: *chunks.Light.Workspace, baker: *chunks.Prepared.Baker, inputs: *const FrameInputs, light: ?*const lighting.world_light.Sections) !bool {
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
                    switch (try baker.encode(self.terrain_properties, destination)) {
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
        for ([_]lighting.Layer{ .block, .sky }, 0..) |layer, index| for (0..region.count + 2) |section| {
            if (light) |held| switch (held.light[index][section]) {
                .uniform => |level| @memset(frame.section(), @as(u8, level) * 17),
                .dense => |levels| @memcpy(frame.section(), levels),
            } else workspace.engine.packSection(layer, workspace.targetSection(section), frame.section());
            try frame.commitSection();
        };
        _ = try frame.finish();
        return true;
    }

    fn prepareBackgroundFrame(self: *Lighting) !bool {
        assert(self.deps.chunks.ownsCurrentThread());
        const region = self.background.region.?;
        if (self.background.coverage != (@as(u32, 1) << @intCast(region.count)) - 1) return false;
        const definition = self.deps.worlds.get(region.world).?.dimension;
        const at = self.background.targetColumn();
        if (!self.background.current(self.deps.chunks, region.world, at.x, at.z, definition)) return false;
        const inputs = try self.frameInputs(self.background);
        if (!inputs.clean) return false;
        self.stored_region = null;
        self.stored_view = null;
        return self.encodeFrame(self.background, &self.stored_workspace, self.terrain_baker, &inputs, null);
    }

    pub fn prepare(self: *Lighting, world: u32, x: i32, z: i32, dimension: worlds.Worlds.Dimension, player: usize) !bool {
        if (dimension.sectionCount() == 0 or dimension.sectionCount() > maximum_sections) return error.UnsupportedLightingHeight;
        const all = (@as(u32, 1) << @intCast(dimension.sectionCount())) - 1;
        const solved = self.background.coverage == all and self.background.current(self.deps.chunks, world, x, z, dimension);
        if (!solved and !try self.background.prepare(self.deps.chunks, world, x, z, dimension, player)) return false;
        if (solved) self.background.select(x, z);
        return true;
    }

    /// Bits select sections from the dimension minimum. Their lighting dependencies remain included.
    pub fn lightPrepared(self: *Lighting, selection: u32) !void {
        try self.background.solve(selection);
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

    /// Simulation thread, when a tick ends: light comes in and goes with its columns, and the
    /// tick's edits are patched. Nothing here does IO.
    pub fn finishTick(self: *Lighting) void {
        if (self.memory) |memory| memory.finishTick();
    }

    /// Whether light in memory waits for nothing. Any thread.
    pub fn memoryIdle(self: *Lighting) bool {
        return if (self.memory) |memory| memory.isIdle() else true;
    }

    /// Terrain thread. Reads the light the tick asked for. Answers whether it did any.
    pub fn pollMemory(self: *Lighting) !bool {
        return if (self.memory) |memory| try memory.poll() else false;
    }

    /// Terrain thread. Hands over the light of the column the background workspace has just solved
    /// in full, in answer to the request a stamp names.
    pub fn offer(self: *Lighting, stamp: u64) bool {
        assert(stamp != 0 and self.deps.chunks.ownsCurrentThread());
        const memory = self.memory orelse return false;
        return memory.offer(stamp, self.background);
    }
};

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

    pub fn encodedSize(self: Data) usize {
        assert(self.count > 2 and self.count <= maximum_sections + 2);
        const selected_sections = self.selected();
        const nonzero_sections = self.nonzero();
        const layers: usize = @as(usize, @popCount(selected_sections[0] & nonzero_sections[0])) + @popCount(selected_sections[1] & nonzero_sections[1]);
        return 4 * 9 + 2 + layers * (2 + 2048);
    }

    /// The most `encodedSize` gives for a column of `sections` sections, with every layer of both
    /// kinds of light sent.
    pub fn maximumEncodedSize(sections: usize) usize {
        assert(sections > 0 and sections <= maximum_sections);
        return 4 * 9 + 2 + 2 * (sections + 2) * (2 + 2048);
    }

    pub fn write(self: Data, writer: *std.Io.Writer) !void {
        return self.writeData(writer, null, null);
    }

    pub fn writeFragments(self: Data, fragments: *deflate.fragments.Stream, uniforms: *Uniforms) !void {
        return self.writeData(&fragments.writer, fragments, uniforms);
    }

    fn writeData(self: Data, writer: *std.Io.Writer, fragments: ?*deflate.fragments.Stream, uniforms: ?*Uniforms) !void {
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
        for ([_]u32{ filtered[1], filtered[0] }) |bits| {
            try varint(writer, 1);
            try writer.writeInt(u64, bits, .big);
        }
        for ([_]u32{ selected_sections[1] & ~filtered[1], selected_sections[0] & ~filtered[0] }) |bits| {
            try varint(writer, 1);
            try writer.writeInt(u64, bits, .big);
        }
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
        return .{
            .owner = self,
            .version = switch (data.source) {
                .stored => |view| view.header.revision(),
                .computed, .patched => null,
            },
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

pub fn writeUpdate(packet: wire_1_21_5.play.toClient.packet_update_light.Writer, x: i32, z: i32, data: Data) ![]u8 {
    const cursor = packet._cursor;
    var writer: std.Io.Writer = .fixed(cursor.buffer);
    writer.end = cursor.buffer.len - cursor.rest.len;
    try varint(&writer, x);
    try varint(&writer, z);
    try data.write(&writer);
    return cursor.buffer[0..writer.end];
}

fn varint(writer: *std.Io.Writer, value: i32) !void {
    var remaining: u32 = @bitCast(value);
    while (remaining >= 128) : (remaining >>= 7) try writer.writeByte(@as(u8, @truncate(remaining & 127)) | 128);
    try writer.writeByte(@intCast(remaining));
}

test "uniform light runs preserve complete sparse packets without runtime allocation" {
    var bounded = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const uniforms = try Data.Uniforms.init(bounded.allocator());
    defer uniforms.deinit();
    var decoder = try deflate.Decoder.init(bounded.allocator());
    defer decoder.deinit();
    const expected = try bounded.allocator().alloc(u8, Data.capacity);
    defer bounded.allocator().free(expected);
    const encoded = try bounded.allocator().alloc(u8, Data.capacity + 2048);
    defer bounded.allocator().free(encoded);
    const actual = try bounded.allocator().alloc(u8, Data.capacity);
    defer bounded.allocator().free(actual);
    bounded.fail_index = bounded.alloc_index;
    bounded.resize_fail_index = bounded.resize_index;
    var view: chunks.Light.View = .{ .header = .{ .rules = @splat(0), .minimum = -4, .count = maximum_sections, .skylight = true, .coverage = 0xffffff, .revisions = @splat(1), .biomes = @splat(0) } };
    var random = std.Random.DefaultPrng.init(0x1a6e91);
    for (0..96) |iteration| {
        for (&view.layers) |*layers| for (layers, 0..) |*plane, index| {
            plane.* = .uniform(if (iteration < 16) @intCast(iteration) else @intCast((index / 3 + iteration) % 16));
        };
        const all: u32 = (1 << (maximum_sections + 2)) - 1;
        const selection = if (iteration < 32) all else random.random().int(u32) & all;
        const data: Data = .{ .source = .{ .stored = &view }, .count = maximum_sections + 2, .masks = .{ all, all }, .selection = selection };
        var plain: std.Io.Writer = .fixed(expected);
        try data.write(&plain);
        var fragments = try deflate.fragments.Stream.begin(encoded);
        try data.writeFragments(&fragments, uniforms);
        const frame = try fragments.finish();
        try std.testing.expectEqualSlices(u8, plain.buffered(), try decoder.decode(frame, actual));
        if (iteration < 16) try std.testing.expect(frame.len < plain.end / 10);
    }
    try std.testing.expect(!bounded.has_induced_failure);
}

test "section rows preserve dense strided uniform and unaligned chunk layouts" {
    var dense: [4096]u16 = undefined;
    var bytes: [8193]u8 = undefined;
    const strided = try std.testing.allocator.alloc(u16, side * side * 16);
    defer std.testing.allocator.free(strided);
    @memset(strided, 0xffff);
    for (&dense, 0..) |*state, index| {
        state.* = @truncate(index * 331 + 5);
        std.mem.writeInt(u16, bytes[1 + index * 2 ..][0..2], state.*, .little);
        strided[index / 256 * side * side + index / 16 % 16 * side + index % 16] = state.*;
    }
    const views = [_]Section.View{ .{ .uniform = 42 }, .{ .dense = &dense }, .{ .rows = strided }, .{ .chunk = .{ .uniform = 42 } }, .{ .chunk = .{ .dense = bytes[1..] } } };
    for (views) |view| for (0..256) |row| {
        const states = view.row(@intCast(row));
        for (states, 0..) |state, x| try std.testing.expectEqual(view.get(@intCast(row * 16 + x)), state);
    };
}

test "partial light updates preserve unselected client sections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var engine = try lighting.Engine.init(arena.allocator(), .{ .x = 48, .y = 48, .z = 48 }, try game_data.lighting.init(arena.allocator()));
    try engine.load(.{ .uniform = 0 });
    engine.relight(true);
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const data: Data = .{ .source = .{ .computed = &engine }, .count = 3, .masks = .{ 0, 7 }, .disclosure = 1, .selection = 2 };
    try data.write(&writer);
    for ([_]u64{ 2, 0, 0, 2 }, 0..) |expected, index| {
        try std.testing.expectEqual(@as(u8, 1), buffer[index * 9]);
        try std.testing.expectEqual(expected, std.mem.readInt(u64, buffer[index * 9 + 1 ..][0..8], .big));
    }
}

test "lighting receipts require an accepted snapshot and preserve layer independence" {
    var view: chunks.Light.View = .{ .header = .{ .rules = @splat(1), .minimum = 0, .count = 1, .skylight = true, .coverage = 1, .revisions = @splat(0), .biomes = @splat(0) }, .masks = .{ 2, 7 } };
    const data: Data = .{ .source = .{ .stored = &view }, .count = 3, .masks = .{ 2, 7 }, .disclosure = 1 };
    var receipt_storage: [1]Receipt = @splat(.{});
    var receipts: Receipts = .{ .entries = &receipt_storage, .rules = @splat(1) };
    const original = receipts.capture(data);
    try std.testing.expectEqual([2]u32{ 0, 0 }, receipts.retained(0, receipts.capture(data)));
    receipts.apply(0, original);
    try std.testing.expectEqual([2]u32{ 7, 7 }, receipts.retained(0, receipts.capture(data)));

    var changed = data;
    changed.masks[0] = 0;
    try std.testing.expectEqual([2]u32{ 5, 7 }, receipts.retained(0, receipts.capture(changed)));
    changed.retained = receipts.retained(0, receipts.capture(changed));
    receipts.apply(0, receipts.capture(changed));
    try std.testing.expectEqual([2]u32{ 7, 7 }, receipts.retained(0, receipts.capture(changed)));
    try std.testing.expectEqual([2]u32{ 5, 7 }, receipts.retained(0, receipts.capture(data)));
    receipts.apply(0, original);

    var concealed = data;
    concealed.disclosure = 0;
    try std.testing.expectEqual([2]u32{ 5, 5 }, receipts.retained(0, receipts.capture(concealed)));
    concealed.retained = receipts.retained(0, receipts.capture(concealed));
    receipts.apply(0, receipts.capture(concealed));
    try std.testing.expectEqual([2]u32{ 5, 5 }, receipts.retained(0, receipts.capture(data)));
    receipts.apply(0, original);

    for (&view.header.revisions, 1..) |*revision, sequence| {
        revision.* = sequence;
        try std.testing.expectEqual([2]u32{ 5, 0 }, receipts.retained(0, receipts.capture(data)));
        receipts.apply(0, receipts.capture(data));
        try std.testing.expectEqual([2]u32{ 7, 7 }, receipts.retained(0, receipts.capture(data)));
    }
    view.header.rules[0] += 1;
    var changed_storage: [1]Receipt = @splat(.{});
    var changed_receipts: Receipts = .{ .entries = &changed_storage, .rules = view.header.rules };
    try std.testing.expectEqual([2]u32{ 0, 0 }, changed_receipts.retained(0, changed_receipts.capture(data)));
    changed_receipts.apply(0, changed_receipts.capture(data));
    try std.testing.expectEqual([2]u32{ 7, 7 }, changed_receipts.retained(0, changed_receipts.capture(data)));
    view.header.rules = receipts.rules;
    receipts.reset(0, 1);
    try std.testing.expectEqual([2]u32{ 0, 0 }, receipts.retained(0, receipts.capture(data)));
}

test "lighting receipts preserve both boundary layers at the maximum dimension height" {
    var receipt_storage: [1]Receipt = @splat(.{});
    var receipts: Receipts = .{ .entries = &receipt_storage, .rules = @splat(1) };
    const all = (@as(u32, 1) << (maximum_sections + 2)) - 1;
    const view: chunks.Light.View = .{ .header = .{ .rules = receipts.rules, .minimum = -4, .count = maximum_sections, .skylight = true, .coverage = (@as(u32, 1) << maximum_sections) - 1, .revisions = @splat(7), .biomes = @splat(0) } };
    var data: Data = .{ .source = .{ .stored = &view }, .count = maximum_sections + 2, .masks = .{ all, all } };
    receipts.apply(0, receipts.capture(data));
    try std.testing.expectEqual([2]u32{ all, all }, receipts.retained(0, receipts.capture(data)));
    const top = @as(u32, 1) << (maximum_sections + 1);
    data.selection = top;
    data.masks = .{ all ^ top, all };
    receipts.apply(0, receipts.capture(data));
    try std.testing.expectEqual([2]u32{ top, top }, receipts.retained(0, receipts.capture(data)));
    data.selection = null;
    try std.testing.expectEqual([2]u32{ all, all }, receipts.retained(0, receipts.capture(data)));
}

test "omitted lighting leaves client arrays unchanged and computed light remains conservative" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var engine = try lighting.Engine.init(arena.allocator(), .{ .x = 48, .y = 48, .z = 48 }, try game_data.lighting.init(arena.allocator()));
    try engine.load(.{ .uniform = 0 });
    engine.relight(true);
    var buffer: [8192]u8 = undefined;
    var receipt_storage: [1]Receipt = @splat(.{});
    var receipts: Receipts = .{ .entries = &receipt_storage, .rules = @splat(1) };
    var data: Data = .{ .source = .{ .computed = &engine }, .count = 3, .masks = .{ 0, 7 }, .disclosure = 1 };
    receipts.apply(0, receipts.capture(data));
    try std.testing.expectEqual([2]u32{ 7, 0 }, receipts.retained(0, receipts.capture(data)));
    data.retained = receipts.retained(0, receipts.capture(data));
    var writer: std.Io.Writer = .fixed(&buffer);
    try data.write(&writer);
    for ([_]u64{ 7, 0, 0, 0 }, 0..) |expected, index| {
        try std.testing.expectEqual(@as(u8, 1), buffer[index * 9]);
        try std.testing.expectEqual(expected, std.mem.readInt(u64, buffer[index * 9 + 1 ..][0..8], .big));
    }
    var dark = data;
    dark.masks = .{ 0, 0 };
    dark.retained = .{ 0, 0 };
    receipts.apply(0, receipts.capture(dark));
    dark.retained = receipts.retained(0, receipts.capture(dark));
    writer = .fixed(&buffer);
    try dark.write(&writer);
    try std.testing.expectEqual(@as(usize, 38), writer.end);
    for (0..4) |index| try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, buffer[index * 9 + 1 ..][0..8], .big));
    try std.testing.expectEqual([2]u32{ 7, 0 }, receipts.retained(0, receipts.capture(data)));
}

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
            try data.write(&writer);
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
        try data.write(&writer);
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
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/lighting", .{directory.sub_path});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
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

const ConcurrentLighting = struct {
    directory: std.testing.TmpDir = undefined,
    arena: std.heap.ArenaAllocator = undefined,
    bounded: std.testing.FailingAllocator = undefined,
    registry: metrics.Registry = undefined,
    store: storage.Store = undefined,
    terrain: *chunks.Chunks = undefined,
    dimensions: *worlds.Worlds = undefined,
    service: *Lighting = undefined,
    generation: *Generation = undefined,
    source: Source = .{},
    configuration: Lighting.Configuration = .{ .chunk_sections = 6 },
    metrics_enabled: bool = false,
    path: [256]u8 = undefined,
    delivery_bytes: []u8 = undefined,

    const Source = struct {
        reads: std.atomic.Value(usize) = .init(0),

        fn read(self: *Source, _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| {
                _ = self.reads.fetchAdd(1, .monotonic);
                request.result = chunks.uniform(0, request.output);
            }
        }
    };

    fn init(self: *ConcurrentLighting) !void {
        return self.initHeight(1);
    }

    fn initHeight(self: *ConcurrentLighting, sections: u16) !void {
        const io = std.testing.io;
        self.directory = std.testing.tmpDir(.{});
        errdefer self.directory.cleanup();
        self.arena = .init(std.testing.allocator);
        errdefer self.arena.deinit();
        self.bounded = .init(self.arena.allocator(), .{});
        const allocator = self.bounded.allocator();
        self.registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = self.metrics_enabled });
        errdefer self.registry.deinit();
        self.store = try storage.Store.init(std.testing.allocator, io, .{ .path = try std.fmt.bufPrint(&self.path, ".zig-cache/tmp/{s}/concurrent-lighting", .{self.directory.sub_path}) });
        errdefer self.store.deinit();
        // The cache holds the budgets and nothing more, so every read past them evicts.
        self.terrain = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 1 + self.configuration.chunk_sections, .cache_groups = 2 }, .{
            .metrics = &self.registry,
            .storage = try self.store.openSpace("chunks"),
            .record_workspaces = try records.Workspaces.init(allocator, io, .{}),
        });
        self.dimensions = try worlds.Worlds.allocate(allocator, .{ .maximum = 2 });
        for ([_][]const u8{ "test:sky", "test:dark" }, 0..) |name, index| {
            const world = try self.dimensions.create(.{ .name = name, .dimension = .{ .name = name, .minimum_section = 0, .section_count = sections, .skylight = index == 0 } });
            assert(world == index);
        }
        self.service = try Lighting.init(allocator, self.configuration, .{ .metrics = &self.registry, .blocks = try test_blocks.vanilla(allocator), .chunks = self.terrain, .worlds = self.dimensions });
        self.delivery_bytes = try allocator.alloc(u8, 2 * chunks.Light.maximum_read_bytes);
        self.terrain.setSource(chunks.Source.init(&self.source, Source.read));
        self.generation = try Generation.init(allocator, io, self.terrain.generation, 1);
        self.bounded.fail_index = self.bounded.alloc_index;
        try self.generation.start();
    }

    fn prepareDeliveries(self: *ConcurrentLighting, deliveries: []const Lighting.Delivery) !void {
        assert(deliveries.len <= 2);
        var keys: [2][chunks.Delivery.key_bytes]u8 = undefined;
        var values: [2]?[]const u8 = undefined;
        var complete: [2]bool = undefined;
        for (deliveries, keys[0..deliveries.len]) |delivery, *key| key.* = chunks.Delivery.key(.{ .world = delivery.world, .x = delivery.x, .z = delivery.z });
        var output: records.PackedRead = .{ .bytes = self.delivery_bytes, .values = values[0..deliveries.len], .complete = complete[0..deliveries.len] };
        var batch: chunks.Delivery.ReadBatch = .{ .keys = keys[0..deliveries.len], .output = &output };
        try self.service.prepareDeliveries(deliveries, &batch);
    }

    fn deinit(self: *ConcurrentLighting) void {
        self.generation.stop();
        self.store.deinit();
        self.registry.deinit();
        self.arena.deinit();
        self.directory.cleanup();
    }
};

const LightingWorker = struct {
    const Mode = enum { prepare, snapshot, settle, selected, bake, delivery, batch_delivery, batch_prepare, tile };
    const Command = struct { mode: Mode, reverse: bool = false, world: u32 = 0, x: i32 = 0, selection: u32 = std.math.maxInt(u32), additional: ?u32 = null };

    fixture: *ConcurrentLighting,
    thread: ?std.Thread = null,
    ready: std.Io.Event = .unset,
    request: std.Io.Event = .unset,
    entered: std.Io.Event = .unset,
    done: std.Io.Event = .unset,
    stopping: std.atomic.Value(bool) = .init(false),
    command: Command = undefined,
    result: anyerror!void = {},
    baked_delivery: bool = false,
    states: [maximum_sections]u16 = @splat(0),

    fn deliveredState(self: *LightingWorker, terrain: chunk_encoding.Sections, section: usize) !u16 {
        const cell = 8 * 256 + 8 * 16 + 8;
        const baked = terrain.baked;
        if (baked.view.header.uniform & (@as(u32, 1) << @intCast(section)) != 0) return baked.view.header.states[section];
        var words: [8192]u8 = undefined;
        var states: [4096]u16 = undefined;
        try baked.view.terrain[section].?.view().materialize(&self.fixture.service.stored_workspace.fragment_decoder, &words, &states);
        return states[cell];
    }

    fn start(self: *LightingWorker) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        self.ready.waitUncancelable(std.testing.io);
    }

    fn run(self: *LightingWorker) void {
        const io = std.testing.io;
        self.fixture.terrain.attach();
        defer self.fixture.terrain.stop();
        self.ready.set(io);
        while (true) {
            self.request.waitUncancelable(io);
            self.request.reset();
            if (self.stopping.load(.acquire)) return;
            self.entered.set(io);
            self.result = self.execute();
            self.done.set(io);
        }
    }

    fn execute(self: *LightingWorker) !void {
        const fixture = self.fixture;
        const command = self.command;
        const dimension = fixture.dimensions.get(command.world).?.dimension;
        defer fixture.service.releaseDelivery();
        switch (command.mode) {
            .batch_delivery, .batch_prepare => {
                var deliveries: [2]Lighting.Delivery = undefined;
                for (&deliveries, 0..) |*delivery, index| delivery.* = .{ .world = command.world, .x = command.x + @as(i32, @intCast(if (command.reverse) 1 - index else index)), .z = 0, .dimension = dimension, .selection = command.selection };
                try fixture.prepareDeliveries(&deliveries);
                if (command.mode == .batch_prepare) return;
                for (deliveries, 0..) |delivery, index| {
                    try std.testing.expectEqual(.ready, try fixture.service.prepareDelivery(delivery.world, delivery.x, delivery.z, dimension, .{}));
                    try std.testing.expect(fixture.service.validateDelivery());
                    if (command.additional != null) try std.testing.expect(fixture.service.validateDelivery());
                    const terrain = fixture.service.deliveryTerrain(command.selection | (command.additional orelse 0));
                    self.baked_delivery = terrain == .baked;
                    self.states[index] = try self.deliveredState(terrain, 0);
                    if (command.additional != null) self.states[index + 2] = try self.deliveredState(terrain, 1);
                }
            },
            .prepare => _ = try fixture.service.prepare(command.world, command.x, 0, dimension, 0),
            .bake => if (!try fixture.service.persistBackground()) return error.LightDependenciesDirty,
            .tile => for (0..128) |_| {
                fixture.terrain.ready().reset();
                switch (try fixture.service.prepareTile(command.world, command.x, 0, dimension, .{})) {
                    .kept => return,
                    .dirty => return error.LightDependenciesDirty,
                    .pending, .generating => {
                        try fixture.terrain.ready().waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } });
                        try fixture.terrain.poll();
                    },
                }
            } else return error.LightingDidNotSettle,
            .snapshot, .settle, .selected, .delivery => {
                for (0..128) |_| {
                    fixture.terrain.ready().reset();
                    const complete = switch (command.mode) {
                        .snapshot => try fixture.service.background.prepare(fixture.terrain, command.world, command.x, 0, dimension, 0),
                        .selected => try fixture.service.background.prepareInputs(fixture.terrain, command.world, command.x, 0, dimension, 0),
                        .delivery => (try fixture.service.prepareDelivery(command.world, command.x, 0, dimension, .{})) == .ready and fixture.service.validateDelivery(),
                        else => try fixture.service.prepare(command.world, command.x, 0, dimension, 0),
                    };
                    if (complete) {
                        if (command.mode == .selected) try fixture.service.lightPrepared(command.selection);
                        if (command.mode == .delivery) {
                            if (command.additional != null) {
                                if (!fixture.service.validateDelivery()) continue;
                            }
                            const selection = command.selection | (command.additional orelse 0);
                            const terrain = fixture.service.deliveryTerrain(selection);
                            self.baked_delivery = terrain == .baked;
                            for (0..dimension.sectionCount()) |index| {
                                if (selection & (@as(u32, 1) << @intCast(index)) != 0) self.states[index] = try self.deliveredState(terrain, index);
                            }
                        }
                        return;
                    }
                    try fixture.terrain.ready().waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } });
                    try fixture.terrain.poll();
                }
                return error.LightingDidNotSettle;
            },
        }
    }

    fn begin(self: *LightingWorker, command: Command) !void {
        self.done.reset();
        self.entered.reset();
        self.command = command;
        self.request.set(std.testing.io);
        try self.entered.waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } });
    }

    fn finish(self: *LightingWorker) !void {
        try self.done.waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } });
        try self.result;
    }

    fn stop(self: *LightingWorker) void {
        self.stopping.store(true, .release);
        self.request.set(std.testing.io);
        self.thread.?.join();
        self.thread = null;
    }
};

test "lighting windows retain settled overlap and rebuild after an overlapping edit" {
    var fixture: ConcurrentLighting = .{};
    try fixture.init();
    defer fixture.deinit();
    var worker: LightingWorker = .{ .fixture = &fixture };
    try worker.start();
    defer worker.stop();
    const workspace = fixture.service.background;
    var fresh = try lighting.Engine.init(std.testing.allocator, workspace.engine.dimensions, workspace.engine.registry);
    defer fresh.deinit();
    const actual = try std.testing.allocator.alloc(u8, workspace.engine.dimensions.volume() / 2);
    defer std.testing.allocator.free(actual);
    const expected = try std.testing.allocator.alloc(u8, actual.len);
    defer std.testing.allocator.free(expected);
    const glowstone: u16 = @intCast(game_data.registry.blockStateId("minecraft:glowstone").?);
    const stone: u16 = @intCast(game_data.registry.blockStateId("minecraft:stone").?);
    // The window moves a tile at a time. Each tile's last column holds glowstone, which the
    // windows of that tile and the next one share.
    const last = tile - 1;
    for ([_]i32{ -1, 0, 1, 2 }) |x| {
        try fixture.terrain.setBlock(0, .{ .x = (x * tile + last) * 16 + 5, .y = 8, .z = 8 }, glowstone);
    }
    var held: [1]Section = undefined;
    for ([_]i32{ 0, 1, 2, 1, 0, -1, 0 }, 0..) |x, step| {
        // Moving back from the third tile, the edit is in the overlap the window keeps.
        if (step == 3) try fixture.terrain.setBlock(0, .{ .x = (tile + last) * 16 + 5, .y = 8, .z = 8 }, stone);
        try worker.begin(.{ .mode = .snapshot, .x = x * tile });
        try worker.finish();
        try fresh.load(.{ .ring = .{ .states = workspace.states, .origin = workspace.origin, .sections = .{ .uniforms = &workspace.uniforms, .first = 1, .count = workspace.region.?.count, .stride = maximum_sections } } });
        fresh.relight(true);
        for ([_]lighting.Layer{ .block, .sky }) |layer| {
            workspace.engine.pack(layer, actual);
            fresh.pack(layer, expected);
            try std.testing.expectEqualSlices(u8, expected, actual);
        }
        workspace.columnSections(window_columns + 1 + last, &held);
        try std.testing.expectEqual(if (x == 1 and step >= 3) stone else glowstone, held[0].view.get(8 * 256 + 8 * 16 + 5));
    }
    try std.testing.expect(workspace.work.scrolls >= 4);
    try std.testing.expectEqual(@as(usize, 2), workspace.work.relights);
    try std.testing.expectEqual(@as(usize, 0), fixture.terrain.borrowed_count);
}

test "stored lighting matches computed packets, and a dirty neighbourhood is baked again and not kept" {
    var fixture: ConcurrentLighting = .{};
    try fixture.init();
    defer fixture.deinit();
    var worker: LightingWorker = .{ .fixture = &fixture };
    try worker.start();
    defer worker.stop();
    const expected = try std.testing.allocator.alloc(u8, Data.capacity);
    defer std.testing.allocator.free(expected);
    const actual = try std.testing.allocator.alloc(u8, Data.capacity);
    defer std.testing.allocator.free(actual);
    const glowstone: u16 = @intCast(game_data.registry.blockStateId("minecraft:glowstone").?);
    const position: chunks.Position = .{ .x = -1, .y = 8, .z = 8 };
    try fixture.terrain.setBlock(0, position, glowstone);
    try worker.begin(.{ .mode = .snapshot });
    try worker.finish();
    var before: std.Io.Writer = .fixed(expected);
    try fixture.service.background.data().write(&before);
    try fixture.terrain.checkpoint(try fixture.store.openSpace(chunks.Chunks.id));
    try worker.begin(.{ .mode = .bake });
    try worker.finish();
    try fixture.store.waitDurable(try fixture.store.commit(1));
    const solves = fixture.service.background.work.relights;
    const deliveries = [_]Lighting.Delivery{.{ .world = 0, .x = 0, .z = 0, .dimension = fixture.dimensions.get(0).?.dimension }};
    try fixture.prepareDeliveries(&deliveries);
    try worker.begin(.{ .mode = .delivery });
    try worker.finish();
    try std.testing.expect(fixture.service.delivery_prepared);
    try std.testing.expectEqual(solves, fixture.service.background.work.relights);
    var after: std.Io.Writer = .fixed(actual);
    try fixture.service.deliveryData().write(&after);
    try std.testing.expectEqualSlices(u8, before.buffered(), after.buffered());
    try fixture.prepareDeliveries(&deliveries);
    try fixture.terrain.setBlock(0, position, 0);
    var dirty: [1]chunks.Light.Dependencies = undefined;
    try fixture.terrain.lightDependencies(&.{.{ .column = .{ .world = 0, .x = 0, .z = 0 }, .minimum = 0, .count = 1 }}, &dirty);
    try std.testing.expect(!dirty[0].clean);
    try worker.begin(.{ .mode = .delivery });
    try worker.finish();
    // The stored frame is older than the edit, so the column is baked from what it holds now.
    try std.testing.expect(fixture.service.delivery_prepared and !fixture.service.delivery_storable);
    try std.testing.expectEqual(@as(u8, 0), fixture.service.background.engine.get(.block, stateIndex(window_columns + 1, 0, 8 * 256 + 8 * 16)));
    try worker.begin(.{ .mode = .bake });
    try std.testing.expectError(error.LightDependenciesDirty, worker.finish());
    try fixture.terrain.checkpoint(try fixture.store.openSpace(chunks.Chunks.id));
    try worker.begin(.{ .mode = .delivery });
    try worker.finish();
    try std.testing.expect(fixture.service.delivery_prepared);
    try worker.begin(.{ .mode = .delivery });
    try worker.finish();
    try std.testing.expect(fixture.service.delivery_prepared);
    const data = fixture.service.deliveryData();
    var plane: [2048]u8 = undefined;
    try data.source.stored.layer(0, 1).write(&plane);
    try std.testing.expect(std.mem.allEqual(u8, &plane, 0));
    try std.testing.expect(!fixture.bounded.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), fixture.terrain.borrowed_count);
}

test "a tile is solved once and keeps the frame of every column, which deliveries then read" {
    var fixture: ConcurrentLighting = .{ .metrics_enabled = true };
    try fixture.init();
    defer fixture.deinit();
    var worker: LightingWorker = .{ .fixture = &fixture };
    try worker.start();
    defer worker.stop();
    const expected = try std.testing.allocator.alloc(u8, Data.capacity);
    defer std.testing.allocator.free(expected);
    const actual = try std.testing.allocator.alloc(u8, Data.capacity);
    defer std.testing.allocator.free(actual);
    const glowstone: u16 = @intCast(game_data.registry.blockStateId("minecraft:glowstone").?);
    // Light from inside the tile and from its border reaches its columns.
    for ([_]i32{ -1, 1, 3 }) |column| try fixture.terrain.setBlock(0, .{ .x = column * 16 + 14, .y = 8, .z = 8 }, glowstone);
    // The edits and the window generated for the tile are not written yet: the tile writes them, as
    // a frame is kept only from written blocks.
    try worker.begin(.{ .mode = .tile });
    try worker.finish();
    try fixture.store.waitDurable(try fixture.store.commit(1));
    try std.testing.expectEqual(@as(u64, 1), fixture.service.tiles.work.relights);
    for (0..tile) |column| {
        const x: i32 = @intCast(column);
        try worker.begin(.{ .mode = .snapshot, .x = x });
        try worker.finish();
        var solved: std.Io.Writer = .fixed(expected);
        try fixture.service.background.data().write(&solved);
        const solves = fixture.service.background.work.relights + fixture.service.background.work.scrolls;
        const deliveries = [_]Lighting.Delivery{.{ .world = 0, .x = x, .z = 0, .dimension = fixture.dimensions.get(0).?.dimension }};
        try fixture.prepareDeliveries(&deliveries);
        try worker.begin(.{ .mode = .delivery, .x = x });
        try worker.finish();
        try std.testing.expect(fixture.service.delivery_prepared and fixture.service.stored_view != &fixture.service.fallback_view);
        var stored: std.Io.Writer = .fixed(actual);
        try fixture.service.deliveryData().write(&stored);
        try std.testing.expectEqualSlices(u8, solved.buffered(), stored.buffered());
        // Delivered from the kept frame, not solved again.
        try std.testing.expectEqual(solves, fixture.service.background.work.relights + fixture.service.background.work.scrolls);
    }
    try std.testing.expectEqual(@as(u64, 1), fixture.service.tiles.work.relights);
    try std.testing.expectEqual(@as(u64, tile * tile), fixture.service.kept_frames.value());
    try std.testing.expect(!fixture.bounded.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), fixture.terrain.borrowed_count);
}

test "delivery batches borrow common frames and reject overlapping edits" {
    var fixture: ConcurrentLighting = .{ .metrics_enabled = true };
    try fixture.initHeight(3);
    defer fixture.deinit();
    var worker: LightingWorker = .{ .fixture = &fixture };
    try worker.start();
    defer worker.stop();
    const stone: u16 = game_data.registry.block_stone_default_state;
    const dirt: u16 = game_data.registry.block_dirt_default_state;
    for (0..2) |column| for (0..2) |section| try fixture.terrain.setBlock(0, .{ .x = @as(i32, @intCast(column)) * 16 + 8, .y = @as(i32, @intCast(section)) * 16 + 8, .z = 8 }, if (column == 0) stone else dirt);
    for (0..2) |column| {
        try worker.begin(.{ .mode = .snapshot, .x = @intCast(column) });
        try worker.finish();
    }
    try fixture.terrain.checkpoint(try fixture.store.openSpace(chunks.Chunks.id));
    for (0..2) |column| {
        try worker.begin(.{ .mode = .snapshot, .x = @intCast(column) });
        try worker.finish();
        try worker.begin(.{ .mode = .bake });
        try worker.finish();
    }
    try worker.begin(.{ .mode = .batch_delivery, .selection = 1 });
    try worker.finish();
    try std.testing.expectEqualSlices(u16, &.{ stone, dirt }, worker.states[0..2]);
    try std.testing.expectEqual(@as(usize, 0), fixture.terrain.cache.backend.store.readers);
    var expected_decodes: u64 = 2;
    try std.testing.expectEqual(expected_decodes, fixture.service.stored_decodes.value());
    const repeat_batches = 16;
    for (0..repeat_batches) |turn| {
        try worker.begin(.{ .mode = .batch_delivery, .selection = 1, .reverse = turn % 2 != 0 });
        try worker.finish();
        const expected = if (turn % 2 != 0) [2]u16{ dirt, stone } else [2]u16{ stone, dirt };
        try std.testing.expectEqualSlices(u16, &expected, worker.states[0..2]);
    }
    expected_decodes += 2 * repeat_batches;
    try std.testing.expectEqual(expected_decodes, fixture.service.stored_decodes.value());
    try worker.begin(.{ .mode = .batch_delivery, .selection = 1, .additional = 2 });
    try worker.finish();
    try std.testing.expectEqualSlices(u16, &.{ stone, dirt, stone, dirt }, worker.states[0..4]);
    try std.testing.expectEqual(@as(usize, 0), fixture.terrain.cache.backend.store.readers);
    expected_decodes += 2;
    try std.testing.expectEqual(expected_decodes, fixture.service.stored_decodes.value());
    try fixture.terrain.setBlock(0, .{ .x = -1, .y = 8, .z = 8 }, stone);
    try worker.begin(.{ .mode = .batch_prepare, .selection = 1 });
    try worker.finish();
    try std.testing.expect(fixture.service.prepared[0].view == null);
    try std.testing.expect(fixture.service.prepared[1].view != null);
    expected_decodes += 1;
    try std.testing.expectEqual(expected_decodes, fixture.service.stored_decodes.value());
    try worker.begin(.{ .mode = .snapshot });
    try worker.finish();
    try fixture.terrain.checkpoint(try fixture.store.openSpace(chunks.Chunks.id));
    try worker.begin(.{ .mode = .bake });
    try worker.finish();
    try worker.begin(.{ .mode = .batch_delivery, .selection = 1 });
    try worker.finish();
    expected_decodes += 2;
    try std.testing.expectEqual(expected_decodes, fixture.service.stored_decodes.value());
    try std.testing.expect(!fixture.bounded.has_induced_failure);
}

test "stored delivery selects prepared sections without borrowing voxel groups" {
    var fixture: ConcurrentLighting = .{};
    try fixture.initHeight(3);
    defer fixture.deinit();
    var worker: LightingWorker = .{ .fixture = &fixture };
    try worker.start();
    defer worker.stop();
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    try fixture.terrain.setBlock(0, .{ .x = 8, .y = 8, .z = 8 }, stone);
    try fixture.terrain.setBlock(0, .{ .x = 8, .y = 24, .z = 8 }, stone);
    try worker.begin(.{ .mode = .snapshot });
    try worker.finish();
    try fixture.terrain.checkpoint(try fixture.store.openSpace(chunks.Chunks.id));
    try worker.begin(.{ .mode = .bake });
    try worker.finish();
    try worker.begin(.{ .mode = .delivery, .selection = 0 });
    try worker.finish();
    try std.testing.expect(fixture.service.delivery_prepared);
    try std.testing.expect(worker.baked_delivery);
    try worker.begin(.{ .mode = .delivery, .selection = 1 });
    try worker.finish();
    try std.testing.expectEqual(stone, worker.states[0]);
    try std.testing.expect(worker.baked_delivery);
    try worker.begin(.{ .mode = .delivery, .selection = 1, .additional = 2 });
    try worker.finish();
    try std.testing.expect(!fixture.bounded.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), fixture.terrain.borrowed_count);
}

test "hull replacement hides an enclosed ore in baked and stored terrain until it is exposed" {
    var fixture: ConcurrentLighting = .{};
    try fixture.initHeight(1);
    defer fixture.deinit();
    var worker: LightingWorker = .{ .fixture = &fixture };
    try worker.start();
    defer worker.stop();
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    const ore: u16 = @intCast(game_data.registry.blockStateId("minecraft:coal_ore").?);
    const air: u16 = 0;
    try fixture.terrain.setBlock(0, .{ .x = 8, .y = 8, .z = 8 }, ore);
    for ([_][3]i32{ .{ 7, 8, 8 }, .{ 9, 8, 8 }, .{ 8, 7, 8 }, .{ 8, 9, 8 }, .{ 8, 8, 7 }, .{ 8, 8, 9 } }) |at| try fixture.terrain.setBlock(0, .{ .x = at[0], .y = at[1], .z = at[2] }, stone);
    try worker.begin(.{ .mode = .delivery, .selection = 1 });
    try worker.finish();
    try std.testing.expectEqual(stone, worker.states[0]);
    try worker.begin(.{ .mode = .snapshot });
    try worker.finish();
    try fixture.terrain.checkpoint(try fixture.store.openSpace(chunks.Chunks.id));
    try worker.begin(.{ .mode = .bake });
    try worker.finish();
    try worker.begin(.{ .mode = .delivery, .selection = 1 });
    try worker.finish();
    try std.testing.expect(worker.baked_delivery);
    try std.testing.expectEqual(stone, worker.states[0]);
    try fixture.terrain.setBlock(0, .{ .x = 9, .y = 8, .z = 8 }, air);
    try worker.begin(.{ .mode = .delivery, .selection = 1 });
    try worker.finish();
    try std.testing.expectEqual(ore, worker.states[0]);
    try std.testing.expect(!fixture.bounded.has_induced_failure);
}

test "stored delivery exceeds decoded cache capacity without expanding sections" {
    var fixture: ConcurrentLighting = .{};
    try fixture.initHeight(8);
    defer fixture.deinit();
    var worker: LightingWorker = .{ .fixture = &fixture };
    try worker.start();
    defer worker.stop();
    const stone: u16 = @intCast(game_data.registry.block_stone_default_state);
    const count = fixture.service.background.client.budget() + 1;
    try std.testing.expect(count <= 8);
    for (0..count) |index| try fixture.terrain.setBlock(0, .{ .x = 8, .y = @intCast(index * 16 + 8), .z = 8 }, stone);
    try worker.begin(.{ .mode = .snapshot });
    try worker.finish();
    try fixture.terrain.checkpoint(try fixture.store.openSpace(chunks.Chunks.id));
    try worker.begin(.{ .mode = .bake });
    try worker.finish();
    try worker.begin(.{ .mode = .delivery, .selection = (@as(u32, 1) << @intCast(count)) - 1 });
    try worker.finish();
    try std.testing.expect(fixture.service.delivery_prepared);
    for (worker.states[0..count]) |state| try std.testing.expectEqual(stone, state);
    try std.testing.expect(!fixture.bounded.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), fixture.terrain.borrowed_count);
}

test "stored lighting delivery stays current while edited dependencies are checkpointed" {
    var fixture: ConcurrentLighting = .{};
    try fixture.init();
    defer fixture.deinit();
    var worker: LightingWorker = .{ .fixture = &fixture };
    try worker.start();
    defer worker.stop();
    const glowstone: u16 = @intCast(game_data.registry.blockStateId("minecraft:glowstone").?);
    const position: chunks.Position = .{ .x = -1, .y = 8, .z = 8 };
    const space = try fixture.store.openSpace(chunks.Chunks.id);
    try worker.begin(.{ .mode = .snapshot });
    try worker.finish();
    try fixture.terrain.checkpoint(space);
    try worker.begin(.{ .mode = .bake });
    try worker.finish();
    for (0..32) |iteration| {
        const lit = iteration % 2 == 0;
        try fixture.terrain.setBlock(0, position, if (lit) glowstone else 0);
        try worker.begin(.{ .mode = .delivery });
        try fixture.terrain.checkpoint(space);
        try worker.finish();
        var plane: [2048]u8 = undefined;
        switch (fixture.service.deliveryData().source) {
            .stored => |view| try view.layer(0, 1).write(&plane),
            .computed => |engine| engine.packSection(.block, .{ 1, 1, 1 }, &plane),
            .patched => unreachable,
        }
        const local = 8 * 256 + 8 * 16;
        try std.testing.expectEqual(@as(u8, if (lit) 14 else 0), plane[local / 2] & 15);
        try worker.begin(.{ .mode = .bake });
        try worker.finish();
    }
    try std.testing.expect(!fixture.bounded.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), fixture.terrain.borrowed_count);
}

test "moving partial lighting uses requested depth and matches a complete solve" {
    var fixture: ConcurrentLighting = .{};
    try fixture.initHeight(3);
    defer fixture.deinit();
    var worker: LightingWorker = .{ .fixture = &fixture };
    try worker.start();
    defer worker.stop();
    const workspace = fixture.service.background;
    var fresh = try lighting.Engine.init(std.testing.allocator, workspace.engine.dimensions, workspace.engine.registry);
    defer fresh.deinit();
    const glowstone: u16 = @intCast(game_data.registry.blockStateId("minecraft:glowstone").?);
    // The window moves a tile at a time.
    for ([_]i32{ -1, 0, 1, 2, 3 }) |x| try fixture.terrain.setBlock(0, .{ .x = x * 16 * tile + 8, .y = 31, .z = 8 }, glowstone);
    const Step = struct { x: i32, selection: u32, coverage: u32, first: usize };
    const steps = [_]Step{
        .{ .x = 0, .selection = 2, .coverage = 6, .first = 1 },
        .{ .x = 1, .selection = 4, .coverage = 4, .first = 2 },
        .{ .x = 2, .selection = 4, .coverage = 4, .first = 2 },
        .{ .x = 1, .selection = 2, .coverage = 6, .first = 1 },
        .{ .x = 0, .selection = 4, .coverage = 4, .first = 2 },
        .{ .x = 0, .selection = 2, .coverage = 6, .first = 1 },
        .{ .x = 0, .selection = 4, .coverage = 6, .first = 1 },
        .{ .x = 3, .selection = 0, .coverage = 0, .first = 4 },
    };
    for (steps) |step| {
        try worker.begin(.{ .mode = .selected, .x = step.x * tile, .selection = step.selection });
        try worker.finish();
        try std.testing.expectEqual(step.coverage, workspace.coverage);
        try std.testing.expectEqual(step.first * side * side, workspace.engine.minimum);
        if (step.selection == 0) {
            try std.testing.expect(workspace.engine.uniform_air);
            try std.testing.expectEqual(@as(u64, 0), workspace.engine.work.loaded_rows);
        }
        try fresh.load(.{ .ring = .{ .states = workspace.states, .origin = workspace.origin, .sections = .{ .uniforms = &workspace.uniforms, .first = 1, .count = 3, .stride = maximum_sections } } });
        fresh.relight(true);
        for ([_]lighting.Layer{ .block, .sky }) |layer| for (@min(step.first, 3)..3) |section| for (0..4096) |local| {
            const index = stateIndex(window_columns + 1, section, local);
            try std.testing.expectEqual(fresh.get(layer, index), workspace.engine.get(layer, index));
        };
    }
    try std.testing.expectEqual(@as(usize, 6), workspace.work.relights);
    try std.testing.expectEqual(@as(usize, 1), workspace.work.scrolls);
    try std.testing.expect(!fixture.bounded.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), fixture.terrain.borrowed_count);
}

test "persisted lighting and generated eviction fit the worker stack without runtime allocation" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/cold-stack", .{directory.sub_path});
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
    try std.testing.expect(restored.cache.backend.store.discovery_revision != 0);
    try std.testing.expectEqual(@as(u8, 15), workspace.engine.get(.sky, ((height - 17) * side + side / 2) * side + side / 2));
    try std.testing.expectEqual(@as(usize, 0), restored.borrowed_count);
    try std.testing.expectEqual(failing.fail_index, failing.alloc_index);
}

test "biome views borrow unaligned encoded cells with the same values as native cells" {
    var native: [64]u16 = undefined;
    var bytes: [129]u8 = undefined;
    for (&native, 0..) |*value, index| {
        value.* = @intCast(index * 977);
        std.mem.writeInt(u16, bytes[1 + index * 2 ..][0..2], value.*, .little);
    }
    const encoded: Biomes = .{ .encoded = .{ .bytes = bytes[1..][0..128] } };
    const values: Biomes = .{ .values = &native };
    try std.testing.expect(encoded.encoded.bytes == bytes[1..][0..128]);
    for (0..64) |index| try std.testing.expectEqual(values.get(@intCast(index)), encoded.get(@intCast(index)));
    try std.testing.expect(values.uniform() == null and encoded.uniform() == null);
    @memset(&native, 977);
    for (0..64) |index| std.mem.writeInt(u16, bytes[1 + index * 2 ..][0..2], 977, .little);
    try std.testing.expectEqual(@as(?u16, 977), values.uniform());
    try std.testing.expectEqual(@as(?u16, 977), encoded.uniform());
}

/// A lighting service with a light store over storage-backed terrain. The fixture plays
/// the terrain thread: it solves the columns the sink asks for and hands them back. A
/// second workspace solves from scratch to say what the light should be.
fn isAir(state: u16) bool {
    return state == game_data.registry.block_air_default_state or state == game_data.registry.block_cave_air_default_state or state == game_data.registry.block_void_air_default_state;
}

test "full sends keep sky data up to one section above the highest block" {
    var view: chunks.Light.View = .{ .header = .{ .rules = @splat(1), .minimum = 0, .count = 6, .skylight = true, .coverage = (1 << 6) - 1, .revisions = @splat(0), .biomes = @splat(0) } };
    // Stone in world section 0, a lone flower in section 2, air in the rest.
    view.header.uniform = 0b111011;
    view.header.states[0] = game_data.registry.block_stone_default_state;
    for (1..6) |section| view.header.states[section] = game_data.registry.block_air_default_state;
    try std.testing.expectEqual(@as(usize, 2 + 3), Data.lowestLeft(&view));
    view.header.states[2] = game_data.registry.block_air_default_state;
    view.header.uniform = 0b111111;
    try std.testing.expectEqual(@as(usize, 0 + 3), Data.lowestLeft(&view));
    view.header.states[0] = game_data.registry.block_air_default_state;
    try std.testing.expectEqual(@as(usize, 2), Data.lowestLeft(&view));
}
