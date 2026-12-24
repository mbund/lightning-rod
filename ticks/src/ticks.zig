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
const lightning_rod = @import("lightning_rod");
const system = lightning_rod.system;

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
        /// Memory scheduled ticks live in. Null for a share of the pages of the process, as many as
        /// the machine has, with `guaranteed` always kept for ticks whatever else takes: a test or
        /// embedder gives its own, so runs are alike on any machine.
        memory: ?usize = null,
        /// Ticks run in one game tick. Vanilla runs at most 65536.
        per_tick: u32 = 1 << 16,
        /// Kinds of tick that may be registered.
        kinds: u16 = 64,

        /// What a share keeps for ticks: what servers had to themselves when that was all they had.
        pub const guaranteed = 16 * 1024 * 1024;
    };

    pub const Dependencies = struct {
        domains: *Domains,
        record_workspaces: *records.Workspaces,
        storage: storage.Space,
        inputs: *lightning_rod.Inputs,
        /// The pages of the process, shared with whatever else draws on them.
        memory: ?*lightning_rod.Memory = null,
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
    const record_version = 3;
    const still_loaded = std.math.maxInt(u64);
    /// The keys of what is no column's, whose keys are twelve bytes: the kinds saved, and the last
    /// run that saved any. A run's end is kept under its number. The clock is the simulation's tick.
    const kinds_key = "kinds";
    const run_key = "run";
    const names_max = 64 * 64;

    deps: Dependencies,
    config: Configuration,
    queue: queue.Queue,
    kinds: []KindEntry,
    kind_count: u16 = 0,
    /// By saved kind index, the registered kind it names, if any.
    saved_kinds: []?Kind,
    saved_kind_count: u16 = 0,
    names_resolved: bool = false,
    /// The saved kind names, each a length byte and the name, then names new to this world.
    names: [names_max]u8 = undefined,
    names_length: usize = 0,
    names_dirty: bool = false,
    pool: queue.Pages.Pool,
    /// Columns saved as still loaded, as they are in view but no more in memory.
    away: system.Sorted(queue.Pages, u96, void),
    /// This run of the server, the tick it began at, and whether that is saved. A run that saves
    /// nothing has no number: what is saved stands still from the end of the run that saved it,
    /// which is where the next run began.
    run: u32 = 0,
    begun: u64,
    /// When each run before this one ended, by its number, all read as the server starts.
    ends: []u64 = &.{},
    run_saved: bool = false,
    due: []Event,
    record: []u8,
    pending: []queue.Pending,
    started: bool = false,
    dropped: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Ticks {
        const self = try allocate(allocator, config, deps);
        errdefer self.pool.leave();
        self.names_length = try self.table().get(kinds_key, &self.names) orelse 0;
        try self.loadRuns(allocator);
        return self;
    }

    /// Which run last saved: this one is the next. Each run kept when the one before it ended, but
    /// for the last, which ended as this one began.
    fn loadRuns(self: *Ticks, allocator: std.mem.Allocator) !void {
        var bytes: [4]u8 = undefined;
        const length = try self.table().get(run_key, &bytes) orelse return;
        if (length != bytes.len) return error.CorruptTicks;
        const last = std.mem.readInt(u32, &bytes, .little);
        self.run = last + 1;
        self.ends = try allocator.alloc(u64, self.run);
        self.ends[last] = self.begun;
        var from: u32 = 0;
        while (from < last) {
            const count = @min(last - from, probe_max);
            var keys: [probe_max][7]u8 = undefined;
            var values: [probe_max][8]u8 = undefined;
            var requests: [probe_max]records.Get = undefined;
            var lengths: [probe_max]?usize = undefined;
            for (keys[0..count], values[0..count], requests[0..count], from..) |*key, *value, *request, run| {
                key.* = runKey(@intCast(run));
                request.* = .{ .key = key, .destination = value };
            }
            try self.table().getBatch(requests[0..count], lengths[0..count]);
            for (values[0..count], lengths[0..count], self.ends[from..][0..count]) |*value, found, *end| {
                if (found != value.len) return error.CorruptTicks;
                end.* = std.mem.readInt(u64, value, .little);
            }
            from += count;
        }
    }

    /// Reserves everything and reads nothing.
    pub fn allocate(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Ticks {
        if (config.per_tick == 0 or config.kinds == 0) return error.InvalidConfiguration;
        const self = try allocator.create(Ticks);
        self.* = .{
            .deps = deps,
            .config = config,
            .queue = undefined,
            .pool = undefined,
            .away = undefined,
            .kinds = try allocator.alloc(KindEntry, config.kinds),
            .saved_kinds = try allocator.alloc(?Kind, config.kinds),
            .due = try allocator.alloc(Event, config.per_tick),
            .record = undefined,
            .pending = undefined,
            .begun = deps.inputs.tick,
        };
        try self.pool.begin(allocator, .{ .name = "ticks", .fixed = config.memory, .shared = if (deps.memory) |memory| try memory.pages() else null, .guaranteed = Configuration.guaranteed });
        errdefer self.pool.leave();
        // A column saves or reads at most one tick of each kind at each of its blocks, and no more
        // than the memory holds, whatever the machine. Kinds saved by any run are as many as may
        // register. Each is written before it is read, below the length read or the count taken, so
        // its room is reserved.
        const most = @min(queue.Queue.most(&self.pool), queue.column_cells * @as(usize, config.kinds));
        self.record = try system.Reserved(u8).places(allocator, header_bytes + most * entry_bytes);
        self.pending = try system.Reserved(queue.Pending).places(allocator, most);
        self.queue = try .init(allocator, &self.pool, deps.domains.simulation.capacity());
        self.queue.resumeAt(deps.inputs.tick);
        self.away = try .init(allocator, &self.pool);
        return self;
    }

    /// As its world closes: every page it holds of the pages of the process goes back.
    pub fn close(self: *Ticks, _: *lightning_rod.Closing) void {
        self.pool.leave();
    }

    /// Registers a kind of tick while the server starts. The name keeps saved ticks of the kind
    /// across restarts that register kinds in another order.
    pub fn register(self: *Ticks, name: []const u8, scheduler: Scheduler, handler: Handler) !Kind {
        assert(!self.started and !self.names_resolved);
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
        try self.followDomains();
        self.queue.advance();
        assert(self.queue.now == self.deps.inputs.tick);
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
        try self.resolveNames();
        const count = try self.read(column);
        for (self.pending[0..count]) |found| self.queue.restore(row, found.event, found.trigger, found.order) catch {
            self.dropped += 1;
            return error.TickCapacity;
        };
        // What is saved says it left, or is of an earlier run, unless it was only out of memory.
        self.queue.rows[row].dirty = count > 0 and !was_away;
        if (self.queue.rows[row].dirty) self.queue.any_dirty = true;
    }

    /// How long a column's delays stood still, saved as unloaded at a tick or as loaded by a run.
    fn stoodStill(self: *Ticks, left: u64, run: u32) !u64 {
        if (left != still_loaded) return self.queue.now -| left;
        if (run == self.run) return 0;
        // The server went down with it loaded: from when that run ended.
        if (run > self.run) return error.CorruptTicks;
        return self.queue.now -| self.ends[run];
    }

    /// A column's ticks as they lie in its record.
    const Saved = struct {
        owner: *Ticks,
        bytes: []const u8,
        at: usize,
        left: u64,
        run: u32,

        fn init(owner: *Ticks, bytes: []const u8) !Saved {
            if (bytes.len < header_bytes or bytes[0] != record_version) return error.CorruptTicks;
            if (bytes.len != header_bytes + @as(usize, std.mem.readInt(u32, bytes[13..17], .little)) * entry_bytes) return error.CorruptTicks;
            return .{ .owner = owner, .bytes = bytes, .at = header_bytes, .left = std.mem.readInt(u64, bytes[1..9], .little), .run = std.mem.readInt(u32, bytes[9..13], .little) };
        }

        fn next(self: *Saved, column: Column) !?queue.Pending {
            while (self.at < self.bytes.len) {
                const entry = self.bytes[self.at..];
                self.at += entry_bytes;
                const saved = std.mem.readInt(u16, entry[5..7], .little);
                if (saved >= self.owner.saved_kind_count) return error.CorruptTicks;
                // Ticks of a kind no plugin registers any more are dropped.
                const kind = self.owner.saved_kinds[saved] orelse continue;
                const priority: i8 = @bitCast(entry[7]);
                const y = std.mem.readInt(i32, entry[1..5], .little);
                if (priority < -3 or priority > 3 or y < queue.y_min or y >= queue.y_end) return error.CorruptTicks;
                const found: queue.Pending = .{
                    .event = .{
                        .world = column.world,
                        .position = .{ .x = column.x * 16 + (entry[0] & 15), .y = y, .z = column.z * 16 + (entry[0] >> 4) },
                        .kind = kind,
                        .priority = @fromBackingInt(@intCast(priority)),
                        .scheduler = self.owner.kinds[kind].scheduler,
                    },
                    .trigger = std.mem.readInt(u64, entry[8..16], .little),
                    .order = std.mem.readInt(u64, entry[16..24], .little),
                };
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
        try self.table().put(&key, self.record[0..length]);
    }

    /// A column came into view and not into memory: its delays run on from now, as vanilla has it
    /// loaded.
    fn entered(self: *Ticks, column: Column) !void {
        try self.resolveNames();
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
        try self.resolveNames();
        const column = Column.of(event.world, event.position);
        const count = try self.read(column);
        for (self.pending[0..count]) |held| if (held.event.kind == event.kind and std.meta.eql(held.event.position, event.position)) return;
        if (count == self.pending.len) return error.TickCapacity;
        self.pending[count] = .{ .event = event, .trigger = self.queue.now + delay, .order = self.queue.takeOrder() };
        const in_view = self.deps.domains.view.reached(.{ .world = column.world, .x = column.x, .z = column.z }, .loaded);
        if (in_view) _ = try self.away.add(awayKey(column), {});
        try self.write(column, self.pending[0 .. count + 1], if (in_view) still_loaded else self.queue.now);
    }

    /// Gives each registered kind its saved index once, when every kind is registered.
    fn resolveNames(self: *Ticks) !void {
        if (self.names_resolved) return;
        self.names_resolved = true;
        @memset(self.saved_kinds, null);
        const bytes = &self.names;
        const length = self.names_length;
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

    pub fn checkpoint(self: *Ticks, _: storage.Space) !void {
        try self.resolveNames();
        if (self.names_dirty) {
            // Names of kinds no plugin registers any more stay, so their saved ticks keep their kind.
            try self.table().put(kinds_key, self.names[0..self.names_length]);
            self.names_dirty = false;
        }
        if (!self.queue.any_dirty) return;
        var kept = false;
        for (self.queue.rows, 0..) |*state, row| if (state.dirty) {
            if (state.live) try self.save(@intCast(row), still_loaded) else kept = true;
        };
        self.queue.any_dirty = kept;
    }

    /// Once a run, as it first saves: the run before ended where this one began.
    fn saveRun(self: *Ticks) !void {
        if (self.run_saved) return;
        if (self.run > 0) {
            var end: [8]u8 = undefined;
            std.mem.writeInt(u64, &end, self.begun, .little);
            try self.table().put(&runKey(self.run - 1), &end);
        }
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, self.run, .little);
        try self.table().put(run_key, &bytes);
        self.run_saved = true;
    }

    fn save(self: *Ticks, row: u32, left: u64) !void {
        const count = self.queue.pending(row, self.pending);
        assert(count <= self.pending.len);
        try self.write(self.queue.rows[row].column, self.pending[0..count], left);
        self.queue.rows[row].dirty = false;
    }

    /// Writes a column's record, or takes it out if nothing is scheduled there.
    fn write(self: *Ticks, column: Column, held: []const queue.Pending, left: u64) !void {
        try self.resolveNames();
        const key = columnKey(column);
        if (held.len == 0) return self.table().put(&key, null);
        try self.saveRun();
        encodeHeader(self.record[0..header_bytes], left, self.run, held.len);
        for (held, 0..) |item, index| {
            encodeEntry(self.record[header_bytes + index * entry_bytes ..][0..entry_bytes], item.event.position, self.kinds[item.event.kind].saved.?, item.event.priority, item.trigger, item.order);
        }
        try self.table().put(&key, self.record[0 .. header_bytes + held.len * entry_bytes]);
    }

    fn encodeHeader(header: *[header_bytes]u8, left: u64, run: u32, count: usize) void {
        header[0] = record_version;
        std.mem.writeInt(u64, header[1..9], left, .little);
        std.mem.writeInt(u32, header[9..13], run, .little);
        std.mem.writeInt(u32, header[13..17], @intCast(count), .little);
    }

    fn encodeEntry(entry: *[entry_bytes]u8, position: Position, saved_kind: u16, priority: Priority, trigger: u64, order: u64) void {
        entry[0] = @intCast((position.x & 15) | ((position.z & 15) << 4));
        std.mem.writeInt(i32, entry[1..5], position.y, .little);
        std.mem.writeInt(u16, entry[5..7], saved_kind, .little);
        entry[7] = @bitCast(@backingInt(priority));
        std.mem.writeInt(u64, entry[8..16], trigger, .little);
        std.mem.writeInt(u64, entry[16..24], order, .little);
    }

    /// Ticks a world import brings from vanilla's chunks, written as a column leaving memory
    /// writes its own: unloaded at tick zero, so each is due its delay after its column first
    /// loads, with its kind by name. They run in the order the import lists them among those due
    /// together.
    pub const Import = struct {
        table: records.Table,
        /// The most ticks a column of any server reads back, what the memory kept for ticks holds.
        most: usize,
        record: []u8,
        names: [names_max]u8 = undefined,
        names_length: usize = 0,
        name_count: u16 = 0,
        order: u64 = 0,

        pub const Tick = struct {
            /// The registered name of its kind, vanilla's block or fluid name.
            name: []const u8,
            position: Position,
            /// Game ticks until it is due, overdue when below zero.
            delay: i64,
            priority: Priority,
        };

        pub fn init(allocator: std.mem.Allocator, table_: records.Table) !Import {
            const most = queue.Queue.mostIn(Configuration.guaranteed);
            return .{ .table = table_, .most = most, .record = try allocator.alloc(u8, header_bytes + most * entry_bytes) };
        }

        /// A column's ticks, as vanilla listed them.
        pub fn column(self: *Import, at: Column, listed: []const Tick) !void {
            if (listed.len == 0) return;
            if (listed.len > self.most) return error.TickCapacity;
            encodeHeader(self.record[0..header_bytes], 0, 0, listed.len);
            for (listed, 0..) |each, index| {
                if (!std.meta.eql(Column.of(at.world, each.position), at) or each.position.y < queue.y_min or each.position.y >= queue.y_end) return error.InvalidTick;
                // Places of tick zero, before any a server takes.
                if (self.order == 1 << queue.Queue.order_bits) return error.TickCapacity;
                encodeEntry(self.record[header_bytes + index * entry_bytes ..][0..entry_bytes], each.position, try self.nameIndex(each.name), each.priority, @intCast(@max(each.delay, 0)), self.order);
                self.order += 1;
            }
            try self.table.put(&columnKey(at), self.record[0 .. header_bytes + listed.len * entry_bytes]);
        }

        /// The names of the kinds written, once every column is.
        pub fn finish(self: *Import) !void {
            if (self.name_count > 0) try self.table.put(kinds_key, self.names[0..self.names_length]);
        }

        fn nameIndex(self: *Import, name: []const u8) !u16 {
            if (name.len == 0 or name.len > 64) return error.InvalidName;
            var at: usize = 0;
            var index: u16 = 0;
            while (at < self.names_length) : (index += 1) {
                const size = self.names[at];
                if (std.mem.eql(u8, self.names[at + 1 ..][0..size], name)) return index;
                at += 1 + size;
            }
            if (self.names_length + 1 + name.len > self.names.len or self.name_count == (Configuration{}).kinds) return error.KindCapacity;
            self.names[self.names_length] = @intCast(name.len);
            @memcpy(self.names[self.names_length + 1 ..][0..name.len], name);
            self.names_length += 1 + name.len;
            self.name_count += 1;
            return index;
        }
    };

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
