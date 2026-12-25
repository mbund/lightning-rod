//! What reaches the simulation from outside it, one record a tick: the session events admitted as
//! the tick began, the columns, light and topology answers the terrain thread brought, the players
//! whose terrain was ready for them to be placed, the entity slots every client was told are gone,
//! the wall time. A tick reads nothing else it did
//! not compute.
//!
//! A tick run live records what arrived. A tick replayed takes exactly what its record names, in
//! the order named, waiting for what has not arrived yet and never taking more: the same state and
//! the same records make the same states. A record names what arrived and, where it is checked,
//! a digest of it, never its bytes, which follow from the store and the simulation's own edits.

const std = @import("std");
const system = @import("storage").system;
const Arrivals = @import("records").Arrivals;

const assert = std.debug.assert;

pub const Inputs = struct {
    pub const Kind = enum(u8) {
        /// A column's blocks taken: its column and their digest.
        blocks,
        /// A column's light taken, with its blocks or after: its column and the light's digest.
        light,
        /// A random tick topology answer taken: its column, 1 for one that was unavailable, and the
        /// answer's digest.
        topology,
        /// A player whose terrain was ready to place it: its slot.
        teleport,
        /// Rows read for players and for columns: how many asks were answered in all.
        player_rows,
        column_rows,
    };
    const kinds = @typeInfo(Kind).@"enum".field_names.len;

    pub const Arrival = struct {
        kind: Kind,
        world: u32 = 0,
        x: i32 = 0,
        z: i32 = 0,
        sequence: u64 = 0,
        /// What arrived hashed, zero where it is not checked.
        version: u64 = 0,
    };

    /// Idle outside a simulation, where nothing is recorded and a release frees at once.
    pub const Mode = enum { idle, record, replay };

    /// What frees a released slot.
    pub const Release = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque, u32) void,

        pub fn init(comptime Context: type, context: *Context, comptime run: fn (*Context, u32) void) Release {
            const Adapter = struct {
                fn call(raw: *anyopaque, slot: u32) void {
                    run(@ptrCast(@alignCast(raw)), slot);
                }
            };
            return .{ .context = context, .run = Adapter.call };
        }
    };

    /// The turns of the threads beside the tick where they run only when stepped, as the fuzzer
    /// runs a server: a wait takes a round of them in place of sleeping, as their threads would
    /// work meanwhile. Answers whether any made progress.
    pub const Stepper = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque) anyerror!bool,

        pub fn init(comptime Context: type, context: *Context, comptime run: fn (*Context) anyerror!bool) Stepper {
            const Adapter = struct {
                fn call(raw: *anyopaque) anyerror!bool {
                    return run(@ptrCast(@alignCast(raw)));
                }
            };
            return .{ .context = context, .run = Adapter.call };
        }
    };

    const header_bytes = 8 + 8 + 4 + 4 + 4;
    const arrival_bytes = 1 + 4 + 4 + 4 + 8 + 8;
    /// How long a replayed tick waits for what its record names before it gives up: far longer than
    /// any column, light or answer takes, so only a replay that can never get it stops.
    const stall_ns = 60 * std.time.ns_per_s;

    mode: Mode = .idle,
    /// Whether a tick run live keeps its record, as the fuzzer asks to replay it. A server never
    /// reads one, so its ticks note, copy and encode nothing for it.
    keep: bool = false,
    /// Whether what arrives is hashed, for a replay to check it took the same.
    verify: bool = false,
    io: std.Io = undefined,
    /// The tick under way, the last one done between ticks, and its wall time.
    tick: u64 = 0,
    wall: i64 = 0,
    arrivals: []Arrival = &.{},
    arrival_count: usize = 0,
    /// Where a replay has taken each kind to.
    cursors: [kinds]usize = @splat(0),
    /// Entity slots every client was told are gone by the tick before, free from this tick on.
    freeing: []u32 = &.{},
    freeing_count: usize = 0,
    /// Slots released this tick, which the next one frees.
    next: []u32 = &.{},
    next_count: usize = 0,
    /// The session events, as the boundary writes and reads them.
    session: []u8 = &.{},
    session_len: usize = 0,
    /// The last record, encoded, only where records are kept.
    bytes: []u8 = &.{},
    bytes_len: usize = 0,
    release: ?Release = null,
    /// A stepped server's: what its waits take.
    stepper: ?Stepper = null,
    /// What a tick may hold at most, as plugins declare it while the server starts.
    arrivals_max: usize = 0,
    releases_max: usize = 0,
    session_max: usize = 0,

    /// Startup only: room for as many arrivals a tick.
    pub fn reserve(self: *Inputs, count: usize) void {
        assert(self.arrivals.len == 0);
        self.arrivals_max += count;
    }

    /// Startup only: what frees released slots, and as many as may be released a tick.
    pub fn reserveReleases(self: *Inputs, count: usize, release: Release) void {
        assert(self.arrivals.len == 0 and self.release == null);
        self.release = release;
        self.releases_max = count;
    }

    /// Startup only: room for the session events of a tick.
    pub fn reserveSession(self: *Inputs, bytes: usize) void {
        assert(self.arrivals.len == 0);
        self.session_max += bytes;
    }

    /// Startup only, once every plugin reserved what it records. Arrivals and session events have
    /// room whether kept or not, since a replay loads them from a record made elsewhere.
    pub fn allocate(self: *Inputs, allocator: std.mem.Allocator, io: std.Io) !void {
        self.io = io;
        // Each is valid below its count, so its room is reserved and never written whole.
        self.arrivals = try system.Reserved(Arrival).places(allocator, self.arrivals_max);
        self.freeing = try system.Reserved(u32).places(allocator, self.releases_max);
        self.next = try system.Reserved(u32).places(allocator, self.releases_max);
        self.session = try system.Reserved(u8).places(allocator, self.session_max);
        if (self.keep) self.bytes = try system.Reserved(u8).places(allocator, header_bytes + self.arrivals_max * arrival_bytes + self.releases_max * 4 + self.session_max);
    }

    /// A tick run live begins: what was released last tick is free from now on.
    pub fn begin(self: *Inputs, tick: u64, wall: i64) void {
        self.mode = .record;
        self.tick = tick;
        self.wall = wall;
        self.session_len = 0;
        self.arrival_count = 0;
        @memcpy(self.freeing[0..self.next_count], self.next[0..self.next_count]);
        self.freeing_count = self.next_count;
        self.next_count = 0;
        self.freeReleased();
    }

    /// A tick replayed begins from its record.
    pub fn load(self: *Inputs, bytes: []const u8) !void {
        self.mode = .replay;
        self.next_count = 0;
        self.cursors = @splat(0);
        if (bytes.len < header_bytes) return error.CorruptInputs;
        self.tick = std.mem.readInt(u64, bytes[0..8], .little);
        self.wall = std.mem.readInt(i64, bytes[8..16], .little);
        const count = std.mem.readInt(u32, bytes[16..20], .little);
        const releases = std.mem.readInt(u32, bytes[20..24], .little);
        const session = std.mem.readInt(u32, bytes[24..28], .little);
        if (count > self.arrivals.len or releases > self.freeing.len or session > self.session.len or bytes.len != header_bytes + count * arrival_bytes + releases * 4 + session) return error.CorruptInputs;
        var at: usize = header_bytes;
        for (self.arrivals[0..count]) |*arrival| {
            const field = bytes[at..][0..arrival_bytes];
            arrival.* = .{
                .kind = std.enums.fromInt(Kind, field[0]) orelse return error.CorruptInputs,
                .world = std.mem.readInt(u32, field[1..5], .little),
                .x = std.mem.readInt(i32, field[5..9], .little),
                .z = std.mem.readInt(i32, field[9..13], .little),
                .sequence = std.mem.readInt(u64, field[13..21], .little),
                .version = std.mem.readInt(u64, field[21..29], .little),
            };
            at += arrival_bytes;
        }
        self.arrival_count = count;
        for (self.freeing[0..releases]) |*slot| {
            slot.* = std.mem.readInt(u32, bytes[at..][0..4], .little);
            at += 4;
        }
        self.freeing_count = releases;
        @memcpy(self.session[0..session], bytes[at..][0..session]);
        self.session_len = session;
        self.freeReleased();
    }

    fn freeReleased(self: *Inputs) void {
        const release = self.release orelse return;
        for (self.freeing[0..self.freeing_count]) |slot| release.run(release.context, slot);
    }

    pub fn replaying(self: *const Inputs) bool {
        return self.mode == .replay;
    }

    /// What arrived, as a tick run live takes it, noted only where the record is kept.
    pub fn note(self: *Inputs, arrival: Arrival) void {
        if (self.mode != .record or !self.keep) return;
        assert(self.arrival_count < self.arrivals.len);
        self.arrivals[self.arrival_count] = arrival;
        self.arrival_count += 1;
    }

    /// What a tick reads of tables comes in here and nowhere else: live all that was answered, and
    /// replayed as much as the tick it repeats took. Both ask at the same place in the same tick, so
    /// a replay whose threads take the same turns never waits.
    pub fn takeRows(self: *Inputs, kind: Kind, arrivals: *Arrivals) !void {
        if (self.mode != .replay) {
            const before = arrivals.taken;
            arrivals.take();
            if (arrivals.taken != before) self.note(.{ .kind = kind, .sequence = arrivals.taken });
            return;
        }
        const until = (self.take(kind) orelse return).sequence;
        if (until <= arrivals.taken or until > arrivals.nextNumber()) return error.CorruptInputs;
        const since = self.waitStart();
        while (!arrivals.answeredUntil(until)) try self.wait(since);
        arrivals.takeUntil(until);
    }

    /// Every client was told an entity is gone: its slot is free from the next tick on, or at once
    /// with no simulation ticking.
    pub fn released(self: *Inputs, slot: u32) void {
        switch (self.mode) {
            .idle => if (self.release) |release| release.run(release.context, slot),
            .record => {
                self.next[self.next_count] = slot;
                self.next_count += 1;
            },
            // The record says which are released.
            .replay => {},
        }
    }

    /// A replayed tick's next arrival of a kind, in the order the tick it records took them.
    pub fn take(self: *Inputs, kind: Kind) ?Arrival {
        assert(self.mode == .replay);
        const cursor = &self.cursors[@backingInt(kind)];
        while (cursor.* < self.arrival_count) {
            const arrival = self.arrivals[cursor.*];
            cursor.* += 1;
            if (arrival.kind == kind) return arrival;
        }
        return null;
    }

    /// Whether a replayed tick's record holds an arrival of a kind with this sequence.
    pub fn holds(self: *const Inputs, kind: Kind, sequence: u64) bool {
        assert(self.mode == .replay);
        for (self.arrivals[0..self.arrival_count]) |arrival| {
            if (arrival.kind == kind and arrival.sequence == sequence) return true;
        }
        return false;
    }

    /// A replay waits for something its record names, and a restart for what it brings back: it
    /// lets the threads bringing it work, and stops once it has waited past any wait a live tick has.
    /// A stepped server takes a round of its threads' turns first, and sleeps only if none made
    /// progress, as what it waits for may come with time.
    pub fn wait(self: *Inputs, since: i96) !void {
        if (self.stepper) |stepper| if (try stepper.run(stepper.context)) return;
        const now = std.Io.Clock.now(.awake, self.io).nanoseconds;
        if (now - since > stall_ns) return error.ReplayStalled;
        std.Io.sleep(self.io, .fromNanoseconds(20 * std.time.ns_per_us), .awake) catch {};
    }

    pub fn waitStart(self: *const Inputs) i96 {
        return std.Io.Clock.now(.awake, self.io).nanoseconds;
    }

    /// The tick ends: live, its record is written, and a replay has taken all its record names.
    pub fn finish(self: *Inputs) !void {
        switch (self.mode) {
            .idle => {},
            .replay => {
                for ([_]Kind{ .blocks, .light, .topology, .player_rows, .column_rows }) |kind| if (self.take(kind) != null) return error.ReplayLeftInputs;
            },
            // Unkept, nothing was noted or written to encode.
            .record => if (self.keep) self.encode() else assert(self.arrival_count == 0 and self.session_len == 0),
        }
    }

    /// The last tick's record, good until the next tick ends.
    pub fn record(self: *const Inputs) []const u8 {
        assert(self.mode == .record and self.keep);
        return self.bytes[0..self.bytes_len];
    }

    fn encode(self: *Inputs) void {
        assert(self.mode == .record and self.keep);
        const out = self.bytes;
        std.mem.writeInt(u64, out[0..8], self.tick, .little);
        std.mem.writeInt(i64, out[8..16], self.wall, .little);
        std.mem.writeInt(u32, out[16..20], @intCast(self.arrival_count), .little);
        std.mem.writeInt(u32, out[20..24], @intCast(self.freeing_count), .little);
        std.mem.writeInt(u32, out[24..28], @intCast(self.session_len), .little);
        var at: usize = header_bytes;
        for (self.arrivals[0..self.arrival_count]) |arrival| {
            const bytes = out[at..][0..arrival_bytes];
            bytes[0] = @backingInt(arrival.kind);
            std.mem.writeInt(u32, bytes[1..5], arrival.world, .little);
            std.mem.writeInt(i32, bytes[5..9], arrival.x, .little);
            std.mem.writeInt(i32, bytes[9..13], arrival.z, .little);
            std.mem.writeInt(u64, bytes[13..21], arrival.sequence, .little);
            std.mem.writeInt(u64, bytes[21..29], arrival.version, .little);
            at += arrival_bytes;
        }
        for (self.freeing[0..self.freeing_count]) |slot| {
            std.mem.writeInt(u32, out[at..][0..4], slot, .little);
            at += 4;
        }
        @memcpy(out[at..][0..self.session_len], self.session[0..self.session_len]);
        self.bytes_len = at + self.session_len;
    }
};

test "a recorded tick replays to the same arrivals" {
    var buffer: [16 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const Freed = struct {
        slots: [4]u32 = undefined,
        count: usize = 0,
        fn free(self: *@This(), slot: u32) void {
            self.slots[self.count] = slot;
            self.count += 1;
        }
    };
    var freed: Freed = .{};
    var inputs: Inputs = .{ .keep = true };
    inputs.reserve(4);
    inputs.reserveReleases(2, .init(Freed, &freed, Freed.free));
    inputs.reserveSession(8);
    try inputs.allocate(fixed.allocator(), std.testing.io);
    inputs.begin(1, 1000);
    inputs.note(.{ .kind = .blocks, .world = 2, .x = -3, .z = 4, .sequence = 9, .version = 77 });
    inputs.released(5);
    @memcpy(inputs.session[0..3], "abc");
    inputs.session_len = 3;
    try inputs.finish();
    const first = try fixed.allocator().dupe(u8, inputs.record());
    // The release frees as the next tick begins, and is in its record.
    inputs.begin(2, 1050);
    try std.testing.expectEqual(@as(usize, 1), freed.count);
    try inputs.finish();
    const second = try fixed.allocator().dupe(u8, inputs.record());

    try inputs.load(first);
    try std.testing.expectEqual(@as(i64, 1000), inputs.wall);
    try std.testing.expectEqualStrings("abc", inputs.session[0..inputs.session_len]);
    const taken = inputs.take(.blocks).?;
    try std.testing.expectEqual(@as(i32, -3), taken.x);
    try std.testing.expectEqual(@as(u64, 77), taken.version);
    try std.testing.expectEqual(null, inputs.take(.blocks));
    // A release in a replay frees only from the record.
    inputs.released(6);
    try inputs.finish();
    try inputs.load(second);
    try std.testing.expectEqual(@as(usize, 2), freed.count);
    try std.testing.expectEqual(@as(u32, 5), freed.slots[1]);
    // A replay that leaves what its record names fails.
    inputs.arrivals[inputs.arrival_count] = .{ .kind = .light };
    inputs.arrival_count += 1;
    try std.testing.expectError(error.ReplayLeftInputs, inputs.finish());
}

test "a tick whose record is not kept notes nothing and still frees releases a tick later" {
    var buffer: [4 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const Freed = struct {
        count: usize = 0,
        fn free(self: *@This(), slot: u32) void {
            assert(slot == 5);
            self.count += 1;
        }
    };
    var freed: Freed = .{};
    var inputs: Inputs = .{};
    inputs.reserve(4);
    inputs.reserveReleases(2, .init(Freed, &freed, Freed.free));
    try inputs.allocate(fixed.allocator(), std.testing.io);
    try std.testing.expectEqual(@as(usize, 0), inputs.bytes.len);
    inputs.begin(1, 1000);
    inputs.note(.{ .kind = .blocks, .world = 2, .x = -3, .z = 4, .sequence = 9 });
    try std.testing.expectEqual(@as(usize, 0), inputs.arrival_count);
    inputs.released(5);
    try inputs.finish();
    try std.testing.expectEqual(@as(usize, 0), freed.count);
    inputs.begin(2, 1050);
    try std.testing.expectEqual(@as(usize, 1), freed.count);
    try inputs.finish();
}
