//! What a seed draws for itself before anything else, as swarm testing has it: leaving a feature
//! out of a run makes the rare states of the others common. Its disk's faults, the one draw every
//! fuzzer takes, then which threads take turns, the store's and keeper's budgets, entity memory,
//! and view and simulation distance. A function of the seed alone: every run of the seed, its
//! replay, each fresh start and each check store, uses the same draw, and every range holds what
//! a run had before it was drawn.

const std = @import("std");
const assert = std.debug.assert;
const lightning_rod = @import("lightning_rod");
const storage = lightning_rod.storage;
const DiskFaults = storage.system.DiskFaults;
const page_bytes = @import("entities").pool.page_bytes;
const vanilla = @import("vanilla");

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
/// The most still ticks any kind's rows stand for: items' and orbs' lifetimes, past arrows'
/// despawn.
pub const still_ticks_max = @max(vanilla.ItemEntities.Kept.still, vanilla.Experience.Kept.still, vanilla.Projectiles.Kept.still);
/// How long the host stays away from the starts after a run ends, where a seed draws it: past
/// every kind's still bound, so what lay still in memory as the run ended comes back with its
/// columns out of memory for longer than its rows may stand for. Longer reaches nothing more.
pub const away_ticks = still_ticks_max + 1;
/// Seeds that draw the absence: half, Swarm's rule for a feature, as it fits the budget. Its idle
/// ticks cost about 55 us each, 1.3 s for the four starts of a seed that draws it, against about
/// 7 s for a crash seed of 200 ticks and 15 s or more at the campaign's 2,000: at one seed in two,
/// under a tenth, inside the quarter the bounds are held to.
pub const away_one_in = 2;

pub const Swarm = struct {
    /// Its disk's faults, its bounds armed at ticks of events.
    disk: DiskFaults,
    turns: Turns,
    wal_pages: u32,
    checkpoint_bytes: u64,
    cache_pages: u32,
    ring_bytes: usize,
    /// The entities' memory in place of the default, small enough to run out.
    entity_memory: ?usize,
    view_distance: i32,
    simulation_distance: i32,
    /// Ticks the host stays away from the starts after the run ends, by a crash and by a stop,
    /// before it comes back: none, or `away_ticks`.
    away: u64,

    /// The draw, from a seed's own stream or the first bytes of a coverage guided input. Ticks
    /// armed are among the `ticks` of events.
    pub fn draw(random: std.Random, ticks: usize) Swarm {
        const disk: DiskFaults = .draw(random, ticks);
        const wal_pages: u32 = @intCast(logUniform(random, storage.batch_size, 65536));
        return .{
            .disk = disk,
            .turns = random.enumValue(Turns),
            .wal_pages = wal_pages,
            .checkpoint_bytes = logUniform(random, 4096, @as(u64, wal_pages) * storage.page_size / 2),
            .cache_pages = @intCast(logUniform(random, 1, 64)),
            .ring_bytes = @as(usize, 1024 * 1024) << random.uintAtMost(u3, 5),
            .entity_memory = if (random.uintLessThan(u8, DiskFaults.bound_one_in) == 0) logUniform(random, entity_memory_min, entity_memory_max) else null,
            .view_distance = random.intRangeAtMost(i32, view_distance_min, view_distance_max),
            .simulation_distance = random.intRangeAtMost(i32, least_simulation_distance, simulation_distance_max),
            // Drawn last, so every draw before it is what it was.
            .away = if (random.uintLessThan(u8, away_one_in) == 0) away_ticks else 0,
        };
    }

    /// The draw, as the seed line ends with it.
    pub fn print(self: *const Swarm, writer: *std.Io.Writer) !void {
        try writer.print(" swarm turns={t} wal_pages={d} checkpoint={d} cache_pages={d} ring={d}MiB", .{ self.turns, self.wal_pages, self.checkpoint_bytes, self.cache_pages, self.ring_bytes / (1024 * 1024) });
        if (self.entity_memory) |memory| try writer.print(" entities={d}", .{memory}) else try writer.writeAll(" entities=default");
        try writer.print(" view={d} simulation={d} away={d}", .{ self.view_distance, self.simulation_distance, self.away });
        try self.disk.print(writer);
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
