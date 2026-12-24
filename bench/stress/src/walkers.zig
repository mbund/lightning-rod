//! What the bench's players do in the world: they stand on its ground, and build in their turn as a
//! player whose packets came does.

const std = @import("std");
const lighting = @import("lighting");
const vanilla = @import("vanilla");
const game_data = @import("game_data");
const Players = @import("players").players.Players;
const PlayerTicks = vanilla.PlayerTicks;
const WorldBlocks = vanilla.WorldBlocks;

/// How far over its feet a player looks for ground, so one inside a hill climbs out of it.
const climb = 8;

/// The height a player stands at on the highest block near its feet that stops light, so under
/// trees. None where nothing is in memory.
pub fn ground(blocks: *const WorldBlocks, rules: *const lighting.Registry, world: u32, position: [3]f64) ?f64 {
    var at: struct { x: i32, y: i32, z: i32 } = .{ .x = @intFromFloat(@floor(position[0])), .y = @intFromFloat(@floor(position[1])), .z = @intFromFloat(@floor(position[2])) };
    at.y += climb;
    while (true) : (at.y -= 1) {
        const state = blocks.get(world, .{ .x = at.x, .y = at.y, .z = at.z }) orelse return null;
        if (rules.states[state].opacity == 15) return @floatFromInt(at.y + 1);
    }
}

/// Everybody places a cube of blocks and takes it away again on their next turn, so each edit
/// changes terrain. Players take turns, so every tick has its share.
pub const Builders = struct {
    pub const id = "stress:builders";
    pub const Configuration = struct {};
    pub const Dependencies = struct { players: *Players, player_ticks: *PlayerTicks, world_blocks: *WorldBlocks };
    pub const side_max = 16;

    deps: Dependencies,
    /// Ticks between one player's edits. None are made with zero.
    interval: u32 = 0,
    lead: i32 = 0,
    side: i32 = 1,
    state: u16 = 0,
    turns: usize = 0,
    edits: usize = 0,
    placed: []?[3]i32,
    cube: []vanilla.BlockEdit,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Builders {
        const self = try allocator.create(Builders);
        self.* = .{ .deps = deps, .placed = try allocator.alloc(?[3]i32, deps.players.records.len), .cube = try allocator.alloc(vanilla.BlockEdit, side_max * side_max * side_max) };
        @memset(self.placed, null);
        try deps.player_ticks.on(.connection, .init(Builders, self, build));
        return self;
    }

    fn build(self: *Builders, slots: []const usize) !void {
        if (self.interval == 0) return;
        for (slots) |slot| {
            if (slot == self.deps.players.activeSlots()[0]) self.turns += 1;
            if ((self.turns + slot) % self.interval != 0) continue;
            const record = &self.deps.players.records[slot];
            const low = self.placed[slot] orelse [3]i32{
                @as(i32, @intFromFloat(@floor(record.position.x))) + self.lead,
                @intFromFloat(@floor(record.position.y)),
                @intFromFloat(@floor(record.position.z)),
            };
            const state: u16 = if (self.placed[slot] == null) self.state else game_data.registry.block_air_default_state;
            self.placed[slot] = if (self.placed[slot] == null) low else null;
            const count: usize = @intCast(self.side * self.side * self.side);
            for (self.cube[0..count], 0..) |*edit, index| {
                const cell: i32 = @intCast(index);
                edit.* = .{ .position = .{ .x = low[0] + @mod(cell, self.side), .y = low[1] + @divFloor(cell, self.side * self.side), .z = low[2] + @mod(@divFloor(cell, self.side), self.side) }, .state = state };
            }
            try self.deps.world_blocks.set(record.world, self.cube[0..count], .{});
            self.edits += count;
        }
    }
};
