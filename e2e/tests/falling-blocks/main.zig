//! Falling blocks: sand placed in the air falls and lands as sand, gravel that falls onto a torch
//! breaks into its item, a gravel column with air under it comes down piece by piece, white
//! concrete powder that falls into water lands as concrete, and an anvil that falls on alice
//! hurts her.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Players = @import("players").players.Players;
const protocols = @import("protocols");
const sessions = @import("sessions");
const e2e = @import("e2e");

pub fn main(init: std.process.Init) !void {
    const plugins = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.replace(e2e.profile.plugins(), .{
            lightning_rod.plugin.configured(Players, .{ .quick_moves_put_back = false, .maximum = 1, .render_distance = 2 }),
            lightning_rod.plugin.configured(vanilla.PlayerStates, .{ .gamemode = .survival }),
        }),
        lightning_rod.plugin.configured(Probe, .{}),
    });
    try e2e.profile.run(init, plugins, .{});
}

/// A stone floor, a torch on it and a hole of water in it, and once the client is ready, sand six
/// blocks up, gravel two blocks above the torch, a column of three gravel one block above the floor,
/// white concrete powder over the water, and an anvil over alice, who is in survival.
const Probe = struct {
    pub const id = "e2e:falling_blocks";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        world_blocks: *vanilla.WorldBlocks,
        control: *e2e.Control,
    };

    deps: Dependencies,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Probe {
        const self = try allocator.create(Probe);
        self.* = .{ .deps = deps };
        deps.control.on(self, message);
        return self;
    }

    fn message(self: *Probe, handle: sessions.Handle, text: []const u8) !e2e.Control.Result {
        if (!std.mem.eql(u8, text, "ready")) return .unhandled;
        try self.setup(handle);
        try self.deps.control.send(handle, "setup");
        return .handled;
    }

    fn state(name: []const u8) !u16 {
        return @intCast(protocols.registry.blockStateId(name) orelse return error.UnknownBlockState);
    }

    fn setup(self: *Probe, handle: sessions.Handle) !void {
        const player = &self.deps.players.records[handle.index];
        const world = player.world;
        const stone: u16 = @intCast(protocols.registry.block_stone_default_state);
        var floor: [15 * 10]vanilla.BlockEdit = undefined;
        for (0..15) |x| for (0..10) |z| {
            floor[x * 10 + z] = .{ .position = .{ .x = @intCast(x), .y = 64, .z = @intCast(z) }, .state = stone };
        };
        try self.deps.world_blocks.set(world, &floor, .{});
        // A hole of still water in the floor, stone under it.
        try self.deps.world_blocks.set(world, &.{
            .{ .position = .{ .x = 13, .y = 63, .z = 8 }, .state = stone },
            .{ .position = .{ .x = 13, .y = 64, .z = 8 }, .state = try state("minecraft:water[level=0]") },
        }, .{});
        try self.deps.world_blocks.set(world, &.{.{ .position = .{ .x = 8, .y = 65, .z = 4 }, .state = try state("minecraft:torch") }}, .{});
        try self.deps.players.teleport(player, world, .{ .x = 6.5, .y = 65, .z = 8.5 }, .{ .yaw = 180, .pitch = 20 });
        try self.deps.world_blocks.set(world, &.{
            .{ .position = .{ .x = 4, .y = 70, .z = 4 }, .state = try state("minecraft:sand") },
            .{ .position = .{ .x = 8, .y = 67, .z = 4 }, .state = try state("minecraft:gravel") },
            .{ .position = .{ .x = 11, .y = 66, .z = 4 }, .state = try state("minecraft:gravel") },
            .{ .position = .{ .x = 11, .y = 67, .z = 4 }, .state = try state("minecraft:gravel") },
            .{ .position = .{ .x = 11, .y = 68, .z = 4 }, .state = try state("minecraft:gravel") },
            .{ .position = .{ .x = 13, .y = 69, .z = 8 }, .state = try state("minecraft:white_concrete_powder") },
            .{ .position = .{ .x = 6, .y = 70, .z = 8 }, .state = try state("minecraft:anvil[facing=north]") },
        }, .{});
    }
};
