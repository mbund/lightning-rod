//! A std.Io for tests whose time, randomness and disk belong to the test. Time is virtual: every
//! clock reads it, and it moves only when the code under test reads it, sleeps, waits with a
//! timeout, waits on a sync its disk takes time over, or the test advances it, so nothing ever
//! waits in real time. Randomness, even what asks to be secure, comes from a seed, so a run replays
//! exactly. Files and directories are a SimulatedDisk in memory: nothing touches a real disk, and
//! power can be cut at any operation.
//! The rest is std.Io.Threaded's, run on the calling thread alone: with nothing else running, a
//! wait nothing can end is a deadlock, and panics rather than hangs.
const std = @import("std");
const assert = std.debug.assert;
const SimulatedDisk = @import("simulated_disk.zig").SimulatedDisk;
const DiskFaults = @import("disk_faults.zig").DiskFaults;

pub const DeterministicIo = struct {
    pub const Options = struct {
        seed: u64 = 0,
        /// What the real clock reads at the start; the others start at zero.
        start: std.Io.Timestamp = .{ .nanoseconds = 0 },
        /// The disk to run on, taken over and released at the end: if none, an empty one on disks
        /// of its own, sized by `bounds`, which the disks it images go on too.
        disk: ?*SimulatedDisk = null,
        bounds: SimulatedDisk.Bounds = .{},
        /// Other threads run beside the caller, as in tests of what one does while another waits:
        /// clocks, sleeps and waits are the real ones, the disk still the simulated one.
        threads: bool = false,
        /// What its disk does wrong, as a fuzzer drew it: latency, each wait drawn from a stream of
        /// the seed's own, and short writes. None by default, so a test never fails at random.
        faults: DiskFaults = .{},
    };

    threaded: std.Io.Threaded,
    vtable: std.Io.VTable,
    prng: std.Random.DefaultPrng,
    disk: *SimulatedDisk,
    /// The disks it made for itself, if it was given none: freed after its disk, once every
    /// image of it was released.
    owned: ?*SimulatedDisk.Disks,
    /// Virtual nanoseconds since the start.
    elapsed: i96 = 0,
    start: i96,

    /// Ready once in its final place: `io` refers back to it.
    pub fn init(allocator: std.mem.Allocator, options: Options) error{OutOfMemory}!DeterministicIo {
        @disableInstrumentation();
        // Nothing runs beside the caller, so waiting is the only way for time to pass.
        var threaded = std.Io.Threaded.init(allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
        var vtable = threaded.io().vtable.*;
        vtable.random = random;
        vtable.randomSecure = randomSecure;
        if (!options.threads) {
            vtable.now = now;
            vtable.clockResolution = clockResolution;
            vtable.sleep = sleep;
            vtable.futexWait = futexWait;
            vtable.futexWaitUncancelable = futexWaitUncancelable;
        }
        SimulatedDisk.install(&vtable, diskOf);
        assert(options.start.nanoseconds >= 0);
        const owned = if (options.disk == null) try SimulatedDisk.Disks.init(allocator, options.bounds) else null;
        const disk = options.disk orelse owned.?.disk();
        assert(options.faults.latency <= SimulatedDisk.latency_max);
        disk.latency = options.faults.latency;
        // With real clocks a sync could not take virtual time.
        assert(!options.threads or (options.faults.sync_ns == 0 and options.faults.sync_block_ns == 0));
        disk.sync_ns = options.faults.sync_ns;
        disk.sync_block_ns = options.faults.sync_block_ns;
        if (options.faults.short_writes) disk.short_writes = true;
        disk.latency_random = .init(options.seed ^ 0x1a7e_c0de);
        return .{ .threaded = threaded, .vtable = vtable, .prng = .init(options.seed), .disk = disk, .owned = owned, .start = options.start.nanoseconds };
    }

    pub fn deinit(self: *DeterministicIo) void {
        @disableInstrumentation();
        self.disk.release();
        if (self.owned) |disks| disks.deinit();
        self.threaded.deinit();
        self.* = undefined;
    }

    pub fn io(self: *DeterministicIo) std.Io {
        @disableInstrumentation();
        return .{ .userdata = &self.threaded, .vtable = &self.vtable };
    }

    /// Moves time on, as if the test had waited that long.
    pub fn advance(self: *DeterministicIo, duration: std.Io.Duration) void {
        @disableInstrumentation();
        assert(duration.nanoseconds >= 0);
        self.elapsed += duration.nanoseconds;
    }

    fn owner(raw: ?*anyopaque) *DeterministicIo {
        @disableInstrumentation();
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(raw.?));
        return @alignCast(@fieldParentPtr("threaded", threaded));
    }

    fn diskOf(raw: ?*anyopaque) *SimulatedDisk {
        return owner(raw).disk;
    }

    fn random(raw: ?*anyopaque, buffer: []u8) void {
        @disableInstrumentation();
        owner(raw).prng.random().bytes(buffer);
    }

    fn randomSecure(raw: ?*anyopaque, buffer: []u8) std.Io.RandomSecureError!void {
        @disableInstrumentation();
        random(raw, buffer);
    }

    /// Each reading is a nanosecond after the last, so time never stands still between two.
    fn now(raw: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        @disableInstrumentation();
        const self = owner(raw);
        self.elapsed += 1;
        const elapsed = self.elapsed + self.disk.slept_ns;
        return .{ .nanoseconds = if (clock == .real) self.start + elapsed else elapsed };
    }

    fn clockResolution(_: ?*anyopaque, _: std.Io.Clock) std.Io.Clock.ResolutionError!std.Io.Duration {
        @disableInstrumentation();
        return .{ .nanoseconds = 1 };
    }

    fn sleep(raw: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        @disableInstrumentation();
        const self = owner(raw);
        const duration = timeout.toDurationFromNow(self.io()) orelse @panic("deterministic io: a sleep without end never returns");
        self.advance(.{ .nanoseconds = @max(0, duration.raw.nanoseconds) });
    }

    /// Nothing else runs to wake a waiter, so a wait ends now if its value already changed, at
    /// its timeout otherwise, and never if it has none.
    fn futexWait(raw: ?*anyopaque, pointer: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        @disableInstrumentation();
        if (@atomicLoad(u32, pointer, .acquire) != expected) return;
        const self = owner(raw);
        const duration = timeout.toDurationFromNow(self.io()) orelse @panic("deterministic io: a wait nothing can end");
        self.advance(.{ .nanoseconds = @max(0, duration.raw.nanoseconds) });
    }

    fn futexWaitUncancelable(_: ?*anyopaque, pointer: *const u32, expected: u32) void {
        @disableInstrumentation();
        if (@atomicLoad(u32, pointer, .acquire) == expected) @panic("deterministic io: a wait nothing can end");
    }
};

test "files live on the simulated disk and a crash keeps what was synced" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    const file = try std.Io.Dir.cwd().createFile(io, "kept", .{});
    try file.writePositionalAll(io, "synced", 0);
    try file.sync(io);
    file.close(io);
    try (std.Io.File{ .handle = std.posix.AT.FDCWD, .flags = .{ .nonblocking = false } }).sync(io);
    var restarted: DeterministicIo = try .init(std.testing.allocator, .{ .disk = deterministic.disk.image(.{ .mode = .discard }) });
    defer restarted.deinit();
    var buffer: [8]u8 = undefined;
    const reopened = try std.Io.Dir.cwd().openFile(restarted.io(), "kept", .{});
    defer reopened.close(restarted.io());
    try std.testing.expectEqualStrings("synced", buffer[0..try reopened.readPositionalAll(restarted.io(), &buffer, 0)]);
}
