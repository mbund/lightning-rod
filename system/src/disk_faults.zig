//! What a seed draws of its simulated disk's faults, the one draw every fuzzer takes: how late
//! asynchronous I/O completes, whether writes stop short, what a power cut keeps and after which
//! operations one comes, and the bounds armed at a drawn point of a run, a disk that fills up and
//! a kernel that dies. A function of the stream it is drawn from alone, and printed, so a seed
//! reproduces it. Every range holds the disk with no faults, and `.{}` is that disk: what plain
//! unit tests run on, so they never fail at random.
const std = @import("std");
const assert = std.debug.assert;
const SimulatedDisk = @import("simulated_disk.zig").SimulatedDisk;

pub const DiskFaults = struct {
    /// Each bound that ends a run comes in a seed in this many: three of them in the server
    /// fuzzer (a full disk, a kernel that died, entity memory), each losing half a run on
    /// average, cost at most 3 / 8 / 2 of a campaign's ticks, under a quarter.
    pub const bound_one_in = 8;

    /// Polls an operation submitted to a FileBatch on the disk waits at most.
    latency: u8 = 0,
    /// How long each sync takes in virtual time, for tests of what waits on one. Not drawn: the
    /// fuzzers do not move time between ticks, so a sync that takes time would complete only
    /// when waited on.
    sync_ns: u64 = 0,
    /// What each sync takes besides for each block it makes durable, as `sync_ns`.
    sync_block_ns: u64 = 0,
    /// Each write the disk takes stops short, as a kernel may: callers loop for the rest.
    short_writes: bool = false,
    /// What a power cut may keep of what was not durable.
    modes: std.EnumSet(SimulatedDisk.Mode) = .full,
    /// The operations a power cut may come after.
    cuts: std.EnumSet(SimulatedDisk.Kind) = .full,
    /// The point of the run at which the disk's limit becomes what it holds.
    disk_full: ?u64 = null,
    /// The point of the run from whose k-th operation every one fails.
    kernel_death: ?Death = null,

    /// `share` of the operations of the point before is k.
    pub const Death = struct { at: u64, share: u32 };

    /// The draw, from a seed's own stream or the first bytes of a coverage guided input. Points
    /// armed are among the `points` of the run: its ticks of events, or its steps.
    pub fn draw(random: std.Random, points: u64) DiskFaults {
        assert(points > 0);
        return .{
            .latency = random.uintAtMost(u8, SimulatedDisk.latency_max),
            .short_writes = random.boolean(),
            .modes = some(SimulatedDisk.Mode, random),
            .cuts = some(SimulatedDisk.Kind, random),
            .disk_full = if (random.uintLessThan(u8, bound_one_in) == 0) random.uintLessThan(u64, points) else null,
            .kernel_death = if (random.uintLessThan(u8, bound_one_in) == 0) .{ .at = random.uintLessThan(u64, points), .share = random.int(u32) } else null,
        };
    }

    /// Each member in with chance a half, at least one.
    fn some(comptime E: type, random: std.Random) std.EnumSet(E) {
        var set: std.EnumSet(E) = .empty;
        for (std.enums.values(E)) |value| if (random.boolean()) set.insert(value);
        if (set.count() == 0) set.insert(random.enumValue(E));
        return set;
    }

    /// One of the crash modes drawn, uniformly.
    pub fn mode(self: *const DiskFaults, random: std.Random) SimulatedDisk.Mode {
        assert(self.modes.count() > 0);
        var left = random.uintLessThan(usize, self.modes.count());
        var each = self.modes.iterator();
        while (each.next()) |value| {
            if (left == 0) return value;
            left -= 1;
        }
        unreachable;
    }

    /// The k-th operation from which a kernel that died fails, of a point before it with
    /// `operations`.
    pub fn deathAt(death: Death, operations: u64) u64 {
        return 1 + @as(u64, @intCast(@as(u128, operations) * death.share >> 32));
    }

    /// The draw, as a seed's line ends with it.
    pub fn print(self: *const DiskFaults, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print(" disk latency={d}{s}", .{ self.latency, if (self.short_writes) " short_writes" else "" });
        if (self.sync_ns != 0) try writer.print(" sync_ms={d}", .{self.sync_ns / std.time.ns_per_ms});
        if (self.sync_block_ns != 0) try writer.print(" sync_block_us={d}", .{self.sync_block_ns / std.time.ns_per_us});
        try list(SimulatedDisk.Mode, writer, " modes=", self.modes);
        try list(SimulatedDisk.Kind, writer, " cuts=", self.cuts);
        if (self.disk_full) |at| try writer.print(" disk_full@{d}", .{at}) else try writer.writeAll(" disk_full=none");
        if (self.kernel_death) |death| try writer.print(" kernel@{d}", .{death.at}) else try writer.writeAll(" kernel=none");
    }

    fn list(comptime E: type, writer: *std.Io.Writer, label: []const u8, set: std.EnumSet(E)) std.Io.Writer.Error!void {
        try writer.writeAll(label);
        var first = true;
        var each = set.iterator();
        while (each.next()) |value| {
            try writer.print("{s}{t}", .{ if (first) "" else ",", value });
            first = false;
        }
    }
};

test "every draw holds a mode and a kind, and arms its bounds inside the run" {
    for (0..4096) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const faults: DiskFaults = .draw(prng.random(), 200);
        try std.testing.expect(faults.latency <= SimulatedDisk.latency_max);
        try std.testing.expect(faults.modes.count() > 0 and faults.cuts.count() > 0);
        if (faults.disk_full) |at| try std.testing.expect(at < 200);
        if (faults.kernel_death) |death| try std.testing.expect(death.at < 200);
        try std.testing.expect(faults.modes.contains(faults.mode(prng.random())));
    }
}
