//! Where a thread slept, counted by the thread itself. A thread names the wait it is about to sleep
//! in, and the process's Io, wrapped by `Counting`, counts each sleep it goes through, on a futex or
//! in a file's read, write or sync, under that name, or under the sleep's own kind when none is
//! named. A tick that stood still then says what it waited on, and a thread it waited for what that
//! one slept on meanwhile. Naming costs a few thread-local stores and no clock: only a sleep reads
//! the clock, twice.

const std = @import("std");
const linux = std.os.linux;
const assert = std.debug.assert;

pub const Wait = enum(u8) {
    /// Unnamed, by kind: a futex (a lock, an event, a condition), a file read, written, synced,
    /// made, renamed or deleted, a store's pages read or written, and any other operation.
    lock,
    file,
    page_read,
    page_write,
    io,
    /// The keeper: a call answered in turn, room in its ring, the turn to hand over, and a commit
    /// waited for until durable.
    keeper_call,
    keeper_room,
    keeper_turn,
    keeper_sync,
    /// The chunk store: a workspace, a group another thread fills, or the cache room it pins.
    chunk_store,
    /// The page store, while another thread is inside it, named by the kind of operation.
    store,
};

const count = @typeInfo(Wait).@"enum".field_names.len;

/// What one thread slept, by wait. Its own thread writes it, and any thread may read it.
pub const Ledger = struct {
    ns: [count]std.atomic.Value(u64) = @splat(.init(0)),

    pub const Snapshot = struct {
        ns: [count]u64,

        pub fn of(self: Snapshot, wait: Wait) u64 {
            return self.ns[@backingInt(wait)];
        }

        pub fn since(self: Snapshot, before: Snapshot) Snapshot {
            var result: Snapshot = undefined;
            for (&result.ns, self.ns, before.ns) |*left, later, then| left.* = later -| then;
            return result;
        }

        pub fn total(self: Snapshot) u64 {
            var sum: u64 = 0;
            for (self.ns) |value| sum += value;
            return sum;
        }

        /// Each wait slept on, longest first, as `name:ms` separated by commas, those under a
        /// millisecond left out.
        pub fn format(self: Snapshot, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            var left = self;
            var first = true;
            while (true) {
                var largest: usize = 0;
                for (left.ns, 0..) |value, index| if (value > left.ns[largest]) {
                    largest = index;
                };
                if (left.ns[largest] < std.time.ns_per_ms) break;
                try writer.print("{s}{t}:{d}", .{ if (first) "" else ",", @as(Wait, @fromBackingInt(@as(u8, @intCast(largest)))), left.ns[largest] / std.time.ns_per_ms });
                left.ns[largest] = 0;
                first = false;
            }
            if (first) try writer.writeAll("none");
        }
    };

    pub fn snapshot(self: *const Ledger) Snapshot {
        var result: Snapshot = undefined;
        for (&result.ns, &self.ns) |*value, *source| value.* = source.load(.monotonic);
        return result;
    }

    fn add(self: *Ledger, wait: Wait, ns: u64) void {
        const slot = &self.ns[@backingInt(wait)];
        slot.store(slot.load(.monotonic) + ns, .monotonic);
    }
};

threadlocal var ledger: Ledger = .{};
threadlocal var naming: ?Wait = null;
threadlocal var naming_detail: []const u8 = "";
/// The longest named sleep since this thread last took it, and what it named.
threadlocal var longest: Longest = .{};

pub const Longest = struct { ns: u64 = 0, wait: Wait = .lock, detail: []const u8 = "" };

/// The batches of a store's pages this thread read since it last took them, and the longest one.
pub const Reads = struct { batches: u64 = 0, pages: u64 = 0, longest_ns: u64 = 0 };
threadlocal var reads: Reads = .{};

pub fn takeReads() Reads {
    defer reads = .{};
    return reads;
}

/// This thread's ledger, which stays where it is while the thread runs.
pub fn mine() *Ledger {
    return &ledger;
}

/// This thread's longest named sleep since it last took it.
pub fn takeLongest() Longest {
    defer longest = .{};
    return longest;
}

/// The wait named until `end`, which names again what was named before it.
pub const Named = struct {
    previous: ?Wait,
    previous_detail: []const u8,

    pub fn end(self: Named) void {
        naming = self.previous;
        naming_detail = self.previous_detail;
    }
};

/// What this thread sleeps in until `end` is called on the result counts under `wait`, with
/// `detail` kept if it is the longest. `detail` lives as long as the thread may take it, such as
/// a table's space name.
pub fn name(wait: Wait, detail: []const u8) Named {
    assert(@backingInt(wait) > @backingInt(Wait.io));
    const previous: Named = .{ .previous = naming, .previous_detail = naming_detail };
    naming = wait;
    naming_detail = detail;
    return previous;
}

fn now() u64 {
    var spec: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &spec)) != .SUCCESS) return 0;
    return @as(u64, @intCast(spec.sec)) * std.time.ns_per_s + @as(u64, @intCast(spec.nsec));
}

/// A sleep that does not go through the Io, such as one on a ring of the kernel's, counted as if
/// it did, from now until `end`.
pub fn sleeping(kind: Wait) Sleeping {
    assert(@backingInt(kind) <= @backingInt(Wait.io));
    return .{ .kind = kind, .started = now() };
}

pub const Sleeping = struct {
    kind: Wait,
    started: u64,

    pub fn end(self: Sleeping) void {
        counted(self.kind, self.started);
    }

    /// The end of one batch of that many pages read.
    pub fn endRead(self: Sleeping, pages: usize) void {
        assert(self.kind == .page_read);
        reads = .{ .batches = reads.batches + 1, .pages = reads.pages + pages, .longest_ns = @max(reads.longest_ns, now() -| self.started) };
        self.end();
    }
};

fn counted(kind: Wait, started: u64) void {
    const slept = now() -| started;
    const wait = naming orelse kind;
    ledger.add(wait, slept);
    if (naming != null and slept > longest.ns) longest = .{ .ns = slept, .wait = wait, .detail = naming_detail };
}

/// The process's Io, its sleeps counted in the ledger of the thread that sleeps. One a process:
/// the wrapped vtable's functions are kept where its own reach them.
pub const Counting = struct {
    vtable: std.Io.VTable,
    userdata: ?*anyopaque,

    var inner: ?*const std.Io.VTable = null;

    pub fn init(self: *Counting, wrapped: std.Io) void {
        assert(inner == null or inner == wrapped.vtable);
        inner = wrapped.vtable;
        self.userdata = wrapped.userdata;
        self.vtable = wrapped.vtable.*;
        self.vtable.futexWait = futexWait;
        self.vtable.futexWaitUncancelable = futexWaitUncancelable;
        self.vtable.operate = operate;
        self.vtable.fileReadPositional = fileReadPositional;
        self.vtable.fileWritePositional = fileWritePositional;
        self.vtable.fileSync = fileSync;
        self.vtable.dirCreateFile = dirCreateFile;
        self.vtable.dirRename = dirRename;
        self.vtable.dirDeleteFile = dirDeleteFile;
        self.vtable.sleep = sleep;
    }

    pub fn io(self: *const Counting) std.Io {
        return .{ .userdata = self.userdata, .vtable = &self.vtable };
    }

    fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const started = now();
        defer counted(.lock, started);
        return inner.?.futexWait(userdata, ptr, expected, timeout);
    }

    fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
        const started = now();
        defer counted(.lock, started);
        inner.?.futexWaitUncancelable(userdata, ptr, expected);
    }

    fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        const started = now();
        defer counted(switch (operation) {
            .file_read_streaming, .file_write_streaming => .file,
            else => .io,
        }, started);
        return inner.?.operate(userdata, operation);
    }

    fn fileReadPositional(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
        const started = now();
        defer counted(.file, started);
        return inner.?.fileReadPositional(userdata, file, data, offset);
    }

    fn fileWritePositional(userdata: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
        const started = now();
        defer counted(.file, started);
        return inner.?.fileWritePositional(userdata, file, header, data, splat, offset);
    }

    fn fileSync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
        const started = now();
        defer counted(.file, started);
        return inner.?.fileSync(userdata, file);
    }

    fn dirCreateFile(userdata: ?*anyopaque, directory: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
        const started = now();
        defer counted(.file, started);
        return inner.?.dirCreateFile(userdata, directory, path, options);
    }

    fn dirRename(userdata: ?*anyopaque, from: std.Io.Dir, old: []const u8, to: std.Io.Dir, new: []const u8) std.Io.Dir.RenameError!void {
        const started = now();
        defer counted(.file, started);
        return inner.?.dirRename(userdata, from, old, to, new);
    }

    fn dirDeleteFile(userdata: ?*anyopaque, directory: std.Io.Dir, path: []const u8) std.Io.Dir.DeleteFileError!void {
        const started = now();
        defer counted(.file, started);
        return inner.?.dirDeleteFile(userdata, directory, path);
    }

    fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const started = now();
        defer counted(.io, started);
        return inner.?.sleep(userdata, timeout);
    }
};

test "a sleep counts under the wait named, or its own kind, and the longest named keeps its detail" {
    var counting: Counting = undefined;
    counting.init(std.testing.io);
    const io = counting.io();
    const before = mine().snapshot();
    _ = takeLongest();
    try io.sleep(.fromMilliseconds(2), .awake);
    {
        const named = name(.keeper_call, "minecraft:players");
        defer named.end();
        try io.sleep(.fromMilliseconds(3), .awake);
    }
    var event: std.Io.Event = .unset;
    var setter = try std.Thread.spawn(.{}, setLater, .{ io, &event });
    event.waitUncancelable(io);
    setter.join();
    const slept = mine().snapshot().since(before);
    try std.testing.expect(slept.of(.io) >= 2 * std.time.ns_per_ms);
    try std.testing.expect(slept.of(.keeper_call) >= 3 * std.time.ns_per_ms);
    try std.testing.expect(slept.of(.lock) > 0);
    const taken = takeLongest();
    try std.testing.expectEqual(Wait.keeper_call, taken.wait);
    try std.testing.expectEqualStrings("minecraft:players", taken.detail);
    try std.testing.expectEqual(0, takeLongest().ns);
    var buffer: [64]u8 = undefined;
    var shown: Ledger.Snapshot = .{ .ns = @splat(0) };
    shown.ns[@backingInt(Wait.io)] = 2 * std.time.ns_per_ms;
    shown.ns[@backingInt(Wait.keeper_call)] = 3 * std.time.ns_per_ms;
    const text = try std.fmt.bufPrint(&buffer, "{f}", .{shown});
    try std.testing.expectEqualStrings("keeper_call:3,io:2", text);
}

fn setLater(io: std.Io, event: *std.Io.Event) void {
    io.sleep(.fromMilliseconds(5), .awake) catch {};
    event.set(io);
}
