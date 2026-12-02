const e2e = @import("e2e");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Players = @import("players").players.Players;
const sessions = @import("sessions");

pub fn main(init: std.process.Init) !void {
    const plugins = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.replace(e2e.profile.plugins(), .{
            lightning_rod.plugin.configured(Players, Players.Configuration{ .quick_moves_put_back = false, .render_distance = 2 }),
            lightning_rod.plugin.configured(vanilla.PlayerStates, .{ .gamemode = .survival }),
        }),
        lightning_rod.plugin.configured(Probe, .{}),
    });
    try e2e.profile.run(init, plugins, .{});
}

const Probe = struct {
    pub const id = "e2e:respawn";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        player_states: *vanilla.PlayerStates,
        sessions: *sessions.Service,
    };
    deps: Dependencies,
    killed: []u32,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Probe {
        const killed = try allocator.alloc(u32, deps.players.records.len);
        @memset(killed, 0);
        const self = try allocator.create(Probe);
        self.* = .{ .deps = deps, .killed = killed };
        return self;
    }

    pub fn tick(self: *Probe) !void {
        for (self.deps.sessions.input_events) |event| {
            if (event == .joined and event.joined.cause == .reload) self.killed[event.joined.handle.index] = event.joined.handle.generation;
        }

        for (self.deps.players.records, self.killed) |*player, *killed| {
            const handle = player.handle orelse continue;
            if (player.stage != .ready or !player.loaded or killed.* == handle.generation) continue;
            self.deps.player_states.of(player).health = 0;
            killed.* = handle.generation;
        }
    }
};
