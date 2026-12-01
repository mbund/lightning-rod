//! Domains say which columns the server works on, as vanilla's two levels of chunk tickets do.
//! Simulation: within simulation distance of a player entities and random ticks run, one column
//! further scheduled ticks and block entities, and one more those may read and write. View: within
//! the view distance entities are in the tick order, and one column further in memory. Both are
//! squares around the player's column, and reach forced columns too. A player counts from the
//! moment they are placed in a world, as vanilla adds the player ticket then. What a client shows is
//! a circle, as vanilla measures it.
//!
//! They move at their turn in the tick, and whoever keeps something by column reads what began and
//! what stopped at its own turn after that: what stopped first, as a column may do both.

const std = @import("std");
const Players = @import("players").players.Players;
const area = @import("area.zig");
const IndexSet = @import("lightning_rod").system.IndexSet;

const assert = std.debug.assert;

pub const Column = area.Column;
pub const none = area.none;

/// What runs in a column simulated, each a column further out than the one before it.
pub const Simulated = enum(u2) { entities, blocks, readable };
/// What of a column in view is kept, the second a column further out than the first.
pub const Viewed = enum(u1) { ordered, loaded };

pub const Domains = struct {
    pub const id = "lightning_rod:domains";
    pub const Configuration = struct {
        /// Columns commands and plugins may force at once.
        forced: usize = 256,
    };
    pub const Dependencies = struct { players: *Players };
    pub const Simulation = area.Area(Simulated);
    pub const View = area.Area(Viewed);

    deps: Dependencies,
    simulation: Simulation,
    view: View,
    /// Players in a world, and those that were until the domains heard they left.
    followed: IndexSet,
    /// Rises whenever a column began or stopped being simulated.
    revision: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Domains {
        // The domains follow the players indexed as there: without an index they would see none.
        assert(deps.players.connected.positions.len == deps.players.records.len);
        const self = try allocator.create(Domains);
        const players = deps.players.config;
        const sources = deps.players.records.len;
        self.* = .{
            .deps = deps,
            .simulation = try .init(allocator, .{ .sources = sources, .maximum_radius = players.simulation_distance, .forced = config.forced }),
            .view = try .init(allocator, .{ .sources = sources, .maximum_radius = players.render_distance, .forced = config.forced }),
            .followed = try .init(allocator, sources),
        };
        return self;
    }

    /// Whether entities tick in a column this tick, and blocks tick randomly.
    pub fn ticks(self: *const Domains, column: Column) bool {
        return self.simulation.reached(column, .entities);
    }

    /// Whether scheduled ticks and block entities run in a column, as they do one column past
    /// where entities tick.
    pub fn ticksBlocks(self: *const Domains, column: Column) bool {
        return self.simulation.reached(column, .blocks);
    }

    /// Columns that ticking systems may read.
    pub fn readable(self: *const Domains, column: Column) bool {
        return self.simulation.find(column) != none;
    }

    /// Whether a column's entities are in memory.
    pub fn loads(self: *const Domains, column: Column) bool {
        return self.view.reached(column, .loaded);
    }

    pub fn force(self: *Domains, column: Column) !void {
        try self.simulation.force(column);
        try self.view.force(column);
    }

    pub fn unforce(self: *Domains, column: Column) !void {
        try self.simulation.unforce(column);
        try self.view.unforce(column);
    }

    /// Whether a player's client shows a column: vanilla's view distance from the nearest edge of
    /// the player's column, by strict squared distance.
    pub fn viewed(self: *const Domains, slot: usize, column: Column) bool {
        assert(slot < self.deps.players.records.len);
        const player = self.deps.players.records[slot];
        if (!player.inWorld() or player.world != column.world) return false;
        return viewContains(self.deps.players.viewDistanceOf(player), playerColumn(player), .{ column.x, column.z });
    }

    /// Players are positioned by the time plugins after Players tick, so the domains move first.
    pub fn tick(self: *Domains) void {
        const players = self.deps.players;
        for (players.activeSlots()) |slot| self.followed.insert(slot);
        var at: usize = 0;
        while (at < self.followed.count) {
            const slot = self.followed.indices[at];
            const player = &players.records[slot];
            if (!player.inWorld()) {
                self.simulation.move(slot, null);
                self.view.move(slot, null);
                self.followed.remove(slot);
                continue;
            }
            const center = playerColumn(player.*);
            self.simulation.move(slot, .{ .world = player.world, .x = center[0], .z = center[1], .radius = players.config.simulation_distance });
            self.view.move(slot, .{ .world = player.world, .x = center[0], .z = center[1], .radius = players.config.render_distance });
            at += 1;
        }
        self.simulation.update();
        self.view.update();
        for (std.enums.values(Simulated)) |level| {
            if (self.simulation.started(level).len + self.simulation.stopped(level).len > 0) self.revision += 1;
        }
    }
};
fn playerColumn(player: Players.Player) [2]i32 {
    return .{ @intFromFloat(@floor(player.position.x / 16)), @intFromFloat(@floor(player.position.z / 16)) };
}

pub fn viewContains(radius: i32, center: [2]i32, at: [2]i32) bool {
    assert(radius >= 0);
    const x = @abs(@as(i64, at[0]) - center[0]);
    const z = @abs(@as(i64, at[1]) - center[1]);
    const r: u64 = @intCast(radius);
    if (x > r or z > r) return false;
    if (radius == 0) return true;
    return (x -| 1) * (x -| 1) + (z -| 1) * (z -| 1) < r * r;
}

test "view containment measures from the nearest edge like vanilla" {
    try std.testing.expect(viewContains(2, .{ 0, 0 }, .{ 2, 0 }));
    try std.testing.expect(viewContains(2, .{ 0, 0 }, .{ 2, 2 }));
    try std.testing.expect(!viewContains(2, .{ 0, 0 }, .{ 3, 0 }));
    try std.testing.expect(viewContains(0, .{ 5, 5 }, .{ 5, 5 }));
}
