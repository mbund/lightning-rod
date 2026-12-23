//! Random ticks: vanilla picks `speed` random cells of every ticking section each game tick and
//! ticks the ones whose block ticks randomly. A cell is picked with probability speed/4096 each
//! tick, independent of every other cell. This engine draws the same process without visiting
//! idle sections: a section with n acting cells waits a geometric number of picks, with success
//! n/4096, until its next hit, and a hit ticks one of its acting cells, chosen uniformly.
//!
//! A cell acts when a rule of the layer plugins registered says a hit on it could change
//! something. A hit on any other cell would do nothing in vanilla, so leaving those out keeps
//! every acting cell's rate. Counts come from a topology the chunk store keeps in the derived
//! cache, so a column entering the ticking domain costs one record read, and edits ask again for
//! the columns they reach. The terrain thread does every block read counting takes then, and what
//! edits change is counted again here, from the blocks in memory.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const chunks = @import("chunks");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Batch = @import("world_blocks").Batch;
const Domains = @import("domains").domains.Domains;
const Worlds = @import("worlds").Worlds;

const assert = std.debug.assert;
const layer = chunks.layer;
const Topology = chunks.topology.Topology;
const Pages = chunks.section_tables.Pages;

pub const Set = layer.Set;
pub const Node = layer.Node;
pub const Rule = layer.Rule;

pub const Hit = struct {
    world: u32,
    position: chunks.Position,
    state: u16,
};

pub const Handler = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, Hit) anyerror!void,

    pub fn init(comptime Context: type, context: *Context, comptime run: fn (*Context, Hit) anyerror!void) Handler {
        const Adapter = struct {
            fn call(raw: *anyopaque, hit: Hit) anyerror!void {
                return run(@ptrCast(@alignCast(raw)), hit);
            }
        };
        return .{ .context = context, .run = Adapter.call };
    }
};

/// What ticks randomly and what runs when it does. Plugins define sets of block states and
/// register rules over them while the server starts: the cells a rule selects tick where its
/// expression holds. Compose it before them and RandomTicks after them. RandomTicks seals it,
/// as the counts it persists are keyed by the layer the rules make.
const RandomTickRegistry = struct {
    pub const id = "lightning_rod:random_tick_registry";

    pub const Configuration = struct {
        /// Block states, the length of the set table.
        states: u16 = 0,
    };

    pub const none = std.math.maxInt(u8);

    /// The sets each block state is in, one bit per set.
    properties: []u8,
    sets: u8 = 0,
    layer: layer.Layer,
    handlers: [layer.rules_max]Handler = undefined,
    /// The rule of each block state, or none for states that do not tick. Filled when sealed.
    by_state: []u8,
    sealed: bool = false,

    pub fn init(allocator: std.mem.Allocator, config: Configuration) !*RandomTickRegistry {
        if (config.states == 0) return error.InvalidConfiguration;
        const self = try allocator.create(RandomTickRegistry);
        const properties = try allocator.alloc(u8, config.states);
        @memset(properties, 0);
        self.* = .{ .properties = properties, .layer = .init(properties), .by_state = try allocator.alloc(u8, config.states) };
        @memset(self.by_state, none);
        return self;
    }

    pub fn addSet(self: *RandomTickRegistry) !Set {
        if (self.sealed) return error.RandomTicksStarted;
        if (self.sets == layer.sets_max) return error.SetCapacity;
        defer self.sets += 1;
        return @intCast(self.sets);
    }

    pub fn include(self: *RandomTickRegistry, set: Set, state: u16) void {
        assert(!self.sealed and set < self.sets);
        self.properties[state] |= @as(u8, 1) << set;
    }

    /// Runs `handler` when a hit lands on a cell `rule` says acts.
    pub fn register(self: *RandomTickRegistry, rule: Rule, handler: Handler) !void {
        if (self.sealed) return error.RandomTicksStarted;
        if (rule.selected >= self.sets) return error.UnknownSet;
        for (rule.nodes) |node| switch (node) {
            .set => |set| if (set >= self.sets) return error.UnknownSet,
            else => {},
        };
        const index = self.layer.count;
        try self.layer.add(rule);
        self.handlers[index] = handler;
    }

    fn seal(self: *RandomTickRegistry) !void {
        assert(!self.sealed);
        self.sealed = true;
        var selected: [layer.rules_max]usize = @splat(0);
        for (self.properties, self.by_state) |sets, *rule_index| {
            for (self.layer.selected[0..self.layer.count], 0..) |selected_set, index| {
                if (sets & (@as(u8, 1) << selected_set) == 0) continue;
                if (rule_index.* != none) return error.DuplicateHandler;
                rule_index.* = @intCast(index);
                selected[index] += 1;
            }
        }
        for (selected[0..self.layer.count]) |count| if (count == 0) return error.NoStates;
    }
};

pub const RandomTicks = struct {
    pub const id = "lightning_rod:random_ticks";
    pub const Registry = RandomTickRegistry;

    pub const Configuration = struct {
        /// Cells vanilla picks in each section per game tick, its randomTickSpeed.
        speed: u8 = 3,
        /// Columns asked for and not yet answered.
        requests: u32 = 64,
        /// Masks answers may carry at once. Each request holds one per section.
        masks: u32 = 2048,
        seed: u64 = 0x72616e646f6d,
    };

    pub const Dependencies = struct {
        domains: *Domains,
        chunks: *chunks.Chunks,
        world_blocks: *WorldBlocks,
        worlds: *Worlds,
        registry: *Registry,
        generators: *lightning_rod.Generators,
        /// Answers come from the terrain thread when they come: each tick records how many it took.
        inputs: *lightning_rod.Inputs,
    };

    const none = std.math.maxInt(u32);
    const sections_max = chunks.topology.sections_max;

    const ColumnState = struct {
        world: u32,
        x: i32,
        z: i32,
        minimum: i32 = 0,
        count: u8 = 0,
        counts: [sections_max]u16 = @splat(0),
        /// Tracked section slots with acting cells, by section.
        slots: [sections_max]u32 = @splat(none),
        /// Asked for, or about to be.
        asking: bool = false,
        /// In the list of columns to ask for.
        queued: bool = false,
        /// An edit reached the column after it was asked for, so the answer is out of date.
        answer_stale: bool = false,
        /// Sections an edit may have changed what acts in, counted again on this thread before
        /// the next hit.
        recount: u32 = 0,
        /// Of each section in `recount`, the rows of cells the edits may have changed.
        rows: [sections_max]layer.Rows = @splat(.none),
    };

    const SectionSlot = struct {
        column: u32,
        offset: u8,
        /// The pick that hits next, counting `speed` picks per game tick.
        next: u64,
        heap: u32,
        next_free: u32,
        /// The acting cells, as the topology found them.
        mask: chunks.topology.Mask = undefined,
    };

    deps: Dependencies,
    config: Configuration,
    topology: *Topology,
    random: std.Random.DefaultPrng,
    /// By the column's row in the domains.
    column_states: []ColumnState,
    /// Rows whose column state is valid: a state is written as its column starts.
    live: std.DynamicBitSetUnmanaged,
    /// The sections with acting cells, as many as there are, in pages of the blocks' pool, and the
    /// heap of their next hits, as long.
    slots: Pages.Array(SectionSlot),
    slot_free: u32 = none,
    heap: Pages.Array(u32),
    heap_count: u32 = 0,
    /// Columns to ask for, each at most once.
    unasked: []u32,
    unasked_count: u32 = 0,
    /// Columns with sections to count again, each at most once.
    recounting: []u32,
    recounting_count: u32 = 0,
    /// Counts a section's acting cells here, as terrain does for a whole column.
    workspace: *layer.Workspace,
    recount_mask: chunks.topology.Mask = undefined,
    /// The masks of the answer being taken.
    answer_masks: *[sections_max]chunks.topology.Mask,
    /// The game tick whose picks come next.
    tick_count: u64 = 0,
    /// The next pick not drawn yet. Counts that change draw their next hit from here.
    cursor: u64 = 0,
    /// The blocks' pool ran out under a section that came to act: its owner's budget is too small.
    overflow: bool = false,
    /// By world, the shape of its columns, for the terrain thread counting every column the store
    /// holds, until it has.
    saved_shapes: []?chunks.topology.Shape,
    counting_saved: bool = true,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*RandomTicks {
        if (config.speed == 0 or config.requests == 0) return error.InvalidConfiguration;
        const columns = deps.domains.simulation.capacity();
        if (columns >= none) return error.InvalidConfiguration;
        try deps.registry.seal();
        const self = try allocator.create(RandomTicks);
        const column_states = try lightning_rod.system.Reserved(ColumnState).places(allocator, columns);
        self.* = .{
            .deps = deps,
            .config = config,
            .topology = try deps.chunks.openTopology(allocator, &deps.registry.layer, id, config.requests, config.masks),
            .random = .init(config.seed),
            .column_states = column_states,
            .live = try .initEmpty(allocator, columns),
            .slots = try .init(allocator, &deps.world_blocks.pool),
            .heap = try .init(allocator, &deps.world_blocks.pool),
            .unasked = try allocator.alloc(u32, columns),
            .recounting = try allocator.alloc(u32, columns),
            .workspace = try allocator.create(layer.Workspace),
            .answer_masks = try allocator.create([sections_max]chunks.topology.Mask),
            .saved_shapes = try allocator.alloc(?chunks.topology.Shape, deps.worlds.entries.len),
        };
        // A world imported, or counted under other rules, has no records that hold: every column
        // of it is counted once in the background, not as players first reach it.
        try self.topology.countSaved(allocator, self.saved_shapes.len);
        try deps.generators.keep(id ++ ".random", .xoshiro(&self.random));
        // A tick takes at most every answer asked for.
        deps.inputs.reserve(config.requests);
        try deps.world_blocks.follow(.init(RandomTicks, self, blocksChanged));
        return self;
    }

    fn followDomains(self: *RandomTicks) void {
        for (self.deps.domains.stopped(.entities)) |change| if (self.live.isSet(change.row)) self.dropColumn(change.row);
        for (self.deps.domains.started(.entities)) |change| {
            const column = change.column;
            const world = self.deps.worlds.get(column.world) orelse continue;
            const count = world.dimension.sectionCount();
            if (count == 0 or count > sections_max) continue;
            const state = &self.column_states[change.row];
            assert(!self.live.isSet(change.row));
            state.* = .{ .world = column.world, .x = column.x, .z = column.z, .minimum = world.dimension.minimumSection(), .count = @intCast(count), .asking = true };
            self.live.set(change.row);
            self.pushUnasked(change.row);
        }
    }

    fn pushUnasked(self: *RandomTicks, index: u32) void {
        const state = &self.column_states[index];
        if (state.queued) return;
        // Every column is queued at most once, and there are no more columns.
        assert(self.unasked_count < self.unasked.len);
        state.queued = true;
        self.unasked[self.unasked_count] = index;
        self.unasked_count += 1;
    }

    /// Asks again for the columns the edits can change what acts in. Only cells whose sets
    /// changed matter, and only as far as the layer reaches.
    fn blocksChanged(self: *RandomTicks, batch: Batch) !void {
        const section = batch.section;
        const properties = self.deps.registry.properties;
        var low: [3]i32 = @splat(16);
        var high: [3]i32 = @splat(-1);
        for (batch.edits, batch.previous) |edit, old| {
            if (properties[edit.state] == properties[old]) continue;
            const cell = [3]i32{ edit.index & 15, edit.index >> 8, (edit.index >> 4) & 15 };
            for (0..3) |axis| {
                low[axis] = @min(low[axis], cell[axis]);
                high[axis] = @max(high[axis], cell[axis]);
            }
        }
        if (high[0] < 0) return;
        const influence = self.deps.registry.layer.influence;
        // A cell reads cells up to `influence` away, so an edit reaches cells that far back.
        var reached_low: [3]i32 = undefined;
        var reached_high: [3]i32 = undefined;
        for (0..3) |axis| {
            reached_low[axis] = low[axis] - influence.high[axis];
            reached_high[axis] = high[axis] - influence.low[axis];
        }
        var z = @divFloor(reached_low[2], 16);
        while (z <= @divFloor(reached_high[2], 16)) : (z += 1) {
            var x = @divFloor(reached_low[0], 16);
            while (x <= @divFloor(reached_high[0], 16)) : (x += 1) {
                // Columns past the edge of the coordinate range do not exist.
                const column_x = std.math.add(i32, section.x, x) catch continue;
                const column_z = std.math.add(i32, section.z, z) catch continue;
                var y = @divFloor(reached_low[1], 16);
                while (y <= @divFloor(reached_high[1], 16)) : (y += 1) {
                    const rows: layer.Rows = .{
                        .low = .{ local(reached_low[1] - y * 16), local(reached_low[2] - z * 16) },
                        .high = .{ local(reached_high[1] - y * 16), local(reached_high[2] - z * 16) },
                    };
                    self.markRecount(section.world, column_x, column_z, section.y + y, rows);
                }
            }
        }
    }

    /// A coordinate in a section, from one relative to it that may lie past it.
    fn local(at: i32) u4 {
        return @intCast(std.math.clamp(at, 0, 15));
    }

    /// Marks rows of a section of a column to count again here. A column still waiting for its
    /// first count is asked for again instead, as that answer may miss the edit.
    fn markRecount(self: *RandomTicks, world: u32, x: i32, z: i32, y: i32, rows: layer.Rows) void {
        assert(!rows.empty());
        const index = self.find(world, x, z) orelse return;
        const state = &self.column_states[index];
        if (state.asking) {
            state.answer_stale = true;
            return;
        }
        if (y < state.minimum or y >= state.minimum + @as(i32, state.count)) return;
        const offset: usize = @intCast(y - state.minimum);
        const was = state.recount;
        state.recount |= @as(u32, 1) << @intCast(offset);
        state.rows[offset] = state.rows[offset].merge(rows);
        if (was != 0) return;
        // Every column is listed at most once, and there are no more columns.
        assert(self.recounting_count < self.recounting.len);
        self.recounting[self.recounting_count] = index;
        self.recounting_count += 1;
    }

    /// Counts again the sections edits marked, on this thread, so a hit never waits for terrain.
    /// A section with a neighbour memory does not hold, which may be on disk, has its column
    /// counted by terrain instead.
    fn recount(self: *RandomTicks) !void {
        while (self.recounting_count != 0) {
            self.recounting_count -= 1;
            const index = self.recounting[self.recounting_count];
            const state = &self.column_states[index];
            var pending = state.recount;
            state.recount = 0;
            if (!self.live.isSet(index) or state.asking) {
                state.rows = @splat(.none);
                continue;
            }
            while (pending != 0) : (pending &= pending - 1) {
                const offset: u8 = @intCast(@ctz(pending));
                const rows = state.rows[offset];
                state.rows[offset] = .none;
                try self.recountSection(index, offset, rows);
            }
        }
    }

    /// Counts again a section's acting cells in the rows edits reached, from the blocks in memory,
    /// which every column about one whose random ticks run has its own in.
    fn recountSection(self: *RandomTicks, index: u32, offset: u8, rows: layer.Rows) !void {
        const state = self.column_states[index];
        const loaded = self.deps.world_blocks;
        var sections: layer.Neighbourhood = @splat(null);
        for (&sections, 0..) |*section, at| {
            const found = loaded.place(state.world, state.x +| (@as(i32, @intCast(at % 3)) - 1), state.minimum + offset + @as(i32, @intCast(at / 9)) - 1, state.z +| (@as(i32, @intCast(at / 3 % 3)) - 1)) orelse continue;
            section.* = .{ .cells = loaded.view(found).blocks };
        }
        assert(sections[layer.neighbour(0, 0, 0)] != null);
        // What acted before is kept by its slot, and a section with no slot had nothing acting,
        // unless the pool ran out under it: then it is all counted again.
        const slot_index = state.slots[offset];
        const kept = slot_index != none or state.counts[offset] == 0;
        if (slot_index != none) self.recount_mask = self.slotAt(slot_index).mask else @memset(&self.recount_mask, 0);
        const count = self.deps.registry.layer.update(self.workspace, &sections, if (kept) rows else .all, &self.recount_mask, if (kept) state.counts[offset] else 0);
        self.setCount(index, offset, count, self.cursor);
        if (count != 0) {
            const slot = self.column_states[index].slots[offset];
            if (slot != none) self.slotAt(slot).mask = self.recount_mask;
        }
    }

    pub fn tick(self: *RandomTicks) !void {
        if (self.overflow) return error.MemoryExhausted;
        try self.deps.world_blocks.catchUp();
        // Terrain counts what the store holds.
        try self.deps.world_blocks.write();
        self.followDomains();
        try self.collect();
        self.allowSaved();
        // Edits since the last tick, by anyone, before the first hit.
        try self.recount();
        const start = self.tick_count * self.config.speed;
        const end = start + self.config.speed;
        self.cursor = @max(self.cursor, start);
        while (self.heap_count != 0) {
            const slot_index = self.heapAt(0).*;
            if (self.slotAt(slot_index).next >= end) break;
            try self.hitSection(slot_index, end);
        }
        self.tick_count += 1;
        self.cursor = end;
    }

    /// Takes answers and asks for columns still unasked. Answers come in the order they were asked
    /// for, so a replayed tick takes as many as the tick it replays did, waiting for them, and an
    /// answer that was unavailable then is so again.
    fn collect(self: *RandomTicks) !void {
        const inputs = self.deps.inputs;
        if (inputs.replaying()) {
            while (inputs.take(.topology)) |named| {
                const since = inputs.waitStart();
                var answer = while (true) {
                    if (self.topology.take(self.answer_masks)) |found| break found;
                    self.deps.chunks.ready().set(self.deps.chunks.io);
                    try inputs.wait(since);
                };
                if (answer.column.world != named.world or answer.column.x != named.x or answer.column.z != named.z) return error.ReplayDiverged;
                if (named.sequence == 1) {
                    answer.result = .unavailable;
                } else if (answer.result == .unavailable) return error.ReplayDiverged;
                // One asked for before the last edits near it may be of other blocks, and is not used.
                if (named.version != 0 and self.used(answer) and self.version(answer) != named.version) return error.ReplayDiverged;
                self.apply(answer);
            }
        } else while (self.topology.take(self.answer_masks)) |answer| {
            inputs.note(.{ .kind = .topology, .world = answer.column.world, .x = answer.column.x, .z = answer.column.z, .sequence = @intFromBool(answer.result == .unavailable), .version = if (inputs.verify and self.used(answer)) self.version(answer) else 0 });
            self.apply(answer);
        }
        if (self.unasked_count == 0) return;
        var columns: [64]chunks.topology.Column = undefined;
        var begin: u32 = 0;
        while (begin < self.unasked_count) {
            const batch = @min(columns.len, self.unasked_count - begin);
            for (self.unasked[begin..][0..batch], columns[0..batch]) |index, *column| {
                const state = &self.column_states[index];
                column.* = .{ .world = state.world, .x = state.x, .z = state.z, .minimum = state.minimum, .count = state.count };
            }
            const accepted = self.topology.request(columns[0..batch]);
            // What is asked for now is read after every edit made so far.
            for (self.unasked[begin..][0..accepted]) |index| {
                self.column_states[index].answer_stale = false;
                self.column_states[index].queued = false;
            }
            begin += @intCast(accepted);
            if (accepted < batch) break;
        }
        std.mem.copyForwards(u32, self.unasked[0 .. self.unasked_count - begin], self.unasked[begin..self.unasked_count]);
        self.unasked_count -= begin;
    }

    /// Lets the terrain thread count as many of the store's columns in the background this tick as
    /// may be asked for at once, so the background never costs it more in a tick than columns
    /// entering the domain may. Columns asked for go first.
    fn allowSaved(self: *RandomTicks) void {
        if (!self.counting_saved) return;
        @memset(self.saved_shapes, null);
        for (self.deps.worlds.all()) |world| {
            if (world.id >= self.saved_shapes.len) continue;
            const count = world.dimension.sectionCount();
            if (count == 0 or count > sections_max) continue;
            self.saved_shapes[world.id] = .{ .minimum = world.dimension.minimumSection(), .count = @intCast(count) };
        }
        self.counting_saved = self.topology.allowSaved(self.config.requests, self.saved_shapes);
    }

    /// Whether an answer is taken as what acts in its column.
    fn used(self: *const RandomTicks, answer: chunks.topology.Answer) bool {
        const index = self.find(answer.column.world, answer.column.x, answer.column.z) orelse return false;
        const state = self.column_states[index];
        return state.asking and !state.answer_stale and answer.result == .counted;
    }

    /// An answer's counts and the masks it carries, hashed.
    fn version(self: *const RandomTicks, answer: chunks.topology.Answer) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.sliceAsBytes(answer.counts[0..answer.column.count]));
        hasher.update(std.mem.sliceAsBytes(self.answer_masks[0..answer.masks]));
        return hasher.final();
    }

    fn apply(self: *RandomTicks, answer: chunks.topology.Answer) void {
        const column = answer.column;
        // The column may have left the domain, and maybe come back, since it was asked for.
        const index = self.find(column.world, column.x, column.z) orelse return;
        const state = &self.column_states[index];
        if (!state.asking) return;
        if (state.answer_stale or answer.result == .unavailable) {
            self.pushUnasked(index);
            return;
        }
        state.asking = false;
        var mask: usize = 0;
        for (0..state.count) |offset| {
            const count = answer.counts[offset];
            self.setCount(index, @intCast(offset), count, self.cursor);
            if (count == 0) continue;
            const slot_index = state.slots[offset];
            if (slot_index != none) self.slotAt(slot_index).mask = self.answer_masks[mask];
            mask += 1;
        }
        assert(mask == answer.masks);
    }

    /// Runs every hit due this tick on one section.
    fn hitSection(self: *RandomTicks, slot_index: u32, end: u64) !void {
        const column = self.slotAt(slot_index).column;
        const offset = self.slotAt(slot_index).offset;
        const state = self.column_states[column];
        const y = state.minimum + offset;
        while (true) {
            const slot = self.slotAt(slot_index);
            // A hit may have left the section without acting cells, which frees its slot.
            if (slot.column != column or slot.offset != offset or slot.heap == none) return;
            const pick = slot.next;
            if (pick >= end) return;
            self.cursor = pick + 1;
            const cell = self.pickCell(&slot.mask, self.column_states[column].counts[offset]);
            const found = self.deps.world_blocks.place(state.world, state.x, y, state.z).?;
            const hit: Hit = .{
                .world = state.world,
                .position = .{ .x = state.x * 16 + (cell & 15), .y = y * 16 + (cell >> 8), .z = state.z * 16 + ((cell >> 4) & 15) },
                .state = self.deps.world_blocks.view(found).get(cell),
            };
            // An edit the answer has not caught up with yet may have left the cell idle.
            const rule = self.deps.registry.by_state[hit.state];
            if (rule != Registry.none) {
                const handler = self.deps.registry.handlers[rule];
                try handler.run(handler.context, hit);
            }
            const after = self.slotAt(slot_index).*;
            if (after.column == column and after.offset == offset and after.heap != none and after.next == pick) self.reschedule(slot_index, pick + 1);
            // What the hit changed acts, or stops, from the next one on.
            try self.recount();
        }
    }

    /// One acting cell of `mask`, uniformly.
    fn pickCell(self: *RandomTicks, mask: *const chunks.topology.Mask, count: u16) u12 {
        assert(count > 0);
        var rank = self.random.random().uintLessThan(u16, count);
        for (mask, 0..) |word, index| {
            const ones: u16 = @popCount(word);
            if (rank < ones) {
                var bits = word;
                for (0..rank) |_| bits &= bits - 1;
                return @intCast(index * 64 + @ctz(bits));
            }
            rank -= ones;
        }
        unreachable;
    }

    fn dropColumn(self: *RandomTicks, index: u32) void {
        const state = &self.column_states[index];
        for (state.slots) |slot_index| if (slot_index != none) self.freeSlot(slot_index);
        // An answer still coming finds no column and is dropped.
        for (self.unasked[0..self.unasked_count], 0..) |unasked, position| if (unasked == index) {
            self.unasked[position] = self.unasked[self.unasked_count - 1];
            self.unasked_count -= 1;
            break;
        };
        if (state.recount != 0) for (self.recounting[0..self.recounting_count], 0..) |listed, position| if (listed == index) {
            self.recounting[position] = self.recounting[self.recounting_count - 1];
            self.recounting_count -= 1;
            break;
        };
        state.recount = 0;
        self.live.unset(index);
    }

    fn setCount(self: *RandomTicks, column: u32, offset: u8, count: u16, pick: u64) void {
        const state = &self.column_states[column];
        state.counts[offset] = count;
        const slot_index = state.slots[offset];
        if (count == 0) {
            if (slot_index != none) self.freeSlot(slot_index);
            return;
        }
        if (slot_index == none) {
            const index = self.takeSlot() orelse {
                self.overflow = true;
                return;
            };
            self.slotAt(index).* = .{ .column = column, .offset = offset, .next = 0, .heap = none, .next_free = none };
            state.slots[offset] = index;
            self.reschedule(index, pick);
            return;
        }
        // Picks are memoryless, so a new count draws the next hit afresh.
        self.reschedule(slot_index, pick);
    }

    fn reschedule(self: *RandomTicks, slot_index: u32, from: u64) void {
        const slot = self.slotAt(slot_index);
        const count = self.column_states[slot.column].counts[slot.offset];
        assert(count > 0);
        slot.next = from + self.gap(count) - 1;
        if (slot.heap == none) self.push(slot_index) else {
            self.siftUp(slot.heap);
            self.siftDown(self.slotAt(slot_index).heap);
        }
    }

    /// Picks until the next hit, at least one, with success count/4096 per pick.
    fn gap(self: *RandomTicks, count: u16) u64 {
        if (count >= 4096) return 1;
        const p = @as(f64, @floatFromInt(count)) / 4096;
        const u = 1 - self.random.random().float(f64);
        const g = @floor(@log(u) / std.math.log1p(-p));
        return 1 + @as(u64, @intFromFloat(@min(g, 1e15)));
    }

    fn slotAt(self: *const RandomTicks, index: u32) *SectionSlot {
        return self.slots.at(index);
    }

    fn heapAt(self: *const RandomTicks, at: u32) *u32 {
        return self.heap.at(at);
    }

    /// A slot let go before, or a new one, with room in the heap for it.
    fn takeSlot(self: *RandomTicks) ?u32 {
        if (self.slot_free != none) {
            const index = self.slot_free;
            self.slot_free = self.slotAt(index).next_free;
            return index;
        }
        const index = self.slots.append(undefined) catch return null;
        _ = self.heap.append(none) catch {
            self.slots.pop();
            return null;
        };
        return @intCast(index);
    }

    fn freeSlot(self: *RandomTicks, slot_index: u32) void {
        const slot = self.slotAt(slot_index);
        if (slot.heap != none) self.heapRemove(slot.heap);
        self.column_states[slot.column].slots[slot.offset] = none;
        slot.column = none;
        slot.next_free = self.slot_free;
        self.slot_free = slot_index;
    }

    /// The row of a column whose random ticks run. Domains may have moved on since this plugin's
    /// turn, and given the row to another column.
    fn find(self: *const RandomTicks, world: u32, x: i32, z: i32) ?u32 {
        const row = self.deps.domains.simulation.find(.{ .world = world, .x = x, .z = z });
        if (row == none) return null;
        const state = &self.column_states[row];
        return if (self.live.isSet(row) and state.world == world and state.x == x and state.z == z) row else null;
    }

    fn place(self: *RandomTicks, at: u32, index: u32) void {
        self.heapAt(at).* = index;
        self.slotAt(index).heap = at;
    }

    fn push(self: *RandomTicks, index: u32) void {
        assert(self.heap_count < self.heap.len);
        self.heap_count += 1;
        self.place(self.heap_count - 1, index);
        self.siftUp(self.heap_count - 1);
    }

    fn heapRemove(self: *RandomTicks, at: u32) void {
        const removed = self.heapAt(at).*;
        self.slotAt(removed).heap = none;
        self.heap_count -= 1;
        if (at == self.heap_count) return;
        self.place(at, self.heapAt(self.heap_count).*);
        self.siftDown(at);
        self.siftUp(self.slotAt(self.heapAt(at).*).heap);
    }

    fn siftUp(self: *RandomTicks, start: u32) void {
        var at = start;
        while (at > 0) {
            const parent = (at - 1) / 2;
            if (self.slotAt(self.heapAt(at).*).next >= self.slotAt(self.heapAt(parent).*).next) break;
            const moved = self.heapAt(parent).*;
            self.place(parent, self.heapAt(at).*);
            self.place(at, moved);
            at = parent;
        }
    }

    fn siftDown(self: *RandomTicks, start: u32) void {
        var at = start;
        while (true) {
            var best = at;
            for ([_]u32{ 2 * at + 1, 2 * at + 2 }) |child| {
                if (child < self.heap_count and self.slotAt(self.heapAt(child).*).next < self.slotAt(self.heapAt(best).*).next) best = child;
            }
            if (best == at) return;
            const moved = self.heapAt(best).*;
            self.place(best, self.heapAt(at).*);
            self.place(at, moved);
            at = best;
        }
    }
};
