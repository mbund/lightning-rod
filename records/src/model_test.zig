//! The records model: a table, a cache over another range of its keys, a single value and the
//! store beneath, against sorted rows as of each commit. Table keys are read and written through
//! the table, cached keys only through the cache, as the server does. Capacities are drawn small:
//! writes run out of WAL room, the cache runs out of unpinned slots and value bytes, and power is
//! lost at any write or sync of a window of work, on a disk whose faults are drawn as every fuzzer
//! draws them.
const std = @import("std");
const records = @import("records");
const storage = @import("storage");
const SimulatedDisk = storage.system.SimulatedDisk;
const structure = @import("structure_test.zig");
const model = storage.system.model;

const table_keys = 1000;
const cache_keys = 24;
const keys_total = table_keys + cache_keys;
const cache_value_bytes = 1300;
const value_max = 140_000;
const batch_max = 24;
const bulk_max = 400;
const key_max = 64;
const reads_max = 8;
const held_max = 3;
const commits_max = 12;
const table_lengths = [_]u32{ 0, 0, 3, 3, 42, 42, 519, 519, 1035, 1035, 1277, 1278, 1900, 3000, 4064, 4065, 4065, 5964, 7064, 8193, 8193, 20000, 66000, value_max };
const cache_lengths = [_]u32{ 0, 1, 3, 42, 200, 519, 1035, 1299, cache_value_bytes };

/// The tallest tree any seed grew, for the test to know its seeds split branches too.
var deepest: usize = 0;

/// Values are cut from noise at an offset, so values of one length still differ.
var noise: [value_max + 256]u8 = undefined;

const Row = struct {
    present: bool = false,
    fill: u8 = 0,
    length: u32 = 0,

    fn bytes(self: Row) []const u8 {
        return noise[self.fill..][0..self.length];
    }
};

const State = struct { rows: [keys_total]Row = @splat(.{}), value: ?Row = null };
const Commit = struct { tick: u64, state: State };
/// A lease held across operations.
const Held = struct { id: usize, lease: Cache.Lease };

/// Table keys sort by the id in their second and third bytes, and most run as long as the longest a table takes, so few fit
/// a branch and trees grow deep. Cached keys are two bytes, as the cache holds them.
const Key = struct {
    bytes: [key_max]u8 = undefined,
    len: u8 = 0,

    fn slice(self: *const Key) []const u8 {
        return self.bytes[0..self.len];
    }

    fn equals(self: Key, bytes: []const u8) bool {
        return std.mem.eql(u8, self.bytes[0..self.len], bytes);
    }
};

fn tableKey(id: usize) Key {
    const pads = [_]u8{ 0, key_max - 3, key_max - 3, key_max - 3 };
    var key: Key = .{ .len = 3 + pads[id % pads.len] };
    key.bytes[0] = 0;
    std.mem.writeInt(u16, key.bytes[1..3], @intCast(id), .big);
    @memset(key.bytes[3..key.len], @truncate(id));
    return key;
}

fn cachedKey(id: usize) Key {
    var key: Key = .{ .len = 2 };
    key.bytes[0] = 1;
    key.bytes[1] = @intCast(id - table_keys);
    return key;
}

const Cache = records.CacheFor(records.Table);

const Records = struct {
    environment: model.Environment,
    options: storage.Store.Options,
    resources_configuration: records.Resources.Configuration,
    cache_slots: usize,
    stream: bool,
    memory: storage.system.Memory = undefined,
    /// The store's, on the run's disk, so its syncs complete as late as the disk draws.
    storage_resources: *storage.Resources,
    store: storage.Store = undefined,
    resources: *records.Resources = undefined,
    table: records.Table = undefined,
    value: records.Value = undefined,
    cache: Cache = undefined,
    open: bool = false,
    current: State = .{},
    durable: Commit = .{ .tick = 0, .state = .{} },
    commits: [commits_max]Commit = undefined,
    commits_count: usize = 0,
    /// Table keys written since the last check, whose bytes it reads again.
    touched: [table_keys]bool = @splat(true),
    held: [held_max]Held = undefined,
    held_count: usize = 0,
    /// Read destinations, one apart from the next, with room for guards around them.
    buffers: []u8,

    fn driven(self: *Records) model.Model {
        return .{ .name = "records", .context = self, .begin = begin, .step = step, .check = check, .end = end };
    }

    fn of(context: *anyopaque) *Records {
        return @ptrCast(@alignCast(context));
    }

    fn buffer(self: *Records, index: usize) []u8 {
        return self.buffers[index * (value_max + 64) ..][0 .. value_max + 64];
    }

    fn begin(context: *anyopaque, environment: model.Environment, source: *model.Source) !void {
        const self = of(context);
        var prng: std.Random.DefaultPrng = .init(0x7265636f726473);
        prng.random().bytes(&noise);
        const storage_resources = try storage.Resources.init(std.testing.allocator, environment.io, .{ .io_mode = .standard, .simulated = environment.disk });
        errdefer storage_resources.deinit();
        self.* = .{
            .environment = environment,
            .storage_resources = storage_resources,
            .options = .{
                .path = environment.path,
                .io_mode = .standard,
                .resources = storage_resources,
                .maximum_wal_pages = source.pick(u32, &.{ 64, 128, 256, 512 }),
                .checkpoint_bytes = source.pick(u64, &.{ 64, 256 * 1024 }),
            },
            .resources_configuration = .{
                .readers = 1,
                .writers = 1,
                .navigation_pages = source.pick(usize, &.{ 1, 2, 64 }),
                .cached_locations = source.pick(usize, &.{ 0, 1, 5, 4096 }),
            },
            .cache_slots = source.pick(usize, &.{ 2, 3, 5, 16 }),
            .stream = source.chance(30),
            .buffers = try std.testing.allocator.alloc(u8, reads_max * (value_max + 64)),
        };
        errdefer std.testing.allocator.free(self.buffers);
        try self.reopen(environment.io);
    }

    fn end(context: *anyopaque) void {
        const self = of(context);
        if (self.open) self.close();
        std.testing.allocator.free(self.buffers);
        self.storage_resources.deinit();
    }

    /// Opens the store, finds which commit it holds, and starts an empty cache. Nothing is
    /// allocated after: tables, the cache and the store work in what they were given.
    fn reopen(self: *Records, io: std.Io) !void {
        if (self.open) self.close();
        try self.openParts(io);
        self.open = true;
        const tick = self.store.lastTick();
        if (tick != self.durable.tick) {
            self.durable = for (self.commits[0..self.commits_count]) |commit| {
                if (commit.tick == tick) break commit;
            } else {
                std.debug.print("records reopened at tick {d}, durable {d}, {d} commits after\n", .{ tick, self.durable.tick, self.commits_count });
                return error.LostDurableCommit;
            };
        }
        self.commits_count = 0;
        self.current = self.durable.state;
        self.touched = @splat(true);
    }

    fn openParts(self: *Records, io: std.Io) !void {
        self.memory = .init(std.testing.allocator, io);
        errdefer self.memory.deinit();
        const allocator = self.memory.allocator("records");
        self.store = try storage.Store.init(allocator, io, self.options);
        errdefer self.store.deinit();
        self.resources = try records.Resources.init(allocator, io, self.resources_configuration);
        self.table = records.Table.init(try self.store.openSpace("model"), self.resources);
        if (self.stream) self.table.value_cache = .stream;
        self.value = records.Value.init(try self.store.openSpace("value"), self.resources);
        self.cache = try .init(allocator, self.table, .{ .slots = self.cache_slots, .key_bytes = 2, .value_bytes = cache_value_bytes });
        self.memory.seal();
    }

    fn close(self: *Records) void {
        self.releaseHeld();
        self.resources.deinit();
        self.store.deinit();
        self.memory.deinit();
        self.open = false;
    }

    fn releaseHeld(self: *Records) void {
        for (self.held[0..self.held_count]) |held| held.lease.release();
        self.held_count = 0;
    }

    fn lastTick(self: *const Records) u64 {
        return if (self.commits_count == 0) self.durable.tick else self.commits[self.commits_count - 1].tick;
    }

    fn drawRow(source: *model.Source, lengths: []const u32) Row {
        if (source.chance(20)) return .{};
        return .{ .present = true, .fill = @intCast(source.below(256)), .length = source.pick(u32, lengths) };
    }

    const Operation = enum {
        put,
        put_batch,
        bulk,
        get,
        prefixes,
        lengths,
        packed_get,
        scan,
        scan_keys,
        value,
        cache_edit,
        cache_hold,
        cache_release,
        cache_flush,
        cache_drain,
        commit,
        durable,
        maintenance,
        reopen,
        crash,
    };
    const weights = [_]struct { Operation, u8 }{
        .{ .put, 10 },          .{ .put_batch, 12 },  .{ .bulk, 3 },        .{ .get, 8 },     .{ .prefixes, 4 },    .{ .lengths, 3 },
        .{ .packed_get, 4 },    .{ .scan, 5 },        .{ .scan_keys, 3 },   .{ .value, 4 },   .{ .cache_edit, 24 }, .{ .cache_hold, 4 },
        .{ .cache_release, 4 }, .{ .cache_flush, 5 }, .{ .cache_drain, 2 }, .{ .commit, 10 }, .{ .durable, 3 },     .{ .maintenance, 8 },
        .{ .reopen, 3 },        .{ .crash, 2 },
    };

    /// What runs while power may be lost: no holding, no reopening.
    fn windowed(operation: Operation) bool {
        return switch (operation) {
            .cache_hold, .cache_release, .reopen, .crash => false,
            else => true,
        };
    }

    fn draw(source: *model.Source, comptime window: bool) Operation {
        var total: u64 = 0;
        for (weights) |weight| total += if (window and !windowed(weight[0])) 0 else weight[1];
        var at = source.below(total);
        for (weights) |weight| {
            if (window and !windowed(weight[0])) continue;
            if (at < weight[1]) return weight[0];
            at -= weight[1];
        }
        unreachable;
    }

    fn step(context: *anyopaque, source: *model.Source, note: *model.Note) !model.Outcome {
        const self = of(context);
        const operation = draw(source, false);
        note.print("{t}", .{operation});
        switch (operation) {
            .reopen => {
                try self.reopen(self.environment.io);
                return .done;
            },
            .crash => return self.crash(source, note),
            else => return self.apply(operation, source, note) catch |err| switch (err) {
                // The store refuses the transaction: it reopens at a commit it made.
                error.NoSpace => {
                    note.print(" no space", .{});
                    // Nothing of a refused transaction is committed.
                    if (source.chance(50)) {
                        if (self.store.commit(self.lastTick() + 1)) |_| return error.CommittedRefused else |failure| if (failure != error.FailedTransaction) return failure;
                    }
                    try self.reopen(self.environment.io);
                    return .exhausted;
                },
                else => return err,
            },
        }
    }

    fn apply(self: *Records, operation: Operation, source: *model.Source, note: *model.Note) !model.Outcome {
        switch (operation) {
            .put => {
                const id = source.below(table_keys);
                const row = drawRow(source, &table_lengths);
                note.print(" {d}={d}/{d}", .{ id, row.fill, if (row.present) row.length else 0 });
                const key = tableKey(id);
                try self.table.put(key.slice(), if (row.present) row.bytes() else null);
                self.current.rows[id] = row;
                self.touched[id] = true;
            },
            .put_batch => {
                var keys: [batch_max]Key = undefined;
                var writes: [batch_max]records.Write = undefined;
                var rows: [batch_max]Row = undefined;
                var ids: [batch_max]usize = undefined;
                const count = 1 + source.below(batch_max);
                // Duplicates are allowed: the last write of a key wins.
                const start = source.below(table_keys);
                const stride = source.below(4);
                for (0..count) |index| {
                    ids[index] = if (source.chance(70)) (start + index * stride) % table_keys else source.below(table_keys);
                    rows[index] = drawRow(source, &table_lengths);
                    keys[index] = tableKey(ids[index]);
                    writes[index] = .{ .key = keys[index].slice(), .value = if (rows[index].present) rows[index].bytes() else null };
                }
                note.print(" count={d} start={d} stride={d}", .{ count, start, stride });
                try self.table.putBatch(writes[0..count]);
                for (ids[0..count], rows[0..count]) |id, row| {
                    self.current.rows[id] = row;
                    self.touched[id] = true;
                }
            },
            .bulk => {
                // More keys than one sorted window holds, in small values, many of them written twice.
                var keys: [bulk_max]Key = undefined;
                var writes: [bulk_max]records.Write = undefined;
                var rows: [bulk_max]Row = undefined;
                var ids: [bulk_max]usize = undefined;
                const count = bulk_max / 4 + source.below(bulk_max * 3 / 4);
                for (0..count) |index| {
                    ids[index] = source.below(table_keys);
                    rows[index] = drawRow(source, &.{ 0, 3, 42, 300, 1035 });
                    keys[index] = tableKey(ids[index]);
                    writes[index] = .{ .key = keys[index].slice(), .value = if (rows[index].present) rows[index].bytes() else null };
                }
                note.print(" count={d}", .{count});
                try self.table.putBatch(writes[0..count]);
                for (ids[0..count], rows[0..count]) |id, row| {
                    self.current.rows[id] = row;
                    self.touched[id] = true;
                }
            },
            .get => try self.get(source, note),
            .prefixes => try self.prefixes(source, note),
            .lengths => {
                var keys: [reads_max]Key = undefined;
                var slices: [reads_max][]const u8 = undefined;
                var lengths: [reads_max]?usize = undefined;
                var ids: [reads_max]usize = undefined;
                const count = 1 + source.below(reads_max);
                for (keys[0..count], slices[0..count], ids[0..count]) |*key, *slice, *id| {
                    id.* = source.below(table_keys + 4);
                    key.* = tableKey(id.*);
                    slice.* = key.slice();
                }
                try self.table.lengthsBatch(slices[0..count], lengths[0..count]);
                for (ids[0..count], lengths[0..count]) |id, length| {
                    const row: Row = if (id < table_keys) self.current.rows[id] else .{};
                    if (length != (if (row.present) @as(?usize, row.length) else null)) return error.LengthDiffers;
                }
            },
            .packed_get => try self.packedGet(source, note),
            .scan => try self.scan(source, note, false),
            .scan_keys => try self.scan(source, note, true),
            .value => {
                if (source.chance(40)) {
                    const destination = self.buffer(0);
                    const length = try self.value.read(destination);
                    const expected = self.current.value;
                    if ((length == null) != (expected == null)) return error.ValueDiffers;
                    if (expected) |row| if (!std.mem.eql(u8, row.bytes(), destination[0..length.?])) return error.ValueDiffers;
                    return .done;
                }
                var row = drawRow(source, &.{ 0, 18, storage.page_size - 24, storage.page_size - 23, 9000, 66000, value_max });
                row.present = true;
                note.print(" write {d}/{d}", .{ row.fill, row.length });
                try self.value.write(row.bytes());
                self.current.value = row;
            },
            .cache_edit, .cache_hold, .cache_release, .cache_flush, .cache_drain => return self.cacheOperation(operation, source, note),
            .commit => {
                try self.flush();
                if (self.commits_count == commits_max) {
                    try self.store.waitDurable(self.store.lastCommit());
                    self.durable = self.commits[self.commits_count - 1];
                    self.commits_count = 0;
                }
                const next = self.lastTick() + 1;
                // Recorded before asking: a commit that fails partway may still be on disk.
                self.commits[self.commits_count] = .{ .tick = next, .state = self.current };
                self.commits_count += 1;
                note.print(" tick={d}", .{next});
                const commit = try self.store.commit(next);
                // Every page is the tree's, a value's or free: the inspection reads the files beneath
                // the store, which mean what they say between checkpoints.
                if (self.store.phase == .idle) deepest = @max(deepest, (try structure.inspect(self.table)).height);
                try self.verify(true);
                if (source.chance(40)) {
                    try self.store.waitDurable(commit);
                    self.durable = self.commits[self.commits_count - 1];
                    self.commits_count = 0;
                }
            },
            .durable => {
                try self.store.waitDurable(self.store.lastCommit());
                if (self.commits_count != 0) self.durable = self.commits[self.commits_count - 1];
                self.commits_count = 0;
            },
            .maintenance => {
                const polls = 1 + source.below(16);
                const budget: storage.MaintenanceBudget = .{ .index_entries = source.pick(usize, &.{ 1, 4, 64 }), .pages = source.pick(usize, &.{ 1, 4, 32 }) };
                note.print(" polls={d}", .{polls});
                for (0..polls) |_| _ = try self.store.pollMaintenance(budget);
            },
            .reopen, .crash => unreachable,
        }
        return .done;
    }

    /// What is dirty is written, held or not. A lease held reads the same after.
    fn flush(self: *Records) !void {
        var dirty: [16]Cache.Lease = undefined;
        const count = self.cache.dirty_entries.count;
        for (self.cache.dirty_entries.values(), dirty[0..count]) |index, *held| held.* = self.cache.pin(index);
        if (count != 0) try self.writeBack(dirty[0..count]);
        if (self.cache.dirty_entries.count != 0) return error.CacheStayedDirty;
    }

    fn get(self: *Records, source: *model.Source, note: *model.Note) !void {
        var keys: [reads_max]Key = undefined;
        var requests: [reads_max]records.Get = undefined;
        var lengths: [reads_max]?usize = undefined;
        var ids: [reads_max]usize = undefined;
        const count = 1 + source.below(reads_max);
        var too_small = false;
        for (0..count) |index| {
            const id = source.below(table_keys + 4);
            ids[index] = id;
            keys[index] = tableKey(id);
            const row: Row = if (id < table_keys) self.current.rows[id] else .{};
            const room = if (source.chance(5)) source.below(value_max + 1) else @max(row.length, source.below(value_max + 1));
            too_small = too_small or (row.present and room < row.length);
            requests[index] = .{ .key = keys[index].slice(), .destination = self.buffer(index)[0..room], .placement = if (source.chance(50)) .start else .end };
        }
        note.print(" count={d}", .{count});
        self.table.getBatch(requests[0..count], lengths[0..count]) catch |err| switch (err) {
            error.BufferTooSmall => return if (too_small) {} else err,
            else => return err,
        };
        if (too_small) return error.ExpectedBufferTooSmall;
        for (ids[0..count], requests[0..count], lengths[0..count]) |id, request, length| {
            const row: Row = if (id < table_keys) self.current.rows[id] else .{};
            if (length != (if (row.present) @as(?usize, row.length) else null)) return error.LengthDiffers;
            if (!row.present) continue;
            const at = if (request.placement == .start) 0 else request.destination.len - row.length;
            if (!std.mem.eql(u8, row.bytes(), request.destination[at..][0..row.length])) return error.ValueDiffers;
        }
    }

    /// Prefixes fill no more than their room, and touch nothing around it.
    fn prefixes(self: *Records, source: *model.Source, note: *model.Note) !void {
        var keys: [reads_max]Key = undefined;
        var requests: [reads_max]records.Get = undefined;
        var lengths: [reads_max]?usize = undefined;
        var ids: [reads_max]usize = undefined;
        const count = 1 + source.below(reads_max);
        for (0..count) |index| {
            ids[index] = source.below(table_keys + 2);
            keys[index] = tableKey(ids[index]);
            const room = source.pick(usize, &.{ 0, 1, 17, 336, 1200, 4096, 8193 });
            const whole = self.buffer(index)[0 .. room + 2];
            @memset(whole, 0x97);
            requests[index] = .{ .key = keys[index].slice(), .destination = whole[1..][0..room], .placement = if (source.chance(50)) .start else .end };
        }
        note.print(" count={d}", .{count});
        try self.table.prefixesBatch(requests[0..count], lengths[0..count]);
        for (ids[0..count], requests[0..count], lengths[0..count], 0..) |id, request, length, index| {
            const row: Row = if (id < table_keys) self.current.rows[id] else .{};
            const whole = self.buffer(index)[0 .. request.destination.len + 2];
            if (!row.present) {
                if (length != null or !std.mem.allEqual(u8, whole, 0x97)) return error.PrefixDiffers;
                continue;
            }
            const copied = @min(row.length, request.destination.len);
            if (length != copied) return error.PrefixDiffers;
            const at = 1 + if (request.placement == .start) 0 else request.destination.len - copied;
            if (!std.mem.eql(u8, row.bytes()[0..copied], whole[at..][0..copied])) return error.PrefixDiffers;
            if (!std.mem.allEqual(u8, whole[0..at], 0x97) or !std.mem.allEqual(u8, whole[at + copied ..], 0x97)) return error.PrefixOverran;
        }
    }

    /// Packed reads fill one buffer in order, leave out what does not fit for another batch,
    /// and refuse a value larger than the whole buffer.
    fn packedGet(self: *Records, source: *model.Source, note: *model.Note) !void {
        var keys: [reads_max]Key = undefined;
        var slices: [reads_max][]const u8 = undefined;
        var values: [reads_max]?[]const u8 = undefined;
        var complete: [reads_max]bool = undefined;
        var ids: [reads_max]usize = undefined;
        const count = 1 + source.below(reads_max);
        const prefix: ?usize = if (source.chance(25)) source.below(64) else null;
        const room = source.pick(usize, &.{ 64, 2048, 9000, 40000, value_max });
        var too_large = false;
        for (0..count) |index| {
            ids[index] = source.below(table_keys + 2);
            keys[index] = tableKey(ids[index]);
            slices[index] = keys[index].slice();
            const row: Row = if (ids[index] < table_keys) self.current.rows[ids[index]] else .{};
            too_large = too_large or (row.present and @min(row.length, prefix orelse row.length) > room);
        }
        note.print(" count={d} room={d} prefix={?d}", .{ count, room, prefix });
        var output: records.PackedRead = .{ .bytes = self.buffer(0)[0..room], .values = values[0..count], .complete = complete[0..count], .prefix_bytes = prefix };
        self.table.getPacked(slices[0..count], &output) catch |err| switch (err) {
            error.BufferTooSmall => return if (too_large) {} else err,
            else => return err,
        };
        var completed: usize = 0;
        for (ids[0..count], values[0..count], complete[0..count]) |id, value, done| {
            if (!done) {
                if (value != null) return error.PackedDiffers;
                continue;
            }
            completed += 1;
            const row: Row = if (id < table_keys) self.current.rows[id] else .{};
            if (!row.present) {
                if (value != null) return error.PackedDiffers;
                continue;
            }
            const expected = row.bytes()[0..@min(row.length, prefix orelse row.length)];
            const actual = value orelse return error.PackedDiffers;
            if (!std.mem.eql(u8, expected, actual)) return error.PackedDiffers;
            if (expected.len != 0 and (@intFromPtr(actual.ptr) < @intFromPtr(output.bytes.ptr) or @intFromPtr(actual.ptr) + actual.len > @intFromPtr(output.bytes.ptr) + output.used)) return error.PackedOutside;
        }
        if (completed == 0 or too_large) return error.PackedStalled;
    }

    /// Scans of the table's keys, from a random key to a random bound, in random batch sizes.
    /// A batch whose buffers are too small fails and leaves the cursor for a retry.
    fn scan(self: *Records, source: *model.Source, note: *model.Note, comptime keys_only: bool) !void {
        var after: [key_max]u8 = undefined;
        var cursor: records.ScanCursor = .{ .after = &after };
        var first: usize = 0;
        if (source.chance(60)) {
            first = source.below(table_keys);
            const key = tableKey(first);
            @memcpy(after[0..key.len], key.slice());
            cursor.after_len = key.len;
            first += 1;
        }
        const last = if (source.chance(40)) source.below(table_keys + 1) else table_keys;
        const before = tableKey(last);
        cursor.before = before.slice();
        const batch = 1 + source.below(reads_max);
        note.print(" from={d} to={d} batch={d}", .{ first, last, batch });
        var id = first;
        var key_bytes: [reads_max][key_max]u8 = undefined;
        var rounds: usize = 0;
        // A batch retried after its buffers were too small has room: drawn small again, it could
        // fail for good, as it does once fuzzer bytes run out and every chance comes up.
        var retried = false;
        while (true) : (rounds += 1) {
            if (rounds > 3 * table_keys + 8) return error.ScanDidNotEnd;
            var result: records.ScanResult = undefined;
            var entries: [reads_max]records.ScanEntry = undefined;
            var names: [reads_max]records.ScanKey = undefined;
            if (keys_only) {
                for (&names, &key_bytes) |*name, *bytes| name.* = .{ .key = bytes };
                result = try self.table.scanKeys(&cursor, names[0..batch]);
            } else {
                const small = !retried and source.chance(10);
                retried = false;
                for (&entries, &key_bytes, 0..) |*entry, *bytes, index| entry.* = .{ .key = bytes, .value = self.buffer(index)[0..if (small) 64 else value_max] };
                const kept = cursor.after_len;
                result = self.table.scan(&cursor, entries[0..batch]) catch |err| switch (err) {
                    error.BufferTooSmall => {
                        if (!small or cursor.after_len != kept) return error.ScanDiffers;
                        retried = true;
                        continue;
                    },
                    else => return err,
                };
            }
            for (0..result.count) |index| {
                while (id < last and !self.current.rows[id].present) id += 1;
                if (id >= last) return error.ScanPastBound;
                const name = if (keys_only) names[index].key[0..names[index].key_len] else entries[index].key[0..entries[index].key_len];
                if (!tableKey(id).equals(name)) return error.ScanDiffers;
                if (!keys_only and !std.mem.eql(u8, self.current.rows[id].bytes(), entries[index].value[0..entries[index].value_len])) return error.ScanDiffers;
                id += 1;
            }
            if (!result.more) break;
        }
        while (id < last and !self.current.rows[id].present) id += 1;
        if (id < last) return error.ScanStoppedShort;
    }

    fn cacheOperation(self: *Records, operation: Operation, source: *model.Source, note: *model.Note) !model.Outcome {
        switch (operation) {
            .cache_edit => {
                var ids: [4]usize = undefined;
                var leases: [4]Cache.Lease = undefined;
                const count = 1 + source.below(@min(ids.len, self.cache_slots));
                for (ids[0..count]) |*id| id.* = table_keys + source.below(cache_keys);
                note.print(" count={d}", .{count});
                if (!try self.lease(ids[0..count], leases[0..count], source)) return .exhausted;
                defer for (leases[0..count]) |held| held.release();
                for (ids[0..count], leases[0..count], 0..) |id, held, index| {
                    try expectLease(held, self.current.rows[id]);
                    // A key leased twice in one batch is edited once.
                    if (std.mem.indexOfScalar(usize, ids[0..index], id) != null or source.chance(30)) continue;
                    var row = drawRow(source, &cache_lengths);
                    row.present = true;
                    @memcpy(held.edit()[0..row.length], row.bytes());
                    held.commit(row.length);
                    self.current.rows[id] = row;
                    note.print(" {d}={d}/{d}", .{ id, row.fill, row.length });
                }
            },
            .cache_hold => {
                if (self.held_count == held_max) return .done;
                const id = table_keys + source.below(cache_keys);
                var leases: [1]Cache.Lease = undefined;
                if (!try self.lease(&.{id}, &leases, source)) return .exhausted;
                self.held[self.held_count] = .{ .id = id, .lease = leases[0] };
                self.held_count += 1;
                note.print(" {d}", .{id});
            },
            .cache_release => {
                if (self.held_count == 0) return .done;
                const at = source.below(self.held_count);
                self.held[at].lease.release();
                self.held[at] = self.held[self.held_count - 1];
                self.held_count -= 1;
            },
            .cache_flush => try self.flush(),
            .cache_drain => {
                // With nothing held, every slot can be had at once: no pin is lost to a path that
                // forgot to give it back.
                self.releaseHeld();
                var ids: [16]usize = undefined;
                var leases: [16]Cache.Lease = undefined;
                const first = source.below(cache_keys);
                for (ids[0..self.cache_slots], 0..) |*id, at| id.* = table_keys + (first + at) % cache_keys;
                if (!try self.lease(ids[0..self.cache_slots], leases[0..self.cache_slots], source)) return error.CacheLeaked;
                defer for (leases[0..self.cache_slots]) |held| held.release();
                for (ids[0..self.cache_slots], leases[0..self.cache_slots]) |id, held| try expectLease(held, self.current.rows[id]);
            },
            else => unreachable,
        }
        return .done;
    }

    /// Leases cached keys as the chunk store does: dirty records in the way are written first, and
    /// what is not in memory is read from the table, or where it holds none, sometimes made anew.
    /// False when too few slots are unpinned.
    fn lease(self: *Records, ids: []const usize, leases: []Cache.Lease, source: *model.Source) !bool {
        var keys: [16]Key = undefined;
        var slices: [16][]const u8 = undefined;
        var victims: [16]Cache.Lease = undefined;
        for (ids, keys[0..ids.len], slices[0..ids.len]) |id, *key, *slice| {
            key.* = cachedKey(id);
            slice.* = key.slice();
        }
        // Each time asked, at least one dirty record less is in the way.
        for (0..self.cache_slots + 1) |_| {
            switch (try self.cache.reserveMany(slices[0..ids.len], leases, victims[0..ids.len])) {
                .ready => break,
                .blocked => return false,
                .writeback => |dirty| try self.writeBack(dirty),
            }
        } else return error.ReservationDidNotEnd;
        errdefer for (leases) |held| held.release();
        for (ids, leases) |id, held| {
            if (self.cache.entries[held.index].loaded) continue;
            const fill = held.reserve();
            const length = self.table.get(held.key(), fill.bytes) catch |err| {
                fill.cancel();
                return err;
            };
            fill.load(length);
            if (length != null or source.chance(50)) continue;
            var row = drawRow(source, &cache_lengths);
            row.present = true;
            const made = held.reserve();
            @memcpy(made.bytes[0..row.length], row.bytes());
            made.publish(row.length);
            self.current.rows[id] = row;
        }
        return true;
    }

    fn writeBack(self: *Records, dirty: []const Cache.Lease) !void {
        defer for (dirty) |victim| victim.release();
        var writes: [16]records.Write = undefined;
        for (dirty, writes[0..dirty.len]) |victim, *write| write.* = .{ .key = victim.key(), .value = victim.read() };
        try self.cache.writeBack(writes[0..dirty.len]);
        for (dirty) |victim| victim.markWritten();
    }

    fn expectLease(held: Cache.Lease, row: Row) !void {
        const value = held.read();
        if ((value == null) == row.present) return error.CacheDiffers;
        if (value) |bytes| if (!std.mem.eql(u8, row.bytes(), bytes)) return error.CacheDiffers;
    }

    /// Power is lost at a write, sync or change of names of a window of work, or just after it.
    /// The disk keeps what was synced and, as the drawn mode says, some of what was not.
    fn crash(self: *Records, source: *model.Source, note: *model.Note) !model.Outcome {
        const disk = self.environment.disk;
        // Opened afresh, so no I/O is under way as power is lost.
        try self.reopen(self.environment.io);
        const cut = 1 + source.below(300);
        const policy: SimulatedDisk.Crash = .{ .mode = self.environment.faults.mode(source.random()), .seed = source.below(1 << 32) };
        note.print(" cut={d} mode={t} seed={d}:", .{ cut, policy.mode, policy.seed });
        disk.cut = disk.operations + cut;
        defer {
            disk.cut = std.math.maxInt(u64);
            disk.failed = false;
        }
        for (0..1 + source.below(12)) |_| {
            const operation = draw(source, true);
            note.print(" {t}", .{operation});
            _ = self.apply(operation, source, note) catch |err| switch (err) {
                error.IoFailure, error.FailedTransaction, error.NoSpace => break,
                else => return err,
            };
            if (disk.failed) break;
        }
        self.close();
        disk.crash(policy);
        disk.cut = std.math.maxInt(u64);
        disk.failed = false;
        try self.reopen(self.environment.io);
        return .crashed;
    }

    fn check(context: *anyopaque) !void {
        const self = of(context);
        try self.verify(false);
        for (self.held[0..self.held_count]) |held| try expectLease(held.lease, self.current.rows[held.id]);
    }

    /// The bytes and lengths of the table keys written since the last look, and every length
    /// when asked. A reopening marks every key written.
    fn verify(self: *Records, every_length: bool) !void {
        const lengths_max = 160;
        var keys: [lengths_max]Key = undefined;
        var slices: [lengths_max][]const u8 = undefined;
        var lengths: [lengths_max]?usize = undefined;
        var ids: [lengths_max]usize = undefined;
        var count: usize = 0;
        for (0..table_keys + 1) |id| {
            if (count == lengths_max or (id == table_keys and count != 0)) {
                try self.table.lengthsBatch(slices[0..count], lengths[0..count]);
                for (ids[0..count], lengths[0..count]) |at, length| {
                    const row = self.current.rows[at];
                    if (length != (if (row.present) @as(?usize, row.length) else null)) return error.TableDiffers;
                }
                count = 0;
            }
            if (id == table_keys) break;
            if (!every_length and !self.touched[id]) continue;
            keys[count] = tableKey(id);
            slices[count] = keys[count].slice();
            ids[count] = id;
            count += 1;
        }
        var requests: [reads_max]records.Get = undefined;
        for (0..table_keys + 1) |id| {
            if (count == reads_max or (id == table_keys and count != 0)) {
                try self.table.getBatch(requests[0..count], lengths[0..count]);
                for (ids[0..count], requests[0..count]) |at, request| {
                    const row = self.current.rows[at];
                    if (!std.mem.eql(u8, row.bytes(), request.destination[0..row.length])) return error.TableDiffers;
                }
                count = 0;
            }
            if (id == table_keys) break;
            if (!self.current.rows[id].present or !self.touched[id]) continue;
            keys[count] = tableKey(id);
            requests[count] = .{ .key = keys[count].slice(), .destination = self.buffer(count)[0..value_max] };
            ids[count] = id;
            count += 1;
        }
        self.touched = @splat(false);
    }
};

test "records hold what each commit held through the cache, exhaustion and power loss" {
    var state: Records = undefined;
    deepest = 0;
    try model.seeds(state.driven(), .{ .seeds = 24, .steps = 300 });
    if (std.testing.environ.getPosix("LR_SEED") == null and deepest < 3) return error.TreesStayedShallow;
}

test "a scan of rows longer than a small batch ends when nothing is left to draw from" {
    var deterministic: storage.system.DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    var state: Records = undefined;
    var nothing: model.Source = .fuzzed(&.{});
    try Records.begin(&state, .{ .io = deterministic.io(), .disk = deterministic.disk, .faults = .{}, .path = "records/world" }, &nothing);
    defer Records.end(&state);
    for (0..2) |id| {
        const row: Row = .{ .present = true, .fill = @intCast(id), .length = 3000 };
        try state.table.put(tableKey(id).slice(), row.bytes());
        state.current.rows[id] = row;
    }
    // From the first key to the last, one a batch. Every chance after that comes up, so each row's
    // batch is drawn too small, and has room only as it is tried again.
    var source: model.Source = .fuzzed(&.{ 99, 99, 0 });
    var note: model.Note = .{};
    try state.scan(&source, &note, false);
}

/// The fuzz target's body: fuzzer bytes drive the same model.
pub fn fuzz(environment: model.Environment, bytes: []const u8) !void {
    var state: Records = undefined;
    try model.fuzz(state.driven(), environment, bytes);
}
