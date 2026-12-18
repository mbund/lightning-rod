//! What a seed draws for itself before anything else, as swarm testing has it: leaving a feature
//! out of a run makes the rare states of the others common. Latency, which threads take turns,
//! short writes, crash modes and cut kinds, the store's and keeper's budgets, entity memory, view
//! and simulation distance, and bounds armed at a drawn tick. A function of the seed alone: every
//! run of the seed, its replay, each fresh start and each check store, uses the same draw, and
//! every range holds what a run had before it was drawn.

const std = @import("std");
const assert = std.debug.assert;
const lightning_rod = @import("lightning_rod");
const storage = lightning_rod.storage;
const SimulatedDisk = storage.system.SimulatedDisk;
const page_bytes = @import("entities").pool.page_bytes;

pub const Turns = @import("server.zig").Turns;

/// The least simulation distance whose entities tick on the whole ground, as Domains' rule gives
/// it: held to the rule by a test.
pub const least_simulation_distance = 3;
/// The largest measured inside the tick's budget, and what runs had before they drew.
pub const simulation_distance_max = 7;
/// Players' least, and the Setup default.
pub const view_distance_min = 2;
pub const view_distance_max = 8;
/// The entity substrate's default memory, before what players take.
pub const entity_memory_max = 64 * 1024 * 1024;
/// What a server takes of it to open, before what players take: with no more, the first tick that
/// needs a page runs out. Held to the server by a test that opens it.
pub const entity_memory_min = 17 * page_bytes;
/// Each bound that ends a run comes in a seed in this many: three of them, each losing half a run
/// on average, cost at most 3 / 8 / 2 of a campaign's ticks, under a quarter.
pub const bound_one_in = 8;

pub const Swarm = struct {
    /// Polls an operation submitted to a FileBatch waits at most.
    latency: u8,
    turns: Turns,
    short_writes: bool,
    /// What a power cut keeps of what was not durable, and the operations a cut may come after.
    modes: std.EnumSet(SimulatedDisk.Mode),
    cuts: std.EnumSet(SimulatedDisk.Kind),
    wal_pages: u32,
    checkpoint_bytes: u64,
    cache_pages: u32,
    ring_bytes: usize,
    /// The entities' memory in place of the default, small enough to run out.
    entity_memory: ?usize,
    view_distance: i32,
    simulation_distance: i32,
    /// The tick of events at which the disk's limit becomes what it holds.
    disk_full: ?u64,
    /// The tick of events from whose k-th operation every one fails, k a share of the operations
    /// of the tick before.
    kernel_death: ?Death,

    pub const Death = struct { tick: u64, share: u32 };

    /// The draw, from a seed's own stream or the first bytes of a coverage guided input. Ticks
    /// armed are among the `ticks` of events.
    pub fn draw(random: std.Random, ticks: usize) Swarm {
        assert(ticks > 0);
        const wal_pages: u32 = @intCast(logUniform(random, storage.batch_size, 65536));
        return .{
            .latency = random.uintAtMost(u8, SimulatedDisk.latency_max),
            .turns = random.enumValue(Turns),
            .short_writes = random.boolean(),
            .modes = some(SimulatedDisk.Mode, random),
            .cuts = some(SimulatedDisk.Kind, random),
            .wal_pages = wal_pages,
            .checkpoint_bytes = logUniform(random, 4096, @as(u64, wal_pages) * storage.page_size / 2),
            .cache_pages = @intCast(logUniform(random, 1, 64)),
            .ring_bytes = @as(usize, 1024 * 1024) << random.uintAtMost(u3, 5),
            .entity_memory = if (random.uintLessThan(u8, bound_one_in) == 0) logUniform(random, entity_memory_min, entity_memory_max) else null,
            .view_distance = random.intRangeAtMost(i32, view_distance_min, view_distance_max),
            .simulation_distance = random.intRangeAtMost(i32, least_simulation_distance, simulation_distance_max),
            .disk_full = if (random.uintLessThan(u8, bound_one_in) == 0) random.uintLessThan(u64, ticks) else null,
            .kernel_death = if (random.uintLessThan(u8, bound_one_in) == 0) .{ .tick = random.uintLessThan(u64, ticks), .share = random.int(u32) } else null,
        };
    }

    /// Each member in with chance a half, at least one.
    fn some(comptime E: type, random: std.Random) std.EnumSet(E) {
        var set: std.EnumSet(E) = .empty;
        for (std.enums.values(E)) |value| if (random.boolean()) set.insert(value);
        if (set.count() == 0) set.insert(random.enumValue(E));
        return set;
    }

    /// The k-th operation from which a kernel that died fails, of a tick before it with
    /// `operations`.
    pub fn deathAt(death: Death, operations: u64) u64 {
        return 1 + @as(u64, @intCast(@as(u128, operations) * death.share >> 32));
    }

    /// The draw, as the seed line ends with it.
    pub fn print(self: *const Swarm, writer: *std.Io.Writer) !void {
        try writer.print(" swarm latency={d} turns={t}{s} wal_pages={d} checkpoint={d} cache_pages={d} ring={d}MiB", .{ self.latency, self.turns, if (self.short_writes) " short_writes" else "", self.wal_pages, self.checkpoint_bytes, self.cache_pages, self.ring_bytes / (1024 * 1024) });
        if (self.entity_memory) |memory| try writer.print(" entities={d}", .{memory}) else try writer.writeAll(" entities=default");
        try writer.print(" view={d} simulation={d}", .{ self.view_distance, self.simulation_distance });
        try list(SimulatedDisk.Mode, writer, " modes=", self.modes);
        try list(SimulatedDisk.Kind, writer, " cuts=", self.cuts);
        if (self.disk_full) |tick| try writer.print(" disk_full@{d}", .{tick}) else try writer.writeAll(" disk_full=none");
        if (self.kernel_death) |death| try writer.print(" kernel@{d}", .{death.tick}) else try writer.writeAll(" kernel=none");
    }

    fn list(comptime E: type, writer: *std.Io.Writer, label: []const u8, set: std.EnumSet(E)) !void {
        try writer.writeAll(label);
        var first = true;
        var each = set.iterator();
        while (each.next()) |value| {
            try writer.print("{s}{t}", .{ if (first) "" else ",", value });
            first = false;
        }
    }
};

/// Uniform in the logarithm, from `low` to `high`.
fn logUniform(random: std.Random, low: u64, high: u64) u64 {
    assert(low > 0 and low <= high);
    const bottom = @log(@as(f64, @floatFromInt(low)));
    const top = @log(@as(f64, @floatFromInt(high)));
    const value: u64 = @intFromFloat(@round(@exp(bottom + random.float(f64) * (top - bottom))));
    return std.math.clamp(value, low, high);
}
