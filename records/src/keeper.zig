//! The keeper: it owns every table while the server runs, on one thread. Other threads hand it rows
//! and ask it to read, in one order, so a read sees what was written before it and no table is
//! ever touched by two threads.
//!
//! Rows handed over go to the log, and at once into their tables, whose pages the store rewrites
//! in place until they are committed. The log alone makes them durable: a commit ends with a
//! marker, synced while the keeper goes on. The store commits its pages now and then, at a marker
//! with nothing past it applied, and the log before that is not needed again. Nothing the keeper
//! does between commits waits for a sync: reads and rows handed over go on while one is out.
//!
//! Every commit writes its marker, but only a commit with rows, or the first one without rows after
//! one with rows, is synced. A commit without rows after one without rows changes nothing a crash
//! could lose, so it counts as durable once the commits before it are: an idle server writes a
//! marker a tick and syncs nothing. A power cut can then take back the markers past the last sync,
//! so the tick a store opened again recovers may be earlier than the last durable one, but only by
//! ticks with no rows: the world is the same, and only the tick count goes back. A process that
//! dies without the power going keeps every marker it wrote, as the kernel holds them.
//!
//! What is handed over lies in a ring of bytes. With it full, whoever hands over waits: a disk far
//! slower than the game slows the game, and nothing is lost.

const std = @import("std");
const storage = @import("storage");
const waits = storage.system.waits;
const Bell = storage.system.loop.Bell;
const Reserved = storage.system.Reserved;
const Ring = storage.system.ReservedAligned(u8, .@"8");
const metrics = @import("metrics");
const log_module = @import("log.zig");
const table_module = @import("table.zig");
const Arrivals = @import("arrivals.zig").Arrivals;

const assert = std.debug.assert;
const Log = log_module.Log;
const Table = table_module.Table;

pub const Keeper = struct {
    pub const Configuration = struct {
        /// The ring rows are handed over in, a power of two.
        ring_bytes: usize = 32 * 1024 * 1024,
        /// How much of the log gathers before it goes to the file, unless a commit ends first.
        buffer_bytes: usize = log_module.default_buffer_bytes,
        /// Where the log counts what it writes, by kind.
        metrics: ?*metrics.Registry = null,
        /// Each row is held to what its table stores before it goes in: rows handed over unchanged
        /// are counted, and every table's rows are hashed as they stand at each commit. A read a
        /// row, for benches and the fuzzer.
        audit: bool = false,
        /// The table resources it reads through, shared with keepers opened before and after it
        /// (each store open is told apart by its revision). Its own if none.
        resources: ?*table_module.Resources = null,
    };

    /// What one table was handed, counted as it is handed over: the logical bytes, keys and
    /// values, against which what reaches the disk is held.
    pub const Handed = struct {
        /// Rows by size, key and value: under 16 bytes, then each power of two, the last holding
        /// every larger one.
        pub const size_classes = 16;
        rows: u64 = 0,
        deletes: u64 = 0,
        bytes: u64 = 0,
        sizes: [size_classes]u64 = @splat(0),

        pub fn sizeClass(bytes: usize) usize {
            if (bytes < 16) return 0;
            return @min(size_classes - 1, std.math.log2_int(usize, bytes) - 3);
        }

        pub fn add(self: *Handed, other: Handed) void {
            self.rows += other.rows;
            self.deletes += other.deletes;
            self.bytes += other.bytes;
            for (&self.sizes, other.sizes) |*mine, theirs| mine.* += theirs;
        }

        pub fn since(self: Handed, before: Handed) Handed {
            var result: Handed = .{ .rows = self.rows - before.rows, .deletes = self.deletes - before.deletes, .bytes = self.bytes - before.bytes };
            for (&result.sizes, self.sizes, before.sizes) |*left, now, then| left.* = now - then;
            return result;
        }
    };

    /// What auditing found of one table, as of the last commit: rows handed over that changed
    /// nothing, and every row it holds hashed, each with its key, summed so no order counts.
    pub const Audit = struct {
        unchanged: u64 = 0,
        unchanged_bytes: u64 = 0,
        rows_hash: u64 = 0,
        begun: bool = false,
    };

    /// A row's part of its table's hash.
    pub fn rowHash(key: []const u8, value: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(&.{@as(u8, @intCast(key.len))});
        hasher.update(key);
        hasher.update(value);
        return hasher.final();
    }

    /// The largest value auditing reads back: past it a row is not audited but fails.
    pub const audit_value_max = 16 * 1024 * 1024;

    /// Every row a table holds, hashed as `Audit.rows_hash` sums them. Reads through the table's
    /// keeper if one runs. `buffer` holds a value at a time.
    pub fn tableHash(table: Table, buffer: []u8) storage.Error!u64 {
        var after: [table_module.maximum_key]u8 = undefined;
        var key: [table_module.maximum_key]u8 = undefined;
        var cursor: table_module.ScanCursor = .{ .after = &after };
        var sum: u64 = 0;
        while (true) {
            var entry: [1]table_module.ScanEntry = .{.{ .key = &key, .value = buffer }};
            const result = try table.scan(&cursor, &entry);
            if (result.count == 1) sum +%= rowHash(key[0..entry[0].key_len], buffer[0..entry[0].value_len]);
            if (!result.more) return sum;
        }
    }

    /// What the keeper counts of its commits.
    pub const Counters = struct {
        /// Commits, those with no rows in them, and the store's commits of its pages.
        commits: metrics.Counter = .{},
        empty_commits: metrics.Counter = .{},
        settles: metrics.Counter = .{},
    };

    pub const space_name = "lightning_rod:log";
    const control_magic = "LRKEEP01";
    const tables_max = 256;
    const entry_bytes = 16;
    /// Before a hand's rows: whose they are, and the table number rows begin with, here of none.
    const hand_header_bytes = @sizeOf(Hand) + 4;
    /// Those of players and of columns, for each simulation the store holds.
    const askers_max = 64;
    /// Rows applied by one call of the table.
    const apply_max = 1024;

    const EntryKind = enum(u32) { skip, rows, commit, call, ask, hand };
    const Roll = enum { none, waiting, ending, naming };
    const Entry = extern struct { length: u32, kind: u32, argument: u64 };

    /// Work another thread waits for the keeper to do, in its place among what was handed over.
    pub const Call = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque) void,
        /// What it reads, such as its table's space name, which a tick that waited for it names.
        detail: []const u8 = "",
        done: std.Io.Event = .unset,
    };

    /// Who is handed rows to work into its tables itself, in their place among all that is handed
    /// over: what it writes is logged and applied there, in the commit of the rows around it, and
    /// its failure is the keeper's. Nobody waits for it. Its context lives as long as the keeper runs.
    pub const Hand = struct {
        context: *anyopaque,
        /// On the keeper's thread, with the rows as they were handed over together.
        run: *const fn (*anyopaque, []const table_module.Write) anyerror!void,
    };
    /// Rows of one entry a hand is given at most.
    const hand_max = Table.write_batch_size;

    /// Where the log is as of the store's last commit.
    const Control = struct {
        run: u64 = 0,
        position: u64 = 0,
        segment: u64 = 0,
        /// The store's commit it is written in: the log goes on from that one and no other.
        commit: u64 = 0,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    store: *storage.Store,
    resources: *table_module.Resources,
    /// Whether the resources are its own, made as it opened, or another's it reads through.
    owns_resources: bool,
    space: storage.Space,
    root: storage.PageId,
    log: Log,
    journal: storage.Journal,

    ring: []align(8) u8,
    /// Handing over: one thread at a time.
    producing: std.Io.Mutex = .init,
    /// Where the next entry goes, the producers' alone, and how far the keeper may read.
    write: u64 = 0,
    published: std.atomic.Value(u64) = .init(0),
    read: std.atomic.Value(u64) = .init(0),
    woken: u64 = 0,
    room_mutex: std.Io.Mutex = .init,
    room: std.Io.Condition = .init,
    waiting_room: std.atomic.Value(bool) = .init(false),

    /// Numbering tables and counting what each was handed, from producers and from work handed
    /// over as it writes, never held while anything is waited for.
    tables_mutex: std.Io.Mutex = .init,
    /// Every table seen, by the number its rows carry.
    tables: [tables_max]Table = undefined,
    tables_count: usize = 0,
    /// Those the segment being written has named.
    defined: std.StaticBitSet(tables_max) = .empty,

    /// Whose asks it has not answered yet.
    askers: [askers_max]*Arrivals = undefined,
    askers_count: usize = 0,

    /// Commits asked for, and the tick of the last.
    commits: std.atomic.Value(u64) = .init(0),
    tick: std.atomic.Value(u64),
    rows_since_commit: std.atomic.Value(bool) = .init(false),
    /// The commit the last rows written by work the keeper ran are part of: the next it logs. Whether that
    /// is handed over yet is not the work's to know.
    lent_commit: std.atomic.Value(u64) = .init(0),
    /// Commits in the log, those durable, and those the sync under way covers. A commit is durable
    /// once synced, or once the commits before it are if it needs no sync of its own.
    logged: u64 = 0,
    synced: std.atomic.Value(u64) = .init(0),
    syncing: u64 = 0,
    syncing_tick: u64 = 0,
    /// The last commit that must be synced to be durable: one with rows, or the first after one.
    sync_through: u64 = 0,
    /// Whether the last commit had rows. A start counts as one that had, so the first commit
    /// after it is synced whatever it holds.
    rows_before: bool = true,
    durable_tick: std.atomic.Value(u64),
    sync_active: bool = false,
    /// Where a roll is, the log's syncs its own until it is done: none, waiting for the sync under
    /// way, the ended segment's last sync, then the next segment's and the directory's.
    roll: Roll = .none,
    /// The commits in the segment the roll ended, and the tick of the last.
    roll_logged: u64 = 0,
    roll_tick: u64 = 0,
    synced_mutex: std.Io.Mutex = .init,
    synced_changed: std.Io.Condition = .init,

    /// Where the log was as the store last committed its pages, and that commit while under way:
    /// the log before it is not needed once it is durable.
    settled_end: log_module.Position = 0,
    settling: ?struct { commit: storage.CommitId, position: log_module.Position } = null,
    /// Where the log was as of the store's last durable commit.
    settled_durable: log_module.Position = 0,
    last_tick: u64,
    /// What the log held was left out as it was opened.
    left_out: bool,

    /// Rung for the loop that steps it, as there is something to take.
    bell: ?*Bell = null,
    /// Whether another thread than those that wait for it steps it. If not, whoever waits does.
    apart: bool = false,
    thread_id: std.atomic.Value(std.Thread.Id) = .init(0),
    /// What the thread that steps it slept on, while that is another than those that wait for it.
    thread_waits: std.atomic.Value(?*const waits.Ledger) = .init(null),
    running: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    /// The log's syncs, through the store's way of doing I/O.
    syncs: storage.system.FileBatch = undefined,
    scratch: [apply_max]table_module.Write = undefined,
    /// Someone's work runs in a step, a call or a hand: what it writes is logged and applied at once.
    lending: bool = false,
    /// Why applying what it wrote failed, which it was told only as a failed transaction.
    lent_failure: ?anyerror = null,
    /// Rows that work writes, laid out as the log has them, and those a hand is given.
    lent_rows: []align(8) u8,
    hand_writes: [hand_max]table_module.Write = undefined,

    counters: Counters = .{},
    /// Rows went in since the last commit, as the keeper applied them.
    rows_in_commit: bool = false,
    /// Each table's rows as handed over, under `tables_mutex`.
    handed: [tables_max]Handed = @splat(.{}),
    /// Auditing: the keeper's own count, and what it was at the last commit, under `audit_mutex`.
    audit: ?*AuditState = null,
    audit_mutex: std.Io.Mutex = .init,

    const AuditState = struct {
        tables: [tables_max]Audit = @splat(.{}),
        committed: [tables_max]Audit = @splat(.{}),
        committed_tick: u64 = 0,
        /// Whether that commit had rows.
        committed_rows: bool = false,
        /// A stored value, read back to be held to the row that replaces it.
        value: []u8,
    };

    /// Opens a store's log and brings the store up to the last whole commit in it. Before any
    /// table is read.
    pub fn open(allocator: std.mem.Allocator, io: std.Io, store: *storage.Store, configuration: Configuration) !*Keeper {
        if (!std.math.isPowerOfTwo(configuration.ring_bytes) or configuration.ring_bytes < 1024 * 1024 or configuration.buffer_bytes == 0) return error.InvalidConfiguration;
        const self = try allocator.create(Keeper);
        store.fresh = store.fresh or store.isNew();
        errdefer allocator.destroy(self);
        const resources = configuration.resources orelse try table_module.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 });
        errdefer if (configuration.resources == null) resources.deinit();
        const space = try store.openSpace(space_name);
        const identity = store.storeIdentity();
        var recovery = try log_module.Recovery.open(allocator, io, store.directory, store.name, identity);
        recovery.damage = store.damage;
        // Commits the store lost show in the log it was cut after: the WAL, if recovery took a
        // damaged commit for a torn tail. Found before anything is written.
        const lost: ?[]const u8 = if (store.torn_tail) store.wal_name else null;
        const root = try space.getRoot() orelse made: {
            // No keeper opened this store, so nothing was logged for it.
            if (try recovery.logged()) return storage.Damage.found(store.damage, lost orelse store.name);
            var ids: [1]storage.PageId = undefined;
            try space.allocatePages(&ids);
            try writeControl(space, ids[0], .{});
            try space.setRoot(ids[0]);
            break :made ids[0];
        };
        const control = try readControl(space, root);
        // Every store commit the keeper makes writes the control just before it, recovery's too.
        store.writesAtCommit(root);
        // A store committed to since is another program's, as of one that knows no logs: what the log
        // holds is of a time that ended, and must not come over what that one wrote.
        // A clean stop commits once more after the log was emptied, which leaves nothing out.
        const continues = control.commit == @backingInt(store.lastCommit());
        const left_out = !continues and recovery.written;
        if (left_out) std.log.warn("event=log_left_out reason=store_committed_since commit={d} expected={d}", .{ @backingInt(store.lastCommit()), control.commit });
        if (continues and control.segment != 0) recovery.from(control.segment, control.position, store.damage, lost);
        const recovered: Replayed = if (continues) try replay(allocator, &recovery, store, resources, control) else .{};
        const tick = @max(recovered.tick orelse 0, store.lastTick());
        const next: Control = .{
            .run = @max(control.run, recovery.run) + 1,
            .position = @max(control.position, recovered.position),
            .segment = @max(control.segment, recovery.last) + 1,
            .commit = nextCommit(store),
        };
        // The segment is there, synced, before the control naming it is, as when the log rolls.
        var log = try Log.create(allocator, io, store.directory, store.name, identity, next.run, next.segment, next.position, configuration.buffer_bytes);
        errdefer log.deinit(allocator);
        try writeControl(space, root, next);
        try store.waitDurable(try store.commit(tick));
        // All it held is in the store now, synced, so a run begins with none before it.
        recovery.last = 0;
        try recovery.discardAfter(next.segment);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .store = store,
            .resources = resources,
            .owns_resources = configuration.resources == null,
            .space = space,
            .root = root,
            .left_out = left_out,
            .log = log,
            .journal = .{ .context = self, .owned = owned, .commit = journalCommit, .wait = journalWait, .state = journalState },
            // Entries are written into the ring before they are read, so its room is reserved.
            .ring = try Ring.places(allocator, configuration.ring_bytes),
            .lent_rows = try Ring.places(allocator, configuration.ring_bytes / 2),
            .tick = .init(tick),
            .durable_tick = .init(tick),
            .last_tick = tick,
        };
        if (configuration.metrics) |registry| self.log.counters = .{
            .define = try registry.counter(.{ .namespace = "keeper", .name = "define_bytes", .description = "Table definitions logged", .unit = .bytes }),
            .rows = try registry.counter(.{ .namespace = "keeper", .name = "rows_bytes", .description = "Rows logged", .unit = .bytes }),
            .commit = try registry.counter(.{ .namespace = "keeper", .name = "commit_bytes", .description = "Commit markers logged", .unit = .bytes }),
            .fsyncs = try registry.counter(.{ .namespace = "keeper", .name = "fsyncs", .description = "Log files synced" }),
        };
        if (configuration.metrics) |registry| self.counters = .{
            .commits = try registry.counter(.{ .namespace = "keeper", .name = "commits", .description = "Commits logged" }),
            .empty_commits = try registry.counter(.{ .namespace = "keeper", .name = "empty_commits", .description = "Commits logged with no rows in them" }),
            .settles = try registry.counter(.{ .namespace = "keeper", .name = "settles", .description = "Commits of the store's own pages" }),
        };
        if (configuration.audit) {
            const audit = try allocator.create(AuditState);
            audit.* = .{ .value = try Reserved(u8).places(allocator, audit_value_max) };
            self.audit = audit;
        }
        if (recovered.rows != 0) std.log.info("event=log_replayed rows={d} tick={d}", .{ recovered.rows, tick });
        return self;
    }

    /// The store is its opener's alone again, with everything in it durable.
    pub fn close(self: *Keeper) void {
        assert(self.store.journal == null);
        self.log.deinit(self.allocator);
        if (self.owns_resources) self.resources.deinit();
        Ring.release(self.allocator, self.ring);
        Ring.release(self.allocator, self.lent_rows);
        const allocator = self.allocator;
        if (self.audit) |audit| {
            Reserved(u8).release(allocator, audit.value);
            allocator.destroy(audit);
        }
        allocator.destroy(self);
    }

    /// The tables handed rows so far, by number, with what each was handed.
    pub fn handedTables(self: *Keeper, output: []Handed) []Handed {
        self.tables_mutex.lockUncancelable(self.io);
        defer self.tables_mutex.unlock(self.io);
        const count = @min(output.len, self.tables_count);
        @memcpy(output[0..count], self.handed[0..count]);
        return output[0..count];
    }

    /// A table's name for printing: its space's, and where in it its root is kept if it shares one.
    pub fn tableName(self: *Keeper, number: usize, buffer: []u8) []const u8 {
        self.producing.lockUncancelable(self.io);
        const table = self.tables[number];
        self.producing.unlock(self.io);
        const space = self.store.spaceName(table.space.id);
        if (table.directory) |directory| return std.fmt.bufPrint(buffer, "{s}@{d}+{d}", .{ space, @backingInt(directory), table.root_offset }) catch space;
        return space;
    }

    /// Auditing's count as of the last commit, by table number, the tick of that commit, and whether
    /// it had rows.
    pub fn audited(self: *Keeper, output: []Audit) struct { tables: []Audit, tick: u64, rows: bool } {
        const audit = self.audit.?;
        self.audit_mutex.lockUncancelable(self.io);
        defer self.audit_mutex.unlock(self.io);
        const count = @min(output.len, self.tables_count);
        @memcpy(output[0..count], audit.committed[0..count]);
        return .{ .tables = output[0..count], .tick = audit.committed_tick, .rows = audit.committed_rows };
    }

    /// The table a number names.
    pub fn tableOfNumber(self: *Keeper, number: usize) Table {
        self.producing.lockUncancelable(self.io);
        defer self.producing.unlock(self.io);
        assert(number < self.tables_count);
        return self.tables[number];
    }

    const Replayed = struct { tick: ?u64 = null, position: u64 = 0, rows: u64 = 0 };

    fn replay(allocator: std.mem.Allocator, recovery: *log_module.Recovery, store: *storage.Store, resources: *table_module.Resources, control: Control) !Replayed {
        var result: Replayed = .{};
        var writes: [apply_max]table_module.Write = undefined;
        while (try recovery.segment()) |segment| {
            defer allocator.free(segment.bytes);
            var tables: [tables_max]?Table = @splat(null);
            var entries: log_module.Entries = .{ .bytes = segment.bytes[0..segment.commits] };
            while (true) {
                const at = segment.start + entries.at;
                const entry = entries.next() orelse break;
                switch (entry.kind) {
                    .define => {
                        if (entry.bytes.len != @sizeOf(log_module.Definition)) return error.Corrupt;
                        const definition = std.mem.bytesToValue(log_module.Definition, entry.bytes[0..@sizeOf(log_module.Definition)]);
                        if (definition.number >= tables_max) return error.Corrupt;
                        tables[definition.number] = tableOf(store, resources, definition);
                    },
                    .rows => {
                        var rows = log_module.Rows.init(entry.bytes) orelse return error.Corrupt;
                        if (at < control.position) continue;
                        if (rows.table >= tables_max) return error.Corrupt;
                        const table = tables[rows.table] orelse return error.Corrupt;
                        var more = true;
                        while (more) {
                            var count: usize = 0;
                            while (count < writes.len) : (count += 1) {
                                const row = try rows.next() orelse {
                                    more = false;
                                    break;
                                };
                                writes[count] = .{ .key = row.key, .value = row.value };
                            }
                            result.rows += count;
                            if (count > 0) try table.putBatch(writes[0..count]);
                        }
                    },
                    .commit => {
                        const marker = std.mem.bytesToValue(log_module.Commit, entry.bytes[0..@sizeOf(log_module.Commit)]);
                        if (at >= control.position) result.tick = marker.tick;
                        result.position = segment.start + entries.at;
                    },
                    else => return error.Corrupt,
                }
            }
        }
        return result;
    }

    fn tableOf(store: *storage.Store, resources: *table_module.Resources, definition: log_module.Definition) Table {
        return .{
            .space = .{
                .store = store,
                .id = @fromBackingInt(definition.space),
                .store_is_new = false,
                .root = if (definition.root_space == 0) null else .{
                    .space = @fromBackingInt(definition.root_space),
                    .page = @fromBackingInt(definition.root_page),
                    .offset = @intCast(definition.root_offset),
                },
            },
            .resources = resources,
            .directory = if (definition.directory == 0) null else @fromBackingInt(definition.directory),
            .root_offset = @intCast(definition.offset),
        };
    }

    fn definitionOf(number: usize, table: Table) log_module.Definition {
        return .{
            .number = @intCast(number),
            .space = @backingInt(table.space.id),
            .root_space = if (table.space.root) |root| @backingInt(root.space) else 0,
            .root_offset = if (table.space.root) |root| root.offset else 0,
            .root_page = if (table.space.root) |root| @backingInt(root.page) else 0,
            .directory = if (table.directory) |page| @backingInt(page) else 0,
            .offset = table.root_offset,
        };
    }

    /// The store's commit what is written now will be in.
    fn nextCommit(store: *const storage.Store) u64 {
        return @backingInt(store.lastCommit()) + 1;
    }

    fn readControl(space: storage.Space, root: storage.PageId) !Control {
        var page: storage.Page = undefined;
        try space.readPages(&.{.{ .id = root, .destination = &page }});
        if (!std.mem.eql(u8, page[0..8], control_magic)) return error.Corrupt;
        return .{
            .run = std.mem.readInt(u64, page[8..16], .little),
            .position = std.mem.readInt(u64, page[16..24], .little),
            .segment = std.mem.readInt(u64, page[24..32], .little),
            .commit = std.mem.readInt(u64, page[32..40], .little),
        };
    }

    fn writeControl(space: storage.Space, root: storage.PageId, control: Control) !void {
        var page: storage.Page = @splat(0);
        @memcpy(page[0..8], control_magic);
        std.mem.writeInt(u64, page[8..16], control.run, .little);
        std.mem.writeInt(u64, page[16..24], control.position, .little);
        std.mem.writeInt(u64, page[24..32], control.segment, .little);
        std.mem.writeInt(u64, page[32..40], control.commit, .little);
        try space.writePages(&.{.{ .id = root, .source = &page }});
    }

    /// Commits in the log are the store's as far as anyone else can tell.
    pub fn lastCommit(self: *const Keeper) u64 {
        return self.commits.load(.acquire);
    }

    /// Which run of the log this is: nothing of an earlier run is mistaken for this one's.
    pub fn run(self: *const Keeper) u64 {
        return self.log.run;
    }

    // Starting and stopping, while nobody else uses the store.

    /// From here on rows are the keeper's. It has no thread: its owner steps it, interleaved with
    /// its own work as it chooses, as a server's disk part does.
    pub fn start(self: *Keeper) !void {
        assert(!self.running.load(.acquire) and self.store.journal == null);
        // What was written to the store directly so far is durable before the log counts on it.
        self.store.fresh = false;
        try self.settleNow();
        self.syncs = try .init(self.io, self.store.io_mode, self.store.resources.simulated);
        self.rows_before = true;
        self.running.store(true, .release);
        self.store.journal = &self.journal;
    }

    fn endRunning(self: *Keeper) void {
        self.running.store(false, .release);
        self.store.journal = null;
        self.syncs.deinit();
        self.bell = null;
    }

    /// Everything handed over is in the store and durable, and the store is the caller's alone. Its
    /// caches are closed, trusted after any restart, until they are written again.
    pub fn stop(self: *Keeper) void {
        if (!self.halt()) return;
        if (self.failed.load(.acquire)) return;
        self.settleNow() catch |err| return self.fail(err);
        self.store.closeCaches();
    }

    /// It stops as a crash would leave the files: the store commits nothing more, so what
    /// it holds past its last commit is in the log alone. For crash tests, which open the files again,
    /// and for a store that found a file damaged, which must write nothing over it.
    pub fn abandon(self: *Keeper) void {
        if (!self.halt()) return;
        if (self.settling) |settling| self.store.waitDurable(settling.commit) catch {};
    }

    fn halt(self: *Keeper) bool {
        if (!self.running.load(.acquire)) return false;
        assert(!self.apart);
        while (!self.failed.load(.acquire) and self.read.load(.monotonic) != self.published.load(.acquire)) _ = self.step(std.math.maxInt(usize));
        self.within(finish);
        self.endRunning();
        return true;
    }

    pub fn check(self: *const Keeper) !void {
        if (self.failed.load(.acquire)) return self.failure.?;
    }

    /// Why what gave `err` failed: whoever hands rows to a failed keeper is told only that the
    /// transaction did, and the keeper knows what of.
    pub fn causeOf(self: *const Keeper, err: anyerror) anyerror {
        if (err == error.FailedTransaction) self.check() catch |cause| return cause;
        return err;
    }

    /// What a failed write or sync of the log gives: a full disk names its segment. The store names
    /// its own files.
    fn logFailure(self: *Keeper, err: anyerror) anyerror {
        var buffer: [std.fs.max_name_bytes]u8 = undefined;
        return fileFailure(self.store.damage, err, self.log.fileName(&buffer));
    }

    /// A failed sync names the file it covered: the ended segment while a roll waits for its last
    /// sync, the next once it has its name.
    fn syncFailure(self: *Keeper, err: anyerror) anyerror {
        var buffer: [std.fs.max_name_bytes]u8 = undefined;
        return fileFailure(self.store.damage, err, switch (self.roll) {
            .none => self.log.fileName(&buffer),
            .waiting, .ending => self.log.endedFileName(&buffer),
            .naming => self.log.fileName(&buffer),
        });
    }

    /// A full disk names the file as damage does, which stops the server. Any other failure is
    /// told with the file before it stops it.
    fn fileFailure(damage: ?*storage.Damage, err: anyerror, file: []const u8) anyerror {
        switch (err) {
            error.NoSpaceLeft, error.DiskQuota, error.FileTooBig, error.DiskFull => return storage.Damage.diskFull(damage, file),
            else => {
                std.log.warn("event=log_failed file={s} error={t}", .{ file, err });
                return err;
            },
        }
    }

    pub fn fail(self: *Keeper, err: anyerror) void {
        if (self.failed.load(.acquire)) return;
        // Only the log's own writes fail with std's errors: the store's are its own.
        const reason = switch (err) {
            error.NoSpaceLeft, error.DiskQuota, error.FileTooBig => self.logFailure(err),
            else => err,
        };
        // A warning, as damage found is: the failure reaches the server through `check`, which stops
        // it with the error. Tests that fail the disk on purpose expect it.
        std.log.warn("event=keeper_failed reason={t}", .{reason});
        self.failure = reason;
        self.failed.store(true, .release);
        self.synced_mutex.lockUncancelable(self.io);
        self.synced_changed.broadcast(self.io);
        self.synced_mutex.unlock(self.io);
        self.freeRoom();
    }

    // Handing over, from any thread but the keeper's.

    fn owned(context: *anyopaque) bool {
        const self: *Keeper = @ptrCast(@alignCast(context));
        return !self.running.load(.acquire) or self.thread_id.load(.acquire) == std.Thread.getCurrentId();
    }

    /// The keeper a table's rows go to from this thread, if one runs and this is not it.
    pub fn of(table: Table) ?*Keeper {
        const journal = table.space.store.journal orelse return null;
        if (journal.owned(journal.context)) return null;
        return @ptrCast(@alignCast(journal.context));
    }

    /// Whether someone's work runs in a step on this thread.
    fn lentHere(self: *const Keeper) bool {
        return self.thread_id.load(.acquire) == std.Thread.getCurrentId() and self.lending;
    }

    /// The keeper a table's rows go to from this thread: as `of`, and the keeper itself while it
    /// runs someone's work, so that what that writes is logged in its place.
    pub fn writerOf(table: Table) ?*Keeper {
        const journal = table.space.store.journal orelse return null;
        const self: *Keeper = @ptrCast(@alignCast(journal.context));
        if (journal.owned(journal.context) and !self.lending) return null;
        return self;
    }

    pub fn wake(self: *Keeper) void {
        if (self.bell) |bell| bell.set(self.io);
    }

    /// Room for an entry of `length` bytes, waited for while the ring is full. Entries lie in one
    /// piece: one that would not fit before the ring's end begins at its start. A failed keeper makes
    /// room too, as it still takes entries to answer calls.
    fn reserve(self: *Keeper, length: usize) []align(8) u8 {
        assert(length % 8 == 0 and length <= self.ring.len / 2);
        const at: usize = @intCast(self.write % self.ring.len);
        const left = self.ring.len - at;
        const skipped = if (left < length) left else 0;
        self.awaitRoom(skipped + length);
        if (skipped > 0) {
            std.mem.writeInt(u32, self.ring[at..][0..4], @intCast(skipped), .little);
            std.mem.writeInt(u32, self.ring[at + 4 ..][0..4], @backingInt(EntryKind.skip), .little);
            self.write += skipped;
        }
        const begin: usize = @intCast(self.write % self.ring.len);
        self.write += length;
        return @alignCast(self.ring[begin..][0..length]);
    }

    fn awaitRoom(self: *Keeper, length: usize) void {
        if (self.write + length - self.read.load(.acquire) <= self.ring.len) return;
        // All that is written is the keeper's to read: it is what makes room.
        self.published.store(self.write, .release);
        if (!self.apart) {
            _ = self.step(std.math.maxInt(usize));
            if (self.write + length - self.read.load(.acquire) > self.ring.len) @panic("keeper: no room and nothing to take");
            return;
        }
        self.wake();
        const named = waits.name(.keeper_room, "");
        defer named.end();
        self.room_mutex.lockUncancelable(self.io);
        defer self.room_mutex.unlock(self.io);
        self.waiting_room.store(true, .seq_cst);
        defer self.waiting_room.store(false, .release);
        while (self.write + length - self.read.load(.seq_cst) > self.ring.len) self.room.waitUncancelable(self.io, &self.room_mutex);
    }

    fn freeRoom(self: *Keeper) void {
        if (!self.waiting_room.load(.seq_cst)) return;
        self.room_mutex.lockUncancelable(self.io);
        self.room.broadcast(self.io);
        self.room_mutex.unlock(self.io);
    }

    fn publish(self: *Keeper, urgent: bool) void {
        self.published.store(self.write, .release);
        // Rows alone may wait: the keeper is woken for what someone waits on, and before the ring
        // is so full that its work comes all at once.
        if (!urgent and self.write - self.woken < self.ring.len / 8) return;
        self.woken = self.write;
        self.wake();
    }

    /// Hands over rows of a table. They are copied, and go to the log and the table in this order.
    pub fn put(self: *Keeper, table: Table, writes: []const table_module.Write) storage.Error!void {
        for (writes) |entry| if (entry.key.len == 0 or entry.key.len > table_module.maximum_key) return error.InvalidArgument;
        if (self.lentHere()) return self.putLent(table, writes);
        self.takeTurn();
        defer self.producing.unlock(self.io);
        if (self.failed.load(.acquire)) return error.FailedTransaction;
        const number = try self.numbered(table, writes);
        var begin: usize = 0;
        while (begin < writes.len) {
            const piece = pieceOf(writes[begin..], apply_max, self.ring.len / 8);
            const length = std.mem.alignForward(usize, entry_bytes + 4 + piece.bytes, 8);
            if (length > self.ring.len / 2) return error.NoSpace;
            const bytes = self.reserve(length);
            @as(*Entry, @ptrCast(bytes.ptr)).* = .{ .length = @intCast(length), .kind = @backingInt(EntryKind.rows), .argument = 4 + piece.bytes };
            std.mem.writeInt(u32, bytes[entry_bytes..][0..4], @intCast(number), .little);
            var at: usize = entry_bytes + 4;
            for (writes[begin..][0..piece.rows]) |entry| at += log_module.Rows.write(bytes[at..], entry.key, entry.value);
            assert(at == entry_bytes + 4 + piece.bytes);
            begin += piece.rows;
        }
        self.rows_since_commit.store(true, .release);
        self.publish(false);
    }

    /// Whether rows were handed over, or written by work it ran, that no commit handed over covers.
    pub fn uncommitted(self: *const Keeper) bool {
        return self.rows_since_commit.load(.acquire) or self.lent_commit.load(.acquire) > self.commits.load(.acquire);
    }

    /// The table's number, with what it is handed counted.
    fn numbered(self: *Keeper, table: Table, writes: []const table_module.Write) storage.Error!usize {
        self.tables_mutex.lockUncancelable(self.io);
        defer self.tables_mutex.unlock(self.io);
        const number = try self.numberOf(table);
        const handed = &self.handed[number];
        for (writes) |entry| {
            const bytes = entry.key.len + if (entry.value) |value| value.len else 0;
            handed.rows += 1;
            handed.deletes += @intFromBool(entry.value == null);
            handed.bytes += bytes;
            handed.sizes[Handed.sizeClass(bytes)] += 1;
        }
        return number;
    }

    /// Rows written by someone's work as it runs in a step: logged and applied at once, in its place.
    fn putLent(self: *Keeper, table: Table, writes: []const table_module.Write) storage.Error!void {
        if (self.failed.load(.acquire) or self.lent_failure != null) return error.FailedTransaction;
        const number = try self.numbered(table, writes);
        // Applying them is the keeper's own work.
        self.lending = false;
        defer self.lending = true;
        self.lent_commit.store(self.logged + 1, .release);
        var begin: usize = 0;
        while (begin < writes.len) {
            const piece = pieceOf(writes[begin..], apply_max, self.lent_rows.len - 4);
            if (4 + piece.bytes > self.lent_rows.len) return error.NoSpace;
            std.mem.writeInt(u32, self.lent_rows[0..4], @intCast(number), .little);
            var at: usize = 4;
            for (writes[begin..][0..piece.rows]) |entry| at += log_module.Rows.write(self.lent_rows[at..], entry.key, entry.value);
            assert(at == 4 + piece.bytes);
            self.apply(self.lent_rows[0..at]) catch |err| {
                self.lent_failure = err;
                return error.FailedTransaction;
            };
            begin += piece.rows;
        }
    }

    /// Work it runs found something it cannot go on from: the keeper fails with the first reason once
    /// that work ends.
    pub fn failWork(self: *Keeper, err: anyerror) void {
        assert(self.lentHere());
        if (self.lent_failure == null) self.lent_failure = err;
    }

    /// Hands rows to whoever works them into its tables. They are copied, and it gets them in this
    /// order, in their place among what is handed over. Nobody waits for it.
    pub fn hand(self: *Keeper, whose: Hand, writes: []const table_module.Write) storage.Error!void {
        for (writes) |entry| if (entry.key.len == 0 or entry.key.len > table_module.maximum_key) return error.InvalidArgument;
        self.takeTurn();
        defer self.producing.unlock(self.io);
        if (self.failed.load(.acquire)) return error.FailedTransaction;
        var begin: usize = 0;
        while (begin < writes.len) {
            const piece = pieceOf(writes[begin..], hand_max, self.ring.len / 8);
            const length = std.mem.alignForward(usize, entry_bytes + hand_header_bytes + piece.bytes, 8);
            if (length > self.ring.len / 2) return error.NoSpace;
            const bytes = self.reserve(length);
            @as(*Entry, @ptrCast(bytes.ptr)).* = .{ .length = @intCast(length), .kind = @backingInt(EntryKind.hand), .argument = 4 + piece.bytes };
            @as(*Hand, @ptrCast(@alignCast(bytes[entry_bytes..].ptr))).* = whose;
            std.mem.writeInt(u32, bytes[entry_bytes + @sizeOf(Hand) ..][0..4], 0, .little);
            var at: usize = entry_bytes + hand_header_bytes;
            for (writes[begin..][0..piece.rows]) |entry| at += log_module.Rows.write(bytes[at..], entry.key, entry.value);
            assert(at == entry_bytes + hand_header_bytes + piece.bytes);
            begin += piece.rows;
        }
        self.rows_since_commit.store(true, .release);
        self.publish(false);
    }

    /// The first of the rows that go together: at most `rows_max`, and past one no more than `bytes_max`.
    fn pieceOf(writes: []const table_module.Write, rows_max: usize, bytes_max: usize) struct { rows: usize, bytes: usize } {
        var end: usize = 0;
        var size: usize = 0;
        while (end < writes.len and end < rows_max) : (end += 1) {
            const row = log_module.Rows.size(writes[end].key, writes[end].value);
            if (end > 0 and size + row > bytes_max) break;
            size += row;
        }
        return .{ .rows = end, .bytes = size };
    }

    fn numberOf(self: *Keeper, table: Table) storage.Error!usize {
        for (self.tables[0..self.tables_count], 0..) |known, number| if (std.meta.eql(known.identity(), table.identity())) return number;
        if (self.tables_count == tables_max) return error.NoSpace;
        self.tables[self.tables_count] = table;
        self.tables_count += 1;
        return self.tables_count - 1;
    }

    /// What the thread that steps it slept on so far, if that is another than those that wait for it.
    pub fn threadWaits(self: *const Keeper) ?*const waits.Ledger {
        return self.thread_waits.load(.acquire);
    }

    /// The turn to hand over, its wait named while another thread has it.
    fn takeTurn(self: *Keeper) void {
        const named = waits.name(.keeper_turn, "");
        defer named.end();
        self.producing.lockUncancelable(self.io);
    }

    /// Has the keeper do something, in its place, and waits for it.
    pub fn call(self: *Keeper, request: *Call) void {
        {
            self.takeTurn();
            defer self.producing.unlock(self.io);
            const bytes = self.reserve(entry_bytes);
            @as(*Entry, @ptrCast(bytes.ptr)).* = .{ .length = entry_bytes, .kind = @backingInt(EntryKind.call), .argument = @intFromPtr(request) };
            self.publish(true);
        }
        if (!self.apart) {
            // Taking what is before it answers it, or failing does.
            while (!request.done.isSet()) if (!self.step(std.math.maxInt(usize)) and !request.done.isSet()) @panic("keeper: a call nothing answers");
            return;
        }
        const named = waits.name(.keeper_call, request.detail);
        defer named.end();
        request.done.waitUncancelable(self.io);
    }

    /// Has the keeper read what arrives with the subjects asked for up to `through`, in its place
    /// among what was handed over, and waits for nothing.
    pub fn ask(self: *Keeper, arrivals: *Arrivals, through: u64) storage.Error!void {
        self.takeTurn();
        defer self.producing.unlock(self.io);
        if (self.failed.load(.acquire)) return error.FailedTransaction;
        const length = entry_bytes + 8;
        const bytes = self.reserve(length);
        @as(*Entry, @ptrCast(bytes.ptr)).* = .{ .length = length, .kind = @backingInt(EntryKind.ask), .argument = @intFromPtr(arrivals) };
        std.mem.writeInt(u64, bytes[entry_bytes..][0..8], through, .little);
        self.publish(true);
    }

    /// On the keeper's side: nothing more is answered there.
    pub fn forget(self: *Keeper, arrivals: *Arrivals) void {
        const at = std.mem.indexOfScalar(*Arrivals, self.askers[0..self.askers_count], arrivals) orelse return;
        self.askers_count -= 1;
        self.askers[at] = self.askers[self.askers_count];
    }

    fn journalCommit(context: *anyopaque, tick: u64) storage.Error!storage.CommitId {
        const self: *Keeper = @ptrCast(@alignCast(context));
        self.takeTurn();
        defer self.producing.unlock(self.io);
        if (self.failed.load(.acquire)) return error.FailedTransaction;
        if (tick < self.tick.load(.monotonic)) return error.InvalidArgument;
        const bytes = self.reserve(entry_bytes);
        @as(*Entry, @ptrCast(bytes.ptr)).* = .{ .length = entry_bytes, .kind = @backingInt(EntryKind.commit), .argument = tick };
        self.tick.store(tick, .release);
        self.rows_since_commit.store(false, .release);
        const number = self.commits.load(.monotonic) + 1;
        self.commits.store(number, .release);
        self.publish(true);
        return @fromBackingInt(number);
    }

    fn journalWait(context: *anyopaque, through: storage.CommitId, deadline: ?std.Io.Clock.Timestamp) storage.Error!void {
        const self: *Keeper = @ptrCast(@alignCast(context));
        if (!self.apart) {
            while (self.synced.load(.acquire) < @backingInt(through)) {
                if (self.failed.load(.acquire)) return error.FailedTransaction;
                // All taken, the commit is logged and its sync under way, if a step did not end it.
                if (!self.step(std.math.maxInt(usize)) and self.synced.load(.acquire) < @backingInt(through)) self.within(awaitSync);
            }
            return;
        }
        const named = waits.name(.keeper_sync, "");
        defer named.end();
        self.synced_mutex.lockUncancelable(self.io);
        defer self.synced_mutex.unlock(self.io);
        while (self.synced.load(.acquire) < @backingInt(through)) {
            if (self.failed.load(.acquire)) return error.FailedTransaction;
            if (deadline) |until| {
                self.synced_changed.waitTimeout(self.io, &self.synced_mutex, .{ .deadline = until }) catch |err| return switch (err) {
                    error.Timeout => error.Timeout,
                    error.Canceled => error.IoFailure,
                };
            } else self.synced_changed.waitUncancelable(self.io, &self.synced_mutex);
        }
    }

    fn journalState(context: *anyopaque) storage.Journal.State {
        const self: *Keeper = @ptrCast(@alignCast(context));
        return .{ .tick = self.tick.load(.acquire), .durable = self.durable_tick.load(.acquire), .commits = self.commits.load(.acquire), .written = self.uncommitted() };
    }

    // The keeper's work.

    /// One step, on the caller's thread: up to `limit` entries handed over taken, then the log's
    /// sync and the store's commit of its pages looked at. Whether an entry was taken. A failure is
    /// the keeper's, told by `check`, and calls are answered after it.
    pub fn step(self: *Keeper, limit: usize) bool {
        assert(limit > 0);
        // The tables are the caller's meanwhile, failed or not: a call answered here reads them
        // itself rather than call the keeper again.
        self.thread_id.store(std.Thread.getCurrentId(), .release);
        defer self.thread_id.store(0, .release);
        if (self.failed.load(.acquire)) {
            self.answerCalls();
            return false;
        }
        return self.work(limit) catch |err| {
            self.fail(err);
            self.answerCalls();
            return false;
        };
    }

    /// Whether all handed over is taken and no sync is under way, so that another thread may step it.
    pub fn quiet(self: *const Keeper) bool {
        return self.read.load(.monotonic) == self.published.load(.acquire) and (!self.sync_active or self.failed.load(.acquire));
    }

    /// Keeper work on the caller's thread, the tables its own meanwhile, as on the keeper's.
    fn within(self: *Keeper, comptime run_work: fn (*Keeper) anyerror!void) void {
        if (self.failed.load(.acquire)) return;
        self.thread_id.store(std.Thread.getCurrentId(), .release);
        defer self.thread_id.store(0, .release);
        run_work(self) catch |err| self.fail(err);
    }

    /// What one turn of the keeper's loop does.
    fn work(self: *Keeper, limit: usize) !bool {
        const took = try self.take(limit);
        const answered = try self.answerAsks();
        try self.pollSync(false);
        try self.pollSettled();
        return took or answered;
    }

    /// One pass of reads for each that waits for some and has room for them: whether there was any.
    fn answerAsks(self: *Keeper) !bool {
        var progressed = false;
        for (self.askers[0..self.askers_count]) |arrivals| progressed = try arrivals.answer() or progressed;
        return progressed;
    }

    /// What the keeper does last: the log on disk and synced.
    fn finish(self: *Keeper) !void {
        try self.log.flush();
        while (self.sync_active) try self.pollSync(true);
    }

    fn awaitSync(self: *Keeper) !void {
        if (!self.sync_active) @panic("keeper: a sync waited for that never began");
        try self.pollSync(true);
    }

    /// After a failure nothing is applied, and only calls are answered.
    fn answerCalls(self: *Keeper) void {
        while (self.read.load(.monotonic) != self.published.load(.acquire)) {
            const entry = self.entryAt(self.read.load(.monotonic));
            if (entry.kind == .call) self.answer(entry.argument);
            self.advance(entry.length);
        }
    }

    const Taken = struct { length: usize, kind: EntryKind, argument: u64, at: usize };

    fn entryAt(self: *Keeper, position: u64) Taken {
        const at: usize = @intCast(position % self.ring.len);
        const length = std.mem.readInt(u32, self.ring[at..][0..4], .little);
        const kind: EntryKind = @fromBackingInt(std.mem.readInt(u32, self.ring[at + 4 ..][0..4], .little));
        return .{ .length = length, .kind = kind, .argument = if (kind == .skip) 0 else std.mem.readInt(u64, self.ring[at + 8 ..][0..8], .little), .at = at };
    }

    fn advance(self: *Keeper, length: usize) void {
        self.read.store(self.read.load(.monotonic) + length, .seq_cst);
        self.freeRoom();
    }

    fn answer(self: *Keeper, argument: u64) void {
        const request: *Call = @ptrFromInt(argument);
        assert(!self.lending);
        self.lending = true;
        request.run(request.context);
        self.lending = false;
        // Its memory is the waiter's again from here.
        request.done.set(self.io);
    }

    /// What was handed over, up to `limit` entries of it: whether there was any.
    fn take(self: *Keeper, limit: usize) !bool {
        const until = self.published.load(.acquire);
        if (self.read.load(.monotonic) == until) return false;
        var taken: usize = 0;
        while (self.read.load(.monotonic) != until and taken < limit) : (taken += 1) {
            const entry = self.entryAt(self.read.load(.monotonic));
            switch (entry.kind) {
                .skip => {},
                .rows => try self.apply(self.ring[entry.at + entry_bytes ..][0..@intCast(entry.argument)]),
                .commit => try self.commit(entry.argument),
                .call => self.answer(entry.argument),
                .ask => {
                    const arrivals: *Arrivals = @ptrFromInt(entry.argument);
                    arrivals.wanted = std.mem.readInt(u64, self.ring[entry.at + entry_bytes ..][0..8], .little);
                    if (std.mem.indexOfScalar(*Arrivals, self.askers[0..self.askers_count], arrivals) == null) {
                        if (self.askers_count == askers_max) return error.NoSpace;
                        self.askers[self.askers_count] = arrivals;
                        self.askers_count += 1;
                    }
                },
                .hand => try self.runHand(entry),
            }
            self.advance(entry.length);
            // A call told its caller already, so it is behind before the keeper fails of it.
            if (self.lent_failure) |err| return err;
        }
        return true;
    }

    fn runHand(self: *Keeper, entry: Taken) !void {
        const bytes = self.ring[entry.at + entry_bytes ..];
        const whose: *const Hand = @ptrCast(@alignCast(bytes.ptr));
        var rows = log_module.Rows.init(bytes[@sizeOf(Hand)..][0..@intCast(entry.argument)]).?;
        var count: usize = 0;
        while (try rows.next()) |row| : (count += 1) self.hand_writes[count] = .{ .key = row.key, .value = row.value };
        assert(!self.lending);
        self.lending = true;
        defer self.lending = false;
        whose.run(whose.context, self.hand_writes[0..count]) catch |err| return self.lent_failure orelse err;
    }

    fn apply(self: *Keeper, bytes: []const u8) !void {
        var rows = log_module.Rows.init(bytes).?;
        const table = self.tables[rows.table];
        if (!self.defined.isSet(rows.table)) {
            const definition = definitionOf(rows.table, table);
            try self.log.append(.define, &.{std.mem.asBytes(&definition)});
            self.defined.set(rows.table);
        }
        try self.log.append(.rows, &.{bytes});
        var count: usize = 0;
        while (try rows.next()) |row| : (count += 1) self.scratch[count] = .{ .key = row.key, .value = row.value };
        self.rows_in_commit = true;
        try self.awaitWal();
        if (self.audit) |audit| try auditRows(audit, rows.table, table, self.scratch[0..count]);
        try table.putBatch(self.scratch[0..count]);
    }

    /// Each row held to what its table stores, or to the row before it of the same key, before
    /// they go in: those equal are counted, and the table's hash moves from each old row to its new.
    /// What the table stores is read a batch of keys at a time, which share the pages they pass.
    fn auditRows(audit: *AuditState, number: usize, table: Table, writes: []const table_module.Write) !void {
        const counts = &audit.tables[number];
        if (!counts.begun) {
            counts.rows_hash = try tableHash(table, audit.value);
            counts.begun = true;
        }
        const batch_max = Table.write_batch_size;
        var begin: usize = 0;
        while (begin < writes.len) {
            const end = @min(writes.len, begin + batch_max);
            // By write in this batch: the row before it of the same key, if any.
            var earlier: [batch_max]?usize = undefined;
            var keys: [batch_max][]const u8 = undefined;
            var reading: [batch_max]usize = undefined;
            var read_count: usize = 0;
            for (writes[begin..end], earlier[0 .. end - begin], begin..) |write, *found, at| {
                found.* = for (0..at) |back| {
                    if (std.mem.eql(u8, writes[at - 1 - back].key, write.key)) break at - 1 - back;
                } else null;
                if (found.* != null) continue;
                keys[read_count] = write.key;
                reading[read_count] = at - begin;
                read_count += 1;
            }
            var values: [batch_max]?[]const u8 = undefined;
            var complete: [batch_max]bool = undefined;
            var output: table_module.PackedRead = .{ .bytes = audit.value, .values = values[0..read_count], .complete = complete[0..read_count] };
            try table.getPacked(keys[0..read_count], &output);
            // By write in this batch: what it replaces, once known.
            var old: [batch_max]?[]const u8 = undefined;
            for (earlier[0 .. end - begin], old[0 .. end - begin]) |found, *was| was.* = if (found) |at| writes[at].value else null;
            for (reading[0..read_count], values[0..read_count]) |at, value| old[at] = value;
            for (reading[0..read_count], complete[0..read_count]) |at, whole| {
                if (whole) auditRow(counts, writes[begin + at], old[at]);
            }
            for (earlier[0 .. end - begin], 0..) |found, at| {
                if (found != null) auditRow(counts, writes[begin + at], old[at]);
            }
            // Values too large for what the batch left of the buffer, each read on its own once the
            // batch's are done with.
            for (reading[0..read_count], complete[0..read_count]) |at, whole| {
                if (whole) continue;
                const length = (try table.get(writes[begin + at].key, audit.value)).?;
                auditRow(counts, writes[begin + at], audit.value[0..length]);
            }
            begin = end;
        }
    }

    /// One row held to the row it replaces, none for a key not stored.
    fn auditRow(counts: *Audit, write: table_module.Write, old: ?[]const u8) void {
        const same = if (old) |was| if (write.value) |now| std.mem.eql(u8, was, now) else false else write.value == null;
        if (same) {
            counts.unchanged += 1;
            counts.unchanged_bytes += write.key.len + if (write.value) |value| value.len else 0;
        }
        if (old) |was| counts.rows_hash -%= rowHash(write.key, was);
        if (write.value) |now| counts.rows_hash +%= rowHash(write.key, now);
    }

    /// Rows go into pages the store's WAL holds until a checkpoint lets go of them, which it does
    /// for committed pages only. Commits come once it is half full, so the other half is for what
    /// is written meanwhile: past three quarters with committed pages in it, the keeper waits for
    /// maintenance to give them back, and the game waits for the keeper, instead of a write
    /// finding no room. Only one commit's own pages past the whole WAL cannot wait: the owner's
    /// budget for the log on disk.
    fn awaitWal(self: *Keeper) !void {
        while (true) {
            const use = self.store.walUse();
            if (use.pages * 4 < use.limit * 3 or use.pages == use.uncommitted) return;
            try self.pollSync(false);
            try self.pollSettled();
            if (try self.store.pollMaintenance(self.store.maintenanceBudget()) != .progressed) self.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
    }

    fn commit(self: *Keeper, tick: u64) !void {
        try self.log.commit(tick);
        self.logged += 1;
        self.last_tick = tick;
        self.counters.commits.add(1);
        if (!self.rows_in_commit) self.counters.empty_commits.add(1);
        if (self.rows_in_commit or self.rows_before) self.sync_through = self.logged;
        self.rows_before = self.rows_in_commit;
        if (self.audit) |audit| {
            self.audit_mutex.lockUncancelable(self.io);
            defer self.audit_mutex.unlock(self.io);
            audit.committed = audit.tables;
            audit.committed_tick = tick;
            audit.committed_rows = self.rows_in_commit;
        }
        self.rows_in_commit = false;
        // A roll always has a sync of its own under way.
        assert(self.roll == .none or self.sync_active);
        if (!self.sync_active) try self.syncOrPublish();
        // The store commits its pages only here, between one commit and the next, when what a
        // crash would replay reaches its budget. A roll may be under way still, as it outlives the
        // settle it began with: the control then names the segment that roll ended.
        if (self.settling == null and self.unsettled() >= self.settleBudget()) try self.settle();
    }

    /// The log begins its next segment, under a name no reader takes for one, and its syncs are
    /// the roll's until the segment is named and synced: the ended one's last sync once the sync
    /// under way is done, then the name.
    fn beginRoll(self: *Keeper) !void {
        assert(self.roll == .none);
        self.log.beginNext() catch |err| {
            var buffer: [std.fs.max_name_bytes]u8 = undefined;
            return fileFailure(self.store.damage, err, self.log.nextFileName(&buffer));
        };
        self.defined = .empty;
        self.roll = .waiting;
        self.roll_logged = self.logged;
        self.roll_tick = self.last_tick;
        if (!self.sync_active) try self.endSegment();
    }

    /// The ended segment's last sync: every commit in it is durable once it is done.
    fn endSegment(self: *Keeper) !void {
        assert(self.roll == .waiting and !self.sync_active);
        self.syncing = self.roll_logged;
        self.syncing_tick = self.roll_tick;
        self.log.counters.fsyncs.add(1);
        try self.syncs.submit(&.{.{ .sync_data = self.log.ended.? }});
        self.sync_active = true;
        self.roll = .ending;
    }

    /// The ended segment is whole: the next takes its name, and it and the directory are synced,
    /// after which a control may name it. The commits written to it so far are durable with them.
    fn nameSegment(self: *Keeper) !void {
        assert(self.roll == .ending and !self.sync_active);
        self.log.nameNext() catch |err| {
            var buffer: [std.fs.max_name_bytes]u8 = undefined;
            return fileFailure(self.store.damage, err, self.log.nextFileName(&buffer));
        };
        self.syncing = self.logged;
        self.syncing_tick = self.last_tick;
        self.log.counters.fsyncs.add(2);
        try self.syncs.submit(&.{ .{ .sync = self.log.file }, .{ .sync = self.log.directoryFile() } });
        self.sync_active = true;
        self.roll = .naming;
    }

    /// What follows a sync's end: the roll's next step if one is under way, or else the next sync.
    fn afterSync(self: *Keeper) !void {
        assert(!self.sync_active);
        switch (self.roll) {
            .none => try self.syncOrPublish(),
            .waiting => try self.endSegment(),
            .ending => try self.nameSegment(),
            .naming => {
                self.roll = .none;
                try self.syncOrPublish();
            },
        }
    }

    fn beginSync(self: *Keeper) !void {
        assert(!self.sync_active);
        self.syncing = self.logged;
        self.syncing_tick = self.last_tick;
        self.log.counters.fsyncs.add(1);
        try self.syncs.submit(&.{.{ .sync_data = self.log.file }});
        self.sync_active = true;
    }

    /// The sync under way, waited for or only looked at, and the next begun if more was logged.
    fn pollSync(self: *Keeper, wait: bool) !void {
        if (!self.sync_active) return;
        if (wait) {
            self.syncs.drain() catch |err| return self.syncFailure(err);
        } else if (!(self.syncs.poll() catch |err| return self.syncFailure(err))) return;
        self.sync_active = false;
        self.publishDurable(self.syncing, self.syncing_tick);
        try self.afterSync();
    }

    /// With no sync under way: one begun if a commit logged since the last needs it, or else every
    /// commit logged durable at once, as none since the last synced holds rows a crash could lose.
    fn syncOrPublish(self: *Keeper) !void {
        assert(!self.sync_active);
        if (self.sync_through > self.synced.load(.monotonic)) return self.beginSync();
        if (self.logged > self.synced.load(.monotonic)) self.publishDurable(self.logged, self.last_tick);
    }

    fn publishDurable(self: *Keeper, commits: u64, tick: u64) void {
        self.synced_mutex.lockUncancelable(self.io);
        self.synced.store(commits, .release);
        self.durable_tick.store(tick, .release);
        self.synced_changed.broadcast(self.io);
        self.synced_mutex.unlock(self.io);
    }

    /// What a crash would have recovery redo: the log since the store last committed its pages, and
    /// the pages written since, which the WAL holds uncommitted.
    fn unsettled(self: *Keeper) u64 {
        return self.log.end() - self.settled_end + @as(u64, self.store.walUse().uncommitted) * storage.page_size;
    }

    /// Half the owner's budget for the log on disk, the WAL's: the other half is for what is
    /// written while the store commits and maintenance folds the WAL into the database. No other
    /// bound is needed: the log and the WAL are both disk that recovery reads.
    fn settleBudget(self: *Keeper) u64 {
        return @as(u64, self.store.walUse().limit) * storage.page_size / 2;
    }

    /// The store commits its pages as of the last marker, and the log rolls there if no roll is
    /// under way. Nothing waits for a sync. The control names the last segment whose name and
    /// header are synced: recovery reads from it, or from the next if it is gone, when that one
    /// begins by the marker. The log need not be synced to the marker: a store durable past the
    /// log recovers that much more, and replay begins at the marker, past the log's end or not.
    fn settle(self: *Keeper) !void {
        const named = if (self.roll == .none) self.log.segment else self.log.segment - 1;
        const position = self.log.end();
        try writeControl(self.space, self.root, .{ .run = self.log.run, .position = position, .segment = named, .commit = nextCommit(self.store) });
        const id = try self.store.commit(self.last_tick);
        try self.store.submitSync(id);
        self.counters.settles.add(1);
        self.settled_end = position;
        self.settling = .{ .commit = id, .position = position };
        if (self.roll == .none) try self.beginRoll();
    }

    /// The store's commit durable, the segments before the newest named one go once it begins by
    /// the commit's marker: recovery reads none of them.
    fn pollSettled(self: *Keeper) !void {
        if (self.settling) |pending| {
            try self.store.progress();
            if (!self.store.isDurable(pending.commit)) return;
            self.settled_durable = pending.position;
            self.settling = null;
        }
        if (self.roll == .none and self.log.oldest < self.log.segment and self.log.start <= self.settled_durable) try self.log.cut(self.log.segment);
    }

    /// Everything in the store is durable, and the log holds nothing. With the keeper not running.
    fn settleNow(self: *Keeper) !void {
        assert(!self.sync_active and self.roll == .none and self.synced.load(.monotonic) == self.logged);
        try self.log.flush();
        try self.log.roll();
        self.defined = .empty;
        try writeControl(self.space, self.root, .{ .run = self.log.run, .position = self.log.end(), .segment = self.log.segment, .commit = nextCommit(self.store) });
        self.last_tick = @max(self.last_tick, self.store.lastTick());
        try self.store.waitDurable(try self.store.commit(self.last_tick));
        try self.log.cut(self.log.segment);
        self.settled_end = self.log.end();
        self.settled_durable = self.settled_end;
        self.settling = null;
    }
};
