//! Sends falling blocks to the players who track them through the shared entity sync, as
//! ServerEntity does on EntityType.FALLING_BLOCK's interval of twenty ticks. The spawn carries the
//! block, and the data the block it fell from.

const std = @import("std");
const replication = @import("replication");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const Players = @import("players").players.Players;
const FallingBlocks = @import("falling_blocks.zig").FallingBlocks;

const Tracking = replication.tracking.Tracking;
const entity_sync = replication.entity_sync;

/// What vanilla synchronizes for a falling block: Entity's flags and DATA_START_POS.
const FallingData = struct {
    burning: bool = false,
    start: entity_sync.BlockPos = .{ .x = 0, .y = 0, .z = 0 },
};

const Sync = entity_sync.EntitySync(FallingData, FallingBlockReplication);

/// EntityType.FALLING_BLOCK's updateInterval.
const update_interval = 20;

pub const FallingBlockReplication = struct {
    pub const id = "minecraft:falling_block_replication";
    pub const Configuration = struct {
        trace_sends: bool = false,
    };
    pub const Dependencies = struct { falling_blocks: *FallingBlocks, players: *Players, sessions: *sessions.Service, packets: *packets.Packets, tracking: *Tracking };

    deps: Dependencies,
    tracker: Tracking.TrackerId,
    sync: Sync,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*FallingBlockReplication {
        const self = try allocator.create(FallingBlockReplication);
        const owned = deps.falling_blocks.deps.entities;
        self.* = .{ .deps = deps, .tracker = try deps.tracking.register(.{ .kinds = deps.falling_blocks.kinds, .exact = .of(FallingBlocks, deps.falling_blocks) }), .sync = undefined };
        self.sync = try .init(allocator, .{ .trace_sends = config.trace_sends, .visits = true }, .{ .players = deps.players, .sessions = deps.sessions, .packets = deps.packets, .tracking = deps.tracking, .tracker = self.tracker, .pool = &owned.pool, .slots = owned.directory.capacity(), .directory = &owned.directory }, .{
            .kind = self,
            .write_data = writeData,
            .body = body,
            .identity = identity,
            .client = .{ .unpredictable = .{ .update_interval = update_interval } },
        });
        return self;
    }

    pub fn traced(self: *const FallingBlockReplication) u64 {
        return self.sync.traced;
    }

    /// A removed one is let go once no client knows of it, its slot free to be taken again.
    fn release(self: *FallingBlockReplication, slot: u32) !void {
        const owner = self.deps.falling_blocks;
        if (self.deps.tracking.known(slot).any()) return;
        const entry = owner.deps.entities.directory.entry(slot);
        if (owner.falling.slotOf(entry.id) != slot or !owner.falling.ptr(slot).removed) return;
        try self.sync.forget(slot);
        owner.forget(slot);
    }

    pub fn tick(self: *FallingBlockReplication) !void {
        const falling_blocks = self.deps.falling_blocks;
        errdefer self.sync.abandon();
        try self.sync.begin();
        var changes = self.deps.tracking.changesOf(self.tracker);
        while (changes.next()) |change| if (change.gone) {
            try self.sync.gone(change.slot);
            try self.release(change.slot);
        };
        for (falling_blocks.replicated.values()) |slot| self.sync.mark(@intCast(slot));
        falling_blocks.replicated.clear();
        const directory = &falling_blocks.deps.entities.directory;
        var visiting = try self.sync.collect();
        while (visiting.next()) |slot| {
            const entry = directory.entry(slot);
            if (falling_blocks.falling.slotOf(entry.id) != slot) continue;
            const falling = falling_blocks.falling.ptr(slot);
            // Removed: its removal goes with tracking's changes, and the slot once no client has it.
            if (falling.removed) {
                try self.release(slot);
                continue;
            }
            try self.sync.update(slot, .{
                .id = entry.id,
                .impulse = falling.impulse,
                .data = .{ .burning = falling.fire_ticks > 0, .start = .{ .x = falling.start.x, .y = falling.start.y, .z = falling.start.z } },
                .changed = self.deps.tracking.changed(slot) != null,
            });
            falling.impulse = false;
        }
        try self.sync.finish();
    }
};

fn writeData(_: *FallingBlockReplication, entries: *entity_sync.Entries, data: FallingData, changes: Sync.DataChanges) !void {
    if (changes.contains(.burning)) try entries.putByte(0, if (data.burning) 1 else 0);
    if (changes.contains(.start)) try entries.putBlockPos(8, data.start);
}

/// FallingBlockEntity.getAddEntityPacket: the spawn's data is the block, as Block.getId numbers it.
fn identity(self: *FallingBlockReplication, slot: u32) Sync.Identity {
    const state = self.deps.falling_blocks.deps.entities.body(slot).?;
    return .{ .uuid = state.uuid, .entity_type = state.kind, .object_data = .{ .block_state = self.deps.falling_blocks.falling.ptr(slot).state } };
}

/// Where it is, one asleep as far along its path as the ticks since.
fn body(self: *FallingBlockReplication, slot: u32) Sync.Body {
    const now = self.deps.falling_blocks.present(slot) catch unreachable;
    return .{
        .position = now.body.position,
        .velocity = now.body.velocity,
        .yaw = now.body.yaw,
        .pitch = now.body.pitch,
        .on_ground = now.falling.on_ground,
    };
}
