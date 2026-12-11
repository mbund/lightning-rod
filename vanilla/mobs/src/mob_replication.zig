//! Sends mobs to the players who track them, as vanilla's ChunkMap.TrackedEntity and
//! ServerEntity do, through the shared entity sync: mobs say what they synchronize and what each
//! is now. Only mobs with something to send are visited: those that took their full tick or were
//! changed from outside it, those whose audience changed, those owed, and those whose interval
//! falls, an idle one read from its idle group alone.

const std = @import("std");
const entities = @import("entities");
const replication = @import("replication");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const Players = @import("players").players.Players;
const mob_state = @import("mob.zig");
const mobs_module = @import("mobs.zig");
const Mobs = mobs_module.Mobs;
const species_data = @import("species.zig");
const mob_equipment = @import("mob_equipment.zig");
const mob_effects = @import("mob_effects.zig");
const EffectLook = @import("players").player_state.EffectLook;
const item_packets = @import("vanilla_items").item_packets;
const wire = @import("wire_1_21_5");

const Tracking = replication.tracking.Tracking;
const Mob = mob_state.Mob;

/// The data vanilla synchronizes for a mob, in its entries' order: what every animal has, then
/// the entries its species declares, each kept as it differs from the entry's default, so a fresh
/// entity's zero is the species' default too.
const MobData = struct {
    /// Entity's flags: on fire, invisible and glowing.
    flags: u8 = 0,
    air: i32 = 300,
    dying: bool = false,
    ticks_frozen: i32 = 0,
    /// LivingEntity's flags: using an item, and with the off hand.
    living_flags: u8 = 0,
    health: f32 = 1,
    /// What its effects last showed it as, the swirl and its ambience written from them.
    look: u32 = 0,
    /// LivingEntity.DATA_EFFECT_AMBIENCE_ID.
    ambient: bool = false,
    /// Mob's flags: no AI, left handed, aggressive.
    mob_flags: u8 = 0,
    baby: bool = false,
    /// The species' entries, by its declared order.
    first: u8 = 0,
    second: u8 = 0,

    fn of(mobs: *const Mobs, mob: Mob) MobData {
        const effects = mob.part(.effects);
        var own: [2]u8 = .{ 0, 0 };
        const entries = mobs.traits(mob.entity.species).definition.data;
        for (entries, own[0..entries.len]) |entry, *value| value.* = mob.kin.bytes[entry.kin] ^ entry.default;
        return .{
            .flags = @as(u8, @intFromBool(mob.entity.fire_ticks > 0)) | (if (effects) |part| @as(u8, @intFromBool(part.invisible)) << 5 | @as(u8, @intFromBool(part.glowing)) << 6 else 0),
            .look = if (effects) |part| part.look else 0,
            .ambient = if (effects) |part| part.ambient else false,
            .air = mob.living.air_supply,
            .dying = !mob.alive(),
            .ticks_frozen = mob.entity.ticks_frozen,
            .living_flags = mob.combat.living_flags,
            .health = mob.living.health,
            .mob_flags = @as(u8, @intFromBool(mob.control.no_ai)) | @as(u8, @intFromBool(mob.control.left_handed)) << 1 | @as(u8, @intFromBool(mob.combat.aggressive)) << 2,
            .baby = mob.baby(),
            .first = own[0],
            .second = own[1],
        };
    }
};

const entity_sync = replication.entity_sync;
const Sync = entity_sync.EntitySync(MobData, MobReplication);

pub const MobReplication = struct {
    pub const id = "minecraft:mob_replication";
    pub const Configuration = struct {
        /// Keep a hash of every packet queued and of its viewers, for runs to be compared by.
        trace_sends: bool = false,
    };
    pub const Dependencies = struct { mobs: *Mobs, players: *Players, sessions: *sessions.Service, packets: *packets.Packets, tracking: *Tracking };

    deps: Dependencies,
    /// Made once the first species registers, whose interval every one after must share.
    sync: Sync,
    started: bool = false,
    config: Configuration,
    allocator: std.mem.Allocator,
    /// The mob being sent, as its body and identity are read: whole, or an idle cow from its row.
    reading: Reading = .{ .idle = undefined },
    /// What went wrong holding events early, from inside the mobs' tick, told at the next tick.
    failure: ?anyerror = null,
    /// Ticks on which some mob's audience changed, for measuring.
    audience_changes: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*MobReplication {
        const self = try allocator.create(MobReplication);
        self.* = .{
            .deps = deps,
            .sync = undefined,
            .config = config,
            .allocator = allocator,
        };
        deps.mobs.events_full = .{ .context = self, .call = eventsFull };
        try deps.mobs.onSpecies(.{ .context = self, .registered = speciesRegistered });
        return self;
    }

    /// A species registered: its mobs tracked at its range, and sent at its interval, which every
    /// species shares as their entity types say.
    fn speciesRegistered(context: *anyopaque, species: mob_state.Species) !void {
        const self: *MobReplication = @ptrCast(@alignCast(context));
        const deps = self.deps;
        const traits = deps.mobs.traits(species);
        if (traits.definition.data.len > 2) return error.TooManySpeciesEntries;
        if (!self.started) {
            const directory = &deps.mobs.deps.entities.directory;
            self.sync = try .init(self.allocator, .{ .trace_sends = self.config.trace_sends, .visits = true }, .{ .players = deps.players, .sessions = deps.sessions, .packets = deps.packets, .tracking = deps.tracking, .pool = &deps.mobs.deps.entities.pool, .slots = directory.capacity(), .directory = directory }, .{
                .kind = self,
                .write_data = writeData,
                .body = body,
                .identity = identity,
                .equipment = equipment,
                .data_bytes = dataBytes,
                // A client eases a mob toward what it is sent, and its AI is the server's alone.
                .client = .{ .unpredictable = .{ .update_interval = traits.update_interval, .track_deltas = traits.track_deltas } },
            });
            self.started = true;
        }
        const first = deps.mobs.traits(@fromBackingInt(@intCast(0)));
        if (traits.update_interval != first.update_interval or traits.track_deltas != first.track_deltas) return error.MixedMobIntervals;
        try self.sync.track(try deps.tracking.register(.{ .kinds = .of(&.{traits.entity_type}) }));
    }

    /// A running hash of every packet asked to be sent and whom to, when tests trace it.
    pub fn traced(self: *const MobReplication) u64 {
        return self.sync.traced;
    }

    pub fn tick(self: *MobReplication) !void {
        const mobs = self.deps.mobs;
        const tracking = self.deps.tracking;
        if (!self.started) return;
        errdefer self.sync.abandon();
        if (self.failure) |err| return err;
        // What befell mobs goes first, in order, to those who knew them as it did: a death's
        // puff arrives before the removal.
        try self.holdEvents();
        try self.sync.begin();
        for (mobs.replicated.values()) |slot| self.sync.mark(@intCast(slot));
        mobs.replicated.clear();
        var changed = false;
        const directory = &mobs.deps.entities.directory;
        var visiting = try self.sync.collect();
        while (visiting.next()) |index| {
            // A slot let go since it was marked, or another kind's now.
            if (mobs.slotOf(directory.entry(index).id) != index) continue;
            const mob_row = mobs.rows.ref(index);
            const state = mob_row.field("tracking");
            const change = tracking.changed(index);
            if (change != null) changed = true;
            // An idle mob that went through here once since it began idling changes nothing a viewer
            // sees but its head, nor do its viewers change, so it is sent from its idle group alone.
            if (change == null and state.idling and !state.fresh and !tracking.stale(index).any()) {
                self.reading = .{ .idle = mob_row };
                try self.sync.update(index, .{ .id = mob_row.field("entity").id, .data = null, .changed = false });
                continue;
            }
            try self.send(index, change != null);
        }
        try self.sync.finish();
        if (changed) self.audience_changes += 1;
    }

    /// One mob's tick of ChunkMap.TrackedEntity and ServerEntity.
    fn send(self: *MobReplication, index: u32, changed: bool) !void {
        const mobs = self.deps.mobs;
        const mob = try mobs.inSlot(index);
        self.reading = .{ .whole = mob };
        try self.sync.update(index, .{
            .id = mob.entity.id,
            .impulse = mob.entity.has_impulse,
            .hurt_marked = mob.entity.hurt_marked,
            .data = MobData.of(mobs, mob),
            .equipment_changed = mob_equipment.takeChanged(mob),
            .changed = changed,
        });
        mob.entity.has_impulse = false;
        mob.entity.hurt_marked = false;
        // From here an idle mob's idle group alone sends it, on its interval.
        mobs.trackingOf(index).fresh = false;
        if (mob.entity.removed) {
            // Released once no client has it: until then it is visited again each tick.
            if (self.deps.tracking.known(index).any()) return self.sync.mark(index);
            try self.sync.forget(index);
            try mobs.release(@intCast(index));
        }
    }

    /// What befell mobs since the events were last taken, held for those who know each mob now.
    fn holdEvents(self: *MobReplication) !void {
        const mobs = self.deps.mobs;
        for (mobs.takeEvents()) |event| {
            std.debug.assert(mobs.rows.ref(event.slot).field("entity").id == event.id);
            try self.sync.hold(event.slot, switch (event.what) {
                .status => |status| .{ .status = status },
                // Players' network ids are their slots plus one, and the packet adds one more.
                .damage => |dealt| .{ .damage = .{ .type_id = mobs.damageTypeId(dealt.type), .cause = if (dealt.attacker) |slot| @as(i32, @intCast(slot)) + 2 else 0 } },
                .animation => |animation| .{ .animation = animation },
            });
        }
    }

    /// More befell mobs in a tick than the mobs hold: what is held moves to the sync now.
    fn eventsFull(context: *anyopaque) void {
        const self: *MobReplication = @ptrCast(@alignCast(context));
        self.holdEvents() catch |err| {
            self.failure = err;
        };
    }
};

/// How the mob being sent is read: a mob in full, or an idle cow from its idle group alone, on
/// the ground and looking level.
const Reading = union(enum) {
    whole: Mob,
    idle: mobs_module.Table.Ref,
};

/// The entity data packet's entries for a mob. 26.1 put age_locked before the species' own data,
/// which moved it from index 17 to 18.
fn writeData(self: *MobReplication, entries: *entity_sync.Entries, data: MobData, changes: Sync.DataChanges) !void {
    if (changes.contains(.flags)) try entries.putByte(0, @bitCast(data.flags));
    if (changes.contains(.air)) try entries.putInt(1, data.air);
    if (changes.contains(.dying)) try entries.putPose(6, if (data.dying) 7 else 0);
    if (changes.contains(.ticks_frozen)) try entries.putInt(7, data.ticks_frozen);
    if (changes.contains(.living_flags)) try entries.putByte(8, @bitCast(data.living_flags));
    if (changes.contains(.health)) try entries.putFloat(9, data.health);
    if (changes.contains(.look)) {
        // LivingEntity's effect particles, as its effects show now.
        const shown = mob_effects.look(self.deps.mobs, try self.deps.mobs.inSlot(entries.slot));
        try entries.putParticles(&shown);
    }
    if (changes.contains(.ambient)) try entries.putBoolean(11, data.ambient);
    if (changes.contains(.mob_flags)) try entries.putByte(15, @bitCast(data.mob_flags));
    if (changes.contains(.baby)) try entries.putBoolean(16, data.baby);
    // Whose entries they are, by the entity's own species.
    const species = self.deps.mobs.rows.ref(entries.slot).field("entity").species;
    const own = self.deps.mobs.traits(species).definition.data;
    const fields = [2]Sync.DataChanges.Field{ .first, .second };
    const kept = [2]u8{ data.first, data.second };
    for (own, fields[0..own.len], kept[0..own.len]) |entry, field, stored| {
        if (!changes.contains(field)) continue;
        const key = if (entries.protocol >= 775) entry.modern_key else entry.key;
        const value = stored ^ entry.default;
        switch (entry.serializer) {
            .byte => try entries.putByte(key, @bitCast(value)),
            .cow_variant => try entries.putCowVariant(key, value),
        }
    }
}

/// Room for a mob's data: more for one with effects, whose swirl may be long.
fn dataBytes(self: *MobReplication, slot: u32) usize {
    const extras = self.deps.mobs.rows.ref(slot).field("extras").*;
    return if (extras == @import("extras.zig").none) 256 else 256 + EffectLook.max_particle_bytes * @typeInfo(@FieldType(EffectLook, "particles")).array.len + 8;
}

fn identity(self: *MobReplication, _: u32) Sync.Identity {
    return switch (self.reading) {
        .whole => |mob| .{ .uuid = mob.entity.uuid, .entity_type = self.deps.mobs.traits(mob.entity.species).entity_type },
        .idle => |row| .{ .uuid = row.field("entity").uuid, .entity_type = self.deps.mobs.traits(row.field("entity").species).entity_type },
    };
}

fn body(self: *MobReplication, _: u32) Sync.Body {
    return switch (self.reading) {
        .whole => |mob| .{
            .position = mob.motion.position,
            .velocity = mob.motion.velocity,
            .yaw = mob.motion.yaw,
            .pitch = mob.motion.pitch,
            .head_yaw = mob.idle.head_yaw,
            .on_ground = mob.motion.on_ground,
        },
        .idle => |row| .{
            .position = row.field("motion").position,
            .velocity = row.field("motion").velocity,
            .yaw = row.field("motion").yaw,
            .pitch = 0,
            .head_yaw = row.field("idle").head_yaw,
            .on_ground = true,
        },
    };
}

/// What a mob wears and holds, each stack read from the inventories as it is written.
fn equipment(self: *MobReplication, slot: u32) entity_sync.Equipment {
    const mob = self.deps.mobs.inSlot(slot) catch unreachable;
    return .{ .held = mob.gear.held(), .writer = .{ .context = self, .write = writeEquipped } };
}

fn writeEquipped(context: *anyopaque, slot: u32, equipment_slot: u3, destination: wire.OptionalItemStack.Destination, registry: packets.Registry, recipient: ?u128) anyerror!wire.OptionalItemStack.Completion {
    const self: *MobReplication = @ptrCast(@alignCast(context));
    const mobs = self.deps.mobs;
    const mob = try mobs.inSlot(slot);
    const stack = try mob_equipment.stack(mobs, mob, @fromBackingInt(@intCast(equipment_slot)));
    const pinned = if (stack) |held| try mobs.deps.items.acquire(held) else null;
    defer if (pinned) |value| value.release();
    return item_packets.writeSlot(destination, .{ .registry = registry, .items = mobs.deps.items, .stack = stack, .recipient = recipient orelse 0, .view = if (pinned) |value| value.view else null });
}
