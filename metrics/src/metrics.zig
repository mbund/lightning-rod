const std = @import("std");
const builtin = @import("builtin");
const system = @import("system");
const assert = std.debug.assert;

pub const Exporter = @import("exporter.zig").Exporter;
pub const Unit = enum { count, bytes, nanoseconds };
pub const Kind = enum { counter, gauge, timer };
pub const Clock = enum { wall, thread_cpu };
pub const bucket_max = 16;
pub const duration_buckets = &[_]u64{ 1_000, 5_000, 10_000, 50_000, 100_000, 500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000, 20_000_000, 50_000_000, 100_000_000, 500_000_000, 1_000_000_000 };

const Definition = struct {
    namespace: []const u8 = "",
    name: []const u8,
    description: []const u8,
    unit: Unit = .count,
    clock: Clock = .wall,
    buckets: []const u64 = &.{},
};

const ValueDefinition = struct {
    namespace: []const u8 = "",
    name: []const u8,
    description: []const u8,
    unit: Unit = .count,
};

pub const Snapshot = struct {
    name: []const u8,
    description: []const u8,
    kind: Kind,
    unit: Unit,
    clock: Clock,
    count: u64 = 0,
    value: u64 = 0,
    total: u64 = 0,
    maximum: u64 = 0,
    recorded_ns: i96 = 0,
    sequence: u64 = 0,
    bounds: [bucket_max]u64 = @splat(0),
    // Disjoint buckets include their upper bound. The final bucket contains overflow.
    buckets: [bucket_max + 1]u64 = @splat(0),
    bounds_count: u8 = 0,
};

pub const Sample = struct {
    name: []const u8,
    clock: Clock,
    sequence: u64,
    recorded_ns: i96,
    value: u64,
};

/// One producer and one consumer. Overflow invalidates the captured stream.
pub const Stream = struct {
    samples: []Sample,
    head: std.atomic.Value(u64) = .init(0),
    tail: std.atomic.Value(u64) = .init(0),
    overflow: std.atomic.Value(bool) = .init(false),
    freeze: std.atomic.Value(bool) = .init(false),
    sealed: std.atomic.Value(bool) = .init(false),
    ready: std.Io.Event = .unset,
    notify_after: usize = 1,
    producing: std.atomic.Value(bool) = .init(false),

    fn push(self: *Stream, io: std.Io, sample: Sample) void {
        assert(!self.producing.swap(true, .acquire));
        defer self.producing.store(false, .release);
        if (self.sealed.load(.monotonic)) return;
        const tail = self.tail.load(.monotonic);
        if (tail - self.head.load(.acquire) == self.samples.len) {
            self.overflow.store(true, .release);
            return;
        }
        self.samples[tail % self.samples.len] = sample;
        self.tail.store(tail + 1, .release);
        // Include the observation already in flight when a cutoff is requested.
        if (self.freeze.load(.acquire)) self.sealed.store(true, .release);
        if (self.sealed.load(.acquire) or tail + 1 - self.head.load(.acquire) >= self.notify_after) self.ready.set(io);
    }

    pub fn next(self: *Stream) ?Sample {
        const head = self.head.load(.monotonic);
        if (head == self.tail.load(.acquire)) return null;
        const sample = self.samples[head % self.samples.len];
        self.head.store(head + 1, .release);
        return sample;
    }
};

const Record = struct {
    count: std.atomic.Value(u64) = .init(0),
    value: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),
    maximum: std.atomic.Value(u64) = .init(0),
    recorded_ns: std.atomic.Value(i64) = .init(0),
    sequence: std.atomic.Value(u64) = .init(0),
    buckets: [bucket_max + 1]std.atomic.Value(u64) = @splat(.init(0)),

    definition: struct {
        name: []const u8,
        description: []const u8,
        kind: Kind,
        unit: Unit,
        clock: Clock,
        bounds: [bucket_max]u64 = @splat(0),
        bounds_count: u8,
    },
    scalar: std.atomic.Value(u64) = .init(0),
    stream: ?*Stream = null,
    name: [128]u8,
    description: [256]u8,
    pub fn read(self: *Record) Snapshot {
        var snapshot: Snapshot = .{
            .name = self.definition.name,
            .description = self.definition.description,
            .kind = self.definition.kind,
            .unit = self.definition.unit,
            .clock = self.definition.clock,
            .bounds = self.definition.bounds,
            .bounds_count = self.definition.bounds_count,
        };
        if (self.definition.kind == .counter or self.definition.kind == .gauge) {
            snapshot.value = self.scalar.load(.acquire);
            return snapshot;
        }
        // Observations may advance during collection. Quiescent snapshots are exact.
        snapshot.count = self.count.load(.monotonic);
        snapshot.value = self.value.load(.monotonic);
        snapshot.total = self.total.load(.monotonic);
        snapshot.maximum = self.maximum.load(.monotonic);
        snapshot.recorded_ns = self.recorded_ns.load(.monotonic);
        snapshot.sequence = self.sequence.load(.monotonic);
        for (&snapshot.buckets, &self.buckets) |*destination, *source| destination.* = source.load(.monotonic);
        return snapshot;
    }
};

/// Definitions and subscriptions are frozen before workers start.
/// Keep this address stable after creating timer handles.
pub const Registry = struct {
    pub const Configuration = struct { capacity: usize = 256, enabled: bool = true, detailed_timers: bool = false, parent: ?*Registry = null };
    pub const Error = error{ OutOfMemory, Capacity, ConflictingDefinition, InvalidDefinition, InvalidParent, Sealed };
    const records_per_block = @max(1, (std.heap.page_size_min - @sizeOf(usize)) / @sizeOf(Record));
    const Block = struct { next: ?*Block, records: [records_per_block]Record = undefined };

    allocator: std.mem.Allocator,
    io: std.Io,
    records: []*Record,
    blocks: ?*Block = null,
    count: usize = 0,
    enabled: bool = true,
    detailed_timers: bool = false,
    sealed: bool = false,
    sequence: std.atomic.Value(u64) = .init(0),
    parent: ?*Registry = null,
    attached: bool = false,
    children_mutex: std.Io.Mutex = .init,
    first_child: ?*Registry = null,
    next_child: ?*Registry = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Configuration) Error!Registry {
        return .{ .allocator = allocator, .io = io, .records = try allocator.alloc(*Record, if (config.enabled) config.capacity else 0), .enabled = config.enabled, .detailed_timers = config.detailed_timers or (if (config.parent) |parent| parent.detailed_timers else false), .parent = config.parent };
    }

    pub fn deinit(self: *Registry) void {
        assert(self.first_child == null);
        if (self.attached) {
            const parent = self.parent.?;
            parent.children_mutex.lockUncancelable(parent.io);
            defer parent.children_mutex.unlock(parent.io);
            var entry = &parent.first_child;
            while (entry.* != self) entry = &entry.*.?.next_child;
            entry.* = self.next_child;
        }
        var current = self.blocks;
        while (current) |block| {
            current = block.next;
            self.allocator.destroy(block);
        }
        self.allocator.free(self.records);
        self.* = undefined;
    }

    pub fn attach(self: *Registry, parent: *Registry) Error!void {
        if (self.parent != null) return error.InvalidParent;
        var ancestor: ?*Registry = parent;
        while (ancestor) |value| : (ancestor = value.parent) {
            if (value == self) return error.InvalidParent;
        }
        self.parent = parent;
        self.link();
    }

    fn link(self: *Registry) void {
        if (self.attached) return;
        const parent = self.parent orelse return;
        parent.children_mutex.lockUncancelable(parent.io);
        defer parent.children_mutex.unlock(parent.io);
        self.next_child = parent.first_child;
        parent.first_child = self;
        self.attached = true;
    }

    pub fn root(self: *Registry) *Registry {
        var current = self;
        while (current.parent) |parent| current = parent;
        return current;
    }

    pub fn snapshotTree(self: *Registry, destination: []Snapshot) error{SnapshotCapacity}![]Snapshot {
        self.children_mutex.lockUncancelable(self.io);
        defer self.children_mutex.unlock(self.io);
        if (destination.len < self.count) return error.SnapshotCapacity;
        _ = self.snapshot(destination);
        var count = self.count;
        var child = self.first_child;
        while (child) |registry| : (child = registry.next_child) {
            count += (try registry.snapshotTree(destination[count..])).len;
        }
        return destination[0..count];
    }

    pub fn counter(self: *Registry, definition: Counter.Definition) Error!Counter {
        return .{ .record = try self.register(.counter, .{
            .namespace = definition.namespace,
            .name = definition.name,
            .description = definition.description,
            .unit = definition.unit,
        }) };
    }

    pub fn gauge(self: *Registry, definition: Gauge.Definition) Error!Gauge {
        return .{ .record = try self.register(.gauge, .{
            .namespace = definition.namespace,
            .name = definition.name,
            .description = definition.description,
            .unit = definition.unit,
        }) };
    }

    pub fn timer(self: *Registry, definition: Timer.Definition) Error!Timer {
        if (self.sealed) return error.Sealed;
        if (definition.detailed and !self.detailed_timers) return .{};
        return .{ .registry = self, .record = try self.register(.timer, .{
            .namespace = definition.namespace,
            .name = definition.name,
            .description = definition.description,
            .unit = .nanoseconds,
            .clock = definition.clock,
            .buckets = definition.buckets,
        }) };
    }

    pub fn seal(self: *Registry) void {
        self.sealed = true;
    }

    pub fn memoryBytes(self: *const Registry) usize {
        const blocks = std.math.divCeil(usize, self.count, records_per_block) catch unreachable;
        return self.records.len * @sizeOf(*Record) + blocks * @sizeOf(Block);
    }

    pub fn at(self: *const Registry, index: usize) Snapshot {
        assert(index < self.count);
        return self.records[index].read();
    }

    pub fn find(self: *const Registry, name: []const u8) ?Snapshot {
        for (self.records[0..self.count]) |record| {
            if (std.mem.eql(u8, record.definition.name, name)) return record.read();
        }
        return null;
    }

    /// Names and descriptions borrow this registry and must outlive snapshot consumers.
    pub fn snapshot(self: *const Registry, destination: []Snapshot) []Snapshot {
        assert(destination.len >= self.count);
        for (self.records[0..self.count], destination[0..self.count]) |record, *output| output.* = record.read();
        return destination[0..self.count];
    }

    /// Change subscriptions only while the producer is quiescent.
    pub fn subscribe(self: *Registry, name: []const u8, stream: *Stream) !void {
        for (self.records[0..self.count]) |record| {
            if (!std.mem.eql(u8, record.definition.name, name)) continue;
            if (record.definition.kind != .timer or record.stream != null) return error.InvalidSubscription;
            record.stream = stream;
            return;
        }
        return error.MetricNotFound;
    }

    fn register(self: *Registry, kind: Kind, definition: Definition) Error!?*Record {
        if (self.sealed) return error.Sealed;
        // The returned registry must reach its stable address before linking.
        self.link();
        if (definition.name.len == 0 or definition.name.len > 127 or definition.namespace.len > 127 or definition.namespace.len + definition.name.len > 127 or definition.description.len == 0 or definition.description.len > 256 or definition.buckets.len > bucket_max) return error.InvalidDefinition;
        for (definition.buckets, 0..) |bound, i| {
            if (i != 0 and bound <= definition.buckets[i - 1]) return error.InvalidDefinition;
        }
        if (kind != .timer and definition.buckets.len != 0) return error.InvalidDefinition;
        if (!self.enabled) return null;
        var name_buffer: [128]u8 = undefined;
        const prefix = definition.namespace.len + @intFromBool(definition.namespace.len != 0);
        const name = name_buffer[0 .. prefix + definition.name.len];
        if (definition.namespace.len != 0) {
            @memcpy(name[0..definition.namespace.len], definition.namespace);
            name[definition.namespace.len] = '.';
        }
        @memcpy(name[prefix..], definition.name);
        for (self.records[0..self.count]) |record| {
            const existing = &record.definition;
            if (!std.mem.eql(u8, existing.name, name)) continue;
            if (existing.kind != kind or existing.unit != definition.unit or existing.clock != definition.clock or !std.mem.eql(u8, existing.description, definition.description) or !std.mem.eql(u64, existing.bounds[0..existing.bounds_count], definition.buckets)) return error.ConflictingDefinition;
            return record;
        }
        if (self.count == self.records.len) return error.Capacity;
        if (self.count % records_per_block == 0) {
            const block = try self.allocator.create(Block);
            block.next = self.blocks;
            self.blocks = block;
            const count = @min(block.records.len, self.records.len - self.count);
            for (self.records[self.count..][0..count], block.records[0..count]) |*entry, *record| entry.* = record;
        }
        const record = self.records[self.count];
        @memcpy(record.name[0..name.len], name);
        @memcpy(record.description[0..definition.description.len], definition.description);
        record.definition = .{ .name = record.name[0..name.len], .description = record.description[0..definition.description.len], .kind = kind, .unit = definition.unit, .clock = definition.clock, .bounds_count = @intCast(definition.buckets.len) };
        record.scalar = .init(0);
        record.stream = null;
        record.count = .init(0);
        record.value = .init(0);
        record.total = .init(0);
        record.maximum = .init(0);
        record.recorded_ns = .init(0);
        record.sequence = .init(0);
        record.buckets = @splat(.init(0));
        @memcpy(record.definition.bounds[0..definition.buckets.len], definition.buckets);
        self.count += 1;
        return record;
    }
};

pub const Counter = struct {
    pub const Definition = ValueDefinition;

    record: ?*Record = null,

    pub fn add(self: Counter, amount: u64) void {
        const record = self.record orelse return;
        addSaturating(&record.scalar, amount);
    }

    pub fn value(self: Counter) u64 {
        return if (self.record) |record| record.scalar.load(.acquire) else 0;
    }
};

pub const Gauge = struct {
    pub const Definition = ValueDefinition;

    record: ?*Record = null,

    pub fn set(self: Gauge, value: u64) void {
        const record = self.record orelse return;
        record.scalar.store(value, .release);
    }
};

fn addSaturating(target: *std.atomic.Value(u64), amount: u64) void {
    if (amount == 0) return;
    var current = target.load(.monotonic);
    while (current != std.math.maxInt(u64)) current = target.cmpxchgWeak(current, current +| amount, .monotonic, .monotonic) orelse return;
}

fn recordObservation(record: *Record, value: u64) void {
    addSaturating(&record.count, 1);
    record.value.store(value, .monotonic);
    addSaturating(&record.total, value);
    _ = record.maximum.fetchMax(value, .monotonic);
    var bucket: usize = 0;
    while (bucket < record.definition.bounds_count and value > record.definition.bounds[bucket]) : (bucket += 1) {}
    addSaturating(&record.buckets[bucket], 1);
}

pub const Timer = struct {
    pub const Definition = struct {
        namespace: []const u8 = "",
        name: []const u8,
        description: []const u8,
        clock: Clock = .wall,
        detailed: bool = false,
        buckets: []const u64 = duration_buckets,
    };

    registry: ?*Registry = null,
    record: ?*Record = null,

    pub fn start(self: Timer) Span {
        const record = self.record orelse return .{};
        return .{ .timer = self, .started = std.Io.Clock.now(if (record.definition.clock == .wall) .awake else .cpu_thread, self.registry.?.io).nanoseconds };
    }

    pub fn observe(self: Timer, nanoseconds: u64) void {
        if (self.record == null) return;
        self.recordAt(nanoseconds, std.Io.Clock.now(.awake, self.registry.?.io).nanoseconds);
    }

    fn recordAt(self: Timer, nanoseconds: u64, recorded_ns: i96) void {
        const target = self.record orelse return;
        const registry = self.registry.?;
        recordObservation(target, nanoseconds);
        target.recorded_ns.store(@intCast(recorded_ns), .monotonic);
        target.sequence.store(registry.sequence.load(.acquire), .monotonic);
        if (target.stream) |stream| stream.push(registry.io, .{
            .name = target.definition.name,
            .clock = target.definition.clock,
            .sequence = registry.sequence.load(.acquire),
            .recorded_ns = recorded_ns,
            .value = nanoseconds,
        });
    }

    pub fn read(self: Timer) ?Snapshot {
        return if (self.record) |record| record.read() else null;
    }
};

/// A thread CPU span must start and end on the same operating system thread.
pub const Span = struct {
    timer: Timer = .{},
    started: i96 = 0,

    pub fn elapsed(self: Span) u64 {
        const record = self.timer.record orelse return 0;
        const now = std.Io.Clock.now(if (record.definition.clock == .wall) .awake else .cpu_thread, self.timer.registry.?.io).nanoseconds;
        assert(now >= self.started);
        return @intCast(now - self.started);
    }
    pub fn end(self: Span) void {
        const record = self.timer.record orelse return;
        const registry = self.timer.registry.?;
        const ended = std.Io.Clock.now(if (record.definition.clock == .wall) .awake else .cpu_thread, registry.io).nanoseconds;
        assert(ended >= self.started);
        self.timer.recordAt(@intCast(ended - self.started), if (record.definition.clock == .wall) ended else std.Io.Clock.now(.awake, registry.io).nanoseconds);
    }
};

test {
    std.testing.refAllDecls(@This());
}
