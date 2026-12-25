//! Scheduled block ticks: an event at a block that runs on a later game tick, in vanilla's order.
//! What is scheduled where is one sorted set, a column's together, and what is due comes from a heap
//! of the columns that run.
//!
//! As LevelTicks drains: each column's events go by trigger, priority and the order they were
//! scheduled in. The column whose head comes first by priority and order alone, whatever it waited,
//! is the next to give one.

const std = @import("std");
const system = @import("lightning_rod").system;

const assert = std.debug.assert;

pub const Pages = system.Pages(64 * 1024);

pub const Column = struct {
    world: u32,
    x: i32,
    z: i32,

    pub fn of(world: u32, position: Position) Column {
        return .{ .world = world, .x = position.x >> 4, .z = position.z >> 4 };
    }
};

pub const Position = struct { x: i32, y: i32, z: i32 };

/// The heights blocks may be at in any world: vanilla's DimensionType.MIN_Y and MAX_Y + 1.
pub const y_min = -2032;
pub const y_end = 2032;
/// The blocks of a column of the tallest world. A column holds at most one tick of each kind at each.
pub const column_cells = 16 * 16 * (y_end - y_min);

/// What is ticked, by the index the handler was registered under.
pub const Kind = u16;

/// Vanilla's priorities. Lower runs first among ticks due on the same game tick.
pub const Priority = enum(i8) {
    extremely_high = -3,
    very_high = -2,
    high = -1,
    normal = 0,
    low = 1,
    very_low = 2,
    extremely_low = 3,
};

/// Vanilla runs every due block tick and then every due fluid tick, each scheduler in its own order.
pub const Scheduler = enum(u1) { block, fluid };

pub const Event = struct {
    world: u32,
    position: Position,
    kind: Kind,
    priority: Priority = .normal,
    /// Set from the kind by Ticks.
    scheduler: Scheduler = .block,
};

/// A scheduled event, when it runs, and its place among all ever scheduled.
pub const Pending = struct { event: Event, trigger: u64, order: u64 };

pub const Queue = struct {
    const none = std.math.maxInt(u32);
    /// Sixteen million places a tick, for two thousand years of ticks.
    pub const order_bits = 24;

    const Slot = struct {
        trigger: u64,
        order: u64,
        row: u32,
        cell: u21,
        kind: Kind,
        priority: Priority,
        scheduler: Scheduler,
        /// Its place in the heap, `none` while its column does not run. The next free slot of one.
        heap: u32,
    };

    pub const Row = struct {
        column: Column = undefined,
        /// Its events are in memory.
        live: bool = false,
        running: bool = false,
        count: u32 = 0,
    };

    /// Known up to the end of the last row ever open.
    rows: system.Reserved(Row),
    /// Rows whose events changed since they were read or saved, in the order they first did.
    dirty: system.IndexSet,
    slots: Pages.Array(Slot),
    free: u32 = none,
    used: u32 = 0,
    /// By row, scheduler, kind and cell, the event's slot.
    places: system.Sorted(Pages, u64, u32),
    /// By scheduler, the events of columns that run, by trigger, priority and order.
    heaps: [2]Pages.Array(u32),
    heap_counts: [2]u32 = .{ 0, 0 },
    /// What is due, and where each column's begin while they are drained.
    due: Pages.Array(u32),
    runs: Pages.Array(Run),
    now: u64 = 0,
    /// The place the next event scheduled takes: the tick and a count within it, so that places only
    /// rise though none is saved but with what took it.
    next_order: u64 = 0,

    const Run = struct { at: u32, end: u32 };

    /// The most events a pool holds: each has at least its slot and its place in it, so no column
    /// has more, whatever else they share it with.
    pub fn most(pool: *const Pages.Pool) usize {
        return mostIn(pool.pageCount() * Pages.page_bytes);
    }

    /// The most ticks pages of `bytes` hold.
    pub fn mostIn(bytes: usize) usize {
        return bytes / Pages.page_bytes * Pages.page_bytes / (@sizeOf(Slot) + @sizeOf(u64) + @sizeOf(u32));
    }

    pub fn init(allocator: std.mem.Allocator, pool: *Pages.Pool, rows: usize) !Queue {
        if (rows == 0 or rows > 1 << 24) return error.InvalidConfiguration;
        return .{
            .rows = try .init(allocator, rows),
            .dirty = try .init(allocator, rows),
            .slots = try .init(allocator, pool),
            .places = try .init(allocator, pool),
            .heaps = .{ try .init(allocator, pool), try .init(allocator, pool) },
            .due = try .init(allocator, pool),
            .runs = try .init(allocator, pool),
        };
    }

    /// Whether a row's events are in memory.
    pub fn isOpen(self: *const Queue, row: u32) bool {
        return row < self.rows.high and self.rows.at(row).live;
    }

    /// A column's events are kept from now on, none yet.
    pub fn open(self: *Queue, row: u32, column: Column) void {
        assert(!self.isOpen(row));
        self.rows.fillTo(@as(usize, row) + 1, .{}) catch unreachable;
        self.rows.at(row).* = .{ .column = column, .live = true };
    }

    /// They go from memory, as once they are saved.
    pub fn close(self: *Queue, row: u32) void {
        assert(self.rows.at(row).live);
        while (self.places.first(rowKey(row))) |found| {
            if (found.key >= rowKey(row + 1)) break;
            self.remove(found.value);
        }
        assert(self.rows.at(row).count == 0);
        self.rows.at(row).* = .{};
        self.dirty.remove(row);
    }

    /// Whether an event of its kind is scheduled at its block, and not taken to be run.
    pub fn scheduled(self: *Queue, row: u32, event: Event) bool {
        return self.places.get(keyOf(row, event)) != null;
    }

    /// Schedules an event in a column in memory, `delay` ticks from now. One of the same kind at the
    /// same block keeps its time, as in vanilla. Memory used up changes nothing.
    pub fn schedule(self: *Queue, row: u32, event: Event, delay: u64) !void {
        try self.restore(row, event, self.now + delay, self.next_order);
        _ = self.takeOrder();
        self.dirty.insert(row);
    }

    /// As `schedule`, for an event read back, at its time and place.
    pub fn restore(self: *Queue, row: u32, event: Event, trigger: u64, order: u64) !void {
        const state = self.rows.at(row);
        assert(state.live and std.meta.eql(state.column, Column.of(event.world, event.position)));
        const key = keyOf(row, event);
        if (self.places.get(key) != null) return;
        // Room for it everywhere first, to be due as well, so failing leaves nothing half done and
        // nothing that takes events or lets a column run ever lacks any.
        for (&self.heaps) |*heap| try heap.ensure(self.used + 1);
        try self.due.ensure(self.used + 1);
        try self.runs.ensure(self.used + 1);
        const slot = if (self.free != none) self.free else made: {
            const at = try self.slots.append(undefined);
            self.slots.at(at).heap = none;
            self.free = @intCast(at);
            break :made self.free;
        };
        const next_free = self.slots.at(slot).heap;
        _ = try self.places.add(key, slot);
        self.free = next_free;
        self.slots.at(slot).* = .{ .trigger = trigger, .order = order, .row = row, .cell = cellOf(event.position), .kind = event.kind, .priority = event.priority, .scheduler = event.scheduler, .heap = none };
        self.used += 1;
        state.count += 1;
        if (state.running) self.push(slot);
    }

    /// Whether a column runs. What came due while it did not is run when it does.
    pub fn setRunning(self: *Queue, row: u32, running: bool) void {
        const state = self.rows.at(row);
        assert(state.live);
        if (state.running == running) return;
        state.running = running;
        var walk = self.places.range(rowKey(row), rowKey(row + 1));
        while (walk.next()) |found| {
            const slot = self.slots.at(found.value.*);
            if (running) self.push(found.value.*) else self.heapRemove(slot.scheduler, slot.heap);
        }
    }

    /// Advances the game tick. Events whose time has come are due after this.
    pub fn advance(self: *Queue) void {
        self.now += 1;
        self.next_order = @max(self.next_order, self.now << order_bits);
    }

    /// The clock goes on from where it was.
    pub fn resumeAt(self: *Queue, now: u64) void {
        assert(self.used == 0);
        self.now = now;
        self.next_order = now + 1 << order_bits;
    }

    pub fn takeOrder(self: *Queue) u64 {
        self.next_order += 1;
        return self.next_order - 1;
    }

    /// Takes a scheduler's due events in the order they run, at most `output.len`. Those left stay
    /// due. One taken may be scheduled again at once.
    pub fn takeDue(self: *Queue, scheduler: Scheduler, output: []Event) usize {
        const heap = @backingInt(scheduler);
        var count: usize = 0;
        var late = false;
        while (self.heap_counts[heap] != 0) {
            const top = self.heaps[heap].at(0).*;
            const slot = self.slots.at(top);
            if (slot.trigger > self.now) break;
            // All due on this very tick, the heap gives them in the order they run.
            late = late or slot.trigger != self.now;
            if (!late and count == output.len) break;
            self.heapRemove(scheduler, 0);
            self.due.at(count).* = top;
            count += 1;
        }
        if (!late) {
            for (0..count) |at| output[at] = self.take(self.due.at(at).*);
            return count;
        }
        return self.drain(count, output);
    }

    /// Takes what is due as LevelTicks.drainContainers does: always the next of the column whose head
    /// comes first. That a column goes on while its head does is the same. What there is no room for
    /// goes back.
    fn drain(self: *Queue, count: usize, output: []Event) usize {
        std.sort.pdqContext(0, count, ByColumn{ .queue = self });
        var runs: usize = 0;
        for (0..count) |at| {
            if (at > 0 and self.slots.at(self.due.at(at - 1).*).row == self.slots.at(self.due.at(at).*).row) {
                self.runs.at(runs - 1).end = @intCast(at + 1);
                continue;
            }
            self.runs.at(runs).* = .{ .at = @intCast(at), .end = @intCast(at + 1) };
            runs += 1;
        }
        var at = runs / 2;
        while (at > 0) {
            at -= 1;
            self.siftRun(at, runs);
        }
        var taken: usize = 0;
        while (runs > 0 and taken < output.len) {
            const run = self.runs.at(0);
            output[taken] = self.take(self.due.at(run.at).*);
            taken += 1;
            run.at += 1;
            if (run.at == run.end) {
                runs -= 1;
                run.* = self.runs.at(runs).*;
            }
            if (runs > 0) self.siftRun(0, runs);
        }
        for (0..runs) |left| {
            const run = self.runs.at(left).*;
            for (run.at..run.end) |place| self.push(self.due.at(place).*);
        }
        return taken;
    }

    const ByColumn = struct {
        queue: *Queue,
        pub fn lessThan(sort: @This(), a: usize, b: usize) bool {
            const one = sort.queue.due.at(a).*;
            const other = sort.queue.due.at(b).*;
            const row = sort.queue.slots.at(one).row;
            const other_row = sort.queue.slots.at(other).row;
            return if (row != other_row) row < other_row else sort.queue.before(one, other);
        }
        pub fn swap(sort: @This(), a: usize, b: usize) void {
            std.mem.swap(u32, sort.queue.due.at(a), sort.queue.due.at(b));
        }
    };

    /// ScheduledTick.INTRA_TICK_DRAIN_ORDER between what is due at two places.
    fn headBefore(self: *Queue, a: u32, b: u32) bool {
        const one = self.slots.at(self.due.at(a).*);
        const other = self.slots.at(self.due.at(b).*);
        if (one.priority != other.priority) return @backingInt(one.priority) < @backingInt(other.priority);
        return one.order < other.order;
    }

    fn siftRun(self: *Queue, start: usize, count: usize) void {
        var at = start;
        while (true) {
            var best = at;
            for ([_]usize{ 2 * at + 1, 2 * at + 2 }) |child| {
                if (child < count and self.headBefore(self.runs.at(child).at, self.runs.at(best).at)) best = child;
            }
            if (best == at) return;
            std.mem.swap(Run, self.runs.at(at), self.runs.at(best));
            at = best;
        }
    }

    /// A column's events, in the order they were scheduled. How many there are, which may be more
    /// than `output` holds.
    pub fn pending(self: *Queue, row: u32, output: []Pending) usize {
        const state = self.rows.at(row);
        if (state.count > output.len) return state.count;
        var count: usize = 0;
        var walk = self.places.range(rowKey(row), rowKey(row + 1));
        while (walk.next()) |found| : (count += 1) {
            const slot = self.slots.at(found.value.*);
            output[count] = .{ .event = self.eventOf(slot), .trigger = slot.trigger, .order = slot.order };
        }
        assert(count == state.count);
        std.sort.pdq(Pending, output[0..count], {}, struct {
            fn before(_: void, a: Pending, b: Pending) bool {
                return a.order < b.order;
            }
        }.before);
        return count;
    }

    fn eventOf(self: *const Queue, slot: *const Slot) Event {
        const column = self.rows.at(slot.row).column;
        return .{
            .world = column.world,
            .position = .{ .x = column.x * 16 + @as(i32, slot.cell & 15), .y = @as(i32, slot.cell >> 8) - y_offset, .z = column.z * 16 + @as(i32, slot.cell >> 4 & 15) },
            .kind = slot.kind,
            .priority = slot.priority,
            .scheduler = slot.scheduler,
        };
    }

    fn take(self: *Queue, index: u32) Event {
        const event = self.eventOf(self.slots.at(index));
        self.remove(index);
        return event;
    }

    fn remove(self: *Queue, index: u32) void {
        const slot = self.slots.at(index);
        if (slot.heap != none) self.heapRemove(slot.scheduler, slot.heap);
        const state = self.rows.at(slot.row);
        assert(self.places.remove(keyOf(slot.row, self.eventOf(slot))).? == index);
        state.count -= 1;
        self.dirty.insert(slot.row);
        slot.heap = self.free;
        self.free = index;
        self.used -= 1;
    }

    /// What is added to a height to make its place in a cell number.
    const y_offset = 1 << 12;

    fn cellOf(position: Position) u21 {
        assert(position.y >= y_min and position.y < y_end);
        return @intCast(@as(u32, @intCast(position.y + y_offset)) << 8 | @as(u32, @intCast(position.z & 15)) << 4 | @as(u32, @intCast(position.x & 15)));
    }

    fn rowKey(row: u32) u64 {
        return @as(u64, row) << 38;
    }

    fn keyOf(row: u32, event: Event) u64 {
        return rowKey(row) | @as(u64, @backingInt(event.scheduler)) << 37 | @as(u64, event.kind) << 21 | cellOf(event.position);
    }

    fn before(self: *const Queue, a: u32, b: u32) bool {
        const first = self.slots.at(a);
        const second = self.slots.at(b);
        if (first.trigger != second.trigger) return first.trigger < second.trigger;
        if (first.priority != second.priority) return @backingInt(first.priority) < @backingInt(second.priority);
        return first.order < second.order;
    }

    fn put(self: *Queue, heap: u1, at: u32, index: u32) void {
        self.heaps[heap].at(at).* = index;
        self.slots.at(index).heap = at;
    }

    /// There is room: whoever schedules saw to it.
    fn push(self: *Queue, index: u32) void {
        const heap = @backingInt(self.slots.at(index).scheduler);
        assert(self.slots.at(index).heap == none);
        self.heap_counts[heap] += 1;
        self.put(heap, self.heap_counts[heap] - 1, index);
        self.rise(heap, self.heap_counts[heap] - 1);
    }

    fn heapRemove(self: *Queue, scheduler: Scheduler, at: u32) void {
        const heap = @backingInt(scheduler);
        assert(at < self.heap_counts[heap]);
        self.slots.at(self.heaps[heap].at(at).*).heap = none;
        self.heap_counts[heap] -= 1;
        if (at == self.heap_counts[heap]) return;
        const moved = self.heaps[heap].at(self.heap_counts[heap]).*;
        self.put(heap, at, moved);
        self.sift(heap, at);
        self.rise(heap, self.slots.at(moved).heap);
    }

    fn rise(self: *Queue, heap: u1, start: u32) void {
        var at = start;
        while (at > 0) {
            const parent = (at - 1) / 2;
            const one = self.heaps[heap].at(at).*;
            const other = self.heaps[heap].at(parent).*;
            if (!self.before(one, other)) return;
            self.put(heap, parent, one);
            self.put(heap, at, other);
            at = parent;
        }
    }

    fn sift(self: *Queue, heap: u1, start: u32) void {
        var at = start;
        while (true) {
            var best = at;
            for ([_]u32{ 2 * at + 1, 2 * at + 2 }) |child| {
                if (child < self.heap_counts[heap] and self.before(self.heaps[heap].at(child).*, self.heaps[heap].at(best).*)) best = child;
            }
            if (best == at) return;
            const one = self.heaps[heap].at(at).*;
            self.put(heap, at, self.heaps[heap].at(best).*);
            self.put(heap, best, one);
            at = best;
        }
    }
};

const testing = std.testing;

/// Vanilla's LevelTicks and LevelChunkTicks, kept as plain lists.
const Model = struct {
    const Tick = struct { event: Event, trigger: u64, order: u64 };
    const rows = 6;

    containers: [2][rows]std.ArrayList(Tick) = @splat(@splat(.empty)),
    live: [rows]bool = @splat(false),
    running: [rows]bool = @splat(false),

    fn drainOrder(_: void, a: Tick, b: Tick) bool {
        if (a.trigger != b.trigger) return a.trigger < b.trigger;
        return intra(a, b);
    }

    fn intra(a: Tick, b: Tick) bool {
        if (a.event.priority != b.event.priority) return @backingInt(a.event.priority) < @backingInt(b.event.priority);
        return a.order < b.order;
    }

    fn add(self: *Model, row: usize, tick: Tick) !void {
        const container = &self.containers[@backingInt(tick.event.scheduler)][row];
        for (container.items) |held| if (held.event.kind == tick.event.kind and std.meta.eql(held.event.position, tick.event.position)) return;
        try container.append(testing.allocator, tick);
        // lint: stable sort, a test model that never runs in release.
        std.mem.sort(Tick, container.items, {}, drainOrder);
    }

    /// drainContainers and drainFromCurrentContainer, line by line.
    fn take(self: *Model, scheduler: Scheduler, now: u64, output: []Event) usize {
        const containers = &self.containers[@backingInt(scheduler)];
        var queued: [rows]bool = @splat(false);
        for (containers, 0..) |container, row| queued[row] = self.running[row] and container.items.len > 0 and container.items[0].trigger <= now;
        var count: usize = 0;
        while (count < output.len) {
            const current = self.first(containers, &queued) orelse break;
            queued[current] = false;
            const container = &containers[current];
            output[count] = container.orderedRemove(0).event;
            count += 1;
            const other: ?Tick = if (self.first(containers, &queued)) |row| containers[row].items[0] else null;
            while (count < output.len and container.items.len > 0) {
                const head = container.items[0];
                if (head.trigger > now) break;
                if (other) |found| if (intra(found, head)) break;
                output[count] = container.orderedRemove(0).event;
                count += 1;
            }
            if (container.items.len > 0 and container.items[0].trigger <= now and count < output.len) queued[current] = true;
        }
        return count;
    }

    fn first(_: *Model, containers: *const [rows]std.ArrayList(Tick), queued: *const [rows]bool) ?usize {
        var best: ?usize = null;
        for (queued, 0..) |is, row| if (is and (best == null or intra(containers[row].items[0], containers[best.?].items[0]))) {
            best = row;
        };
        return best;
    }

    fn deinit(self: *Model) void {
        for (&self.containers) |*scheduler| for (scheduler) |*container| container.deinit(testing.allocator);
    }
};

/// The queue against vanilla's lists, on a pool drawn small enough to run out: what fails to be
/// scheduled is nowhere, and nothing else is lost.
const Driven = struct {
    arena: std.heap.ArenaAllocator,
    pool: Pages.Pool,
    queue: Queue,
    model: Model,
    overdue: usize,
    limited: usize,
    /// A row's pending ticks, as a save holds them.
    saved: [512]Pending = undefined,

    fn driven(self: *Driven) system.model.Model {
        return .{ .name = "ticks", .context = self, .begin = begin, .step = step, .check = check, .end = end };
    }

    fn of(context: *anyopaque) *Driven {
        return @ptrCast(@alignCast(context));
    }

    fn begin(context: *anyopaque, _: system.model.Environment, source: *system.model.Source) !void {
        const self = of(context);
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        self.pool = try .init(self.arena.allocator(), source.pick(usize, &.{ 3, 4, 64 }) * Pages.page_bytes);
        self.queue = try .init(self.arena.allocator(), &self.pool, Model.rows);
        self.model = .{};
    }

    fn end(context: *anyopaque) void {
        const self = of(context);
        self.model.deinit();
        self.arena.deinit();
    }

    fn step(context: *anyopaque, source: *system.model.Source, note: *system.model.Note) !system.model.Outcome {
        const self = of(context);
        const queue = &self.queue;
        const model = &self.model;
        const row: u32 = @intCast(source.below(Model.rows));
        const column: Column = .{ .world = row % 2, .x = @as(i32, @intCast(row)) - 3, .z = 5 - @as(i32, @intCast(row)) };
        const operation = source.below(40);
        note.print("{d} in {d}", .{ operation, row });
        switch (operation) {
            0 => if (!model.live[row]) {
                queue.open(row, column);
                model.live[row] = true;
            },
            1 => if (model.live[row]) {
                queue.setRunning(row, !model.running[row]);
                model.running[row] = !model.running[row];
            },
            2 => if (model.live[row]) {
                // Saved, gone from memory and back, with what stood still meanwhile moved on.
                const saved = &self.saved;
                const count = queue.pending(row, saved);
                try testing.expectEqual(model.containers[0][row].items.len + model.containers[1][row].items.len, count);
                queue.close(row);
                const moved = source.below(30);
                queue.open(row, column);
                for (saved[0..count]) |held| try queue.restore(row, held.event, held.trigger + moved, held.order);
                for (0..2) |scheduler| for (model.containers[scheduler][row].items) |*tick| {
                    tick.trigger += moved;
                };
                model.running[row] = false;
            },
            3...10 => {
                // Now and then on the same tick: one taken and scheduled again at once runs then.
                if (source.below(5) != 0) queue.advance();
                for ([_]Scheduler{ .block, .fluid }) |scheduler| {
                    var got: [64]Event = undefined;
                    var expected: [64]Event = undefined;
                    const limit = if (source.below(4) == 0) source.below(5) else got.len;
                    for (model.containers[@backingInt(scheduler)], model.running) |container, running| if (running) for (container.items) |tick| {
                        self.overdue += @intFromBool(tick.trigger < queue.now);
                    };
                    const count = model.take(scheduler, queue.now, expected[0..limit]);
                    try testing.expectEqual(count, queue.takeDue(scheduler, got[0..limit]));
                    try testing.expectEqualSlices(Event, expected[0..count], got[0..count]);
                    self.limited += @intFromBool(count == limit and limit > 0);
                    for (got[0..count]) |event| for (model.live, 0..) |_, at| if (queue.isOpen(@intCast(at)) and std.meta.eql(queue.rows.at(at).column, Column.of(event.world, event.position))) {
                        try testing.expect(!queue.scheduled(@intCast(at), event));
                    };
                }
            },
            else => if (model.live[row]) {
                const event: Event = .{
                    .world = column.world,
                    .position = .{ .x = column.x * 16 + @as(i32, @intCast(source.below(3))), .y = -64 + @as(i32, @intCast(source.below(3))), .z = column.z * 16 + 15 },
                    .kind = @intCast(source.below(2)),
                    .priority = @fromBackingInt(@as(i8, @intCast(source.below(7))) - 3),
                    .scheduler = if (source.chance(50)) .block else .fluid,
                };
                const delay = source.below(12);
                const there = queue.scheduled(row, event);
                queue.schedule(row, event, delay) catch |err| {
                    try testing.expectEqual(error.MemoryExhausted, err);
                    try testing.expect(!there and !queue.scheduled(row, event));
                    return .exhausted;
                };
                try model.add(row, .{ .event = event, .trigger = queue.now + delay, .order = queue.next_order - 1 });
                try testing.expect(queue.scheduled(row, event));
            },
        }
        return .done;
    }

    fn check(context: *anyopaque) !void {
        const self = of(context);
        var held: usize = 0;
        for (&self.model.containers) |*scheduler| for (scheduler) |container| {
            held += container.items.len;
        };
        try testing.expectEqual(held, self.queue.used);
        try self.queue.places.check();
    }
};

test "events run as LevelTicks drains its containers, however late columns are, whatever the limit, until memory runs out" {
    const state = try testing.allocator.create(Driven);
    defer testing.allocator.destroy(state);
    state.overdue = 0;
    state.limited = 0;
    try system.model.seeds(state.driven(), .{ .seeds = 6, .steps = 4000, .reach = &.{ .done, .exhausted } });
    try testing.expect(state.overdue > 200 and state.limited > 20);
}
