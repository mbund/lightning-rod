//! What each player's head can see. Takes where the heads are and which sections changed, and
//! answers with masks of the sections seen in each column. Learns what a flood needs to know of
//! columns from storage, and names the tiles it waits on for whoever prepares them.

const std = @import("std");
const chunks = @import("chunks");
const geometry_bounds = @import("occlusion").bounds;
const chunk_horizon = @import("occlusion").chunk_horizon;
const section_visibility_world = @import("occlusion").section_visibility_world;
const section_views = @import("lighting").section_views;
const lightning_rod = @import("lightning_rod");
const metrics = @import("metrics");
const worlds = @import("worlds");
const Lighting = @import("lighting.zig").Lighting;
const assert = std.debug.assert;

const World = section_visibility_world.World;
const Position = chunk_horizon.Position;
const IndexSet = lightning_rod.system.IndexSet;
/// Columns a side of the storage tiles views are prepared by.
const warm_tile = section_views.tile;

/// A section whose blocks changed, and where.
pub const Change = struct {
    section: chunks.Section,
    bounds: geometry_bounds.Box,
    /// Whether an edit changed what a cell occludes, or whether it is air or stone, the only
    /// things the visibility geometry holds. Other edits, as of a plant growing a stage,
    /// still reach the players who hold the section, but nothing is learned again.
    occlusion: bool,

    pub const Extent = struct { bounds: geometry_bounds.Box, occlusion: bool };
    /// Sections whose blocks changed, by section: world, then x, z and y. Hashed, since an edit
    /// burst merges by section (measured 9 times faster than a sorted set).
    pub const Set = lightning_rod.system.HashIndex(chunks.section_tables.Pages, u128, Extent);
    const flip = 0x8000_0000;

    pub fn key(section: chunks.Section) u128 {
        return @as(u128, section.world) << 96 | @as(u128, @as(u32, @bitCast(section.x)) ^ flip) << 64 |
            @as(u128, @as(u32, @bitCast(section.z)) ^ flip) << 32 | (@as(u32, @bitCast(section.y)) ^ flip);
    }

    fn of(entry_key: u128, extent: Extent) Change {
        const section: chunks.Section = .{
            .world = @truncate(entry_key >> 96),
            .x = @bitCast(@as(u32, @truncate(entry_key >> 64)) ^ flip),
            .z = @bitCast(@as(u32, @truncate(entry_key >> 32)) ^ flip),
            .y = @bitCast(@as(u32, @truncate(entry_key)) ^ flip),
        };
        return .{ .section = section, .bounds = extent.bounds, .occlusion = extent.occlusion };
    }

    /// Every change of a set, in no order: what is done with them does not depend on it.
    pub const Walk = struct {
        each: Set.Iterator,

        pub fn init(set: *Set) Walk {
            return .{ .each = set.iterator() };
        }

        pub fn next(self: *Walk) ?Change {
            const entry = self.each.next() orelse return null;
            return of(entry.key, entry.value.*);
        }
    };

    pub fn boundsFor(section: chunks.Section, edits: []const chunks.BlockEdit) ?geometry_bounds.Box {
        assert(edits.len > 0 and edits.len <= 4096);
        var bounds: geometry_bounds.Box = .{ .minimum = @splat(15), .maximum = @splat(0) };
        for (edits) |edit| {
            const point = [3]i32{ edit.index % 16, edit.index / 256, edit.index / 16 % 16 };
            for (0..3) |axis| {
                bounds.minimum[axis] = @min(bounds.minimum[axis], point[axis]);
                bounds.maximum[axis] = @max(bounds.maximum[axis], point[axis] + 1);
            }
        }
        for ([_]i32{ section.x, section.y, section.z }, 0..) |coordinate, axis| {
            const origin = std.math.mul(i32, coordinate, 16) catch return null;
            bounds.minimum[axis] = std.math.add(i32, bounds.minimum[axis], origin) catch return null;
            bounds.maximum[axis] = std.math.add(i32, bounds.maximum[axis], origin) catch return null;
        }
        bounds.validate();
        return bounds;
    }
};

/// A tile someone read a column of and found no frame kept for its blocks as they are.
pub const Producing = struct { world: u32, at: Position, priority: chunks.GenerationPriority, flood: bool = false };

/// Where a player looks from, and the radius of columns their view must cover.
pub const Eye = struct {
    world: u32 = 0,
    point: [3]i32 = @splat(0),
    center: Position = .{ .x = 0, .z = 0 },
    radius: i32 = 0,
    /// In the world, and not in a loading screen.
    there: bool = false,
    /// What they do not see is hidden from them.
    hides: bool = false,
    /// Where their view ends is wanted too.
    frontier: bool = false,
};

pub const Floods = struct {
    pub const Dependencies = struct {
        metrics: *metrics.Registry,
        chunks: *chunks.Chunks,
        worlds: *worlds.Worlds,
        lighting: *Lighting,
        /// Reads block sections to learn what they occlude.
        client: chunks.Chunks.Client,
        classification: *const chunks.classification.Index,
    };

    /// A player's view: where it floods from, and since when they wait for it.
    const Source = struct {
        origin: ?*const section_visibility_world.Source = null,
        known: bool = false,
        /// They had a view since they came or everything changed.
        seen: bool = false,
        pace: section_visibility_world.Pace = .{},
        /// When the player began waiting for a view, by the count of those who had.
        since: u64 = 0,
        /// Generation's completions as the sections around the head were last found not ready.
        unready: ?u64 = null,
        /// What the flood waited on as it made way for another's.
        stalled: ?struct { kept: u64, generated: u64 } = null,
    };

    /// Frames' first bytes, read a batch of columns at a time.
    const Prefixes = [chunks.classification.column_batch_max][chunks.Light.prefix_bytes + 32 + section_visibility_world.prepared_codec.column.?.maximum + 4 + 9 * 8]u8;

    /// The geometry's own counts, each reported by its name there.
    const Counters = struct {
        builds: metrics.Counter,
        rebuilds: metrics.Counter,
        acquisitions: metrics.Counter,
        restored: metrics.Counter,
        section_resolutions: metrics.Counter,
        topology_reuses: metrics.Counter,
        topology_lookups: metrics.Counter,
        unchanged: metrics.Counter,
        evictions: metrics.Counter,
        working_evictions: metrics.Counter,
        visits: metrics.Counter,
        started: metrics.Counter,
        completed: metrics.Counter,
        shared: metrics.Counter,
        restored_sources: metrics.Counter,
    };

    deps: Dependencies,
    /// Whether anything is hidden from anyone.
    enabled: bool,
    geometry: World,
    eyes: []Eye,
    sources: []Source,
    starts: []section_visibility_world.Source,
    /// Players waiting for a view, and of them those to look over: all but whose start waits for its flood.
    waiting: IndexSet,
    due: IndexSet,
    awaited: u64 = 0,
    /// Players whose view was decided anew, for whoever sends them columns.
    answered: IndexSet,
    /// The tile a flood waits on: it is prepared before any player's next.
    named: ?Producing = null,
    /// The tile being prepared, kept in hand until it is.
    producing: ?Producing = null,
    /// The flood that last learned nothing from what is stored of the columns it asked for, and the
    /// tile it named: it reads them again once their blocks change, which makes it outdated, a frame
    /// is kept anywhere, a section finishes generating, or the tile leaves the producer.
    stalled: ?Stall = null,
    turned_down: TurnedDown = .{},
    classifications: []chunks.encoding.Classification,
    column_summaries: []chunks.classification.ColumnSummary,
    column_prefixes: *Prefixes,
    classification_requests: []chunks.Chunks.ClassificationRequest,
    prepared_classifications: []chunks.classification.Prepared,
    counters: Counters,
    counted: [std.meta.fieldNames(Counters).len]u64 = @splat(0),
    cpu: struct { sources: metrics.Timer, flood: metrics.Timer, metadata: metrics.Timer },

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies, players: usize, enabled: bool, view_side: usize) !Floods {
        const side = view_side + 2 * section_visibility_world.Source.horizon_padding;
        const eyes = try allocator.alloc(Eye, players);
        @memset(eyes, .{});
        const sources = try allocator.alloc(Source, players);
        @memset(sources, .{});
        const topology = "streaming.occlusion.";
        const visibility = "streaming.visibility.";
        return .{
            .deps = deps,
            .enabled = enabled,
            .geometry = try World.init(allocator, .{
                .properties = deps.classification.properties,
                .columns = if (enabled) (side + 2) * (side + 2) else 1,
                .summary_columns = if (enabled) try std.math.mul(usize, players, (side + 2) * (side + 2)) else 0,
                .views = players,
                .radius = if (enabled) @intCast((side - 1) / 2) else 0,
            }),
            .eyes = eyes,
            .sources = sources,
            .starts = try allocator.alloc(section_visibility_world.Source, players),
            .waiting = try .init(allocator, players),
            .due = try .init(allocator, players),
            .answered = try .init(allocator, players),
            .classifications = try allocator.alloc(chunks.encoding.Classification, World.batch_max),
            .column_summaries = try allocator.alloc(chunks.classification.ColumnSummary, chunks.classification.column_batch_max),
            .column_prefixes = try allocator.create(Prefixes),
            .classification_requests = try allocator.alloc(chunks.Chunks.ClassificationRequest, World.batch_max),
            .prepared_classifications = try allocatePrepared(allocator),
            .counters = .{
                .builds = try deps.metrics.counter(.{ .name = visibility ++ "section_builds", .description = "Section face connectivity rebuilt" }),
                .rebuilds = try deps.metrics.counter(.{ .name = visibility ++ "metadata_rebuilt", .description = "Initialized section topology changed" }),
                .acquisitions = try deps.metrics.counter(.{ .name = topology ++ "column_acquisitions", .description = "Topology column acquisitions during batched geometry preparation" }),
                .restored = try deps.metrics.counter(.{ .name = topology ++ "metadata_restored", .description = "Section topology restored from prepared world data" }),
                .section_resolutions = try deps.metrics.counter(.{ .name = topology ++ "section_resolutions", .description = "Topology sections resolved in traversal batches" }),
                .topology_reuses = try deps.metrics.counter(.{ .name = topology ++ "cached_columns", .description = "Topology columns resolved through retained slot references" }),
                .topology_lookups = try deps.metrics.counter(.{ .name = topology ++ "column_lookups", .description = "Topology columns requiring a shared cache lookup" }),
                .unchanged = try deps.metrics.counter(.{ .name = visibility ++ "metadata_reused", .description = "Edits retained identical section topology" }),
                .evictions = try deps.metrics.counter(.{ .name = visibility ++ "cache_evictions", .description = "Metadata columns evicted" }),
                .working_evictions = try deps.metrics.counter(.{ .name = visibility ++ "working_evictions", .description = "Metadata evicted inside the active query horizon" }),
                .visits = try deps.metrics.counter(.{ .name = visibility ++ "visits", .description = "Sections traversed through neighboring openings" }),
                .started = try deps.metrics.counter(.{ .name = visibility ++ "sweeps.started", .description = "Visibility snapshots started" }),
                .completed = try deps.metrics.counter(.{ .name = visibility ++ "sweeps.completed", .description = "Visibility snapshots completed" }),
                .shared = try deps.metrics.counter(.{ .name = visibility ++ "sweeps.shared", .description = "Completed visibility snapshots copied between equivalent observers" }),
                .restored_sources = try deps.metrics.counter(.{ .name = visibility ++ "sweeps.restored", .description = "Views kept without a sweep when edits left their source flooding as before" }),
            },
            .cpu = .{
                .sources = try deps.metrics.timer(.{ .name = "streaming.sources.cpu", .description = "Prepare source sections and shared visibility queries", .clock = .thread_cpu, .detailed = true }),
                .flood = try deps.metrics.timer(.{ .name = "streaming.visibility.cpu", .description = "Compute section disclosure masks", .clock = .thread_cpu, .detailed = true }),
                .metadata = try deps.metrics.timer(.{ .name = "streaming.metadata.cpu", .description = "Install baked classification results into visibility caches", .clock = .thread_cpu, .detailed = true }),
            },
        };
    }

    fn allocatePrepared(allocator: std.mem.Allocator) ![]chunks.classification.Prepared {
        // Each is encoded into before it is read.
        const Bytes = lightning_rod.system.Reserved([section_visibility_world.prepared_codec.maximum]u8);
        const buffers = try Bytes.places(allocator, World.batch_max);
        errdefer Bytes.release(allocator, buffers);
        const prepared = try allocator.alloc(chunks.classification.Prepared, buffers.len);
        for (buffers, prepared) |*bytes, *value| value.* = .{ .bytes = bytes };
        return prepared;
    }

    /// Reports what the geometry counted since the last report.
    pub fn report(self: *Floods) void {
        inline for (comptime std.meta.fieldNames(Counters), &self.counted) |name, *counted| {
            const now = @field(self.geometry, name);
            @field(self.counters, name).add(now - counted.*);
            counted.* = now;
        }
    }

    /// A player looks from here now. `anew` once they came, or came to another world or life.
    /// The view they had stays theirs while it is good for where they look from.
    pub fn look(self: *Floods, index: usize, eye: Eye, anew: bool) void {
        const previous = self.eyes[index];
        self.eyes[index] = eye;
        if (!self.enabled) return;
        const source = &self.sources[index];
        self.geometry.captureFrontier(index, eye.frontier);
        if (anew) source.pace = .{};
        source.pace.observe(eye.point);
        if (!anew and !previous.frontier and eye.frontier) return self.lose(index);
        if (!eye.hides) return self.stopWaiting(index);
        const good = !anew and if (source.origin) |origin| origin.supports(eye.world, eye.point) and self.geometry.covers(index, eye.world, eye.center, eye.radius) else false;
        if (!good) return self.lose(index);
        if (self.waitsFor(index)) self.wait(index);
    }

    /// A player's view is no longer theirs: they wait for another.
    fn lose(self: *Floods, index: usize) void {
        self.wait(index);
        self.sources[index].known = false;
        self.sources[index].origin = null;
    }

    /// A player is shown their view from the start, so those behind only on a view go after them.
    pub fn unseen(self: *Floods, index: usize) void {
        self.sources[index].seen = false;
    }

    /// A player left: nobody waits for their view.
    pub fn gone(self: *Floods, index: usize) void {
        self.stopWaiting(index);
        self.sources[index].seen = false;
    }

    /// Whether a player's finished view decides what they are shown.
    pub fn knows(self: *const Floods, index: usize) bool {
        return self.enabled and self.eyes[index].hides and self.sources[index].known and self.geometry.ready(index);
    }

    pub fn waitsFor(self: *const Floods, index: usize) bool {
        return self.enabled and self.eyes[index].hides and !self.knows(index);
    }

    /// Whether it is decided what of a column the player sees: by their finished flood, or by the
    /// flood under way once it has passed the column, so the nearest columns go out while the
    /// farthest are still being learned.
    pub fn decided(self: *const Floods, index: usize, at: Position) bool {
        if (!self.enabled or !self.eyes[index].hides) return false;
        if (self.sources[index].known and self.geometry.readyColumn(index, at.x, at.z)) return true;
        return self.geometry.passedColumn(index, at.x, at.z) != null;
    }

    /// The sections of a decided column the player sees.
    pub fn visible(self: *const Floods, index: usize, at: Position) u32 {
        return self.geometry.decidedMask(index, at.x, at.z);
    }

    /// Of a finished view, the sections of a column it ends in.
    pub fn frontier(self: *const Floods, index: usize, at: Position) u32 {
        if (!self.eyes[index].frontier or !self.decided(index, at) or !self.geometry.ready(index)) return 0;
        return self.geometry.stoppingMask(index, at.x, at.z);
    }

    /// Learns a column from the frame it is sent from.
    pub fn learn(self: *Floods, column: section_visibility_world.Column, metadata: ?chunks.Light.View.Metadata, sections: []const section_views.Section) !void {
        if (metadata) |known| {
            assert(std.mem.eql(u8, &known.identity, &self.deps.classification.identity));
            if (try self.geometry.learnPreparedColumn(column, sections.len, known.bytes)) return;
        }
        self.geometry.learnConstants(column, sections);
    }

    /// The blocks of these sections changed, or of any if `changes` is null. Only a change in what
    /// they occlude costs anyone a flood.
    pub fn blocksChanged(self: *Floods, changes: ?*Change.Set) !void {
        const set = changes orelse {
            self.geometry.invalidate();
            if (self.enabled) for (self.sources, self.eyes, 0..) |*source, eye, index| {
                source.seen = false;
                if (eye.there and eye.hides) self.lose(index) else source.known = false;
            };
            return;
        };
        var occluding = false;
        var walk: Change.Walk = .init(set);
        while (walk.next()) |change| if (change.occlusion) {
            occluding = true;
            self.geometry.changed(change.section.world, self.deps.worlds.get(change.section.world).?.dimension.minimumSection(), change.bounds, self.enabled);
        };
        if (!self.enabled or !occluding) return;
        try self.relearn(set);
        // What could not be compared on relearn invalidates the views that may see it.
        self.geometry.settleChanges();
        for (self.sources, self.eyes, 0..) |source, eye, index| {
            if (source.origin) |origin| {
                const bounds = origin.bounds();
                walk = .init(set);
                const touched = while (walk.next()) |change| {
                    if (!change.occlusion or change.section.world != eye.world) continue;
                    const touches = for (0..3) |axis| {
                        if (change.bounds.minimum[axis] >= bounds.maximum[axis] or change.bounds.maximum[axis] <= bounds.minimum[axis]) break false;
                    } else true;
                    if (touches) break true;
                } else false;
                if (touched) self.lose(index);
            }
            if (eye.there and self.waitsFor(index)) self.wait(index);
        }
    }

    /// Learns the changed sections again from their blocks. A column the geometry holds no tile for
    /// is learned when a view needs it, from the blocks as they are then.
    fn relearn(self: *Floods, set: *Change.Set) !void {
        var window = chunks.ReadWindow(World.batch_max).init(self.deps.client);
        defer window.deinit();
        var sections: [World.batch_max]chunks.Section = undefined;
        var views: [World.batch_max]chunks.View = undefined;
        const capacity = @min(sections.len, self.deps.client.budget());
        var walk: Change.Walk = .init(set);
        var held: usize = 0;
        while (true) {
            const next = walk.next();
            if (next) |change| {
                const minimum = self.deps.worlds.get(change.section.world).?.dimension.minimumSection();
                if (change.occlusion and self.geometry.holds(.{ .world = change.section.world, .x = change.section.x, .z = change.section.z, .minimum = minimum })) {
                    sections[held] = change.section;
                    held += 1;
                }
                if (held < capacity) continue;
            }
            if (held != 0) try window.readMany(sections[0..held], views[0..held]);
            for (sections[0..held], views[0..held]) |section, view| {
                const dimension = self.deps.worlds.get(section.world).?.dimension;
                const offset = section.y - dimension.minimumSection();
                if (offset < 0 or offset >= dimension.sectionCount()) continue;
                self.geometry.learnSection(.{ .world = section.world, .x = section.x, .z = section.z, .minimum = dimension.minimumSection() }, dimension.sectionCount(), @intCast(offset), .fromChunk(view));
            }
            held = 0;
            if (next == null) return;
        }
    }

    /// Has the player's view looked over at the next pass. Who waits already keeps their place.
    fn wait(self: *Floods, index: usize) void {
        if (!self.waiting.contains(index)) {
            self.awaited += 1;
            self.sources[index].since = self.awaited;
            self.waiting.insert(index);
        }
        self.due.insert(index);
    }

    fn stopWaiting(self: *Floods, index: usize) void {
        self.waiting.remove(index);
        self.due.remove(index);
        self.sources[index].stalled = null;
        self.sources[index].unready = null;
    }

    /// Everyone whose view changed is looked over in the pass, whoever's flood is under way: a view
    /// that is ready, shared or kept is theirs at once, and the others' starts are found, for
    /// `flood` to take. Only starts whose sections must be read take turns, `maximum_reads` a pass,
    /// and one not ready is read again once a section finished generating. Answers whether anyone
    /// got a view or more is left to read.
    pub fn takeViews(self: *Floods, maximum_reads: usize) !bool {
        assert(maximum_reads > 0);
        if (self.due.count == 0) return false;
        const cpu = self.cpu.sources.start();
        defer cpu.end();
        const generated = self.deps.client.chunks.generation.version();
        var progressed = false;
        var reads: usize = 0;
        var cursor: usize = 0;
        while (cursor < self.due.count) {
            const index = self.due.indices[cursor];
            const view = self.eyes[index];
            const source = &self.sources[index];
            if (!view.there or !view.hides or (source.known and self.geometry.ready(index))) {
                self.stopWaiting(index);
                continue;
            }
            // Its flood is under way, and decides what comes next as it ends.
            if (self.geometry.active == index) {
                self.due.remove(index);
                continue;
            }
            if (self.shareView(index)) {
                progressed = true;
                continue;
            }
            const dimension = self.deps.worlds.get(view.world).?.dimension;
            if (source.origin == null or self.geometry.sourceInvalidated(index)) {
                const point = view.point;
                var required: [27]chunks.Section = undefined;
                const requirements = World.sourceRequirements(view.world, dimension.minimumSection(), dimension.sectionCount(), point, &required);
                const known = for (requirements) |section| {
                    if (!self.geometry.known(section, dimension.minimumSection(), dimension.sectionCount())) break false;
                } else true;
                if (!known) {
                    if (source.unready == generated) {
                        cursor += 1;
                        continue;
                    }
                    if (reads == maximum_reads) {
                        progressed = true;
                        cursor += 1;
                        continue;
                    }
                    reads += 1;
                }
                const turned_away = self.deps.client.turnedAway();
                _ = try self.learnSources(requirements, index);
                // Slow heads get rays from their head cell. Fast heads keep section-wide reuse.
                source.origin = self.geometry.narrowSource(view.world, dimension.minimumSection(), dimension.sectionCount(), point, source.pace.precision(), &self.starts[index]);
                if (source.origin == null) {
                    // A batch the cache had no room for is read again whatever finishes.
                    source.unready = if (self.deps.client.turnedAway() == turned_away) generated else null;
                    cursor += 1;
                    continue;
                }
                source.unready = null;
                source.stalled = null;
            }
            // A view edits left flooding as before keeps its masks, as a flood would decide them again.
            if (self.geometry.restoreSource(index, source.origin.?, dimension.minimumSection(), dimension.sectionCount(), self.radius(index))) {
                assert(self.giveView(index));
                progressed = true;
                continue;
            }
            self.due.remove(index);
        }
        return progressed;
    }

    /// Gives a waiting player a finished view from where their head is, their own or another's.
    fn shareView(self: *Floods, index: usize) bool {
        const view = self.eyes[index];
        const dimension = self.deps.worlds.get(view.world).?.dimension;
        if (!self.geometry.reuse(index, view.world, view.point, dimension.minimumSection(), dimension.sectionCount(), self.radius(index), self.sources[index].pace.precision())) return false;
        assert(self.giveView(index));
        return true;
    }

    /// Hands a player their view as it now stands. False when their head has left where it is from,
    /// and they wait on.
    fn giveView(self: *Floods, index: usize) bool {
        const view = self.eyes[index];
        const source = &self.sources[index];
        source.known = self.geometry.ready(index) and self.geometry.sourceSnapshot(index).supports(view.world, view.point);
        if (!source.known) {
            source.origin = null;
            self.wait(index);
            return false;
        }
        source.origin = self.geometry.sourceSnapshot(index);
        self.stopWaiting(index);
        source.seen = true;
        self.answered.insert(index);
        return true;
    }

    /// Whose flood goes next: one that can go on before one still waiting on what it named, a player
    /// without any view before one whose view is behind, then whoever waited longest.
    fn nextFlood(self: *Floods) ?struct { index: usize, waits: bool } {
        const kept = self.deps.lighting.tiles_kept.load(.acquire);
        const generated = self.deps.client.chunks.generation.version();
        const Turn = struct {
            waits: bool,
            seen: bool,
            since: u64,

            fn before(a: @This(), b: @This()) bool {
                if (a.waits != b.waits) return b.waits;
                if (a.seen != b.seen) return b.seen;
                return a.since < b.since;
            }
        };
        var best: ?usize = null;
        var first: Turn = undefined;
        for (self.waiting.values()) |index| {
            const source = &self.sources[index];
            if (index == self.geometry.active or self.due.contains(index)) continue;
            assert(source.origin != null);
            const turn: Turn = .{
                .waits = if (source.stalled) |stalled| stalled.kept == kept and stalled.generated == generated else false,
                .seen = source.seen,
                .since = source.since,
            };
            if (best != null and !turn.before(first)) continue;
            best = index;
            first = turn;
        }
        return .{ .index = best orelse return null, .waits = first.waits };
    }

    /// The floods of a pass, after its sends. One goes on whatever else the pass did, then more for
    /// as long as the rest of it took, `spent` nanoseconds, so floods and the rest each have half
    /// the thread at least while both have work. Answers whether any went on.
    pub fn run(self: *Floods, io: std.Io, maximum_batches: usize, spent: i96) !bool {
        const began = std.Io.Clock.now(.awake, io);
        var progressed = false;
        while (try self.flood(maximum_batches)) {
            progressed = true;
            if (began.durationTo(std.Io.Clock.now(.awake, io)).nanoseconds >= spent) break;
        }
        return progressed;
    }

    /// The radius a player's flood covers: what they must be shown, and as far as the open air
    /// around their head can lead.
    fn radius(self: *const Floods, index: usize) i32 {
        return self.eyes[index].radius + section_visibility_world.Source.horizon_padding;
    }

    /// Goes on with one flood, or begins the next. One that waits on what it named makes way for
    /// one that does not, and starts again after: what it learned stays. Answers whether a flood
    /// went on, so a pass that only did that is not idle.
    fn flood(self: *Floods, maximum_batches: usize) !bool {
        assert(maximum_batches > 0);
        if (!self.enabled) return false;
        const cpu = self.cpu.sources.start();
        defer cpu.end();
        // Nobody waits for it any more.
        if (self.geometry.active) |index| if (!self.waiting.contains(index)) self.geometry.setAside();
        if (self.floodWaits()) {
            const next = self.nextFlood() orelse return false;
            if (next.waits) return false;
            const stalled = self.stalled.?;
            const index = self.geometry.active.?;
            self.sources[index].stalled = .{ .kept = stalled.kept, .generated = stalled.generated };
            self.geometry.setAside();
            self.wait(index);
        }
        self.stalled = null;
        const index = self.geometry.active orelse begin: {
            const index = (self.nextFlood() orelse return false).index;
            const source = &self.sources[index];
            const dimension = self.deps.worlds.get(self.eyes[index].world).?.dimension;
            const timing = self.cpu.flood.start();
            defer timing.end();
            self.geometry.begin(index, source.origin.?, dimension.minimumSection(), dimension.sectionCount(), self.radius(index));
            source.origin = self.geometry.sourceSnapshot(index);
            source.stalled = null;
            // One from a head walled in within its section has ended already.
            break :begin index;
        };
        // What the flood learns is read, so the advances of a call bound it.
        for (0..maximum_batches) |batch| {
            if (self.geometry.active == null) break;
            const advanced = evaluate: {
                const timing = self.cpu.flood.start();
                defer timing.end();
                break :evaluate self.geometry.advance();
            };
            if (advanced.requests.len != 0) {
                const taken = @min(advanced.requests.len, chunks.classification.column_batch_max);
                // Counted before the read, so a frame kept or a section generated while it reads is
                // not missed.
                const kept = self.deps.lighting.tiles_kept.load(.acquire);
                const generated = self.deps.client.chunks.generation.version();
                const turned_away = self.deps.client.turnedAway();
                const learned = try self.learnTopologies(advanced.requests[0..taken], index);
                // Its tile is named, and memory asked for its frame too: an edit near it each tick
                // leaves the tile dirty, and a column memory holds the light of gets its frame from that.
                if (learned.waiting) |column| {
                    self.named = .{ .world = column.world, .at = .{ .x = @divFloor(column.x, warm_tile), .z = @divFloor(column.z, warm_tile) }, .priority = .{ .urgency = .occupied, .player = index }, .flood = true };
                    _ = self.deps.lighting.frameComing(column.world, column.x, column.z);
                }
                if (!learned.any) {
                    if (learned.waiting) |column| {
                        self.stalled = .{ .started = self.geometry.started, .world = column.world, .at = .{ .x = @divFloor(column.x, warm_tile), .z = @divFloor(column.z, warm_tile) }, .column = .{ .x = column.x, .z = column.z }, .kept = kept, .generated = generated };
                        // The producer has its tile to take: the pass that named it is not idle,
                        // and the next takes it rather than wait for the tick's end.
                        return true;
                    }
                    // Named nothing: a batch the cache had no room for, read again next pass.
                    assert(self.deps.client.turnedAway() != turned_away);
                    return batch != 0;
                }
            } else assert(advanced.progressed);
        }
        if (self.geometry.active != null) return true;
        if (self.giveView(index)) {
            // Everyone waiting from the same start has the same view.
            var cursor: usize = 0;
            while (cursor < self.waiting.count) {
                const waiting = self.waiting.indices[cursor];
                const view = self.eyes[waiting];
                if (!view.there or !self.shareView(waiting)) cursor += 1;
            }
        }
        return true;
    }

    /// A read of the flood that learned nothing: the flood by the count of those started, the tile
    /// it named and the column it waits on, and the tiles kept and generation's completions before
    /// it read.
    const Stall = struct { started: u64, world: u32, at: Position, column: Position, kept: u64, generated: u64 };

    /// The columns whose light prefix the flood's last read turned down: the flood by the count of
    /// those started, and the tiles kept before it read. A prefix is turned down for want of a frame
    /// kept for its blocks as they are, which only a frame kept ends, and every frame kept counts in
    /// `tiles_kept`. So a read of the same flood with none kept since reads the others alone, and a
    /// flood each generated section wakes does not read its whole batch's prefixes again each time.
    const TurnedDown = struct {
        started: u64 = 0,
        kept: u64 = 0,
        count: usize = 0,
        columns: [chunks.classification.column_batch_max]chunks.classification.Column = undefined,

        fn add(self: *TurnedDown, column: chunks.classification.Column) void {
            assert(self.count < self.columns.len);
            self.columns[self.count] = column;
            self.count += 1;
        }

        /// Looked for first where the same batch read again has it.
        fn contains(self: *const TurnedDown, column: chunks.classification.Column, index: usize) bool {
            if (index < self.count and std.meta.eql(self.columns[index], column)) return true;
            for (self.columns[0..self.count]) |turned| if (std.meta.eql(turned, column)) return true;
            return false;
        }
    };

    /// Whether the stalled flood still waits, skipping its reads. It reads again once its blocks
    /// change, which outdates it, a frame is kept anywhere, a section it found not ready finishes
    /// generating, or the producer lets its tile go, or memory its column: every way a column of
    /// its batch becomes readable. A section of its batch can finish generating long before the
    /// tile it named is kept, as that tile waits for its whole window and a solve, and forever
    /// while edits keep it dirty.
    pub fn floodWaits(self: *Floods) bool {
        const stalled = self.stalled orelse return false;
        return self.geometry.active != null and self.geometry.started == stalled.started and !self.geometry.outdated and
            self.deps.lighting.tiles_kept.load(.acquire) == stalled.kept and self.deps.client.chunks.generation.version() == stalled.generated and
            (self.holdsTile(stalled.world, stalled.at) or self.deps.lighting.frameAwaited(stalled.world, stalled.column.x, stalled.column.z));
    }

    /// Whether the producer still holds a tile: waiting for the flood, in hand, or its frames to
    /// come from light handed for it. One it lets go it kept, found current or lost with its world.
    pub fn holdsTile(self: *Floods, world: u32, at: Position) bool {
        if (self.named) |waiting| if (waiting.world == world and std.meta.eql(waiting.at, at)) return true;
        if (self.producing) |held| if (held.world == world and std.meta.eql(held.at, at)) return true;
        return self.deps.lighting.handedIn(world, at.x * warm_tile, at.z * warm_tile);
    }

    /// Learns the sections around a head from their records, or from their blocks.
    pub fn learnSources(self: *Floods, positions: []const chunks.Section, player: usize) !bool {
        assert(positions.len <= World.batch_max);
        if (positions.len == 0) return false;
        const capacity = self.deps.client.budget();
        assert(capacity > 0);
        var batch: [World.batch_max]chunks.Section = undefined;
        const reads = self.classification_requests;
        var count: usize = 0;
        var learned = false;
        const world = positions[0].world;
        const dimension = self.deps.worlds.get(world).?.dimension;
        for (positions) |section| {
            assert(section.world == world);
            if (self.geometry.known(section, dimension.minimumSection(), dimension.sectionCount())) continue;
            reads[count] = .{ .section = section, .result = &self.classifications[count], .prepared = &self.prepared_classifications[count] };
            count += 1;
        }
        if (count != 0) learned = try self.learnClassifications(reads[0..count]) or learned;
        count = 0;
        for (positions) |section| {
            if (self.geometry.known(section, dimension.minimumSection(), dimension.sectionCount())) continue;
            batch[count] = section;
            count += 1;
        }
        // The source's sections are read again until known: none waits on a tile.
        var unready: ?chunks.Section = null;
        var begin: usize = 0;
        while (begin < count) {
            const end = begin + @min(count - begin, capacity);
            learned = try self.learnPrepared(batch[begin..end], player, &unready) or learned;
            begin = end;
        }
        return learned;
    }

    /// What a batch of columns taught the geometry, and the first column it waits on the producer
    /// for: one never prepared, or whose blocks changed since it was and that the geometry knows
    /// nothing of, else one known in part whose other sections were not ready.
    const Learned = struct { any: bool, waiting: ?chunks.classification.Column = null };

    /// Learns columns from what is stored of them: the classification of the frame kept for their
    /// neighbourhood, else the records of their sections. Nothing is classified here. Sections an
    /// edit made unknown are learned from their blocks, as every edit is, and a column the
    /// geometry knows nothing of waits for its tile to be prepared.
    pub fn learnTopologies(self: *Floods, columns: []const chunks.classification.Column, player: usize) !Learned {
        assert(columns.len > 0 and columns.len <= chunks.classification.column_batch_max);
        const dimension = self.deps.worlds.get(columns[0].world).?.dimension;
        const minimum = dimension.minimumSection();
        const count = dimension.sectionCount();
        const capacity = self.deps.client.budget();
        var unresolved: [chunks.classification.column_batch_max]chunks.classification.Column = undefined;
        var unresolved_count: usize = 0;
        var learned = false;
        if (self.deps.lighting.classification != null) {
            // Counted before the read, as a prefix turned down stays so until a frame is kept.
            const kept = self.deps.lighting.tiles_kept.load(.acquire);
            const memo = &self.turned_down;
            const again = memo.started == self.geometry.started and memo.kept == kept;
            var requests: [chunks.classification.column_batch_max]chunks.Light.PrefixRequest = undefined;
            var snapshots: [chunks.classification.column_batch_max]chunks.Light.PrefixSnapshot = undefined;
            var read: [chunks.classification.column_batch_max]bool = undefined;
            var read_count: usize = 0;
            for (columns, read[0..columns.len], 0..) |column, *reading, index| {
                reading.* = !again or !memo.contains(column, index);
                if (!reading.*) continue;
                requests[read_count] = .{ .column = .{ .world = column.world, .x = column.x, .z = column.z }, .minimum = column.minimum, .count = column.count, .destination = &self.column_prefixes[read_count] };
                read_count += 1;
            }
            if (read_count != 0) try self.deps.chunks.lightPrefixes(requests[0..read_count], snapshots[0..read_count]);
            // The memo is read above only, so this read's columns take its place as they are judged.
            memo.* = .{ .started = self.geometry.started, .kept = kept };
            var next: usize = 0;
            for (columns, read[0..columns.len]) |column, reading| {
                const Outcome = enum { learned, declined, turned_down };
                const outcome: Outcome = outcome: {
                    if (!reading) break :outcome .turned_down;
                    const snapshot = snapshots[next];
                    const buffer = &self.column_prefixes[next];
                    next += 1;
                    if (!snapshot.clean) break :outcome .turned_down;
                    const length = snapshot.length orelse break :outcome .turned_down;
                    const prefix = try chunks.Light.Prefix.read(buffer[0..length]);
                    if (prefix.minimum != column.minimum or prefix.count != column.count or !std.mem.eql(u8, &prefix.rules, &self.deps.lighting.rules)) break :outcome .turned_down;
                    const metadata = prefix.metadata orelse break :outcome .turned_down;
                    if (!std.mem.eql(u8, &metadata.identity, &self.deps.classification.identity)) break :outcome .turned_down;
                    const accepted = try self.geometry.learnPreparedColumn(.{ .world = column.world, .x = column.x, .z = column.z, .minimum = column.minimum }, column.count, metadata.bytes);
                    break :outcome if (accepted) .learned else .declined;
                };
                if (outcome == .turned_down) memo.add(column);
                learned = learned or outcome == .learned;
                if (outcome != .learned) {
                    unresolved[unresolved_count] = column;
                    unresolved_count += 1;
                }
            }
            assert(next == read_count);
        } else {
            @memcpy(unresolved[0..columns.len], columns);
            unresolved_count = columns.len;
        }
        // An edit beside a column leaves its frame behind and its own records as they were.
        const summaries = self.column_summaries[0..unresolved_count];
        if (unresolved_count != 0) try self.deps.chunks.storedSummaries(unresolved[0..unresolved_count], summaries, self.geometry.properties, section_visibility_world.occluder_property);
        learned = apply: {
            const timing = self.cpu.metadata.start();
            defer timing.end();
            break :apply (try self.geometry.learnColumnTopology(unresolved[0..unresolved_count], summaries)) or learned;
        };
        var waiting: ?chunks.classification.Column = null;
        var unready: ?chunks.Section = null;
        var missing: [World.batch_max]chunks.Section = undefined;
        var missing_count: usize = 0;
        for (columns) |column| {
            assert(column.world == columns[0].world and column.minimum == minimum and column.count == count);
            const all: u32 = @truncate((@as(u64, 1) << @intCast(count)) - 1);
            const known = self.geometry.knownTopology(.{ .world = column.world, .x = column.x, .z = column.z, .minimum = minimum }, count);
            if (known == 0) {
                if (waiting == null) waiting = column;
                continue;
            }
            var unavailable = all & ~known;
            while (unavailable != 0) : (unavailable &= unavailable - 1) {
                missing[missing_count] = .{ .world = column.world, .x = column.x, .z = column.z, .y = minimum + @as(i32, @intCast(@ctz(unavailable))) };
                missing_count += 1;
                if (missing_count == capacity) {
                    learned = try self.learnPrepared(missing[0..missing_count], player, &unready) or learned;
                    missing_count = 0;
                }
            }
        }
        if (missing_count != 0) learned = try self.learnPrepared(missing[0..missing_count], player, &unready) or learned;
        // Sections generating for the player generate its tile's window, which the producer waits on.
        if (waiting == null) if (unready) |section| {
            waiting = .{ .world = section.world, .x = section.x, .z = section.z, .minimum = minimum, .count = columns[0].count };
        };
        return .{ .any = learned, .waiting = waiting };
    }

    fn learnClassifications(self: *Floods, reads: []const chunks.Chunks.ClassificationRequest) !bool {
        assert(reads.len <= World.batch_max);
        try self.deps.chunks.classify(reads, self.geometry.properties, section_visibility_world.occluder_property);
        const dimension = self.deps.worlds.get(reads[0].section.world).?.dimension;
        const cpu = self.cpu.metadata.start();
        defer cpu.end();
        return self.geometry.learnClassifications(reads, dimension.minimumSection(), dimension.sectionCount(), .source);
    }

    /// Learns sections from their blocks, loading or generating them for the player. The first not
    /// ready yet is kept in `unready` unless it holds one.
    fn learnPrepared(self: *Floods, positions: []const chunks.Section, player: usize, unready: *?chunks.Section) !bool {
        assert(positions.len > 0 and positions.len <= self.deps.client.budget());
        var leases: [World.batch_max]chunks.Lease = undefined;
        var requests: [World.batch_max]chunks.Chunks.Preparation = undefined;
        var ready: [World.batch_max]bool = undefined;
        for (positions, 0..) |_, index| requests[index] = .{ .sections = positions[index..][0..1], .leases = leases[index..][0..1], .priority = .{ .urgency = .occupied, .player = player } };
        try self.deps.client.prepareMany(requests[0..positions.len], ready[0..positions.len]);
        defer for (leases[0..positions.len], ready[0..positions.len]) |lease, complete| if (complete) lease.release();
        var learned = false;
        for (positions, leases[0..positions.len], ready[0..positions.len]) |position, lease, complete| {
            if (!complete) {
                if (unready.* == null) unready.* = position;
                continue;
            }
            const dimension = self.deps.worlds.get(position.world).?.dimension;
            const view = lease.view();
            self.geometry.learnSection(.{ .world = position.world, .x = position.x, .z = position.z, .minimum = dimension.minimumSection() }, dimension.sectionCount(), @intCast(position.y - dimension.minimumSection()), .fromChunk(view));
            learned = true;
        }
        return learned;
    }
};
