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

/// A stream in a trench one block wide, cut into the flat world's grass at z 8: a source at x 4
/// flowing east to a pit seven deep at x 12. A cow and a dropped stone go into the stream once
/// the player is in. Neither gets into the pit unless the current carries it there: a cow does
/// not walk down more than three blocks, and an item does not move by itself.
const Scene = struct {
    pub const id = "e2e:water_currents_scene";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        world_blocks: *vanilla.WorldBlocks,
        worlds: *vanilla.VanillaWorlds,
        players: *Players,
        mobs: *vanilla.Mobs,
        cow: *vanilla.Cow,
        dropped: *vanilla.ItemEntities,
        items: *vanilla.Items,
    };

    deps: Dependencies,
    placed: bool = false,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Scene {
        const self = try allocator.create(Scene);
        self.* = .{ .deps = deps };
        const world = deps.worlds.overworld;
        for (4..12) |x| try deps.world_blocks.set(world, &.{.{ .position = .{ .x = @intCast(x), .y = 64, .z = 8 }, .state = 0 }}, .{});
        for (58..65) |y| try deps.world_blocks.set(world, &.{.{ .position = .{ .x = 12, .y = @intCast(y), .z = 8 }, .state = 0 }}, .{});
        try deps.world_blocks.set(world, &.{.{ .position = .{ .x = 4, .y = 64, .z = 8 }, .state = @intCast(protocols.registry.blockStateId("minecraft:water[level=0]") orelse return error.UnknownBlockState) }}, .{});
        // Walled in, as a cow strolls up out of a trench a block deep.
        const stone: u16 = protocols.registry.block_stone_default_state;
        for (3..14) |x| for (65..67) |y| {
            for ([_]i32{ 7, 9 }) |z| try deps.world_blocks.set(world, &.{.{ .position = .{ .x = @intCast(x), .y = @intCast(y), .z = z }, .state = stone }}, .{});
            if (x == 3 or x == 13) try deps.world_blocks.set(world, &.{.{ .position = .{ .x = @intCast(x), .y = @intCast(y), .z = 8 }, .state = stone }}, .{});
        };
        return self;
    }

    pub fn tick(self: *Scene) !void {
        if (self.placed) return;
        const ready = for (self.deps.players.activeSlots()) |index| {
            if (self.deps.players.records[index].stage == .ready) break true;
        } else false;
        if (!ready) return;
        self.placed = true;
        const world = self.deps.worlds.overworld;
        _ = try self.deps.mobs.spawn(.{ .species = self.deps.cow.species, .world = world, .position = .{ 6.5, 64, 8.5 }, .yaw = -90 });
        _ = try self.deps.dropped.create(world, .{ 5.5, 64.5, 8.5 }, .{ 0, 0, 0 }, .{ .item = try self.deps.items.define("minecraft:stone"), .count = 1 });
    }
};
