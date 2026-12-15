const records = @import("records");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Players = @import("players").players.Players;
const Reload = @import("reload").Reload;
const e2e = @import("e2e");
const sessions = @import("sessions");

pub fn main(init: std.process.Init) !void {
    const plugins = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.replace(e2e.profile.plugins(), .{ lightning_rod.plugin.configured(Players, .{ .quick_moves_put_back = false, .maximum = 2, .render_distance = 2 }), lightning_rod.plugin.configured(vanilla.PlayerStates, .{ .gamemode = .survival, .natural_regeneration = false }) }),
        lightning_rod.plugin.configured(Probe, .{}),
    });
    try e2e.profile.run(init, plugins, .{ .reload_executable = "/proc/self/exe" });
}

const Probe = struct {
    pub const id = "e2e:reload_progress";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        player_states: *vanilla.PlayerStates,
        control: *e2e.Control,
        reload: *Reload,
        storage: lightning_rod.storage.Space,
        record_workspaces: *records.Workspaces,
    };
    const Phase = enum { waiting, restored, configuring, progressing, released };
    const Round = struct { health: f32, x: f64 };
    const rounds = [_]Round{ .{ .health = 10, .x = 5.5 }, .{ .health = 7, .x = 8.5 } };
    const progress_ticks = 10;
    deps: Dependencies,
    phase: Phase = .waiting,
    ready: u2 = 0,
    round: u8 = 0,
    ticks: u8 = 0,
    bob: ?sessions.Handle = null,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Probe {
        const self = try allocator.create(Probe);
        self.* = .{ .deps = deps };
        var saved: [1]u8 = undefined;
        if (try records.Value.init(deps.storage, deps.record_workspaces.resources).read(&saved)) |length| {
            if (length != 1 or saved[0] > 2) return error.InvalidReloadRound;
            self.round = saved[0];
            self.phase = .restored;
        }
        deps.control.on(self, message);
        return self;
    }

    fn message(self: *Probe, handle: sessions.Handle, text: []const u8) !e2e.Control.Result {
        if (std.mem.eql(u8, text, "reload_configuring")) {
            if (self.round != 1 or self.phase != .released) return error.UnexpectedReloadRound;
            self.round = 2;
            try self.deps.reload.stage("e2e:reload_progress");
            return .handled;
        }
        if (!std.mem.eql(u8, text, "ready")) return .unhandled;
        const player = self.deps.players.records[handle.index];
        if (self.phase == .waiting) {
            self.ready |= @as(u2, 1) << @as(u1, @intCast(handle.index));
            if (self.ready == 3) {
                self.round = 1;
                try self.deps.reload.stage("e2e:reload_progress");
            }
        } else if (std.mem.eql(u8, player.name[0..player.name_len], "bob")) {
            if (self.phase != .configuring) return error.UnexpectedReloadProgress;
            self.bob = handle;
            self.phase = .progressing;
        }
        return .handled;
    }

    pub fn checkpoint(self: *Probe, space: lightning_rod.storage.Space) !void {
        try records.Value.init(space, self.deps.record_workspaces.resources).write(&.{self.round});
    }

    pub fn tick(self: *Probe) !void {
        if (self.phase == .waiting or self.phase == .released) return;
        var count: usize = 0;
        var alice: ?*Players.Player = null;
        for (self.deps.players.records) |*player| {
            if (player.handle == null) continue;
            count += 1;
            if (std.mem.eql(u8, player.name[0..player.name_len], "alice")) alice = player;
        }
        if (count != 2 or alice == null or !alice.?.configuring or !alice.?.inWorld()) return error.ReloadLostPlayer;
        const player = alice.?;
        const state = self.deps.player_states.of(player);
        const expected = rounds[self.round - 1];
        if (self.phase == .restored) {
            state.health = expected.health;
            try self.deps.players.teleport(player, player.world, .{ .x = expected.x, .y = 65, .z = 0.5 }, .{ .yaw = 0, .pitch = 0 });
            self.phase = .configuring;
        }
        if (state.health != expected.health or player.position.x != expected.x) return error.ReloadRestoredStalePlayer;
        if (self.phase == .progressing) {
            self.ticks += 1;
            if (self.ticks == progress_ticks) {
                try self.deps.control.send(self.bob.?, if (self.round == 1) "ack_progressed" else "configuration_progressed");
                self.phase = .released;
            }
        }
    }
};
