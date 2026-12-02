//! Scheduled block ticks: systems schedule an event at a block for a later game tick, and their
//! handler runs then, in vanilla's order. A column's are in memory with its row of the domains, and
//! run where the domains say blocks tick. Times are ticks of one clock: what came due while a column
//! did not run is run when it does. Only while vanilla would have the column unloaded do its delays
//! stand still, so a column that leaves memory is saved with the tick it was unloaded at, or as
//! still loaded, when that follows as it leaves the view.

const std = @import("std");
const records = @import("records");
const storage = @import("storage");
const Domains = @import("domains").domains.Domains;
const queue = @import("queue.zig");
const system = @import("lightning_rod").system;

const assert = std.debug.assert;

pub const Column = queue.Column;
pub const Position = queue.Position;
pub const Priority = queue.Priority;
pub const Kind = queue.Kind;
pub const Event = queue.Event;
pub const Scheduler = queue.Scheduler;

pub const Ticks = struct {
    pub const id = "lightning_rod:ticks";

    pub const Configuration = struct {
        /// Memory scheduled ticks live in.
        memory: usize = 16 * 1024 * 1024,
        /// Ticks run in one game tick. Vanilla runs at most 65536.
        per_tick: u32 = 1 << 16,
        /// Ticks one column may save.
        column_events: u32 = 1 << 14,
        /// Kinds of tick that may be registered.
        kinds: u16 = 64,
    };

    pub const Dependencies = struct {
        domains: *Domains,
        record_workspaces: *records.Workspaces,
        storage: storage.Space,
    };

    pub const Handler = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque, Event) anyerror!void,

        pub fn init(comptime Context: type, context: *Context, comptime run: fn (*Context, Event) anyerror!void) Handler {
            const Adapter = struct {
                fn call(raw: *anyopaque, event: Event) anyerror!void {
                    return run(@ptrCast(@alignCast(raw)), event);
                }
            };
            return .{ .context = context, .run = Adapter.call };
        }
    };

    const KindEntry = struct { name: []const u8, scheduler: Scheduler, handler: Handler, saved: ?u16 = null };

    /// Saved bytes per tick: local x and z, y, saved kind, priority, trigger and place.
    const entry_bytes = 1 + 4 + 2 + 1 + 8 + 8;
    /// Before them: the version, the tick the column was unloaded at, `still_loaded` if it was not, and
    /// the run of the server that wrote it, then how many.
    const header_bytes = 1 + 8 + 4 + 4;
    const record_version = 2;
    /// As kept before, with the delay each had left and in the order they were scheduled.
    const delays_version = 1;
    const delay_bytes = 1 + 4 + 2 + 1 + 4;
    const still_loaded = std.math.maxInt(u64);
    /// The keys of what is no column's, whose keys are twelve bytes: the kinds saved, and the clock
    /// with the run. A run's end is kept under its number.
    const kinds_key = "kinds";
    const clock_key = "clock";
    const names_max = 64 * 64;

    deps: Dependencies,
    config: Configuration,
    queue: queue.Queue,
    kinds: []KindEntry,
    kind_count: u16 = 0,
    /// By saved kind index, the registered kind it names, if any.
    saved_kinds: []?Kind,
    saved_kind_count: u16 = 0,
    names_loaded: bool = false,
    /// The saved kind names, each a length byte and the name, then names new to this world.
    names: [names_max]u8 = undefined,
    names_length: usize = 0,
    names_dirty: bool = false,
    pool: queue.Pages.Pool,
    /// Columns saved as still loaded, as they are in view but no more in memory.
    away: system.Sorted(queue.Pages, u96, void),
    /// This run of the server, the clock it began at, and whether that is saved.
    run: u32 = 0,
    begun: u64 = 0,
    clock_loaded: bool = false,
    run_saved: bool = false,
    saved_now: u64 = 0,
    due: []Event,
    record: []u8,
    pending: []queue.Pending,
    started: bool = false,
    dropped: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Ticks {
        if (config.per_tick == 0 or config.column_events == 0 or config.kinds == 0) return error.InvalidConfiguration;
        const self = try allocator.create(Ticks);
        self.* = .{
            .deps = deps,
            .config = config,
            .queue = undefined,
            .pool = try .init(allocator, config.memory),
            .away = undefined,
            .kinds = try allocator.alloc(KindEntry, config.kinds),
            .saved_kinds = try allocator.alloc(?Kind, config.kinds),
            .due = try allocator.alloc(Event, config.per_tick),
            .record = try allocator.alloc(u8, header_bytes + @as(usize, config.column_events) * entry_bytes),
            .pending = try allocator.alloc(queue.Pending, config.column_events),
        };
        self.queue = try .init(allocator, &self.pool, deps.domains.simulation.capacity());
        self.away = try .init(allocator, &self.pool);
        return self;
    }

    /// Storage is read only as columns load, so allocating is initializing.
    pub fn allocate(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Ticks {
        return init(allocator, config, deps);
    }

    /// Registers a kind of tick while the server starts. The name keeps saved ticks of the kind
    /// across restarts that register kinds in another order.
    pub fn register(self: *Ticks, name: []const u8, scheduler: Scheduler, handler: Handler) !Kind {
        assert(!self.started and !self.names_loaded);
        if (name.len == 0 or name.len > 64) return error.InvalidName;
        for (self.kinds[0..self.kind_count]) |entry| if (std.mem.eql(u8, entry.name, name)) return error.DuplicateKind;
        if (self.kind_count == self.kinds.len) return error.KindCapacity;
        self.kinds[self.kind_count] = .{ .name = name, .scheduler = scheduler, .handler = handler };
        self.kind_count += 1;
        return self.kind_count - 1;
    }

    /// Schedules a tick `delay` game ticks from now. A tick of the same kind already scheduled at the
    /// block keeps its time, as in vanilla. In a column not in memory it goes to the store.
    pub fn schedule(self: *Ticks, event: Event, delay: u32) !void {
        assert(event.kind < self.kind_count);
        var queued = event;
        queued.scheduler = self.kinds[event.kind].scheduler;
        const row = self.rowOf(Column.of(event.world, event.position)) orelse return self.scheduleAway(queued, delay);
        self.queue.schedule(row, queued, delay) catch {
            self.dropped += 1;
            return error.TickCapacity;
        };
    }

    /// Whether a tick of its kind is scheduled at a block, and not taken to be run.
    pub fn scheduled(self: *Ticks, event: Event) bool {
        var queued = event;
        queued.scheduler = self.kinds[event.kind].scheduler;
        const row = self.rowOf(Column.of(event.world, event.position)) orelse return false;
        return self.queue.scheduled(row, queued);
    }

    /// The row a column's ticks are in memory under. The domains may have moved on since.
    fn rowOf(self: *const Ticks, column: Column) ?u32 {
        const row = self.deps.domains.simulation.find(.{ .world = column.world, .x = column.x, .z = column.z });
        if (row == std.math.maxInt(u32)) return null;
        const state = &self.queue.rows[row];
        return if (state.live and std.meta.eql(state.column, column)) row else null;
    }

    pub fn now(self: *const Ticks) u64 {
        return self.queue.now;
    }

    /// Columns that went are saved, those that came bring theirs, and those that run are told apart.
    fn followDomains(self: *Ticks) !void {
        const domains = self.deps.domains;
        for (domains.stopped(.blocks)) |change| if (self.queue.rows[change.row].live) self.queue.setRunning(change.row, false);
        for (domains.simulation.stopped(.readable)) |change| if (self.queue.rows[change.row].live) try self.leave(change.row, domains.view.reached(change.column, .loaded));
        for (domains.view.stopped(.loaded)) |change| {
            const column: Column = .{ .world = change.column.world, .x = change.column.x, .z = change.column.z };
            if (self.away.remove(awayKey(column)) != null) try self.unloaded(column);
        }
        // Most columns have no record: which do is asked for a run of columns at once.
        var recorded: [probe_max]bool = undefined;
        var columns: [probe_max]Column = undefined;
        const coming = domains.simulation.started(.readable);
        var start: usize = 0;
        while (start < coming.len) {
            const some = coming[start..@min(coming.len, start + probe_max)];
            start += some.len;
            for (some, columns[0..some.len]) |change, *column| column.* = .{ .world = change.column.world, .x = change.column.x, .z = change.column.z };
            try self.probe(columns[0..some.len], recorded[0..some.len]);
            for (some, columns[0..some.len], recorded[0..some.len]) |change, column, held| {
                self.queue.open(change.row, column);
                const was_away = self.away.remove(awayKey(column)) != null;
                if (held) try self.load(change.row, column, was_away);
            }
        }
        const seen = domains.view.started(.loaded);
        start = 0;
        while (start < seen.len) {
            const some = seen[start..@min(seen.len, start + probe_max)];
            start += some.len;
            for (some, columns[0..some.len]) |change, *column| column.* = .{ .world = change.column.world, .x = change.column.x, .z = change.column.z };
            try self.probe(columns[0..some.len], recorded[0..some.len]);
            for (some, columns[0..some.len], recorded[0..some.len]) |_, column, held| {
                if (held and self.rowOf(column) == null) try self.entered(column);
            }
        }
        for (domains.started(.blocks)) |change| self.queue.setRunning(change.row, true);
    }

    const probe_max = 192;

    /// Whether each column has a record, in one read of the store.
    fn probe(self: *Ticks, columns: []const Column, recorded: []bool) !void {
        assert(columns.len == recorded.len and columns.len <= probe_max);
        var keys: [probe_max][12]u8 = undefined;
        var requests: [probe_max]records.Get = undefined;
        var lengths: [probe_max]?usize = undefined;
        for (columns, keys[0..columns.len], requests[0..columns.len]) |column, *row_key, *request| {
            row_key.* = columnKey(column);
            request.* = .{ .key = row_key, .destination = &.{} };
        }
        try self.table().prefixesBatch(requests[0..columns.len], lengths[0..columns.len]);
        for (lengths[0..columns.len], recorded) |length, *held| held.* = length != null;
    }

    /// Ticks after Domains, so they are current, and before what reacts to block changes.
    pub fn tick(self: *Ticks) !void {
        self.started = true;
        try self.loadClock();
        try self.followDomains();
        self.queue.advance();
        // ServerWorld.tick runs the block scheduler and then the fluid one, each taking what is
        // due before it runs any, at most 65536 by default.
        for ([_]Scheduler{ .block, .fluid }) |scheduler| {
            const count = self.queue.takeDue(scheduler, self.due);
            for (self.due[0..count]) |event| try self.kinds[event.kind].handler.run(self.kinds[event.kind].handler.context, event);
        }
    }

    fn table(self: *const Ticks) records.Table {
        return records.Table.init(self.deps.storage, self.deps.record_workspaces.resources);
    }

    /// A column's saved ticks come into memory, moved on by as long as it was unloaded.
    fn load(self: *Ticks, row: u32, column: Column, was_away: bool) !void {
        try self.loadNames();
        const count = try self.read(column);
        for (self.pending[0..count]) |found| self.queue.restore(row, found.event, found.trigger, found.order) catch {
            self.dropped += 1;
            return error.TickCapacity;
        };
        // What is saved says it left, or is of an earlier run, unless it was only out of memory.
        self.queue.rows[row].dirty = count > 0 and !was_away;
    }

    /// How long a column's delays stood still, saved as unloaded at a tick or as loaded by a run.
    fn stoodStill(self: *Ticks, left: u64, run: u32) !u64 {
        if (left != still_loaded) return self.queue.now -| left;
        if (run == self.run) return 0;
        // The server went down with it loaded: from when that run ended.
        var end: [8]u8 = undefined;
        const found = try self.table().get(&runKey(run), &end);
        return self.queue.now -| if (found == 8) std.mem.readInt(u64, &end, .little) else self.begun;
    }

    /// A column's ticks as they lie in its record.
    const Saved = struct {
        owner: *Ticks,
        bytes: []const u8,
        at: usize,
        older: bool,
        left: u64,
        run: u32,

        fn init(owner: *Ticks, bytes: []const u8) !Saved {
            if (bytes.len < 5) return error.CorruptTicks;
            if (bytes[0] == delays_version) {
                if (bytes.len != 5 + @as(usize, std.mem.readInt(u32, bytes[1..5], .little)) * delay_bytes) return error.CorruptTicks;
                return .{ .owner = owner, .bytes = bytes, .at = 5, .older = true, .left = owner.queue.now, .run = 0 };
            }
            if (bytes[0] != record_version or bytes.len < header_bytes) return error.CorruptTicks;
            if (bytes.len != header_bytes + @as(usize, std.mem.readInt(u32, bytes[13..17], .little)) * entry_bytes) return error.CorruptTicks;
            return .{ .owner = owner, .bytes = bytes, .at = header_bytes, .older = false, .left = std.mem.readInt(u64, bytes[1..9], .little), .run = std.mem.readInt(u32, bytes[9..13], .little) };
        }

        fn next(self: *Saved, column: Column) !?queue.Pending {
            while (self.at < self.bytes.len) {
                const entry = self.bytes[self.at..];
                self.at += if (self.older) delay_bytes else entry_bytes;
                const saved = std.mem.readInt(u16, entry[5..7], .little);
                if (saved >= self.owner.saved_kind_count) return error.CorruptTicks;
                // Ticks of a kind no plugin registers any more are dropped.
                const kind = self.owner.saved_kinds[saved] orelse continue;
                const priority: i8 = @bitCast(entry[7]);
                const y = std.mem.readInt(i32, entry[1..5], .little);
                if (priority < -3 or priority > 3 or y < -4096 or y >= 4096) return error.CorruptTicks;
                var found: queue.Pending = .{
                    .event = .{
                        .world = column.world,
                        .position = .{ .x = column.x * 16 + (entry[0] & 15), .y = y, .z = column.z * 16 + (entry[0] >> 4) },
                        .kind = kind,
                        .priority = @fromBackingInt(@intCast(priority)),
                        .scheduler = self.owner.kinds[kind].scheduler,
                    },
                    .trigger = undefined,
                    .order = undefined,
                };
                if (self.older) {
                    found.trigger = self.owner.queue.now + std.mem.readInt(u32, entry[8..12], .little);
                    found.order = self.owner.queue.takeOrder();
                } else {
                    found.trigger = std.mem.readInt(u64, entry[8..16], .little);
                    found.order = std.mem.readInt(u64, entry[16..24], .little);
                }
                return found;
            }
            return null;
        }
    };

    /// A column leaves memory. Vanilla has it loaded as long as it is in view.
    fn leave(self: *Ticks, row: u32, in_view: bool) !void {
        const state = &self.queue.rows[row];
        const column = state.column;
        if (state.dirty or state.count > 0) try self.save(row, if (in_view) still_loaded else self.queue.now);
        if (in_view and state.count > 0) _ = try self.away.add(awayKey(column), {});
        self.queue.close(row);
    }

    /// A column in view but not in memory left the view: its delays stand still from now.
    fn unloaded(self: *Ticks, column: Column) !void {
        const key = columnKey(column);
        const length = try self.table().get(&key, self.record) orelse return;
        if (length < header_bytes or self.record[0] != record_version) return error.CorruptTicks;
        std.mem.writeInt(u64, self.record[1..9], self.queue.now, .little);
        try self.saveClock();
        try self.table().put(&key, self.record[0..length]);
    }

    /// A column came into view and not into memory: its delays run on from now, as vanilla has it
    /// loaded.
    fn entered(self: *Ticks, column: Column) !void {
        try self.loadNames();
        const count = try self.read(column);
        if (count == 0) return;
        try self.write(column, self.pending[0..count], still_loaded);
        _ = try self.away.add(awayKey(column), {});
    }

    /// A column's saved ticks, moved on by as long as it was unloaded, in `pending`.
    fn read(self: *Ticks, column: Column) !usize {
        const length = try self.table().get(&columnKey(column), self.record) orelse return 0;
        var saved: Saved = try .init(self, self.record[0..length]);
        const still = try self.stoodStill(saved.left, saved.run);
        var count: usize = 0;
        while (try saved.next(column)) |found| : (count += 1) {
            if (count == self.pending.len) return error.CorruptTicks;
            self.pending[count] = found;
            self.pending[count].trigger += still;
        }
        return count;
    }

    /// Schedules in a column that is not in memory, in its record.
    fn scheduleAway(self: *Ticks, event: Event, delay: u32) !void {
        try self.loadClock();
        try self.loadNames();
        const column = Column.of(event.world, event.position);
        const count = try self.read(column);
        for (self.pending[0..count]) |held| if (held.event.kind == event.kind and std.meta.eql(held.event.position, event.position)) return;
        if (count == self.pending.len) return error.TickCapacity;
        self.pending[count] = .{ .event = event, .trigger = self.queue.now + delay, .order = self.queue.takeOrder() };
        const in_view = self.deps.domains.view.reached(.{ .world = column.world, .x = column.x, .z = column.z }, .loaded);
        if (in_view) _ = try self.away.add(awayKey(column), {});
        try self.write(column, self.pending[0 .. count + 1], if (in_view) still_loaded else self.queue.now);
    }

    /// Reads the names of saved kinds once, and gives each registered kind its saved index.
    fn loadNames(self: *Ticks) !void {
        if (self.names_loaded) return;
        self.names_loaded = true;
        @memset(self.saved_kinds, null);
        const bytes = &self.names;
        if (try self.table().get(kinds_key, bytes)) |length| {
            self.names_length = length;
            var at: usize = 0;
            while (at < length) {
                const size = bytes[at];
                if (size == 0 or at + 1 + size > length or self.saved_kind_count == self.saved_kinds.len) return error.CorruptTicks;
                const name = bytes[at + 1 ..][0..size];
                for (self.kinds[0..self.kind_count], 0..) |*entry, kind| if (std.mem.eql(u8, entry.name, name)) {
                    entry.saved = self.saved_kind_count;
                    self.saved_kinds[self.saved_kind_count] = @intCast(kind);
                };
                self.saved_kind_count += 1;
                at += 1 + size;
            }
        }
        // Kinds new to this world are named after the saved ones.
        for (self.kinds[0..self.kind_count], 0..) |*entry, kind| if (entry.saved == null) {
            if (self.saved_kind_count == self.saved_kinds.len) return error.KindCapacity;
            entry.saved = self.saved_kind_count;
            self.saved_kinds[self.saved_kind_count] = @intCast(kind);
            self.saved_kind_count += 1;
            if (self.names_length + 1 + entry.name.len > self.names.len) return error.KindCapacity;
            self.names[self.names_length] = @intCast(entry.name.len);
            @memcpy(self.names[self.names_length + 1 ..][0..entry.name.len], entry.name);
            self.names_length += 1 + entry.name.len;
            self.names_dirty = true;
        };
    }

    /// Reads the clock once. A run begins at the tick the last one saved.
    fn loadClock(self: *Ticks) !void {
        if (self.clock_loaded) return;
        self.clock_loaded = true;
        var bytes: [12]u8 = undefined;
        if (try self.table().get(clock_key, &bytes)) |length| {
            if (length != bytes.len) return error.CorruptTicks;
            self.queue.resumeAt(std.mem.readInt(u64, bytes[0..8], .little));
            self.run = std.mem.readInt(u32, bytes[8..12], .little) + 1;
        }
        self.begun = self.queue.now;
        self.saved_now = self.queue.now;
    }

    pub fn checkpoint(self: *Ticks, _: storage.Space) !void {
        try self.loadClock();
        try self.loadNames();
        if (self.names_dirty) {
            // Names of kinds no plugin registers any more stay, so their saved ticks keep their kind.
            try self.table().put(kinds_key, self.names[0..self.names_length]);
            self.names_dirty = false;
        }
        for (self.queue.rows, 0..) |*state, row| if (state.live and state.dirty) try self.save(@intCast(row), still_loaded);
        // The clock is saved while anything goes by it.
        if (self.queue.used > 0 or self.away.len > 0 or self.run_saved) try self.saveClock();
    }

    /// Once a tick at most, with whatever goes by it, so what a crash leaves is never of a later time
    /// than the clock it left.
    fn saveClock(self: *Ticks) !void {
        if (self.run_saved and self.saved_now == self.queue.now) return;
        if (!self.run_saved and self.run > 0) {
            var end: [8]u8 = undefined;
            std.mem.writeInt(u64, &end, self.begun, .little);
            try self.table().put(&runKey(self.run - 1), &end);
        }
        var bytes: [12]u8 = undefined;
        std.mem.writeInt(u64, bytes[0..8], self.queue.now, .little);
        std.mem.writeInt(u32, bytes[8..12], self.run, .little);
        try self.table().put(clock_key, &bytes);
        self.run_saved = true;
        self.saved_now = self.queue.now;
    }

    fn save(self: *Ticks, row: u32, left: u64) !void {
        const count = self.queue.pending(row, self.pending);
        if (count > self.pending.len) return error.ColumnTickCapacity;
        try self.write(self.queue.rows[row].column, self.pending[0..count], left);
        self.queue.rows[row].dirty = false;
    }

    /// Writes a column's record, or takes it out if nothing is scheduled there.
    fn write(self: *Ticks, column: Column, held: []const queue.Pending, left: u64) !void {
        try self.loadNames();
        const key = columnKey(column);
        if (held.len == 0) return self.table().put(&key, null);
        try self.saveClock();
        self.record[0] = record_version;
        std.mem.writeInt(u64, self.record[1..9], left, .little);
        std.mem.writeInt(u32, self.record[9..13], self.run, .little);
        std.mem.writeInt(u32, self.record[13..17], @intCast(held.len), .little);
        for (held, 0..) |item, index| {
            const entry = self.record[header_bytes + index * entry_bytes ..][0..entry_bytes];
            entry[0] = @intCast((item.event.position.x & 15) | ((item.event.position.z & 15) << 4));
            std.mem.writeInt(i32, entry[1..5], item.event.position.y, .little);
            std.mem.writeInt(u16, entry[5..7], self.kinds[item.event.kind].saved.?, .little);
            entry[7] = @bitCast(@backingInt(item.event.priority));
            std.mem.writeInt(u64, entry[8..16], item.trigger, .little);
            std.mem.writeInt(u64, entry[16..24], item.order, .little);
        }
        try self.table().put(&key, self.record[0 .. header_bytes + held.len * entry_bytes]);
    }

    fn awayKey(column: Column) u96 {
        return @as(u96, column.world) << 64 | @as(u96, @as(u32, @bitCast(column.x))) << 32 | @as(u32, @bitCast(column.z));
    }

    fn runKey(run: u32) [7]u8 {
        var key: [7]u8 = "end\x00\x00\x00\x00".*;
        std.mem.writeInt(u32, key[3..7], run, .big);
        return key;
    }

    fn columnKey(column: Column) [12]u8 {
        var key: [12]u8 = undefined;
        std.mem.writeInt(u32, key[0..4], column.world, .big);
        std.mem.writeInt(i32, key[4..8], column.x, .big);
        std.mem.writeInt(i32, key[8..12], column.z, .big);
        return key;
    }
};
