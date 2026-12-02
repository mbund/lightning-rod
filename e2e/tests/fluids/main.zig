const protocols = @import("protocols");
const e2e = @import("e2e");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Players = @import("players").players.Players;

pub fn main(init: std.process.Init) !void {
    const plugins = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.replace(e2e.profile.plugins(), .{
            lightning_rod.plugin.configured(Players, .{ .quick_moves_put_back = false, .maximum = 1, .render_distance = 2 }),
        }),
        lightning_rod.plugin.configured(Scene, .{}),
    });
    try e2e.profile.run(init, plugins, .{ .plaintext = true });
}

/// Pours water and lava on the flat world's grass at y 64, near spawn.
const Scene = struct {
    pub const id = "e2e:fluids_scene";
    pub const Configuration = struct {};
    pub const Dependencies = struct { world_blocks: *vanilla.WorldBlocks, worlds: *vanilla.VanillaWorlds };

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Scene {
        const self = try allocator.create(Scene);
        self.* = .{};
        const world = deps.worlds.overworld;
        const state = struct {
            fn of(name: []const u8) !u16 {
                return @intCast(protocols.registry.blockStateId(name) orelse return error.UnknownBlockState);
            }
        };
        // A water source spreads seven cells over flat ground.
        try deps.world_blocks.set(world, &.{.{ .position = .{ .x = 4, .y = 65, .z = 4 }, .state = try state.of("minecraft:water[level=0]") }}, .{});
        // Lava spreads three in the overworld.
        try deps.world_blocks.set(world, &.{.{ .position = .{ .x = 30, .y = 65, .z = 10 }, .state = try state.of("minecraft:lava[level=0]") }}, .{});
        // Water flowing onto a lava source makes obsidian.
        try deps.world_blocks.set(world, &.{.{ .position = .{ .x = 20, .y = 65, .z = 20 }, .state = try state.of("minecraft:lava[level=0]") }}, .{});
        try deps.world_blocks.set(world, &.{.{ .position = .{ .x = 22, .y = 65, .z = 20 }, .state = try state.of("minecraft:water[level=0]") }}, .{});
        // Water finds the hole two cells away and falls into it.
        for (61..65) |y| try deps.world_blocks.set(world, &.{.{ .position = .{ .x = 40, .y = @intCast(y), .z = 4 }, .state = 0 }}, .{});
        try deps.world_blocks.set(world, &.{.{ .position = .{ .x = 40, .y = 65, .z = 6 }, .state = try state.of("minecraft:water[level=0]") }}, .{});
        // Flowing water passes a stair by rather than filling it.
        try deps.world_blocks.set(world, &.{.{ .position = .{ .x = 4, .y = 65, .z = 6 }, .state = try state.of("minecraft:oak_stairs[facing=north,half=bottom,shape=straight,waterlogged=false]") }}, .{});
        return self;
    }
};
