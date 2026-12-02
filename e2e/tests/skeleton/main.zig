const e2e = @import("e2e");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Players = @import("players").players.Players;
const Operators = @import("commands").operators.Operators;

pub fn main(init: std.process.Init) !void {
    // Alice may change her game mode and the time, to be shot at night and see the sun burn.
    const operators = e2e.profile.aliceOperator();
    const plugins = lightning_rod.plugin.replace(e2e.profile.plugins(), .{
        lightning_rod.plugin.configured(Players, .{ .quick_moves_put_back = false, .maximum = 1, .render_distance = 2 }),
        lightning_rod.plugin.configured(Operators, Operators.Configuration{ .operators = &operators }),
        // Midnight, when the undead walk unburnt.
        lightning_rod.plugin.configured(vanilla.Time, vanilla.Time.Configuration{ .day_time = 18000, .daylight_cycle = false }),
    });
    try e2e.profile.run(init, plugins, .{ .plaintext = true });
}
