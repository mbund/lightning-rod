//! Many players at once with their chunks streamed, standing, walking or building: what each timer
//! of the server takes a tick, on average and in its worst one. Ticks come twenty a second and
//! terrain has what they leave of the time, as in a server.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const game_data = @import("game_data");
const Players = @import("players").players.Players;
const server_module = @import("simulation_fuzz").server;
const Server = server_module.Server;
const Protocol = server_module.Protocol;
const Snapshot = lightning_rod.metrics.Snapshot;

const tick_ns = 50 * std.time.ns_per_ms;
/// Vanilla's walking speed, in blocks a tick.
const walking = 4.317 / 20.0;
/// Ticks without a column sent before everybody has theirs.
const quiet_ticks = 100;

pub const Options = struct {
    ticks: usize,
    /// Blocks between neighbours on a square grid.
    spacing: usize,
    walk: bool,
    /// Ticks between one player's edits, none with zero.
    build_interval: usize,
};

/// Everybody places a block ahead and takes it away again on their next edit, in their own turn as
/// one whose packets came does. An equal share of them edits each tick.
const Builders = struct {
    players: *Players,
    blocks: *vanilla.WorldBlocks,
    interval: usize = 0,
    turns: usize = 0,
    edits: usize = 0,
    placed: []?@import("chunks").Position,

    fn build(self: *Builders, slots: []const usize) !void {
        if (self.interval == 0) return;
        for (slots) |slot| {
            self.turns += @intFromBool(slot == 0);
            if ((self.turns + slot) % self.interval != 0) continue;
            const player = &self.players.records[slot];
            const at = self.placed[slot] orelse @import("chunks").Position{ .x = @as(i32, @intFromFloat(@floor(player.position.x))) + 3, .y = @intFromFloat(@floor(player.position.y)), .z = @intFromFloat(@floor(player.position.z)) };
            const taken = self.placed[slot] != null;
            self.placed[slot] = if (taken) null else at;
            try self.blocks.set(player.world, &.{.{ .position = at, .state = if (taken) game_data.registry.block_air_default_state else game_data.registry.block_stone_default_state }}, .{});
            self.edits += 1;
        }
    }
};

pub fn run(allocator: std.mem.Allocator, server: *Server, count: usize, options: Options, writer: *std.Io.Writer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const simulation = server.simulation;
    const players = simulation.get(Players);
    const side = std.math.sqrt(count -| 1) + 1;
    const starts = try arena.alloc(f64, count);
    for (players.records[0..count], starts, 0..) |*player, *start, index| {
        // Neighbours stand on different blocks of their columns, so they don't all cross at once.
        player.position.x = @floatFromInt(index % side * options.spacing + index * 7 % 16);
        player.position.z = @floatFromInt(index / side * options.spacing + 8);
        start.* = player.position.x;
    }
    try players.rebuildIndexes();
    var builders: Builders = .{ .players = players, .blocks = simulation.get(vanilla.WorldBlocks), .placed = try arena.alloc(?@import("chunks").Position, count) };
    @memset(builders.placed, null);
    try simulation.get(vanilla.PlayerTicks).on(.connection, .init(Builders, &builders, Builders.build));

    var packets: u64 = 0;
    var recipients: u64 = 0;
    var tick_time: u64 = 0;
    const before = try arena.alloc(Snapshot, simulation.metrics.count);
    const after = try arena.alloc(Snapshot, simulation.metrics.count);
    var quiet: usize = 0;
    var sent: u64 = 0;
    var settling: usize = 0;
    while (quiet < quiet_ticks) : (settling += 1) {
        if (settling == 20_000) return error.NeverSettled;
        try server_module.advance(simulation, server.service, server.handles, server.payloads[0], .idle, &packets, &recipients, &tick_time);
        while (try progress(server)) {}
        try server.io.sleep(.fromMilliseconds(1), .awake);
        const now = columnsSent(simulation.metrics.snapshot(after));
        quiet = if (now == sent) quiet + 1 else 0;
        sent = now;
    }

    builders.interval = options.build_interval;
    const ticks = try arena.alloc(u64, options.ticks);
    const worst = try arena.alloc(u64, simulation.metrics.count);
    @memset(worst, 0);
    const last = try arena.alloc(Snapshot, simulation.metrics.count);
    @memcpy(before, simulation.metrics.snapshot(after));
    @memcpy(last, before);
    var late: usize = 0;
    for (ticks, 0..) |*tick, number| {
        const began = now_ns(server.io);
        if (options.walk) for (starts, 0..) |start, index| {
            const position = players.records[index].position;
            const packet = try Protocol.play.toServer.write(&server.buffers[number % 2][index]).move_player_pos_rot();
            const x = try packet.x(start + walking * @as(f64, @floatFromInt(number + 1)));
            const y = try x.y(position.y);
            const z = try y.z(position.z);
            const yaw = try z.yRot(-90);
            const pitch = try yaw.xRot(0);
            server.payloads[number % 2][index][0] = (try pitch.value(.{ .onGround = true, .horizontalCollision = false })).finish();
        };
        tick_time = 0;
        server_module.terrain_time = 0;
        try server_module.advance(simulation, server.service, server.handles, server.payloads[number % 2], if (options.walk) .moving else .idle, &packets, &recipients, &tick_time);
        tick.* = tick_time - server_module.terrain_time;
        // Until the next tick is due, terrain works, and is late if one of its passes outlasts it.
        while (now_ns(server.io) - began < tick_ns) if (!try progress(server)) try server.io.sleep(.fromMicroseconds(200), .awake);
        late += @intFromBool(now_ns(server.io) - began > tick_ns + tick_ns / 10);
        for (simulation.metrics.snapshot(after), last, worst) |now, was, *most| {
            const spent = if (now.kind == .timer) now.total - was.total else now.value -% was.value;
            most.* = @max(most.*, spent);
        }
        @memcpy(last, after);
    }

    const per: f64 = @floatFromInt(options.ticks);
    var total: u64 = 0;
    for (ticks) |tick| total += tick;
    std.mem.sort(u64, ticks, {}, std.sort.asc(u64));
    try writer.print("crowd players={d} spacing={d} walk={any} build_interval={d} ticks={d} columns_to_settle={d} edits={d} late_ticks={d}\n", .{ count, options.spacing, options.walk, options.build_interval, options.ticks, sent, builders.edits, late });
    try writer.print("tick us average={d:.1} median={d:.1} p99={d:.1} worst={d:.1}\n", .{ @as(f64, @floatFromInt(total)) / per / 1000, micros(ticks[ticks.len / 2]), micros(ticks[ticks.len * 99 / 100]), micros(ticks[ticks.len - 1]) });
    for (last, before, worst) |now, was, most| {
        if (most == 0) continue;
        switch (now.kind) {
            .timer => try writer.print("  {s: <48} us average={d: >10.1} worst={d: >10.1}\n", .{ now.name, micros(now.total - was.total) / per, micros(most) }),
            .counter => try writer.print("  {s: <48}    average={d: >10.2} worst={d: >10}\n", .{ now.name, @as(f64, @floatFromInt(now.value - was.value)) / per, most }),
            else => {},
        }
    }
    try writer.flush();
    builders.interval = 0;
}

/// A pass of terrain. Whether any of it did something.
fn progress(server: *Server) !bool {
    var progressed = false;
    for (std.enums.values(@import("terrain").terrain.Terrain.Step)[1..]) |step| progressed = try server.terrain.step(step) or progressed;
    return progressed;
}

/// Columns sent, a player each.
fn columnsSent(snapshots: []const Snapshot) u64 {
    for (snapshots) |snapshot| if (std.mem.eql(u8, snapshot.name, "streaming.columns") or std.mem.eql(u8, snapshot.name, "streaming.delivery.new_columns")) return snapshot.value;
    unreachable;
}

fn micros(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1000;
}

fn now_ns(io: std.Io) i96 {
    return std.Io.Clock.now(.awake, io).nanoseconds;
}
