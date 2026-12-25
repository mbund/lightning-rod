//! What is made ready for the tick, beside it: the frames of the columns it asks for, read from what
//! is stored or made first, and what each player's head can see. The tick asks and is answered once a
//! tick, all of it at once. It never waits, and nothing here knows who is sent what.

const std = @import("std");
const chunks = @import("chunks");
const metrics = @import("metrics");
const sessions = @import("sessions");
const worlds = @import("worlds");
const lightning_rod = @import("lightning_rod");
const geometry_bounds = @import("occlusion").bounds;
const chunk_horizon = @import("occlusion").chunk_horizon;
const section_visibility_world = @import("occlusion").section_visibility_world;
const section_views = @import("lighting").section_views;
const chunk_encoding = @import("chunk_encoding.zig");
const lighting = @import("lighting.zig");
const memory_light = @import("memory_light.zig");
const floods = @import("floods.zig");
const BlockProperties = @import("block_properties").BlockProperties;

const assert = std.debug.assert;
const parcel = sessions.parcel;
const Position = chunk_horizon.Position;
const Change = floods.Change;
const Eye = floods.Eye;
const IndexSet = lightning_rod.system.IndexSet;
const Reserved = lightning_rod.system.Reserved;
const sections_max = section_views.maximum_sections;
/// Columns a side of the storage tiles frames are made by.
const tile_side = section_views.tile;

/// A column whose frame the tick wants, to be answered in its slot.
pub const Ask = struct {
    slot: u32,
    world: u32,
    x: i32,
    z: i32,
    /// Who wants it first, for whom what is missing is generated.
    player: u32,
    /// A frame whose light trails its blocks will not do: no light of them is in memory.
    lit: bool,
};

/// A column's frame as it arrives, and what of it whoever chooses reads.
pub const Frame = struct {
    state: State,
    /// What its bytes lie in, with those of others. The tick lent it, and lets go of it.
    block: *parcel.Block,
    bytes: parcel.Span,
    entities: parcel.Span,
    /// Sections of its column, from the lowest.
    count: u8,
    /// Its light is of blocks an edit beside has changed since. Goes with step 16 of the one-way
    /// design, which keeps no such frames.
    trailing: bool,
    /// Sections of air with nothing but air above, and those of stone alone.
    sky: u32,
    stone: u32,
    /// Its light sections: the version they are of, none once some were made again, those not dark,
    /// and those at the top a client lights the same with nothing sent.
    light_version: ?u64,
    light: [2]u32,
    light_top: u32,
    /// Sections whose biomes are known, of the column and those about it, and the first biome of each.
    biomes: [9]u32,
    biome: [9][sections_max]u16,

    pub const State = enum {
        ready,
        /// Its world is gone, or nobody wanted it any more.
        none,
        /// Its block entities alone are more than a client takes.
        too_large,
    };
};

/// What a player's head sees, by the last flood from it, whole or as far as it got.
pub const Answer = struct {
    /// Where the flood is from. It holds while the head is where this supports it.
    source: section_visibility_world.Source = undefined,
    /// The columns it covers, a square's rows about the center. None before the first.
    center: Position = .{ .x = 0, .z = 0 },
    radius: i32 = -1,
    /// The flood ended: every column is decided.
    whole: bool = false,
    masks: []u32,
    /// The sections it stops in, for the debug view.
    frontier: []u32,
    decided: std.DynamicBitSetUnmanaged,

    fn init(allocator: std.mem.Allocator, side: usize) !Answer {
        return .{
            .masks = try Reserved(u32).places(allocator, side * side),
            .frontier = try Reserved(u32).places(allocator, side * side),
            .decided = try .initEmpty(allocator, side * side),
        };
    }

    /// Whether it says what is seen from a point.
    pub fn holds(self: *const Answer, world: u32, eye: [3]i32) bool {
        if (self.radius < 0) return false;
        return if (self.whole) self.source.supports(world, eye) else self.source.section.world == world;
    }

    /// Where a column lies in it, none if nothing is decided there.
    pub fn at(self: *const Answer, column: Position) ?usize {
        if (self.radius < 0 or !chunk_horizon.contains(self.radius, self.center, column)) return null;
        const side: usize = @intCast(2 * self.radius + 1);
        const index = @as(usize, @intCast(column.z - self.center.z + self.radius)) * side + @as(usize, @intCast(column.x - self.center.x + self.radius));
        return if (self.whole or self.decided.isSet(index)) index else null;
    }
};

pub const Preparing = struct {
    pub const Configuration = struct {
        /// Sections read at once to learn occlusion geometry, generation it waits for included.
        chunk_sections: usize = section_visibility_world.World.batch_max,
        occlusion: bool = true,
        /// Memory the sections changed between two passes are kept in, two sets of them, an owner's
        /// budget: with none left, every view is looked at again, as if all had changed.
        geometry_memory: usize = 4 * 1024 * 1024,
    };

    pub const Dependencies = struct {
        metrics: *metrics.Registry,
        chunks: *chunks.Chunks,
        sessions: *sessions.Service,
        worlds: *worlds.Worlds,
        lighting: *lighting.Lighting,
        blocks: *BlockProperties,
    };

    const read_max = lighting.Lighting.delivery_batch_max;
    /// Blocks lent at once: one filled while the one before is handed back.
    pub const lent_max = 2;

    /// What the tick and this thread hand each other, all of it under `mutex`, held for no more than
    /// a copy.
    const Exchange = struct {
        mutex: std.Io.Mutex = .init,
        asks: []Ask,
        ask_count: usize = 0,
        landed: []u32,
        landed_count: usize = 0,
        /// By player, where they look from now, and whether they came anew since it was taken.
        eyes: []Eye,
        anew: []bool,
        eyes_changed: IndexSet,
        answers: []Answer,
        answered: IndexSet,
        changes: Changes,
        /// Empty blocks the tick lent, and those handed back, nothing more being put in them.
        lent: [lent_max]*parcel.Block = undefined,
        lent_count: usize = 0,
        sealed: [lent_max]*parcel.Block = undefined,
        sealed_count: usize = 0,
        /// Something was handed to this thread since it last looked.
        told: bool = true,
    };

    /// The sections whose blocks changed, two sets in one pool: the tick adds to the one it writes
    /// while this thread reads the other, which the tick empties once it is done with. It is taken
    /// whole, when the one before is empty.
    const Changes = struct {
        pool: chunks.section_tables.Pages.Pool,
        sets: [2]Change.Set,
        writing: u1 = 0,
        reading: enum { idle, reading, done } = .idle,
        any: bool = false,
        /// The set written ran out of memory: it is taken as if every section changed.
        overflow: bool = false,

        fn release(self: *Changes) void {
            if (self.reading != .done) return;
            self.sets[self.writing ^ 1].clear();
            self.reading = .idle;
        }

        fn add(self: *Changes, section: chunks.Section, bounds: geometry_bounds.Box) void {
            self.release();
            self.any = true;
            // Past its memory, everything is looked at again, so nothing more needs keeping.
            if (self.overflow) return;
            const found = self.sets[self.writing].getOrAdd(Change.key(section)) catch {
                self.overflow = true;
                return;
            };
            if (!found.existing) {
                found.value.* = .{ .bounds = bounds, .occlusion = true };
                return;
            }
            const known = &found.value.bounds;
            for (0..3) |axis| {
                known.minimum[axis] = @min(known.minimum[axis], bounds.minimum[axis]);
                known.maximum[axis] = @max(known.maximum[axis], bounds.maximum[axis]);
            }
        }

        const Taken = struct { set: *Change.Set, overflow: bool };

        fn take(self: *Changes) ?Taken {
            if (!self.any or self.reading != .idle) return null;
            const taken: Taken = .{ .set = &self.sets[self.writing], .overflow = self.overflow };
            self.any = false;
            self.overflow = false;
            self.reading = .reading;
            self.writing ^= 1;
            return taken;
        }
    };

    /// An ask with no current frame to answer it: what makes one, and when it is read again.
    const Parked = struct {
        ask: Ask,
        /// Made from light in memory, as a tick ends, or else with its tile.
        memory: bool,
        /// Generation's completions as its tile was last found to be generated still.
        generating: ?u64 = null,
    };

    deps: Dependencies,
    config: Configuration,
    io: std.Io,
    bell: *lightning_rod.system.loop.Bell,
    exchange: Exchange,
    /// Ticks ended, each once what it changed is in the store.
    ticks: std.atomic.Value(u64) = .init(0),
    frames: []Frame,
    /// By slot, whether anyone wants its column still. Written by the tick.
    wanted: []std.atomic.Value(bool),
    floods: floods.Floods,
    /// Asks to read still, and how many were read ever. The tick asks for more by both.
    queued: std.atomic.Value(usize) = .init(0),
    dealt: std.atomic.Value(u64) = .init(0),
    dealt_before: u64 = 0,
    /// Asks to read, in the order they came, and those that wait for a frame to be made.
    reading: []Ask,
    reading_first: usize = 0,
    reading_count: usize = 0,
    parked: []Parked,
    parked_count: usize = 0,
    /// Whose turn it is to have a tile made, and the player whose ask last had one.
    turn: Turn = .ticking,
    served: usize = 0,
    /// How long the last tile took to solve and keep, in nanoseconds.
    tile_time: i96 = 0,
    /// The ticks ended and frames settled as those parked on light in memory were last looked at.
    looked: [2]u64 = .{ 0, 0 },
    /// The columns whose frames light in memory has on their way.
    awaited: []memory_light.Key,
    eyes: []Eye,
    anew: []bool,
    changed: IndexSet,
    /// Being filled, then swapped with the one the tick reads.
    answer: Answer,
    /// Who was last given an answer of a flood under way.
    partial: ?usize = null,
    entity_data: chunk_encoding.BlockEntityData,
    /// The block frames are put in, what it has room for still, and the ticks ended as its first was.
    filling: ?*parcel.Block = null,
    room: usize = 0,
    filled_since: ?u64 = null,
    metadata: [sections_max]section_views.Section = undefined,
    /// How long the other steps took since the last, in nanoseconds: its floods may take as long.
    spent: i96 = 0,
    reads: metrics.Counter,
    misses: metrics.Counter,
    cpu: metrics.Timer,

    /// `slots` is how many columns may be asked for at once, `radius` how far any eye must cover.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies, players: usize, slots: usize, radius: i32) !Preparing {
        if (config.chunk_sections < 24 or config.chunk_sections > section_visibility_world.World.batch_max) return error.InvalidConfiguration;
        if (config.geometry_memory < 4 * chunks.section_tables.Pages.page_bytes) return error.InvalidConfiguration;
        const client = try deps.chunks.client(.{ .name = "streaming", .sections = config.chunk_sections });
        // A column's groups from bottom to top, wherever in a group its lowest section lies.
        const group_side: usize = deps.chunks.storageGroup(.{ .world = 0, .x = 0, .y = 0, .z = 0 }).side;
        try deps.chunks.reserveGroups(allocator, (sections_max + 2 * (group_side - 1)) / group_side);
        const classification = try prepareMetadata(allocator, deps.chunks);
        if (config.occlusion) deps.lighting.includeClassification(classification);
        const view_side: usize = @intCast(2 * radius + 1);
        const answers = try initAnswers(allocator, players, radius);
        const wanted = try Reserved(std.atomic.Value(bool)).places(allocator, slots);
        const self: Preparing = .{
            .deps = deps,
            .config = config,
            .io = io,
            .bell = deps.chunks.ready(),
            .exchange = .{
                .asks = try Reserved(Ask).places(allocator, slots),
                .landed = try Reserved(u32).places(allocator, slots),
                .eyes = try allocator.alloc(Eye, players),
                .anew = try allocator.alloc(bool, players),
                .eyes_changed = try .init(allocator, players),
                .answers = answers,
                .answered = try .init(allocator, players),
                .changes = .{ .pool = try .init(allocator, config.geometry_memory), .sets = undefined },
            },
            .frames = try Reserved(Frame).places(allocator, slots),
            .wanted = wanted,
            .floods = try .init(allocator, .{ .metrics = deps.metrics, .chunks = deps.chunks, .worlds = deps.worlds, .lighting = deps.lighting, .client = client, .classification = classification }, players, config.occlusion, view_side),
            .reading = try Reserved(Ask).places(allocator, slots),
            .parked = try Reserved(Parked).places(allocator, slots),
            .awaited = try allocator.alloc(memory_light.Key, deps.lighting.framesAwaitedCapacity()),
            .eyes = try allocator.alloc(Eye, players),
            .anew = try allocator.alloc(bool, players),
            .changed = try .init(allocator, players),
            .answer = (try initAnswers(allocator, 1, radius))[0],
            .entity_data = try .init(allocator, deps.chunks, deps.blocks),
            .reads = try deps.metrics.counter(.{ .name = "preparing.reads", .description = "Frames read for the tick" }),
            .misses = try deps.metrics.counter(.{ .name = "preparing.misses", .description = "Columns asked for with no current frame" }),
            .cpu = try deps.metrics.timer(.{ .name = "preparing.cpu", .description = "A step of reading frames and flooding", .clock = .thread_cpu }),
        };
        @memset(self.exchange.eyes, .{});
        @memset(self.exchange.anew, false);
        return self;
    }

    /// Answers none of which says anything yet, for eyes that see so far.
    pub fn initAnswers(allocator: std.mem.Allocator, count: usize, radius: i32) ![]Answer {
        const answers = try allocator.alloc(Answer, count);
        const side: usize = @intCast(2 * radius + 1);
        for (answers) |*answer| answer.* = try .init(allocator, side + 2 * section_visibility_world.Source.horizon_padding);
        return answers;
    }

    /// Bytes a block lent has: the largest column there is, so one always takes a frame at least.
    pub fn blockBytes(blocks: *const BlockProperties) usize {
        return chunks.Light.maximum_bytes + if (blocks.data_max == 0) @as(usize, 0) else chunk_encoding.BlockEntityData.bytes_max;
    }

    /// The sets hold on to the pool where it lies, so this comes once it does.
    pub fn settle(self: *Preparing, allocator: std.mem.Allocator) !void {
        for (&self.exchange.changes.sets) |*set| set.* = try .init(allocator, &self.exchange.changes.pool);
    }

    pub fn prepareMetadata(allocator: std.mem.Allocator, terrain: *chunks.Chunks) !*const chunks.classification.Index {
        const properties = try section_visibility_world.World.createProperties(allocator);
        const registered = terrain.registerClassification(allocator, properties, section_visibility_world.occluder_property, section_visibility_world.prepared_codec) catch |err| {
            allocator.free(properties);
            return err;
        };
        if (registered.properties.ptr != properties.ptr) allocator.free(properties);
        return registered;
    }

    // The tick's side.

    /// What a tick asks for and tells, handed over at once.
    pub fn tell(self: *Preparing, asks: []const Ask) void {
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        defer exchange.mutex.unlock(self.io);
        if (asks.len == 0) return;
        @memcpy(exchange.asks[exchange.ask_count..][0..asks.len], asks);
        exchange.ask_count += asks.len;
        _ = self.queued.fetchAdd(asks.len, .monotonic);
        exchange.told = true;
    }

    /// The tick's, once a tick. How many more columns to ask for: with those not read yet, twice what
    /// was read since the last tick, or a batch. So this thread never runs out before the next, and what
    /// is asked for is chosen as late as can be, by where players are then. The asks `given_up` cost no
    /// read, so they leave their room to others at once.
    pub fn takesMore(self: *Preparing, given_up: usize) usize {
        const dealt = self.dealt.load(.monotonic);
        const since: usize = @intCast(dealt - self.dealt_before);
        self.dealt_before = dealt;
        return @max(read_max, 2 * since) -| (self.queued.load(.monotonic) -| given_up);
    }

    /// An empty block to put frames in.
    pub fn lend(self: *Preparing, block: *parcel.Block) void {
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        defer exchange.mutex.unlock(self.io);
        exchange.lent[exchange.lent_count] = block;
        exchange.lent_count += 1;
        exchange.told = true;
    }

    /// Where players look from, each by its index.
    pub fn look(self: *Preparing, players: []const u32, eyes: []const Eye, anew: []const bool) void {
        if (players.len == 0) return;
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        defer exchange.mutex.unlock(self.io);
        for (players, eyes, anew) |player, eye, came| {
            exchange.eyes[player] = eye;
            exchange.anew[player] = exchange.anew[player] or came;
            exchange.eyes_changed.insert(player);
            // Of the player who had the slot, or of another world.
            if (came) exchange.answers[player].radius = -1;
        }
        exchange.told = true;
    }

    pub const Answered = struct { landed: []u32, sealed: []*parcel.Block };

    /// The slots answered since, copied to `landed`, the players whose answers are new, theirs swapped
    /// with `answers`, and the blocks nothing more is put in.
    pub fn take(self: *Preparing, landed: []u32, sealed: *[lent_max]*parcel.Block, answers: []Answer, answered: *IndexSet) Answered {
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        defer exchange.mutex.unlock(self.io);
        const count = exchange.landed_count;
        @memcpy(landed[0..count], exchange.landed[0..count]);
        exchange.landed_count = 0;
        answered.clear();
        for (exchange.answered.values()) |player| {
            std.mem.swap(Answer, &answers[player], &exchange.answers[player]);
            answered.insert(player);
        }
        exchange.answered.clear();
        const blocks = exchange.sealed_count;
        @memcpy(sealed[0..blocks], exchange.sealed[0..blocks]);
        exchange.sealed_count = 0;
        return .{ .landed = landed[0..count], .sealed = sealed[0..blocks] };
    }

    /// Simulation thread, as an edit changes what blocks of a section occlude.
    pub fn blocksChanged(self: *Preparing, section: chunks.Section, edits: []const chunks.BlockEdit, previous: []const u16) void {
        // Fixed once it is built, so it is read from here as it is there.
        const properties = self.floods.geometry.properties;
        for (edits, previous) |edit, old| {
            if (properties[edit.state] != properties[old]) break;
        } else return;
        const bounds = Change.boundsFor(section, edits) orelse return;
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        defer exchange.mutex.unlock(self.io);
        exchange.changes.add(section, bounds);
        exchange.told = true;
    }

    /// A tick ended, and what it changed is in the store. Whether this thread has work for it.
    pub fn endTick(self: *Preparing) void {
        _ = self.ticks.fetchAdd(1, .release);
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        exchange.changes.release();
        const told = exchange.told;
        exchange.mutex.unlock(self.io);
        // Those parked on light in memory are answered as a tick ends, so this thread looks whenever
        // light in memory is not idle.
        if (told or !self.deps.lighting.memoryIdle()) self.bell.set(self.io);
    }

    // This thread's.

    fn takeTold(self: *Preparing) !bool {
        const exchange = &self.exchange;
        var taken: ?Changes.Taken = null;
        {
            exchange.mutex.lockUncancelable(self.io);
            defer exchange.mutex.unlock(self.io);
            if (!exchange.told) return false;
            // A set still read is emptied as the tick ends, and this one taken after.
            taken = exchange.changes.take();
            exchange.told = exchange.changes.any;
            for (exchange.asks[0..exchange.ask_count]) |ask| self.read(ask);
            exchange.ask_count = 0;
            for (exchange.eyes_changed.values()) |player| {
                self.eyes[player] = exchange.eyes[player];
                self.anew[player] = exchange.anew[player];
                exchange.anew[player] = false;
                self.changed.insert(player);
            }
            exchange.eyes_changed.clear();
        }
        for (self.changed.values()) |player| {
            const eye = self.eyes[player];
            if (self.anew[player]) self.floods.unseen(player);
            self.floods.look(player, eye, self.anew[player]);
            if (!eye.there) self.floods.gone(player);
        }
        self.changed.clear();
        if (taken) |changes| {
            try self.floods.blocksChanged(if (changes.overflow) null else changes.set);
            exchange.mutex.lockUncancelable(self.io);
            exchange.changes.reading = .done;
            exchange.mutex.unlock(self.io);
        }
        return true;
    }

    fn read(self: *Preparing, ask: Ask) void {
        assert(self.reading_count < self.reading.len);
        self.reading[(self.reading_first + self.reading_count) % self.reading.len] = ask;
        self.reading_count += 1;
    }

    /// One parked is read again.
    fn unpark(self: *Preparing, ask: Ask) void {
        _ = self.queued.fetchAdd(1, .monotonic);
        self.read(ask);
    }

    fn land(self: *Preparing, slots: []const u32) void {
        if (slots.len == 0) return;
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        defer exchange.mutex.unlock(self.io);
        @memcpy(exchange.landed[exchange.landed_count..][0..slots.len], slots);
        exchange.landed_count += slots.len;
    }

    /// Those parked on the tile the producer held are read again: it was made, or let go.
    fn releaseTile(self: *Preparing, world: u32, at: Position) void {
        var kept: usize = 0;
        for (self.parked[0..self.parked_count]) |entry| {
            if (!entry.memory and entry.ask.world == world and std.meta.eql(tileOf(entry.ask), at)) {
                self.unpark(entry.ask);
                continue;
            }
            self.parked[kept] = entry;
            kept += 1;
        }
        self.parked_count = kept;
    }

    /// Those parked on light in memory that has answered are read again. It answers as a tick ends, or
    /// as light it handed is let go, whether a frame was kept of it or not.
    fn releaseMemory(self: *Preparing) void {
        const now: [2]u64 = .{ self.ticks.load(.acquire), self.deps.lighting.framesSettled() };
        if (std.mem.eql(u64, &now, &self.looked)) return;
        self.looked = now;
        const awaited = self.deps.lighting.framesAwaited(self.awaited);
        var kept: usize = 0;
        for (self.parked[0..self.parked_count]) |entry| {
            const key: memory_light.Key = .{ .world = entry.ask.world, .x = entry.ask.x, .z = entry.ask.z };
            if (entry.memory and std.sort.binarySearch(memory_light.Key, awaited, key, memory_light.Key.order) == null) {
                self.unpark(entry.ask);
                continue;
            }
            self.parked[kept] = entry;
            kept += 1;
        }
        self.parked_count = kept;
    }

    /// No tile is made for those nobody wants any more: they are read, which answers them.
    fn releaseUnwanted(self: *Preparing) void {
        var kept: usize = 0;
        for (self.parked[0..self.parked_count]) |entry| {
            if (!self.wanted[entry.ask.slot].load(.acquire)) {
                self.unpark(entry.ask);
                continue;
            }
            self.parked[kept] = entry;
            kept += 1;
        }
        self.parked_count = kept;
    }

    fn tileOf(ask: Ask) Position {
        return .{ .x = @divFloor(ask.x, tile_side), .z = @divFloor(ask.z, tile_side) };
    }

    /// The producer's steps, each on its own so a tick may come between them: a tile's window
    /// copied, or the blocks around a column whose light was handed, then the tile solved, then
    /// the frames kept.
    pub const Produce = enum { copy, solve, publish };

    /// Whether the step did anything.
    pub fn produce(self: *Preparing, stage: Produce) !bool {
        const cpu = self.cpu.start();
        defer cpu.end();
        if (!self.deps.chunks.ownsCurrentThread()) return error.InvalidChunkOwner;
        const began = std.Io.Clock.now(.awake, self.io);
        return switch (stage) {
            .copy => try self.copy(),
            // Copied and solved is not yet made: the frames are kept, or not, by the publish after.
            .solve => solve: {
                if (try self.deps.lighting.solveTile()) self.tile_time = began.durationTo(std.Io.Clock.now(.awake, self.io)).nanoseconds;
                break :solve false;
            },
            .publish => publish: {
                const tile = self.deps.lighting.held != null;
                defer if (tile) {
                    self.tile_time += began.durationTo(std.Io.Clock.now(.awake, self.io)).nanoseconds;
                };
                break :publish try self.publishHeld();
            },
        };
    }

    /// The first step: what the window is to hold next, so a stored world is only read: nothing is
    /// made or checked ahead of a read. Frames somebody waits for made from light the tick handed
    /// come first, for as long as a tile takes: they cost no solve, and a tile they are of is left for
    /// them meanwhile. Then a tile, in turn of a column the tick waits on for light, of the flood and of
    /// the columns asked for. Only while no tile is waited for, one frame at a time, those of columns
    /// that went from memory: one that never gets its turn is solved when next needed. One tile is in
    /// hand at a time, as the solver has one window, unless part of its window is being generated:
    /// generation goes on without it. Whether it finished anything: what it copied is finished by the
    /// publish.
    fn copy(self: *Preparing) !bool {
        // What the window holds is made first.
        if (self.deps.lighting.held != null) return false;
        // Frames of light have as long as the last tile took, and one at the least, so a tile goes on in
        // every pass however fast more light comes, and a pass is short enough to hear the next tick.
        const began = std.Io.Clock.now(.awake, self.io);
        var made = false;
        while (true) {
            switch (try self.deps.lighting.copyHanded(false)) {
                .none, .waiting => break,
                .dropped => made = true,
                // One whose blocks around wait to be written is handed again once they are.
                .copied => if (try self.publishHeld()) {
                    made = true;
                } else break,
            }
            if (began.durationTo(std.Io.Clock.now(.awake, self.io)).nanoseconds > self.tile_time) break;
        }
        if (self.floods.producing == null) self.floods.producing = try self.nextTile() orelse return switch (try self.deps.lighting.copyHanded(true)) {
            .none, .waiting => made,
            .dropped => true,
            .copied => try self.publishHeld() or made,
        };
        const held = self.floods.producing.?;
        const world = self.deps.worlds.get(held.world) orelse {
            self.letGoProducing();
            return true;
        };
        const x = held.at.x * tile_side;
        const z = held.at.z * tile_side;
        // Its frames come from light the tick handed.
        if (self.deps.lighting.askHandedIn(held.world, x, z)) {
            self.letGoProducing();
            return true;
        }
        const status = (try self.deps.lighting.copyTile(held.world, x, z, world.dimension, held.priority)) orelse return made;
        switch (status) {
            // Its window still loads: the same tile again.
            .pending => return made,
            // Made since it was missed, or its frames are current again once its window is written.
            .kept => {
                self.letGoProducing();
                return true;
            },
            // Generation goes on without it. A stalled flood waits while its tile is held, and so do
            // those parked on it: each is tried again once generation did more.
            .generating => {
                if (held.flood and self.floods.named == null) self.floods.named = held;
                const generated = self.deps.chunks.generation.version();
                for (self.parked[0..self.parked_count]) |*entry| {
                    if (!entry.memory and entry.ask.world == held.world and std.meta.eql(tileOf(entry.ask), held.at)) entry.generating = generated;
                }
                self.floods.producing = null;
                return true;
            },
            .dirty => unreachable,
        }
    }

    /// Those who wait for tiles, one tile each in turn: none puts off another by asking for more.
    const Turn = enum { ticking, flood, asks };

    fn nextTile(self: *Preparing) !?floods.Producing {
        for (std.enums.values(Turn)) |_| {
            const turn = self.turn;
            self.turn = switch (turn) {
                .ticking => .flood,
                .flood => .asks,
                .asks => .ticking,
            };
            switch (turn) {
                .ticking => if (try self.deps.lighting.waitingTile()) |column|
                    return .{ .world = column.world, .at = .{ .x = @divFloor(column.x, tile_side), .z = @divFloor(column.z, tile_side) }, .priority = .{ .urgency = .occupied } },
                .flood => if (self.floods.named) |named| if (!try self.deps.lighting.windowGenerating(named.world, named.at.x * tile_side, named.at.z * tile_side)) {
                    self.floods.named = null;
                    return named;
                },
                .asks => {
                    self.releaseUnwanted();
                    const ask = self.askedTile() orelse continue;
                    self.served = ask.player;
                    return .{ .world = ask.world, .at = tileOf(ask), .priority = .{ .player = ask.player } };
                },
            }
        }
        return null;
    }

    /// Of the asks parked on tiles, the nearest of the player whose turn it is.
    pub fn askedTile(self: *const Preparing) ?Ask {
        const generated = self.deps.chunks.generation.version();
        var best: ?Ask = null;
        var least: [2]u64 = undefined;
        for (self.parked[0..self.parked_count]) |entry| {
            if (entry.memory or entry.generating == generated) continue;
            const center = self.eyes[entry.ask.player].center;
            const x: i64 = entry.ask.x - center.x;
            const z: i64 = entry.ask.z - center.z;
            const rank: [2]u64 = .{ (entry.ask.player + self.eyes.len - self.served - 1) % self.eyes.len, @intCast(x * x + z * z) };
            if (best != null and std.mem.order(u64, &rank, &least) != .lt) continue;
            best = entry.ask;
            least = rank;
        }
        return best;
    }

    /// The last step: the frames made of what the window held kept.
    fn publishHeld(self: *Preparing) !bool {
        const published = (try self.deps.lighting.publishHeld()) orelse return false;
        switch (published) {
            // Its frames were made, unless something around it waits to be written.
            .handed => |done| return done != null,
            .tile => |status| switch (status) {
                .kept => {
                    self.letGoProducing();
                    return true;
                },
                // An edit came while it was made: the same tile again.
                .dirty => return false,
                .pending, .generating => unreachable,
            },
        }
    }

    /// The producer is done with its tile, whatever became of it.
    fn letGoProducing(self: *Preparing) void {
        const held = self.floods.producing.?;
        self.floods.producing = null;
        self.releaseTile(held.world, held.at);
    }

    /// Takes what the tick told, reads frames for it and floods for as long as the rest took.
    /// Whether it did anything.
    pub fn prepare(self: *Preparing) !bool {
        const began = std.Io.Clock.now(.awake, self.io);
        const cpu = self.cpu.start();
        defer cpu.end();
        defer self.floods.report();
        if (!self.deps.chunks.ownsCurrentThread()) return error.InvalidChunkOwner;
        // A stopping service takes no output, so what is made for it would be wasted.
        if (self.deps.sessions.stopped()) return false;
        var progressed = try self.takeTold();
        self.releaseMemory();
        // One that holds frames goes back once a tick has ended.
        if (self.filled_since) |since| if (since != self.ticks.load(.acquire)) self.seal();
        progressed = try self.readFrames() or progressed;
        progressed = try self.floods.takeViews(read_max) or progressed;
        self.answerAll();
        const flooded = try self.floods.run(self.io, read_max, self.spent + began.durationTo(std.Io.Clock.now(.awake, self.io)).nanoseconds);
        self.spent = 0;
        self.answerAll();
        return progressed or flooded;
    }

    /// Whether there is a block to put frames in.
    fn blockToFill(self: *Preparing) bool {
        if (self.filling != null) return true;
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        defer exchange.mutex.unlock(self.io);
        if (exchange.lent_count == 0) return false;
        exchange.lent_count -= 1;
        self.filling = exchange.lent[exchange.lent_count];
        self.room = blockBytes(self.deps.blocks);
        return true;
    }

    fn seal(self: *Preparing) void {
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        defer exchange.mutex.unlock(self.io);
        exchange.sealed[exchange.sealed_count] = self.filling.?;
        exchange.sealed_count += 1;
        self.filling = null;
        self.filled_since = null;
    }

    /// Reads a batch of the columns asked for, those with no current frame parked until one is made.
    /// Whether any was answered or parked. With no block lent, they wait in their order.
    fn readFrames(self: *Preparing) !bool {
        if (self.reading_count == 0 or !self.blockToFill()) return false;
        var batch: [read_max]Ask = undefined;
        var deliveries: [read_max]lighting.Lighting.Delivery = undefined;
        var gone: [read_max]u32 = undefined;
        var gone_count: usize = 0;
        var count: usize = 0;
        const parked = self.parked_count;
        // Those nobody wants cost no read, so none that is wanted waits behind them.
        for (0..self.reading_count) |_| {
            if (count == batch.len) break;
            if (gone_count == gone.len) {
                self.land(&gone);
                self.deal(gone_count);
                gone_count = 0;
            }
            const ask = self.reading[self.reading_first];
            self.reading_first = (self.reading_first + 1) % self.reading.len;
            self.reading_count -= 1;
            const world = self.deps.worlds.get(ask.world);
            if (world == null or !self.wanted[ask.slot].load(.acquire)) {
                self.frames[ask.slot].state = .none;
                gone[gone_count] = ask.slot;
                gone_count += 1;
                continue;
            }
            // Asked for again as its first slot was given up on its way: each column once a batch.
            const twice = for (batch[0..count]) |other| {
                if (other.world == ask.world and other.x == ask.x and other.z == ask.z) break true;
            } else false;
            if (twice) {
                self.read(ask);
                continue;
            }
            batch[count] = ask;
            deliveries[count] = .{ .world = ask.world, .x = ask.x, .z = ask.z, .dimension = world.?.dimension };
            count += 1;
        }
        self.land(gone[0..gone_count]);
        self.deal(gone_count);
        if (count == 0) return true;
        try self.deps.lighting.readFrames(deliveries[0..count]);
        const block = self.filling.?;
        const blocks = &self.deps.sessions.log.frames;
        var full = false;
        var landed: [read_max]u32 = undefined;
        var landed_count: usize = 0;
        for (batch[0..count], deliveries[0..count], 0..) |ask, delivery, index| {
            const view = switch (self.deps.lighting.frameRead(index)) {
                .ready => |view| view,
                // The rest of the batch filled the room of the read.
                .reading => {
                    self.read(ask);
                    continue;
                },
                .missing => {
                    self.park(ask);
                    continue;
                },
            };
            if (view.header.trailing and ask.lit) {
                self.park(ask);
                continue;
            }
            const frame = &self.frames[ask.slot];
            frame.state = .ready;
            const all: u32 = @truncate((@as(u64, 1) << @intCast(view.header.count)) - 1);
            const found: ?chunk_encoding.BlockEntityData.Found = self.entity_data.read(.{ .world = ask.world, .x = ask.x, .z = ask.z }, view, all) catch |err| switch (err) {
                error.ColumnExceedsPacket => null,
                else => return err,
            };
            if (found) |entities| {
                const bytes = view.bytes.len + entities.lengths.len + entities.bytes.len;
                if (bytes > self.room) {
                    full = true;
                    self.read(ask);
                    continue;
                }
                try self.describe(delivery, view, frame);
                self.room -= bytes;
                if (self.filled_since == null) self.filled_since = self.ticks.load(.acquire);
                frame.block = block;
                frame.bytes = blocks.put(block, view.bytes);
                frame.entities = .{};
                if (entities.lengths.len != 0) {
                    frame.entities = blocks.put(block, entities.lengths);
                    if (entities.bytes.len != 0) frame.entities.length += blocks.put(block, entities.bytes).length;
                }
                // An edit came while it was read.
                if (!self.deps.lighting.frameHolds(index)) {
                    self.read(ask);
                    continue;
                }
            } else frame.state = .too_large;
            landed[landed_count] = ask.slot;
            landed_count += 1;
        }
        self.reads.add(landed_count);
        // Before the block goes back, so the tick knows of every frame in it by then.
        self.land(landed[0..landed_count]);
        self.deal(landed_count + self.parked_count - parked);
        if (full) self.seal();
        return true;
    }

    /// So many asks were answered or parked, which the tick may ask for as many as again.
    fn deal(self: *Preparing, count: usize) void {
        _ = self.queued.fetchSub(count, .monotonic);
        _ = self.dealt.fetchAdd(count, .monotonic);
    }

    /// What whoever chooses must know of a frame, and what floods learn from it.
    fn describe(self: *Preparing, delivery: lighting.Lighting.Delivery, view: *const chunks.Light.View, frame: *Frame) !void {
        const count: usize = view.header.count;
        const column: section_visibility_world.Column = .{ .world = delivery.world, .x = delivery.x, .z = delivery.z, .minimum = view.header.minimum };
        if (self.config.occlusion) try self.floods.learn(column, view.metadata, lighting.Lighting.frameSections(view, &self.metadata));
        const light = lighting.Lighting.frameData(view);
        frame.count = view.header.count;
        frame.trailing = view.header.trailing;
        frame.sky = self.floods.geometry.skyAir(column, count);
        frame.stone = self.floods.geometry.stoneMask(column, count);
        // Light that trails is not that of the blocks its revisions name.
        frame.light_version = if (view.header.trailing) null else view.header.revision();
        frame.light = light.masks;
        frame.light_top = light.fullSkyTop();
        const source: chunk_encoding.BiomeNeighborhood.Source = .{ .baked = view };
        frame.biomes = source.available(count);
        for (&frame.biome, frame.biomes, 0..) |*first, known, beside| {
            var bits = known;
            while (bits != 0) : (bits &= bits - 1) first[@ctz(bits)] = source.get(count, beside, @ctz(bits)).?.get(0);
        }
    }

    fn park(self: *Preparing, ask: Ask) void {
        self.misses.add(1);
        self.parked[self.parked_count] = .{ .ask = ask, .memory = self.deps.lighting.frameComing(ask.world, ask.x, ask.z) };
        self.parked_count += 1;
    }

    /// Hands the tick what players' heads see: of those whose flood ended, and of whose is under way
    /// as far as it got.
    fn answerAll(self: *Preparing) void {
        if (!self.config.occlusion) return;
        for (self.floods.answered.values()) |player| self.answerOne(player, true);
        self.floods.answered.clear();
        const active = self.floods.geometry.active;
        if (self.partial) |player| if (active != player and !self.floods.knows(player)) self.withdraw(player);
        self.partial = if (active) |player| if (self.floods.eyes[player].hides) player else null else null;
        if (self.partial) |player| self.answerOne(player, false);
    }

    /// A flood that ended for nobody says nothing more.
    fn withdraw(self: *Preparing, player: usize) void {
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        defer exchange.mutex.unlock(self.io);
        exchange.answers[player].radius = -1;
        exchange.answered.insert(player);
    }

    fn answerOne(self: *Preparing, player: usize, whole: bool) void {
        const geometry = &self.floods.geometry;
        const key = geometry.views[player].key orelse return;
        const answer = &self.answer;
        answer.source = geometry.sourceSnapshot(player).*;
        answer.center = .{ .x = key.section.x, .z = key.section.z };
        answer.radius = key.radius;
        answer.whole = whole;
        const side: usize = @intCast(2 * key.radius + 1);
        for (0..side * side) |index| {
            const at: Position = .{ .x = answer.center.x - key.radius + @as(i32, @intCast(index % side)), .z = answer.center.z - key.radius + @as(i32, @intCast(index / side)) };
            const decided = chunk_horizon.contains(key.radius, answer.center, at) and self.floods.decided(player, at);
            answer.decided.setValue(index, decided);
            answer.masks[index] = if (decided) self.floods.visible(player, at) else 0;
            answer.frontier[index] = if (decided) self.floods.frontier(player, at) else 0;
        }
        const exchange = &self.exchange;
        exchange.mutex.lockUncancelable(self.io);
        defer exchange.mutex.unlock(self.io);
        // Asked from anew since: this one is of where they were.
        if (exchange.anew[player]) return;
        std.mem.swap(Answer, answer, &exchange.answers[player]);
        exchange.answered.insert(player);
    }

    /// Frames or views are made that the tick takes as it next starts. For checks.
    pub fn answersWait(self: *Preparing) bool {
        self.exchange.mutex.lockUncancelable(self.io);
        defer self.exchange.mutex.unlock(self.io);
        return self.exchange.landed_count != 0 or self.exchange.answered.count != 0;
    }

    /// Nothing asked for waits, nor does any flood. For checks.
    pub fn idle(self: *Preparing) bool {
        self.exchange.mutex.lockUncancelable(self.io);
        defer self.exchange.mutex.unlock(self.io);
        return !self.exchange.told and self.reading_count == 0 and self.parked_count == 0 and self.floods.waiting.count == 0 and self.floods.producing == null and
            self.exchange.landed_count == 0 and self.exchange.answered.count == 0;
    }
};

test "visibility metadata batches respect background capacity and release leases before the next batch" {
    const game_data = @import("game_data");
    const storage = @import("storage");
    const Generator = struct {
        generated: usize = 0,
        fn read(self: *@This(), _: std.Io, batch: chunks.Source.Batch) void {
            for (batch.requests) |*request| {
                self.generated += 1;
                request.result = chunks.uniform(game_data.registry.block_stone_default_state, request.output);
            }
        }
    };
    for ([_]usize{ 24, 168 }) |capacity| {
        var deterministic: storage.system.DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        const io = deterministic.io();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var store = try storage.Store.init(allocator, io, .{ .path = "visibility", .io_mode = .standard });
        defer store.deinit();
        var registry = try metrics.Registry.init(allocator, io, .{ .enabled = false });
        defer registry.deinit();
        const terrain = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = capacity + 1 }, .{
            .metrics = &registry,
            .storage = try store.openSpace(chunks.Chunks.id),
            .record_workspaces = try @import("records").Workspaces.init(allocator, io, .{}),
        });
        const metadata = try Preparing.prepareMetadata(allocator, terrain);
        terrain.attach();
        defer terrain.stop();
        const catalog = try worlds.Worlds.allocate(allocator, .{ .maximum = 1 });
        const world = try catalog.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 24 } });
        var visible = try floods.Floods.init(allocator, .{
            .metrics = &registry,
            .chunks = terrain,
            .worlds = catalog,
            .lighting = undefined,
            .client = try terrain.client(.{ .name = "streaming", .sections = capacity }),
            .classification = metadata,
        }, 1, true, 3);
        var positions: [section_visibility_world.World.batch_max]chunks.Section = undefined;
        for (&positions, 0..) |*position, index| position.* = .{ .world = world, .x = @as(i32, @intCast(index / 24 % 3)) - 1, .y = @intCast(index % 24), .z = @as(i32, @intCast(index / 72)) - 1 };
        try std.testing.expect(try visible.learnSources(&positions, 0));
        try std.testing.expectEqual(@as(usize, 0), terrain.borrowed_count);
        try std.testing.expectEqual(@as(usize, 0), terrain.cache.pinned_entries);
        for (positions) |position| try std.testing.expect(visible.geometry.known(position, 0, 24));

        visible.geometry.invalidate();
        var generator: Generator = .{};
        terrain.stop();
        terrain.setSource(chunks.Source.init(&generator, Generator.read));
        terrain.attach();
        var attempts: usize = 0;
        while (true) : (attempts += 1) {
            try std.testing.expect(attempts < positions.len * 2);
            var missing: [positions.len]chunks.Section = undefined;
            var count: usize = 0;
            for (positions) |position| {
                if (visible.geometry.known(position, 0, 24)) continue;
                missing[count] = position;
                count += 1;
            }
            if (count == 0) break;
            _ = try visible.learnSources(missing[0..count], 0);
            try std.testing.expectEqual(@as(usize, 0), terrain.borrowed_count);
            try std.testing.expect(terrain.cache.pinned_entries <= capacity);
            while (try terrain.generation.processOne(io)) {}
        }
        try std.testing.expectEqual(positions.len, generator.generated);
        try std.testing.expectEqual(@as(usize, 0), terrain.cache.pinned_entries);
        for (positions) |position| try std.testing.expect(visible.geometry.stoneMask(.{ .world = world, .x = position.x, .z = position.z, .minimum = 0 }, 24) & (@as(u32, 1) << @intCast(position.y)) != 0);
    }
}

test "sections changed between passes are all kept, whatever their number, taken whole while the other set fills" {
    const Pages = chunks.section_tables.Pages;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Fixture = struct {
        fn changes(memory: std.mem.Allocator, pages: usize) !*Preparing.Changes {
            const self = try memory.create(Preparing.Changes);
            self.* = .{ .pool = try .init(memory, pages * Pages.page_bytes), .sets = undefined };
            for (&self.sets) |*set| set.* = try .init(memory, &self.pool);
            return self;
        }

        // Spread over worlds, signs and heights, so every part of a key counts.
        fn section(at: usize) chunks.Section {
            const n: i32 = @intCast(at);
            return .{ .world = @intCast(at % 3), .x = @divFloor(n, 7) - 300, .y = @mod(n, 5) - 2, .z = 150 - @divFloor(n, 11) };
        }

        fn edit(at: usize, index: u12) geometry_bounds.Box {
            return Change.boundsFor(section(at), &.{.{ .index = index, .state = 1 }}).?;
        }
    };
    const changes = try Fixture.changes(arena.allocator(), 32);
    const count = 5000;
    // Each section twice, the second time within other bounds.
    for (0..count) |at| changes.add(Fixture.section(at), Fixture.edit(at, 0));
    for (0..count) |at| changes.add(Fixture.section(at), Fixture.edit(at, 4095));
    const taken = changes.take().?;
    try std.testing.expect(!taken.overflow);
    try std.testing.expectEqual(@as(usize, count), taken.set.len);
    for (0..count) |at| {
        const extent = taken.set.get(Change.key(Fixture.section(at))).?;
        const whole = Change.boundsFor(Fixture.section(at), &.{ .{ .index = 0, .state = 1 }, .{ .index = 4095, .state = 1 } }).?;
        try std.testing.expectEqual(whole, extent.bounds);
    }
    var walk: Change.Walk = .init(taken.set);
    var walked: usize = 0;
    while (walk.next()) |change| : (walked += 1) try std.testing.expect(taken.set.get(Change.key(change.section)) != null);
    try std.testing.expectEqual(@as(usize, count), walked);
    // While it is read, changes go to the other set, and nothing more is taken.
    changes.add(Fixture.section(count), Fixture.edit(count, 7));
    try std.testing.expectEqual(@as(usize, count), taken.set.len);
    try std.testing.expect(changes.take() == null);
    // Read: the tick empties it at its next turn, and the other is taken.
    changes.reading = .done;
    changes.add(Fixture.section(count + 1), Fixture.edit(count + 1, 7));
    try std.testing.expectEqual(@as(usize, 0), taken.set.len);
    const next = changes.take().?;
    try std.testing.expect(next.set != taken.set and !next.overflow);
    try std.testing.expectEqual(@as(usize, 2), next.set.len);

    // An owner's budget too small for a burst says so, and the set is taken as if all changed.
    const small = try Fixture.changes(arena.allocator(), 4);
    var at: usize = 0;
    while (!small.overflow) : (at += 1) small.add(Fixture.section(at), Fixture.edit(at, 0));
    try std.testing.expect(at > 256);
    try std.testing.expect(small.take().?.overflow);
}
