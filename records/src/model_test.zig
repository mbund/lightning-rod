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
/// A lease held across operations. Its key invalidated, it is a snapshot of the row as it was
/// then, as `Cache.invalidate` keeps existing leases.
const Held = struct { id: usize, index: usize, generation: u64, snapshot: ?Row = null };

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

const Fixed = records.Cache;
const Pooled = records.CacheWithValues(records.Table, records.PooledValues);
const Cache = union(enum) { fixed: Fixed, pooled: Pooled };

/// Some values go through the encoded buffer, the others are borrowed, and both are the input.
fn encodeCopy(input: []const u8, output: []u8) storage.Error![]const u8 {
    if (input.len % 2 == 0 or input.len > output.len) return input;
    @memcpy(output[0..input.len], input);
    return output[0..input.len];
}

const Records = struct {
    environment: model.Environment,
    options: storage.Store.Options,
    resources_configuration: records.Resources.Configuration,
    cache_configuration: records.Configuration,
    pooled: bool,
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
    /// Cached keys changed since the cache was last flushed: they may be dirty in it.
    changed: [cache_keys]bool = @splat(false),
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
            .cache_configuration = .{
                .slots = source.pick(usize, &.{ 2, 3, 5, 16 }),
                .key_bytes = 2,
                .value_bytes = cache_value_bytes,
                .scan_batch = reads_max,
                .codec = if (source.chance(50)) .{ .encode = encodeCopy } else null,
            },
            .pooled = source.chance(50),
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
        self.changed = @splat(false);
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
        self.cache = if (self.pooled)
            .{ .pooled = try Pooled.init(allocator, io, self.table, self.cache_configuration) }
        else
            .{ .fixed = try Fixed.init(allocator, io, self.table, self.cache_configuration) };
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
        switch (self.cache) {
            inline else => |*cache| for (self.held[0..self.held_count]) |held| {
                (@TypeOf(cache.*).Lease{ .cache = cache, .index = held.index, .generation = held.generation }).release();
            },
        }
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
        cache_reserve,
        cache_flush,
        cache_scan,
        cache_invalidate,
        cache_drain,
        commit,
        durable,
        maintenance,
        reopen,
        crash,
    };
    const weights = [_]struct { Operation, u8 }{
        .{ .put, 10 },          .{ .put_batch, 12 }, .{ .bulk, 3 },  .{ .get, 8 },              .{ .prefixes, 4 },     .{ .lengths, 3 },
        .{ .packed_get, 4 },    .{ .scan, 5 },        .{ .scan_keys, 3 },        .{ .value, 4 },        .{ .cache_edit, 14 },
        .{ .cache_hold, 4 },    .{ .cache_release, 4 }, .{ .cache_reserve, 7 },  .{ .cache_flush, 5 },  .{ .cache_scan, 4 },
        .{ .cache_invalidate, 3 }, .{ .cache_drain, 2 }, .{ .commit, 10 },  .{ .durable, 3 },          .{ .maintenance, 8 },  .{ .reopen, 3 },
        .{ .crash, 2 },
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
            .cache_edit, .cache_hold, .cache_release, .cache_reserve, .cache_flush, .cache_scan, .cache_invalidate, .cache_drain => switch (self.cache) {
                inline else => |*cache| return self.cacheOperation(@TypeOf(cache.*), cache, operation, source, note),
            },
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

    /// Flushing writes what is dirty, which no lease may hold.
    fn flush(self: *Records) !void {
        self.releaseHeld();
        switch (self.cache) {
            inline else => |*cache| try cache.flush(),
        }
        self.changed = @splat(false);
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
                for (&entries, &key_bytes, 0..) |*entry, *bytes, index| entry.* = .{ .key = bytes, .value = self.buffer(index)[0 .. if (small) 64 else value_max] };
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

    fn cacheOperation(self: *Records, comptime C: type, cache: *C, operation: Operation, source: *model.Source, note: *model.Note) !model.Outcome {
        switch (operation) {
            .cache_edit => {
                var keys: [4]Key = undefined;
                var slices: [4][]const u8 = undefined;
                var leases: [4]C.Lease = undefined;
                var ids: [4]usize = undefined;
                const count = 1 + source.below(@min(keys.len, cache.capacity));
                for (0..count) |index| {
                    ids[index] = table_keys + source.below(cache_keys);
                    keys[index] = cachedKey(ids[index]);
                    slices[index] = keys[index].slice();
                }
                note.print(" count={d}", .{count});
                cache.acquireMany(slices[0..count], leases[0..count]) catch |err| switch (err) {
                    error.CachePinned => return .exhausted,
                    else => return err,
                };
                defer for (leases[0..count]) |lease| lease.release();
                for (ids[0..count], leases[0..count], 0..) |id, lease, index| {
                    try expectLease(C, lease, self.current.rows[id]);
                    // A key leased twice in one batch is edited once.
                    if (for (leases[0..index]) |other| {
                        if (other.index == lease.index) break true;
                    } else false) continue;
                    switch (source.below(3)) {
                        0 => {},
                        1 => {
                            lease.remove();
                            self.current.rows[id] = .{};
                            self.changed[id - table_keys] = true;
                            note.print(" {d}=removed", .{id});
                        },
                        else => {
                            var row = drawRow(source, &cache_lengths);
                            row.present = true;
                            if (C == Pooled) {
                                // A value grows only under its one lease.
                                if (cache.entries[lease.index].pins != 1) continue;
                                if (!try self.reserveValue(C, cache, lease, row.length)) return .exhausted;
                            }
                            const bytes = lease.edit();
                            @memcpy(bytes[0..row.length], row.bytes());
                            lease.commit(row.length);
                            self.current.rows[id] = row;
                            self.changed[id - table_keys] = true;
                            note.print(" {d}={d}/{d}", .{ id, row.fill, row.length });
                        },
                    }
                }
            },
            .cache_hold => {
                if (self.held_count == held_max) return .done;
                const id = table_keys + source.below(cache_keys);
                const key = cachedKey(id);
                const lease = cache.acquire(key.slice()) catch |err| switch (err) {
                    error.CachePinned => return .exhausted,
                    else => return err,
                };
                self.held[self.held_count] = .{ .id = id, .index = lease.index, .generation = lease.generation };
                self.held_count += 1;
                note.print(" {d}", .{id});
            },
            .cache_release => {
                if (self.held_count == 0) return .done;
                const at = source.below(self.held_count);
                (C.Lease{ .cache = cache, .index = self.held[at].index, .generation = self.held[at].generation }).release();
                self.held[at] = self.held[self.held_count - 1];
                self.held_count -= 1;
            },
            .cache_reserve => return self.cacheReserve(C, cache, source, note),
            .cache_flush => try self.flush(),
            .cache_scan => {
                // From past every table key, so only cached keys, whose values fit the cache's buffers.
                var after: [2]u8 = .{ 0, 0xff };
                var cursor: records.ScanCursor = .{ .after = &after, .after_len = 2 };
                // Up to a bound or to the end, as on disk: keys at or past it are left out.
                const last = if (source.chance(40)) table_keys + source.below(cache_keys) else keys_total;
                const before = if (last < keys_total) cachedKey(last) else Key{};
                cursor.before = before.slice();
                const batch = 1 + source.below(reads_max);
                note.print(" to={d} batch={d}", .{ last, batch });
                var id: usize = table_keys;
                var key_bytes: [reads_max][2]u8 = undefined;
                var entries: [reads_max]records.ScanEntry = undefined;
                for (&entries, &key_bytes, 0..) |*entry, *bytes, index| entry.* = .{ .key = bytes, .value = self.buffer(index)[0..cache_value_bytes] };
                for (0..keys_total + 1) |_| {
                    const result = try cache.scan(&cursor, entries[0..batch]);
                    for (entries[0..result.count]) |entry| {
                        while (id < last and !self.current.rows[id].present) id += 1;
                        if (id >= last or !cachedKey(id).equals(entry.key[0..entry.key_len])) return error.CacheScanDiffers;
                        if (!std.mem.eql(u8, self.current.rows[id].bytes(), entry.value[0..entry.value_len])) return error.CacheScanDiffers;
                        id += 1;
                    }
                    if (!result.more) break;
                } else return error.ScanDidNotEnd;
                while (id < last and !self.current.rows[id].present) id += 1;
                if (id != last) return error.CacheScanStoppedShort;
            },
            .cache_drain => {
                // With nothing held and nothing dirty, every slot can be had at once: no pin or
                // value byte is lost to a path that forgot to give it back.
                try self.flush();
                var keys: [16]Key = undefined;
                var slices: [16][]const u8 = undefined;
                var leases: [16]C.Lease = undefined;
                const count = @min(cache.capacity, keys.len);
                const first = source.below(cache_keys);
                for (keys[0..count], slices[0..count], 0..) |*key, *slice, at| {
                    key.* = cachedKey(table_keys + (first + at) % cache_keys);
                    slice.* = key.slice();
                }
                cache.acquireMany(slices[0..count], leases[0..count]) catch |err| switch (err) {
                    error.CachePinned => return error.CacheLeaked,
                    else => return err,
                };
                defer for (leases[0..count]) |lease| lease.release();
                for (leases[0..count], 0..) |lease, at| try expectLease(C, lease, self.current.rows[table_keys + (first + at) % cache_keys]);
            },
            .cache_invalidate => {
                const id = table_keys + source.below(cache_keys);
                note.print(" {d}", .{id});
                if (self.changed[id - table_keys]) return .done;
                const key = cachedKey(id);
                cache.invalidate(key.slice());
                // Leases held on it read what it was from now on, whatever a fresh entry becomes.
                for (self.held[0..self.held_count]) |*held| {
                    if (held.id == id and held.snapshot == null) held.snapshot = self.current.rows[id];
                }
            },
            else => unreachable,
        }
        return .done;
    }

    /// Room for a pooled value: dirty victims are written back first. False when every byte is pinned.
    fn reserveValue(self: *Records, comptime C: type, cache: *C, lease: C.Lease, length: usize) !bool {
        _ = self;
        var victims: [8]C.Lease = undefined;
        for (0..cache.entries.len + 1) |_| {
            switch (try cache.reserveValue(lease, length, &victims)) {
                .ready => return true,
                .blocked => return false,
                .writeback => |dirty| try writeBack(C, cache, dirty),
            }
        }
        return error.ReservationDidNotEnd;
    }

    fn writeBack(comptime C: type, cache: *C, dirty: []const C.Lease) !void {
        defer for (dirty) |victim| victim.release();
        var writes: [records.Table.write_batch_size]records.Write = undefined;
        for (dirty, writes[0..dirty.len]) |victim, *write| write.* = .{ .key = victim.key(), .value = victim.read() };
        try cache.writeBack(writes[0..dirty.len]);
        for (dirty) |victim| victim.markWritten();
    }

    /// Reserving without reading: misses are filled by the caller, from the table or anew.
    fn cacheReserve(self: *Records, comptime C: type, cache: *C, source: *model.Source, note: *model.Note) !model.Outcome {
        var keys: [3]Key = undefined;
        var slices: [3][]const u8 = undefined;
        var leases: [3]C.Lease = undefined;
        var victims: [3]C.Lease = undefined;
        var ids: [3]usize = undefined;
        const count = 1 + source.below(@min(keys.len, cache.capacity));
        for (0..count) |index| {
            ids[index] = table_keys + source.below(cache_keys);
            keys[index] = cachedKey(ids[index]);
            slices[index] = keys[index].slice();
        }
        const limit = cache.entries.len - source.below(2);
        note.print(" count={d} limit={d}", .{ count, limit });
        for (0..cache.entries.len + 1) |attempt| {
            if (attempt == cache.entries.len) return error.ReservationDidNotEnd;
            switch (try cache.reserveMany(slices[0..count], leases[0..count], &victims, limit)) {
                .ready => break,
                .blocked => return .exhausted,
                .writeback => |dirty| try writeBack(C, cache, dirty),
            }
        }
        defer for (leases[0..count]) |lease| lease.release();
        for (ids[0..count], leases[0..count], 0..) |id, lease, index| {
            const entry = &cache.entries[lease.index];
            if (entry.loaded or entry.filling) continue;
            var fill = lease.reserve();
            if (C == Pooled) {
                var held: [8]C.Lease = undefined;
                const prepared = for (0..cache.entries.len + 1) |_| {
                    switch (try fill.prepare(cache_value_bytes, &held)) {
                        .ready => break true,
                        .blocked => break false,
                        .writeback => |dirty| try writeBack(C, cache, dirty),
                    }
                } else return error.ReservationDidNotEnd;
                if (!prepared) {
                    // Nothing was read: the slot is given up, and the key is read again when asked.
                    fill.cancel();
                    for (leases[0..count]) |other| if (cache.entries[other.index].occupied and !cache.entries[other.index].loaded and !cache.entries[other.index].filling) cache.invalidate(other.key());
                    return .exhausted;
                }
            }
            if (source.chance(50)) {
                // Read from the table, as the chunk store loads a section.
                const length = try self.table.get(keys[index].slice(), fill.bytes);
                fill.load(length);
                note.print(" {d} loaded", .{id});
            } else {
                var row = drawRow(source, &cache_lengths);
                row.present = true;
                @memcpy(fill.bytes[0..row.length], row.bytes());
                fill.publish(row.length);
                self.current.rows[id] = row;
                self.changed[id - table_keys] = true;
                note.print(" {d} published {d}/{d}", .{ id, row.fill, row.length });
            }
        }
        for (ids[0..count], leases[0..count]) |id, lease| try expectLease(C, lease, self.current.rows[id]);
        return .done;
    }

    fn expectLease(comptime C: type, lease: C.Lease, row: Row) !void {
        const value = lease.read();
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
                error.IoFailure, error.FailedTransaction, error.NoSpace, error.CachePinned => break,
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
        switch (self.cache) {
            inline else => |*cache| for (self.held[0..self.held_count]) |held| {
                try expectLease(@TypeOf(cache.*), .{ .cache = cache, .index = held.index, .generation = held.generation }, held.snapshot orelse self.current.rows[held.id]);
            },
        }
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

/// The fuzz target's body: fuzzer bytes drive the same model.
pub fn fuzz(environment: model.Environment, bytes: []const u8) !void {
    var state: Records = undefined;
    try model.fuzz(state.driven(), environment, bytes);
}

test "a scan whose operations run out while it retries a batch too small still ends" {
    // A fuzzer's input that ran out in the middle of a scan of one key a batch: every byte drawn
    // after it is zero, so every batch was drawn too small for a long value.
    const hex =
        "3f6e90736ddff77ba343b9c090f06c840d59e6a43de26b2bc3446872b7af9b9cb32627ad7d2cf8ae8837fb2e9d205e2115adf64ba1ec2a770f95256f8d65b8ec" ++
        "a1cd2557779818e2b668ce6e5167f11fdd271469c91907ae416e598eb0e48d46e7b062cdfb103983390f77075e64655630880c40f27ff53a7509f5352a0b9a99" ++
        "12e2980d25338cb6e82ecba085ff5b2c36629e93dd965069499a835df212af34ab3db1840e583978cace407d6441ec06c2eb870890e31410c2807e33790bbc25" ++
        "b48fa11682737febabba03a4764342bd94bc152f1f7bd57fe56fe5f63189a418870a7a8e09a2fd70483691cbe58eb3970fc4eb3554bd877c042e761a34c75348" ++
        "1dc52d034a0e335135aaefc5c71cc4a5af6f7386ae9d127ccb8b9086eb0e95767928af3d055f880f588042aa8f2e7950a1471285ba78e76a4842dce5e1fc0393" ++
        "a267c87954a2f4d7bd102c101cbcc950814ca75a0f4fbb4725b3fd411cc02ffebc3f24b6916c396edbfe0f99a593012c22903a19f5d82363ce1f1d8f93c20f26" ++
        "ab293823063c6b42870d3a944902be3ca83bb8e727f4c981b5c893aee2df513ef9abd23b31b1262584d5987c23412064555d7dd4ae8f1dc4acbb7004effd14da" ++
        "2d7ec214f4166e26330e1e05205bc501e72bb59d4a7d0f3608f3d5b09ba62dc4ce41e7292a67767e36f27206c6a394213077501bf186b58e91b3c1aab87bab7a";
    var bytes: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, hex);
    const seed = std.hash.Wyhash.hash(0, &bytes);
    const faults = model.faultsOf(seed, bytes.len + 1);
    var deterministic: storage.system.DeterministicIo = try .init(std.testing.allocator, .{ .seed = seed, .faults = faults });
    defer deterministic.deinit();
    try fuzz(.{ .io = deterministic.io(), .disk = deterministic.disk, .faults = faults, .path = "records/world" }, &bytes);
}

test "a lease held on a key invalidated keeps what it read while a fresh entry of the key is edited" {
    // CI run 51378182928: key 1020 held, invalidated, then edited through a fresh entry, which the
    // held lease, a snapshot since the invalidation, does not see.
    const hex =
        "66ff3c8ce49b04a3c69d085eb561b9e9e38d5742b49bd787620514f8c458dec6125e5aa3b66fa884a1cd7a987f3a0929bd0fafb94615c7ef74db5213d6c14b0f" ++
        "bebd4e20bb9e51d9794b7bfbae7de78a9f23fd075e5afff65d1e8ff38e874eb423a2bd07918846f0c25e55fd449606e64c49bc104dee5b5318389010c377bc43" ++
        "9f515743be2da4797a6928fb7e1cdce8d82e506878e48b53743ead17adc5f7df9e4c318de0f44167845ac482dcd885c4c5fb49b4efb48d37efd7ad37db2c6f25" ++
        "c77f267585fadf95c098d95569d7004051d79a66b3beff0f9ad8da6093066cbefa28463e0cf02eb0d4789845c8ebbcbca4e3285fb75513eb2c3f628fab5fffba" ++
        "c63f352a2b3ab6ef90999ef413b4733902eff7227012780a979c2526b6d7873bcb2b0a2c9963fa7093b36e496fd0fbef48d17f9a880b555c16c4d9b50b90f87f" ++
        "49cc8f8ca29effbe58e25775187c9e1b14dcc98f8ba96db1ff284ff53066edd4bea34eeb83f00acb58d067e22363a48a0d36cca53db92e1174cdcd9306aef388" ++
        "7d1d92bc4175fd894b3990fd6cf1d80fe4d6bcf09ee91fd6a0376968e67973ec42c42181f546995ad528a637d5ef4168213f7b6fc5b64675df7c51c10fda9cc5" ++
        "c2df5d7c0775e615642f2f480b29c2e5b1501e6a7166ff3c8ce49b04a3c69d085eb561b9e9e38d5742b49bd78762051421322603bfd1e35cdf8040b371e53608";
    var bytes: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, hex);
    const seed = std.hash.Wyhash.hash(0, &bytes);
    const faults = model.faultsOf(seed, bytes.len + 1);
    var deterministic: storage.system.DeterministicIo = try .init(std.testing.allocator, .{ .seed = seed, .faults = faults });
    defer deterministic.deinit();
    try fuzz(.{ .io = deterministic.io(), .disk = deterministic.disk, .faults = faults, .path = "records/world" }, &bytes);
}
