const records = @import("records");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Chunks = @import("chunks").Chunks;
const Inventories = @import("inventories").Inventories;
const Players = @import("players").players.Players;
const Reload = @import("reload").Reload;
const Streaming = @import("terrain").streaming.Streaming;
const protocols = @import("protocols");
const sessions = @import("sessions");
const e2e = @import("e2e");

const render_distance = 32;
const player_names = [_][]const u8{ "alice", "bob" };
const bob_initial_x = 8.5;
const bob_resumed_x = 12.5;
const bob_resumed_health = 14;
const progress_ticks = 10;
/// What alice holds as the server reloads, and an effect that outlasts it: minecraft:fire_resistance.
const held_slot = 40;
const held_count = 17;
const effect = 11;

pub fn main(init: std.process.Init) !void {
    const plugins = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.replace(e2e.profile.plugins(), .{
            lightning_rod.plugin.configured(Players, .{ .quick_moves_put_back = false, .render_distance = render_distance }),
            // Health the test sets must hold until it reads it back, so nothing heals it.
            lightning_rod.plugin.configured(vanilla.PlayerStates, .{ .natural_regeneration = false }),
        }),
        lightning_rod.plugin.configured(Probe, .{}),
    });
    try e2e.profile.run(init, plugins, .{ .reload_executable = "/proc/self/exe" });
}

const Probe = struct {
    pub const id = "e2e:reload_world";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        player_states: *vanilla.PlayerStates,
        effects: *vanilla.StatusEffects,
        inventories: *Inventories,
        items: *vanilla.Items,
        streaming: *Streaming,
        chunks: *Chunks,
        reload: *Reload,
        control: *e2e.Control,
        storage: lightning_rod.storage.Space,
        record_workspaces: *records.Workspaces,
        metrics: *lightning_rod.metrics.Registry,
    };
    const Phase = enum { loading, reloading, resumed, complete };
    const Told = struct { handle: sessions.Handle, ticks: u8 = 0 };
    const blocks = [_][]const u8{ "minecraft:gold_block", "minecraft:diamond_block" };
    const saved_bytes = player_names.len * @sizeOf(u128);

    deps: Dependencies,
    phase: Phase = .loading,
    positioned: bool = false,
    ready: u2 = 0,
    /// Players whose client says it has all its terrain, until what the server knows it sent says
    /// so too: that is told once a tick, and a client may answer its last chunk before it is.
    telling: [player_names.len]?Told = @splat(null),
    uuids: [player_names.len]u128 = @splat(0),
    ticks: u64 = 0,
    configuring_ticks: u64 = 0,
    first_players: lightning_rod.metrics.Gauge,
    presence_ticks: lightning_rod.metrics.Counter,
    slow_ticks: lightning_rod.metrics.Counter,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Probe {
        const self = try allocator.create(Probe);
        self.* = .{
            .deps = deps,
            .first_players = try deps.metrics.gauge(.{ .name = "e2e.reload.first_resumed_players", .description = "Players present on the first resumed tick" }),
            .presence_ticks = try deps.metrics.counter(.{ .name = "e2e.reload.presence_ticks", .description = "Resumed ticks with both original players present" }),
            .slow_ticks = try deps.metrics.counter(.{ .name = "e2e.reload.slow_configuration_ticks", .description = "Ticks with the fast client playing and the slow player still configuring" }),
        };
        var saved: [saved_bytes]u8 = undefined;
        if (try records.Value.init(deps.storage, deps.record_workspaces.resources).read(&saved)) |length| {
            if (length != saved.len) return error.InvalidReloadPlayers;
            for (&self.uuids, 0..) |*uuid, index| uuid.* = std.mem.readInt(u128, saved[index * @sizeOf(u128) ..][0..@sizeOf(u128)], .little);
            if (self.uuids[0] == 0 or self.uuids[1] == 0 or self.uuids[0] == self.uuids[1]) return error.InvalidReloadPlayers;
            self.phase = .resumed;
        } else {
            for (blocks, 0..) |block, index| try deps.chunks.setBlock(try deps.players.spawnWorld(), .{ .x = 3 + @as(i32, @intCast(index)), .y = 65, .z = 3 }, @intCast(protocols.registry.blockStateId(block).?));
        }
        deps.control.on(self, message);
        return self;
    }

    fn message(self: *Probe, handle: sessions.Handle, text: []const u8) !e2e.Control.Result {
        if (!std.mem.eql(u8, text, "terrain_ready")) return .unhandled;
        const player = &self.deps.players.records[handle.index];
        if (player.handle == null or !std.meta.eql(player.handle.?, handle)) return error.ReloadUnknownSender;
        const name = player.name[0..player.name_len];
        const index: u1 = if (std.mem.eql(u8, name, player_names[0])) 0 else if (std.mem.eql(u8, name, player_names[1])) 1 else return error.UnexpectedReloadPlayer;
        if (self.ready & (@as(u2, 1) << index) != 0 or self.telling[index] != null) return error.DuplicateReloadReadiness;
        if (self.phase != .loading and self.phase != .resumed) return error.UnexpectedReloadReadiness;
        self.telling[index] = .{ .handle = handle };
        return .handled;
    }

    /// Takes the players whose terrain is told, by what the server knows it sent.
    fn told(self: *Probe) !void {
        for (&self.telling, 0..) |*waiting, index| {
            const pending = waiting.* orelse continue;
            const player = &self.deps.players.records[pending.handle.index];
            if (player.handle == null or !std.meta.eql(player.handle.?, pending.handle)) return error.ReloadLostPlayer;
            // A client tells once it stands where it was sent. The server may not hold it ready yet:
            // a confirm that came after the teleport was sent again is ignored, and the next one
            // is awaited. Its terrain is judged once the server holds it ready.
            if (player.stage != .ready) continue;
            if (!self.terrainSent(pending.handle, player)) {
                if (pending.ticks == 20) return error.ReloadTerrainIncomplete;
                waiting.* = .{ .handle = pending.handle, .ticks = pending.ticks + 1 };
                continue;
            }
            waiting.* = null;
            self.ready |= @as(u2, 1) << @intCast(index);
            if (self.phase != .loading) continue;
            self.uuids[index] = player.uuid;
            if (index == 0) {
                const slot: @import("inventories").Slot = .{ .owner = player.uuid, .index = held_slot };
                const before = try self.deps.inventories.get(slot);
                if (!try self.deps.inventories.set(slot, before.revision, .{ .item = try self.deps.items.define("minecraft:diamond"), .count = held_count })) return error.InventoryConflict;
                if (!try self.deps.effects.add(pending.handle.index, .{ .effect = effect, .duration = 72_000 })) return error.EffectRefused;
            }
            if (self.ready == std.math.maxInt(u2)) {
                self.phase = .reloading;
                try self.deps.reload.stage(id);
            }
        }
    }

    fn terrainSent(self: *Probe, handle: sessions.Handle, player: *const Players.Player) bool {
        const visibility = self.deps.streaming.snapshotVisibility();
        const center = visibility.viewCenter(handle.index);
        for (0..2 * render_distance + 1) |z| for (0..2 * render_distance + 1) |x| {
            const at: Streaming.Position = .{ .x = center.x + @as(i32, @intCast(x)) - render_distance, .z = center.z + @as(i32, @intCast(z)) - render_distance };
            if (!Streaming.Horizon.contains(render_distance, center, at)) continue;
            if (!visibility.visible(handle.index, player, player.world, at.x, at.z)) return false;
        };
        return true;
    }

    pub fn checkpoint(self: *Probe, space: lightning_rod.storage.Space) !void {
        if (self.phase == .loading) return;
        var saved: [saved_bytes]u8 = undefined;
        for (self.uuids, 0..) |uuid, index| std.mem.writeInt(u128, saved[index * @sizeOf(u128) ..][0..@sizeOf(u128)], uuid, .little);
        try records.Value.init(space, self.deps.record_workspaces.resources).write(&saved);
    }

    pub fn tick(self: *Probe) !void {
        if (self.phase == .complete) return;
        try self.told();
        var present: [player_names.len]?*Players.Player = @splat(null);
        var count: usize = 0;
        for (self.deps.players.records) |*player| {
            if (!player.inWorld()) continue;
            count += 1;
            for (player_names, 0..) |name, index| if (std.mem.eql(u8, player.name[0..player.name_len], name)) {
                if (present[index] != null) return error.DuplicateReloadPlayer;
                present[index] = player;
            };
        }
        if (self.phase == .loading) {
            if (!self.positioned) if (present[1]) |bob| {
                if (bob.stage == .ready) {
                    try self.deps.players.teleport(bob, bob.world, .{ .x = bob_initial_x, .y = 65, .z = 0.5 }, .{ .yaw = 0, .pitch = 0 });
                    self.positioned = true;
                }
            };
            return;
        }
        if (self.phase == .reloading) return;
        if (self.ticks == 0) self.first_players.set(count);
        if (count != player_names.len) return error.ReloadLostPlayer;
        for (present, self.uuids) |maybe_player, uuid| {
            const player = maybe_player orelse return error.ReloadLostPlayer;
            if (player.uuid != uuid) return error.ReloadReplacedPlayer;
        }
        const alice = present[0].?;
        const bob = present[1].?;
        const bob_state = self.deps.player_states.of(bob);
        if (self.ticks == 0) {
            if (alice.position.x != 0.5 or bob.position.x != bob_initial_x or alice.world != bob.world) return error.ReloadLostPlayerState;
            const held = (try self.deps.inventories.get(.{ .owner = alice.uuid, .index = held_slot })).stack orelse return error.ReloadLostInventory;
            if (held.count != held_count) return error.ReloadLostInventory;
            if (!self.deps.effects.has(alice.handle.?.index, effect) or self.deps.effects.has(bob.handle.?.index, effect)) return error.ReloadLostEffect;
            for (blocks, 0..) |block, index| {
                if (try (try self.deps.chunks.simulation(1)).getBlock(alice.world, .{ .x = 3 + @as(i32, @intCast(index)), .y = 65, .z = 3 }) != protocols.registry.blockStateId(block).?) return error.ReloadLostWorld;
            }
            bob_state.health = bob_resumed_health;
            try self.deps.players.teleport(bob, bob.world, .{ .x = bob_resumed_x, .y = 65, .z = 0.5 }, .{ .yaw = 0, .pitch = 0 });
        }
        if (bob_state.health != bob_resumed_health or bob.position.x != bob_resumed_x) return error.ReloadRestoredStalePlayer;
        self.ticks += 1;
        self.presence_ticks.add(1);
        if (alice.stage == .ready and bob.configuring) {
            self.configuring_ticks += 1;
            self.slow_ticks.add(1);
            if (self.configuring_ticks == progress_ticks) try self.deps.control.send(alice.handle.?, "simulation_progressed");
        }
        if (self.phase == .resumed and self.ready == std.math.maxInt(u2)) {
            if (self.configuring_ticks < progress_ticks) return error.ReloadWaitedForSlowClient;
            const request = self.deps.reload.latest() orelse return error.ReloadUnavailable;
            if (request.result != .succeeded) return error.ReloadDidNotSucceed;
            var buffer: [128]u8 = undefined;
            try self.deps.control.broadcast(try std.fmt.bufPrint(&buffer, "verified {d} {d}", .{ request.elapsed_ms, self.configuring_ticks }));
            self.phase = .complete;
        }
    }
};
