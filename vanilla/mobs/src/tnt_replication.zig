//! Sends primed TNT to the players who track it through the shared entity sync, as ServerEntity
//! does on EntityType.TNT's interval of ten ticks: its fuse goes as it burns down.

const std = @import("std");
const replication = @import("replication");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const Players = @import("players").players.Players;
const Tnt = @import("tnt.zig").Tnt;
const tnt_module = @import("tnt.zig");

const Tracking = replication.tracking.Tracking;
const entity_sync = replication.entity_sync;

/// What vanilla synchronizes for primed TNT that changes: Entity's flags and PrimedTnt's fuse.
/// Its block state stays TNT's, as nothing here sets another.
const TntData = struct {
    burning: bool = false,
    fuse: i32 = tnt_module.default_fuse,
};

const Sync = entity_sync.EntitySync(TntData, TntReplication);

/// EntityType.TNT's updateInterval.
const update_interval = 10;

pub const TntReplication = struct {
    pub const id = "minecraft:tnt_replication";
    pub const Configuration = struct {
        trace_sends: bool = false,
    };
    pub const Dependencies = struct { tnt: *Tnt, players: *Players, sessions: *sessions.Service, packets: *packets.Packets, tracking: *Tracking };

    deps: Dependencies,
    tracker: Tracking.TrackerId,
    sync: Sync,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*TntReplication {
        const self = try allocator.create(TntReplication);
        const owned = deps.tnt.deps.entities;
        self.* = .{ .deps = deps, .tracker = try deps.tracking.register(.{ .kinds = deps.tnt.kinds }), .sync = undefined };
        self.sync = try .init(allocator, .{ .trace_sends = config.trace_sends, .visits = true }, .{ .players = deps.players, .sessions = deps.sessions, .packets = deps.packets, .tracking = deps.tracking, .tracker = self.tracker, .pool = &owned.pool, .slots = owned.directory.capacity(), .directory = &owned.directory }, .{
            .kind = self,
            .write_data = writeData,
            .body = body,
            .identity = identity,
            .client = .{ .unpredictable = .{ .update_interval = update_interval } },
        });
        return self;
    }

    pub fn traced(self: *const TntReplication) u64 {
        return self.sync.traced;
    }

    /// A removed one is let go once no client knows of it, its slot free to be taken again.
    fn release(self: *TntReplication, slot: u32) !void {
        const owner = self.deps.tnt;
        if (self.deps.tracking.known(slot).any()) return;
        const entry = owner.deps.entities.directory.entry(slot);
        if (owner.primed.slotOf(entry.id) != slot or !owner.primed.ptr(slot).removed) return;
        try self.sync.forget(slot);
        owner.forget(slot);
    }

    pub fn tick(self: *TntReplication) !void {
        const tnt = self.deps.tnt;
        errdefer self.sync.abandon();
        try self.sync.begin();
        var changes = self.deps.tracking.changesOf(self.tracker);
        while (changes.next()) |change| if (change.gone) {
            try self.sync.gone(change.slot);
            try self.release(change.slot);
        };
        for (tnt.replicated.values()) |slot| self.sync.mark(@intCast(slot));
        tnt.replicated.clear();
        const directory = &tnt.deps.entities.directory;
        var visiting = try self.sync.collect();
        while (visiting.next()) |slot| {
            const entry = directory.entry(slot);
            if (tnt.primed.slotOf(entry.id) != slot) continue;
            const primed = tnt.primed.ptr(slot);
            // Removed: its removal goes with tracking's changes, and the slot once no client has it.
            if (primed.removed) {
                try self.release(slot);
                continue;
            }
            try self.sync.update(slot, .{
                .id = entry.id,
                .impulse = primed.impulse,
                .data = .{ .burning = primed.fire_ticks > 0, .fuse = primed.fuse },
                .changed = self.deps.tracking.changed(slot) != null,
            });
            primed.impulse = false;
        }
        try self.sync.finish();
    }
};

fn writeData(_: *TntReplication, entries: *entity_sync.Entries, data: TntData, changes: Sync.DataChanges) !void {
    if (changes.contains(.burning)) try entries.putByte(0, if (data.burning) 1 else 0);
    if (changes.contains(.fuse)) try entries.putInt(8, data.fuse);
}

fn identity(self: *TntReplication, slot: u32) Sync.Identity {
    const state = self.deps.tnt.deps.entities.body(slot).?;
    return .{ .uuid = state.uuid, .entity_type = state.kind };
}

fn body(self: *TntReplication, slot: u32) Sync.Body {
    const state = self.deps.tnt.deps.entities.body(slot).?;
    return .{
        .position = state.position,
        .velocity = state.velocity,
        .yaw = state.yaw,
        .pitch = state.pitch,
        .on_ground = self.deps.tnt.primed.ptr(slot).on_ground,
    };
}
