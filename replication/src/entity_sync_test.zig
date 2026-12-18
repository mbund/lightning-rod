//! A kind its clients step, as an arrow, where the server stops ticking it and starts again.

const std = @import("std");
const entities = @import("entities");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const protocols = packets.protocols;
const Players = @import("players").players.Players;
const Tracking = @import("tracking.zig").Tracking;
const entity_sync = @import("entity_sync.zig");

const Data = struct { burning: bool = false };

/// One entity flying east, its clients stepping it as the server does.
const Arrow = struct {
    const Sync = entity_sync.Sync(Data, Arrow);
    sync: *Sync = undefined,
    body: Sync.Body,

    fn writeData(_: *Arrow, entries: *entity_sync.Entries, data: Data, changes: Sync.DataChanges) !void {
        if (changes.contains(.burning)) try entries.putByte(0, @intFromBool(data.burning));
    }

    fn bodyOf(self: *Arrow, _: u32) Sync.Body {
        return self.body;
    }

    fn identity(_: *Arrow, _: u32) Sync.Identity {
        return .{ .uuid = 1, .entity_type = 0 };
    }

    fn visit(self: *Arrow, slots: []const u32) !void {
        for (slots) |slot| try self.sync.update(slot, .{ .data = null });
    }
};

/// Whether the ground ticks: every column alike.
const Ground = struct {
    ticking: bool = true,

    fn reach(context: *anyopaque, _: entities.Column) entities.Reach {
        const self: *const Ground = @ptrCast(@alignCast(context));
        return if (self.ticking) .simulated else .ordered;
    }
};

/// Packets one tick sent the player: spawns, exact states, and any other.
const Seen = struct { spawns: usize = 0, exact: usize = 0, other: usize = 0 };

test "an entity its clients step sends nothing while it does not tick, and its exact state when it ticks again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const service = try sessions.Service.init(allocator, std.testing.io, undefined, .{ .connections = 1, .page_bytes = 4096, .protocols = &selected });
    const packet_service = try packets.Packets.init(allocator, .{ .sessions = service });
    var records = [_]Players.Player{.{ .handle = .{ .index = 0, .generation = 1 }, .uuid = 1, .protocol = selected[0].number, .name = @splat('a'), .name_len = 1, .stage = .ready, .position = .{ .x = 0, .y = 64, .z = 0 } }};
    service.credit[0].store(@as(u64, 1) << 32 | sessions.Service.active, .release);
    var players: Players = .{
        .deps = .{ .entities = undefined, .sessions = service, .packets = packet_service, .input = undefined, .storage = undefined, .worlds = undefined, .record_workspaces = undefined, .digests = undefined },
        .config = .{ .maximum = 1, .render_distance = 4 },
        .spawn_world = 0,
        .records = &records,
        .dig_handlers = &.{},
    };
    const owned = try entities.Entities.forTests(allocator, std.testing.io, 1024 * entities.pool.page_bytes);
    players.entities = owned;
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    var ground: Ground = .{};
    owned.places.reaching = .{ .context = &ground, .function = Ground.reach };
    const tracking = try Tracking.init(allocator, .{}, .{ .entities = owned, .players = &players });
    const syncs = try entity_sync.EntitySyncs.init(allocator, .{}, .{ .players = &players, .sessions = service, .packets = packet_service, .entities = owned });
    var arrow: Arrow = .{ .body = .{ .position = .{ 8, 70, 8 }, .velocity = .{ 0.25, 0, 0 }, .yaw = 0, .pitch = 0, .on_ground = false } };
    arrow.sync = try Arrow.Sync.register(allocator, syncs, .{
        .kind = &arrow,
        .order = 10,
        .tracking = .{ .kinds = .of(&.{1}), .range = 64 },
        .write_data = Arrow.writeData,
        .body = Arrow.bodyOf,
        .identity = Arrow.identity,
        .client = .{ .simulates = .{} },
        .visit = Arrow.visit,
    });
    const pass = try entity_sync.EntitySyncPass.init(allocator, .{}, .{ .syncs = syncs, .tracking = tracking });
    const id = 1;
    _ = try owned.enter(id, 1);
    try owned.places.insert(id, 0, arrow.body.position, .{ .kind = 1, .half_width = 0.25, .height = 0.5 });
    const column = entities.space.columnOf(0, arrow.body.position);

    const Run = struct {
        players: *Players,
        tracking: *Tracking,
        pass: *entity_sync.EntitySyncPass,
        service: *sessions.Service,
        owned: *entities.Entities,
        arrow: *Arrow,
        ground: *const Ground,

        /// A tick: the arrow moves where it ticks, and what went to the player is counted.
        fn tick(self: @This()) !Seen {
            if (self.ground.ticking) {
                for (&self.arrow.body.position, self.arrow.body.velocity) |*axis, step| axis.* += step;
                try self.owned.places.moveById(id, 0, self.arrow.body.position);
            }
            try self.players.rebuildIndexes();
            try self.tracking.tick();
            try self.pass.tick();
            const Client = protocols.implementations[0].Protocol.play.toClient;
            var seen: Seen = .{};
            while (self.service.take()) |packet| {
                var pieces = sessions.Pieces.ofBytes(packet.bytes, packet.meta.pieces);
                while (pieces.next()) |bytes| {
                    const packet_id = (try Client.readHeader(bytes)).id;
                    if (packet_id == Client.packetId(.add_entity)) {
                        seen.spawns += 1;
                    } else if (packet_id == Client.packetId(.teleport_entity)) {
                        seen.exact += 1;
                    } else if (packet_id != Client.packetId(.bundle_delimiter)) seen.other += 1;
                }
            }
            return seen;
        }

        fn ticks(self: @This(), count: usize) !Seen {
            var total: Seen = .{};
            for (0..count) |_| {
                const seen = try self.tick();
                total.spawns += seen.spawns;
                total.exact += seen.exact;
                total.other += seen.other;
            }
            return total;
        }
    };
    const run: Run = .{ .players = &players, .tracking = tracking, .pass = pass, .service = service, .owned = owned, .arrow = &arrow, .ground = &ground };

    // Ticking, it is spawned, and its clients step it as the server does.
    try std.testing.expectEqual(Seen{ .spawns = 1 }, try run.ticks(8));
    // Frozen a while, then past its backstop: nothing goes, as its clients step it on alone.
    // Ticking again, its exact state goes once, and nothing after.
    for ([_]usize{ 100, 500 }) |frozen| {
        ground.ticking = false;
        try owned.places.simulateColumns(&.{column}, false);
        try std.testing.expectEqual(Seen{}, try run.ticks(frozen));
        ground.ticking = true;
        try owned.places.simulateColumns(&.{column}, true);
        try std.testing.expectEqual(Seen{ .exact = 1 }, try run.tick());
        try std.testing.expectEqual(Seen{}, try run.ticks(8));
    }
}
