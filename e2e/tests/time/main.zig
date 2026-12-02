const e2e = @import("e2e");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Operators = @import("commands").operators.Operators;
const Players = @import("players").players.Players;

pub fn main(init: std.process.Init) !void {
    const operators = e2e.profile.aliceOperator();
    const plugins = lightning_rod.plugin.replace(e2e.profile.plugins(), .{
        lightning_rod.plugin.configured(Players, .{ .quick_moves_put_back = false, .maximum = 2, .render_distance = 2 }),
        lightning_rod.plugin.configured(Operators, .{ .operators = &operators }),
        lightning_rod.plugin.configured(vanilla.Time, .{ .daylight_cycle = false }),
    });
    try e2e.profile.run(init, plugins, .{ .plaintext = true, .reload_executable = "/proc/self/exe" });
}
