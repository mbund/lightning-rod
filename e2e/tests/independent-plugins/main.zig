//! Plugins add and remove themselves: a server without campfires, campfire recipes, furnace blocks
//! and furnace recipes builds, starts and plays, and nothing else names them.

const e2e = @import("e2e");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Players = @import("players").players.Players;

pub fn main(init: std.process.Init) !void {
    const plugin = lightning_rod.plugin;
    const without = plugin.remove(plugin.remove(plugin.remove(plugin.remove(e2e.profile.plugins(), vanilla.Campfires), vanilla.CampfireRecipes), vanilla.FurnaceBlocks), vanilla.Furnaces);
    const plugins = plugin.replace(without, .{
        plugin.configured(Players, Players.Configuration{ .quick_moves_put_back = false, .render_distance = 2, .spawn = .{ .x = 0.5, .y = 73, .z = 0.5 } }),
        // The fall's damage must hold until the client reads it, so nothing heals it.
        plugin.configured(vanilla.PlayerStates, .{ .gamemode = .survival, .natural_regeneration = false }),
    });
    try e2e.profile.run(init, plugins, .{});
}
