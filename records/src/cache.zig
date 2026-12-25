const value = @import("value.zig");
pub const Value = value.Value;
const table = @import("table.zig");
pub const Table = table.Table;
pub const Resources = table.Resources;
pub const Workspaces = table.Workspaces;
pub const Keeper = @import("keeper.zig").Keeper;
pub const Disk = @import("disk.zig").Disk;
pub const Arrivals = @import("arrivals.zig").Arrivals;
pub const Arriving = @import("arrivals.zig").Arriving;
pub const Runs = @import("runs.zig").Runs;
pub const log = @import("log.zig");
pub const Get = table.Get;
pub const PackedRead = table.PackedRead;
pub const Write = table.Write;
pub const ScanEntry = table.ScanEntry;
pub const ScanKey = table.ScanKey;
pub const ScanCursor = table.ScanCursor;
pub const ScanResult = table.ScanResult;
pub const PooledValues = @import("value_pool.zig").Pool;
const std = @import("std");
const metrics = @import("metrics");
const storage = @import("storage");
const Reserved = storage.system.Reserved;
/// Values a cache line apart, as entries are.
const Lines = storage.system.ReservedAligned(u8, .@"64");

const assert = std.debug.assert;
const IndexSet = storage.system.IndexSet;

const Instrumentation = struct {
    acquisition: metrics.Timer = .{},
    lookup: metrics.Timer = .{},
    eviction: metrics.Timer = .{},
    storage: metrics.Timer = .{},
    hits: metrics.Counter = .{},
    misses: metrics.Counter = .{},
    reads: metrics.Counter = .{},
    writes: metrics.Counter = .{},
    evictions: metrics.Counter = .{},
    acquired: metrics.Counter = .{},
    batches: metrics.Counter = .{},

    fn init(registry: ?*metrics.Registry, namespace: []const u8) !Instrumentation {
        const owner = registry orelse return .{};
        return .{
            .acquisition = try owner.timer(.{ .namespace = namespace, .name = "acquisition", .description = "Acquire a working set some of which was not cached" }),
            .lookup = try owner.timer(.{ .namespace = namespace, .name = "lookup", .description = "Locate cached records for a working set some of which was not cached" }),
            .eviction = try owner.timer(.{ .namespace = namespace, .name = "eviction", .description = "Select and reclaim cache slots" }),
            .storage = try owner.timer(.{ .namespace = namespace, .name = "storage", .description = "Read missing records" }),
            .hits = try owner.counter(.{ .namespace = namespace, .name = "hits", .description = "Cached records found" }),
            .misses = try owner.counter(.{ .namespace = namespace, .name = "misses", .description = "Records missing from cache" }),
            .reads = try owner.counter(.{ .namespace = namespace, .name = "reads", .description = "Records read from storage" }),
            .writes = try owner.counter(.{ .namespace = namespace, .name = "writes", .description = "Records written to storage" }),
            .evictions = try owner.counter(.{ .namespace = namespace, .name = "evictions", .description = "Occupied cache slots reclaimed" }),
            .acquired = try owner.counter(.{ .namespace = namespace, .name = "acquired", .description = "Records requested" }),
            .batches = try owner.counter(.{ .namespace = namespace, .name = "batches", .description = "Working sets requested" }),
        };
    }
};

/// Keys of one length and values up to a bound, in memory in front of a backend. The caller reads
/// and writes the backend: a missing record is reserved here and filled by whoever read it.
pub fn CacheFor(comptime Backend: type) type {
    return struct {
        const Self = @This();
        /// Records one reservation asks for at most.
        pub const batch_max = 192;

        pub const Configuration = struct {
            slots: usize,
            key_bytes: usize,
            value_bytes: usize,
            metrics: ?*metrics.Registry = null,
            metrics_namespace: []const u8 = "cache",
        };

        backend: Backend,
        failed: bool = false,
        entries: []Entry,
        keys: []u8,
        values: []u8,
        key_bytes: usize,
        value_bytes: usize,
        /// Where the clock looks next for a slot to reclaim.
        replacement: usize = 0,
        pinned_entries: usize = 0,
        /// The slots a reservation chose to reclaim.
        chosen: []usize,
        lookup: std.StringArrayHashMapUnmanaged(usize) = .empty,
        dirty_entries: IndexSet,
        metrics: Instrumentation,

        const Entry = struct {
            generation: u64 = 0,
            revision: u64 = 0,
            value_len: usize = 0,
            pins: usize = 0,
            referenced: bool = false,
            occupied: bool = false,
            present: bool = false,
            dirty: bool = false,
            editing: bool = false,
            filling: bool = false,
            loaded: bool = false,
        };

        pub fn init(allocator: std.mem.Allocator, backend: Backend, configuration: Configuration) !Self {
            const slots = configuration.slots;
            if (slots == 0 or slots > std.math.maxInt(u32) or configuration.key_bytes == 0 or configuration.value_bytes == 0) return error.InvalidArgument;
            const entries = try allocator.alignedAlloc(Entry, .@"64", slots);
            @memset(entries, .{});
            var lookup: std.StringArrayHashMapUnmanaged(usize) = .empty;
            try lookup.ensureTotalCapacity(allocator, slots);
            return .{
                .backend = backend,
                .entries = entries,
                // Written before they are read, so their room is reserved and costs nothing until
                // entries fill it.
                .keys = try Reserved(u8).places(allocator, try std.math.mul(usize, slots, configuration.key_bytes)),
                .values = try Lines.places(allocator, try std.math.mul(usize, slots, configuration.value_bytes)),
                .key_bytes = configuration.key_bytes,
                .value_bytes = configuration.value_bytes,
                .chosen = try allocator.alloc(usize, @min(slots, batch_max)),
                .lookup = lookup,
                .dirty_entries = try IndexSet.init(allocator, slots),
                .metrics = try Instrumentation.init(configuration.metrics, configuration.metrics_namespace),
            };
        }

        fn addPin(self: *Self, index: usize) void {
            const entry = &self.entries[index];
            if (entry.pins == 0) self.pinned_entries += 1;
            entry.pins += 1;
            assert(self.pinned_entries > 0 and self.pinned_entries <= self.entries.len);
        }

        fn removePin(self: *Self, index: usize) void {
            const entry = &self.entries[index];
            assert(entry.pins > 0 and self.pinned_entries > 0);
            entry.pins -= 1;
            if (entry.pins == 0) self.pinned_entries -= 1;
        }

        pub fn pin(self: *Self, index: usize) Lease {
            assert(self.entries[index].occupied);
            self.addPin(index);
            return self.leaseOf(index);
        }

        /// The lease of a pin already taken.
        fn leaseOf(self: *Self, index: usize) Lease {
            return .{ .cache = self, .index = index, .generation = self.entries[index].generation };
        }

        pub const Reservation = union(enum) { ready, writeback: []Lease, blocked };

        /// Ready, the leases are the caller's, those not loaded to be filled. A writeback pins only the
        /// dirty records in the way: write and release them, then ask again. Blocked, too few slots
        /// are unpinned, and nothing is leased. Reads and writes nothing.
        pub fn reserveMany(self: *Self, keys: []const []const u8, leases: []Lease, victims: []Lease) !Reservation {
            assert(keys.len <= batch_max and leases.len == keys.len and victims.len >= keys.len);
            if (self.failed) return error.FailedTransaction;
            if (keys.len > self.entries.len) return error.WorkingSetTooLarge;
            self.metrics.acquired.add(keys.len);
            self.metrics.batches.add(1);
            // A working set found whole is not timed: reading the clock would cost more than
            // finding it.
            if (self.reserveResident(keys, leases)) return .ready;
            const acquisition = self.metrics.acquisition.start();
            defer acquisition.end();
            // Keep miss buffers out of resident lookup frames.
            return @call(.never_inline, Self.reserveMissing, .{ self, keys, leases, victims });
        }

        fn reserveResident(self: *Self, keys: []const []const u8, leases: []Lease) bool {
            for (keys, 0..) |key, at| {
                assert(key.len == self.key_bytes);
                const index = self.lookup.get(key) orelse {
                    for (leases[0..at]) |lease| lease.release();
                    return false;
                };
                leases[at] = self.pin(index);
            }
            for (leases) |lease| self.entries[lease.index].referenced = true;
            self.metrics.hits.add(keys.len);
            return true;
        }

        fn reserveMissing(self: *Self, keys: []const []const u8, leases: []Lease, victims: []Lease) Reservation {
            var found: [batch_max]?usize = undefined;
            var sorted: [batch_max]u16 = undefined;
            var missing: usize = 0;
            {
                const lookup = self.metrics.lookup.start();
                defer lookup.end();
                // Every hit is pinned before any slot is chosen.
                for (keys, found[0..keys.len], 0..) |key, *hit, at| {
                    hit.* = self.lookup.get(key);
                    if (hit.*) |slot| {
                        self.addPin(slot);
                    } else {
                        sorted[missing] = @intCast(at);
                        missing += 1;
                    }
                }
            }
            const eviction = self.metrics.eviction.start();
            defer eviction.end();
            // By key, then by place, so a key asked for twice takes one slot.
            std.sort.pdq(u16, sorted[0..missing], keys, struct {
                fn less(items: []const []const u8, a: u16, b: u16) bool {
                    return switch (std.mem.order(u8, items[a], items[b])) {
                        .lt => true,
                        .gt => false,
                        .eq => a < b,
                    };
                }
            }.less);
            var needed: usize = 0;
            for (0..missing) |at| needed += @intFromBool(!repeats(keys, sorted[0..missing], at));
            if (needed > self.entries.len - self.pinned_entries) {
                for (found[0..keys.len]) |hit| if (hit) |slot| self.removePin(slot);
                return .blocked;
            }

            const chosen = self.chosen[0..needed];
            self.choose(chosen);
            var dirty: usize = 0;
            for (chosen) |slot| if (self.entries[slot].dirty) {
                victims[dirty] = self.leaseOf(slot);
                dirty += 1;
            };
            if (dirty != 0) {
                for (chosen) |slot| if (!self.entries[slot].dirty) self.removePin(slot);
                for (found[0..keys.len]) |hit| if (hit) |slot| self.removePin(slot);
                // Asked again, the clock starts at the first of them. It may come by others it passed
                // before, dirty too, but fewer are dirty each time.
                self.replacement = chosen[0];
                return .{ .writeback = victims[0..dirty] };
            }

            var claimed: usize = 0;
            for (sorted[0..missing], 0..) |request, at| {
                if (repeats(keys, sorted[0..missing], at)) {
                    found[request] = found[sorted[at - 1]];
                    self.addPin(found[request].?);
                    continue;
                }
                self.claim(chosen[claimed], keys[request]);
                found[request] = chosen[claimed];
                claimed += 1;
            }
            assert(claimed == needed);
            self.metrics.misses.add(needed);
            self.metrics.hits.add(keys.len - needed);
            for (found[0..keys.len], leases) |slot, *lease| {
                self.entries[slot.?].referenced = true;
                lease.* = self.leaseOf(slot.?);
            }
            return .ready;
        }

        fn repeats(keys: []const []const u8, sorted: []const u16, at: usize) bool {
            return at != 0 and std.mem.eql(u8, keys[sorted[at - 1]], keys[sorted[at]]);
        }

        /// Pins as many unpinned slots as asked for, which there are. The clock's first revolution
        /// clears references, and the second takes whatever is left.
        fn choose(self: *Self, output: []usize) void {
            var count: usize = 0;
            for (0..self.entries.len * 2) |_| {
                if (count == output.len) return;
                const slot = self.replacement;
                self.replacement = (slot + 1) % self.entries.len;
                const entry = &self.entries[slot];
                if (entry.pins != 0) continue;
                if (entry.occupied and entry.referenced) {
                    entry.referenced = false;
                    continue;
                }
                output[count] = slot;
                count += 1;
                self.addPin(slot);
            }
            assert(count == output.len);
        }

        /// A chosen slot's record goes, and the slot is the key's, its pin kept.
        fn claim(self: *Self, slot: usize, key: []const u8) void {
            const entry = &self.entries[slot];
            assert(entry.pins == 1 and !entry.dirty and !entry.editing and !entry.filling);
            if (entry.occupied) assert(self.lookup.swapRemove(self.keyBytes(slot)));
            self.metrics.evictions.add(@intFromBool(entry.occupied));
            entry.* = .{ .generation = entry.generation + 1, .occupied = true, .pins = 1 };
            @memcpy(self.keyBytes(slot), key);
            self.lookup.putAssumeCapacityNoClobber(self.keyBytes(slot), slot);
        }

        /// Pins protect these payloads. The caller serializes backend access separately.
        pub fn writeBack(self: *Self, writes: []const Write) !void {
            try self.backend.putBatch(writes);
            self.metrics.writes.add(writes.len);
        }

        fn keyBytes(self: *Self, index: usize) []u8 {
            return self.keys[index * self.key_bytes ..][0..self.key_bytes];
        }

        fn value(self: *Self, index: usize) []u8 {
            return self.values[index * self.value_bytes ..][0..self.value_bytes];
        }

        /// Retains a pin. Load, publish or cancel only after the writer has stopped.
        pub const Fill = struct {
            lease: Lease,
            bytes: []u8,

            /// What the backend held: nothing where it held no such record.
            pub fn load(self: Fill, length: ?usize) void {
                assert(length == null or length.? <= self.bytes.len);
                const entry = self.finish();
                entry.loaded = true;
                entry.present = length != null;
                entry.value_len = length orelse 0;
                entry.revision += 1;
                self.lease.release();
            }

            /// A record the backend does not hold yet.
            pub fn publish(self: Fill, length: usize) void {
                self.finish().editing = true;
                self.lease.commit(length);
                self.lease.release();
            }

            pub fn cancel(self: Fill) void {
                _ = self.finish();
                self.lease.release();
            }

            fn finish(self: Fill) *Entry {
                const entry = self.lease.held();
                assert(entry.filling and !entry.editing and !entry.present and !entry.dirty);
                entry.filling = false;
                return entry;
            }
        };

        pub const Lease = struct {
            cache: *Self,
            index: usize,
            generation: u64,

            fn held(self: Lease) *Entry {
                const entry = &self.cache.entries[self.index];
                assert(entry.generation == self.generation and entry.pins > 0);
                return entry;
            }

            pub fn key(self: Lease) []const u8 {
                _ = self.held();
                return self.cache.keyBytes(self.index);
            }

            pub fn retain(self: Lease) Lease {
                _ = self.held();
                self.cache.addPin(self.index);
                return self;
            }

            pub fn reserve(self: Lease) Fill {
                const entry = self.held();
                assert(!entry.editing and !entry.filling and !entry.present and !entry.dirty);
                entry.filling = true;
                return .{ .lease = self.retain(), .bytes = self.cache.value(self.index) };
            }

            pub fn revision(self: Lease) u64 {
                const entry = self.held();
                assert(!entry.editing);
                return entry.revision;
            }

            pub fn read(self: Lease) ?[]const u8 {
                const entry = self.held();
                assert(!entry.editing and entry.loaded);
                return if (entry.present) self.cache.value(self.index)[0..entry.value_len] else null;
            }

            /// Release without commit poisons the cache: a partial edit cannot be checkpointed.
            pub fn edit(self: Lease) []u8 {
                const entry = self.held();
                assert(!entry.editing and !entry.filling and !self.cache.failed);
                entry.editing = true;
                return self.cache.value(self.index);
            }

            pub fn commit(self: Lease, length: usize) void {
                const entry = self.held();
                assert(entry.editing and length <= self.cache.value_bytes);
                entry.revision += 1;
                entry.value_len = length;
                entry.present = true;
                entry.loaded = true;
                entry.dirty = true;
                entry.editing = false;
                self.cache.dirty_entries.insert(self.index);
            }

            pub fn markWritten(self: Lease) void {
                const entry = self.held();
                assert(entry.dirty and !entry.editing);
                assert(self.cache.dirty_entries.contains(self.index));
                entry.dirty = false;
                self.cache.dirty_entries.remove(self.index);
            }

            pub fn release(self: Lease) void {
                const entry = self.held();
                if (entry.editing) {
                    self.cache.failed = true;
                    self.cache.backend.fail();
                    entry.editing = false;
                }
                assert(!entry.filling or entry.pins > 1);
                self.cache.removePin(self.index);
            }
        };
    };
}
