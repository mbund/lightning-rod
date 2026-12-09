const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Inventories = @import("inventories").Inventories;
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

/// A stone floor with a ring of white wool two high round the place alice lights, and what she
/// lights, places and cooks with in her hotbar.
const Probe = struct {
    pub const id = "e2e:fire";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        menus: *vanilla.PlayerInventory,
        inventories: *Inventories,
        items: *vanilla.Items,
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

    fn setup(self: *Probe, handle: sessions.Handle) !void {
        const player = &self.deps.players.records[handle.index];
        const world = player.world;
        const stone: u16 = @intCast(protocols.registry.block_stone_default_state);
        const wool: u16 = @intCast(protocols.registry.blockStateId("minecraft:white_wool") orelse return error.UnknownBlockState);
        var edits: [15 * 10 + 16]vanilla.BlockEdit = undefined;
        var count: usize = 0;
        for (0..15) |x| for (0..10) |z| {
            edits[count] = .{ .position = .{ .x = @intCast(x), .y = 64, .z = @intCast(z) }, .state = stone };
            count += 1;
        };
        for (65..67) |y| for (9..12) |x| for (3..6) |z| {
            if (x == 10 and z == 4) continue;
            edits[count] = .{ .position = .{ .x = @intCast(x), .y = @intCast(y), .z = @intCast(z) }, .state = wool };
            count += 1;
        };
        std.debug.assert(count == edits.len);
        try self.deps.world_blocks.set(world, &edits, .{});
        try self.deps.players.teleport(player, world, .{ .x = 6.5, .y = 65, .z = 6.5 }, .{ .yaw = 180, .pitch = 0 });
        const Spec = struct { slot: u16, name: []const u8 };
        for ([_]Spec{
            .{ .slot = 36, .name = "minecraft:flint_and_steel" },
            .{ .slot = 37, .name = "minecraft:candle" },
            .{ .slot = 38, .name = "minecraft:campfire" },
            .{ .slot = 39, .name = "minecraft:beef" },
        }) |spec| {
            const value = try self.deps.inventories.get(.{ .owner = player.uuid, .index = spec.slot });
            const committed = try self.deps.inventories.set(.{ .owner = player.uuid, .index = spec.slot }, value.revision, .{ .item = try self.deps.items.define(spec.name), .count = 1 });
            std.debug.assert(committed);
        }
        self.deps.menus.changed(handle.index);
    }
};
