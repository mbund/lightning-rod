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

/// Gives each player stone and an appetite, then two seconds later drops it from a great height.
const Probe = struct {
    pub const id = "e2e:respawn";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        player_states: *vanilla.PlayerStates,
        damage: *vanilla.PlayerDamage,
        menus: *vanilla.PlayerInventory,
        sessions: *sessions.Service,
    };
    const Victim = struct { generation: u32 = 0, given: u32 = 0, killed: bool = false };
    deps: Dependencies,
    victims: []Victim,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Probe {
        const victims = try allocator.alloc(Victim, deps.players.records.len);
        @memset(victims, .{});
        const self = try allocator.create(Probe);
        self.* = .{ .deps = deps, .victims = victims };
        return self;
    }

    pub fn tick(self: *Probe) !void {
        // A reload's joins are the same players, already dead once.
        for (self.deps.sessions.input_events) |event| {
            if (event == .joined and event.joined.cause == .reload) self.victims[event.joined.handle.index] = .{ .generation = event.joined.handle.generation, .killed = true };
        }

        for (self.deps.players.records, self.victims, 0..) |*player, *victim, slot| {
            const handle = player.handle orelse continue;
            if (player.stage != .ready or !player.loaded) continue;
            if (victim.generation != handle.generation) victim.* = .{ .generation = handle.generation };
            if (victim.killed) continue;
            if (victim.given == 0) {
                if (!try self.deps.menus.give(slot, "minecraft:stone", 5)) return error.NoRoom;
                self.deps.player_states.of(player).food = .{ .level = 5, .saturation = 0 };
            }
            victim.given += 1;
            if (victim.given < 40) continue;
            _ = try self.deps.damage.hurt(slot, .{ .type = .fall, .fall_distance = 30 }, 1000);
            victim.killed = true;
        }
    }
};
