//! Vanilla's ServerEntity, once, for every kind: what clients that track an entity were last
//! sent of it, and every tick what changed since. A kind says what its entities synchronize, as
//! its Data and how each entry is written, what one is now, and how its clients move it between
//! what they are sent. This sends its spawns and removals as tracking asks, the whole of it to
//! whoever missed some, and what befell it before it goes; and its movement by how its clients
//! move it. Clients that cannot be predicted are sent it as ServerEntity.sendChanges sends it.
//! Clients that step it themselves are held to models of what they computed, and sent the
//! cheapest correction only where one would look apart from it.
//!
//! What clients that step an entity have is exact wherever the server ticks it. Where it does not,
//! as past the simulation distance, nothing of how it moves is sent, as vanilla sends nothing past
//! the entity ticking range, and its clients step it on alone: what they have is not known, and when
//! it ticks again every viewer is sent its exact state.

const std = @import("std");
const entities = @import("entities");
const lightning_rod = @import("lightning_rod");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const protocols = @import("minecraft_packets").protocols;
const support = @import("protocol_support");
const wire = @import("wire_1_21_5");
const packed_wire = @import("wire_1_21_9");
const wire_26_3 = @import("wire_26_3");
const Players = @import("players").players.Players;
const EffectLook = @import("players").player_state.EffectLook;
const Tracking = @import("tracking.zig").Tracking;
const delivery_module = @import("delivery.zig");
const models_module = @import("models.zig");

const Delivery = delivery_module.Delivery;
const Visit = @import("visit.zig").Visit;
pub const Models = models_module.Models;
pub const Model = models_module.Model;
pub const Classes = models_module.Classes;
const Drift = models_module.Drift;
const IndexSet = lightning_rod.system.IndexSet;

const none = std.math.maxInt(u32);
/// The most slots a kind is handed to visit at once.
pub const max_batch = 16;
/// Turns of the wheel entities are due on: more than the longest update interval.
const wheel_ticks = 64;
/// The most ticks an entity its clients step and that moves goes without being put right for
/// every viewer.
const backstop_ticks = 400;
/// How near the entity a model must be on every axis for its clients to be put right by its
/// motion alone.
const motion_reach = 1.0 / 4096.0;
const bit_sets = lightning_rod.system.bit_sets;
const assert = std.debug.assert;

/// How a kind's clients move its entities between what they are sent.
pub const Client = union(enum) {
    /// Clients step it themselves every tick, as an item or an arrow. It is sent only where a
    /// class of them would look apart from it, as their models say, and only while the server
    /// ticks it: once it ticks again after a pause, every viewer is sent its exact state.
    simulates: Simulation,
    /// What clients make of it cannot be worked out here: mobs (their AI), players (their input),
    /// orbs (they ease toward what they are sent and chase their client's view of the nearest
    /// player). It goes on ServerEntity's schedule.
    unpredictable: Unpredictable,
};

pub const Simulation = struct {
    /// Where clients step it otherwise than the server does: its models, which its kind steps.
    /// Null where they step it as the server does, its spawn's rounded velocity all they differ
    /// by, which keeps them well within the tolerance for as long as the backstop lets it go.
    models: ?Models.Configuration = null,
};

pub const Unpredictable = struct {
    /// EntityType.updateInterval: how often it is looked at, as ServerEntity is.
    update_interval: u32,
    /// EntityType.trackDeltas: its velocity goes whenever it changes.
    track_deltas: bool = true,
};

/// How each protocol rounds the velocity its spawn and motion packets carry, as the writers this
/// sends them by choose for it: a short of eighths of a thousandth, or a packed vector from 1.21.9.
const Rounding = enum(u8) { short, packed_vector };

const roundings: Models.Roundings = .{ .count = @typeInfo(Rounding).@"enum".field_names.len, .of = roundingOf };

pub fn roundingOf(protocol: i32) u8 {
    inline for (protocols.implementations) |Version| {
        const spawn = comptime sessions.packet_api.select(Version, .{ spawnLegacy, spawnPacked });
        const motion = comptime sessions.packet_api.select(Version, .{ writeVelocityLegacy, writeVelocityPacked });
        comptime assert(spawn == motion);
        if (Version.protocol_number == protocol) return spawn;
    }
    unreachable;
}

/// The velocity a client of a rounding is given when sent `velocity`.
fn rounded(rounding: u8, velocity: [3]f64) [3]f64 {
    switch (@as(Rounding, @fromBackingInt(@intCast(rounding)))) {
        .short => return .{ @as(f64, @floatFromInt(shortVelocity(velocity[0]))) / 8000.0, @as(f64, @floatFromInt(shortVelocity(velocity[1]))) / 8000.0, @as(f64, @floatFromInt(shortVelocity(velocity[2]))) / 8000.0 },
        .packed_vector => {
            var buffer: [16]u8 = undefined;
            const rest = support.write_lpVec3(&buffer, .{ .x = velocity[0], .y = velocity[1], .z = velocity[2] }) catch unreachable;
            const read, _ = support.read_lpVec3(buffer[0 .. buffer.len - rest.len]) catch unreachable;
            return .{ read.x, read.y, read.z };
        },
    }
}

/// Which of a kind's Data entries differ between two of its values: a set of its fields.
pub fn Changes(comptime Data: type) type {
    return struct {
        const Self = @This();
        pub const Field = std.meta.FieldEnum(Data);
        set: std.EnumSet(Field) = .empty,

        pub fn between(before: Data, after: Data) Self {
            var result: Self = .{};
            inline for (comptime std.enums.values(Field)) |field| {
                if (!std.meta.eql(@field(before, @tagName(field)), @field(after, @tagName(field)))) result.set.insert(field);
            }
            return result;
        }

        /// Every field: what one that missed any change of them needs, as a field may be back at
        /// what a fresh entity has while the client has what it was between.
        pub const all: Self = .{ .set = .full };

        /// What differs from a fresh entity's data: what pairing sends.
        pub fn fromDefaults(data: Data) Self {
            return between(.{}, data);
        }

        pub fn contains(self: Self, field: Field) bool {
            return self.set.contains(field);
        }

        pub fn any(self: Self) bool {
            return self.set.count() != 0;
        }

        pub fn count(self: Self) usize {
            return self.set.count();
        }
    };
}

/// What of an entity a viewer can have missed, each put right by a packet of its own.
pub const Parts = packed struct(u8) {
    /// Where it is, which way it faces and whether it stands, and with those its motion.
    place: bool = false,
    velocity: bool = false,
    head: bool = false,
    data: bool = false,
    equipment: bool = false,
    passengers: bool = false,
    reserved: u2 = 0,

    pub const whole: Parts = .{ .place = true, .velocity = true, .head = true, .data = true, .equipment = true, .passengers = true };

    pub fn any(self: Parts) bool {
        assert(self.reserved == 0);
        return @as(u8, @bitCast(self)) != 0;
    }

    pub fn with(self: Parts, other: Parts) Parts {
        return @bitCast(@as(u8, @bitCast(self)) | @as(u8, @bitCast(other)));
    }

    pub fn contains(self: Parts, other: Parts) bool {
        return self.with(other) == self;
    }
};

/// A block position in entity data, as BlockPos is written.
pub const BlockPos = struct { x: i32, y: i32, z: i32 };

/// A spawn packet's data: a number as it is, or a block state, which each release numbers its own way.
pub const ObjectData = union(enum) {
    value: i32,
    block_state: u16,

    fn written(self: ObjectData, registry: packets.Registry) !i32 {
        return switch (self) {
            .value => |value| value,
            .block_state => |state| try registry.blockState(state),
        };
    }
};

/// An entity data packet's list of entries, as the protocol writes it.
const MetadataList = packets.Returned(packets.Returned(wire.play.toClient.packet_set_entity_data.Writer.id).packedItems);

/// What a living entity wears and holds, by EquipmentSlot's order: main hand, off hand, feet,
/// legs, chest, head. Its kind writes each stack, an empty one where a slot holds nothing.
pub const Equipment = struct {
    /// The slots holding something.
    held: u6 = 0,
    writer: EquipmentWriter,
};

pub const EquipmentWriter = struct {
    context: *anyopaque,
    write: *const fn (context: *anyopaque, slot: u32, equipment_slot: u3, destination: wire.OptionalItemStack.Destination, registry: packets.Registry, recipient: ?u128) anyerror!wire.OptionalItemStack.Completion,
};

/// An item stack written into an entry: the kind's own writer and what it reads, as a stack's
/// encoding is the items' affair.
pub const StackWriter = struct {
    context: *anyopaque,
    write: *const fn (context: *anyopaque, destination: wire.OptionalItemStack.Destination, registry: packets.Registry, recipient: ?u128) anyerror!wire.OptionalItemStack.Completion,
};

/// The entries of one entity data packet as a kind writes them, in their keys' order, each with
/// the method of its serializer. `protocol` is the layout written, for keys a release moved;
/// `slot` the entity's; and `recipient` the player it is written for, when the kind writes its
/// data for each. Without a list, the entries are only counted, so the packet declares as many as
/// the kind writes.
pub const Entries = struct {
    list: ?*MetadataList,
    written: usize = 0,
    protocol: i32,
    slot: u32,
    recipient: ?u128,
    registry: packets.Registry,

    pub fn putByte(self: *Entries, key: u8, value: i8) !void {
        try self.put("byte", i8, key, value);
    }

    pub fn putInt(self: *Entries, key: u8, value: i32) !void {
        try self.put("int", i32, key, value);
    }

    pub fn putFloat(self: *Entries, key: u8, value: f32) !void {
        try self.put("float", f32, key, value);
    }

    pub fn putBoolean(self: *Entries, key: u8, value: bool) !void {
        try self.put("boolean", bool, key, value);
    }

    pub fn putBlockPos(self: *Entries, key: u8, value: BlockPos) !void {
        const Writer = wire.DataValue.cases.value.block_pos.Writer;
        const write = struct {
            fn write(packet: Writer, entry: Entry(BlockPos)) !Writer.Done {
                return (try (try packet.id(@bitCast(entry.key))).serializer()).value(.{ .x = entry.value.x, .y = @intCast(entry.value.y), .z = entry.value.z });
            }
        }.write;
        const list = self.take() orelse return;
        try list.advance(try packets.nested(.{write}).write((try list.next()).?, Entry(BlockPos){ .key = key, .value = value }));
    }

    /// Entity.DATA_POSE, as the pose's index.
    pub fn putPose(self: *Entries, key: u8, value: i32) !void {
        try self.put("pose", i32, key, value);
    }

    /// A cow's variant, as its registry index.
    pub fn putCowVariant(self: *Entries, key: u8, value: i32) !void {
        try self.put("cow_variant", i32, key, value);
    }

    pub fn putItemStack(self: *Entries, key: u8, stack: StackWriter) !void {
        const Writer = wire.DataValue.cases.value.item_stack.Writer;
        const write = struct {
            fn write(packet: Writer, entry: StackEntry) !Writer.Done {
                var value = try (try (try packet.id(@bitCast(entry.key))).serializer()).value();
                return value.advance(try entry.stack.write(entry.stack.context, try value.begin(), entry.registry, entry.recipient));
            }
        }.write;
        const list = self.take() orelse return;
        try list.advance(try packets.nested(.{write}).write((try list.next()).?, StackEntry{ .key = key, .stack = stack, .registry = self.registry, .recipient = self.recipient }));
    }

    /// LivingEntity's effect particles, at 10.
    pub fn putParticles(self: *Entries, look: *const EffectLook) !void {
        const list = self.take() orelse return;
        var room: [max_swirl]Swirl = undefined;
        const swirl = try swirlOf(self.registry, look, &room);
        try list.advance(try packets.nested(.{writeSwirlEntry}).write((try list.next()).?, swirl));
    }

    const StackEntry = struct { key: u8, stack: StackWriter, registry: packets.Registry, recipient: ?u128 };

    fn put(self: *Entries, comptime serializer: []const u8, comptime Value: type, key: u8, value: Value) !void {
        const Writer = @field(wire.DataValue.cases.value, serializer).Writer;
        const write = struct {
            fn write(packet: Writer, entry: Entry(Value)) !Writer.Done {
                return (try (try packet.id(@bitCast(entry.key))).serializer()).value(entry.value);
            }
        }.write;
        const list = self.take() orelse return;
        try list.advance(try packets.nested(.{write}).write((try list.next()).?, Entry(Value){ .key = key, .value = value }));
    }

    /// The list the next entry goes in, none while counting, the entry counted either way.
    fn take(self: *Entries) ?*MetadataList {
        self.written += 1;
        return self.list;
    }
};

/// One particle of LivingEntity's swirl as sent: its type's id where the client is, and the color
/// minecraft:entity_effect carries.
pub const Swirl = struct { id: i32, color: ?u32 };

/// The most particles a swirl has: one per effect.
pub const max_swirl = @typeInfo(@FieldType(EffectLook, "particles")).array.len;

/// The swirl a look shows, as the client's registry names its particles.
pub fn swirlOf(mapping: packets.Registry, look: *const EffectLook, room: *[max_swirl]Swirl) ![]const Swirl {
    for (look.slice(), room[0..look.count]) |particle, *entry| entry.* = .{ .id = try mapping.particleId(particle.kind), .color = if (particle.kind == .entity_effect) particle.color else null };
    return room[0..look.count];
}

pub const SwirlEntry = wire.DataValue.cases.value.particles.Writer;

/// LivingEntity.DATA_EFFECT_PARTICLES, 10 in every release.
pub fn writeSwirlEntry(packet: SwirlEntry, swirl: []const Swirl) !SwirlEntry.Done {
    var list = try (try (try packet.id(10)).serializer()).value(swirl.len);
    for (swirl) |particle| try list.advance(try packets.nested(.{ SwirlParticle(wire).write, SwirlParticle(packed_wire).write, SwirlParticle(@import("wire_26_1")).write, SwirlParticle(@import("wire_26_2")).write, SwirlParticle(wire_26_3).write }).write((try list.next()).?, particle));
    return list.finish();
}

/// One particle of the swirl: the colored entity_effect, or another with no data.
fn SwirlParticle(comptime layout: type) type {
    return struct {
        fn write(packet: layout.ParticleTypes.Writer, particle: Swirl) !layout.ParticleTypes.Writer.Done {
            var data = try (try packet.type(particle.id)).data();
            const begun = try data.begin();
            return data.advance(if (particle.color) |color| try begun.case_entity_effect(@bitCast(color)) else try begun.case_default());
        }
    };
}

fn Entry(comptime Value: type) type {
    return struct { key: u8, value: Value };
}

/// What of the parts a client is owed a catch-up sends: ServerEntity sends a head only as it turns
/// and passengers only as they change, so a head that never turned and what never carries leave
/// their clients as their spawn did. An item is caught up by its place, motion and data alone.
fn resent(owed: Parts, head_turned: bool, carries: bool) Parts {
    var result = owed;
    result.head = owed.head and head_turned;
    result.passengers = owed.passengers and carries;
    return result;
}

test "a catch-up resends a head only once it turned and passengers only for what carries" {
    const item = resent(.whole, false, false);
    try std.testing.expect(item.place and item.velocity and item.data and item.equipment);
    try std.testing.expect(!item.head and !item.passengers);
    try std.testing.expectEqual(Parts.whole, resent(.whole, true, true));
    try std.testing.expectEqual(Parts{ .data = true }, resent(.{ .data = true, .head = true }, false, true));
}

/// What befell an entity, sent to whoever has it as it is in memory, before anything after.
/// The entities an entity carries, by their network ids in its order, as
/// ClientboundSetPassengersPacket lists them: the first steers.
pub const Passengers = struct {
    pub const max = 4;
    ids: [max]i32 = @splat(0),
    count: u8 = 0,

    pub fn slice(self: *const Passengers) []const i32 {
        return self.ids[0..self.count];
    }

    pub fn eql(self: Passengers, other: Passengers) bool {
        return std.mem.eql(i32, self.slice(), other.slice());
    }

    pub fn has(self: *const Passengers, id: i32) bool {
        return std.mem.indexOfScalar(i32, self.slice(), id) != null;
    }
};

pub const Event = union(enum) {
    /// ClientboundEntityEventPacket.
    status: u8,
    /// ClientboundAnimatePacket.
    animation: u8,
    /// ClientboundDamageEventPacket: the cause and direct cause the same, with no position.
    damage: struct { type_id: i32, cause: i32 },
    /// ClientboundTakeItemEntityPacket: a player took it, or `count` of its stack.
    collect: struct { collector: i32, count: i32 },
};

/// A kind's ServerEntity. `Data` is what the kind synchronizes, with a fresh entity's values as
/// its defaults, and `Kind` the kind itself, which its `Spec` says the rest of. A kind registers
/// one as it begins, and `EntitySyncPass` runs it each tick once entities ticked.
pub fn Sync(comptime Data: type, comptime Kind: type) type {
    return struct {
        const Self = @This();
        pub const DataChanges = Changes(Data);

        /// What a kind supplies.
        pub const Spec = struct {
            kind: *Kind,
            /// Where its sends go among the turns each tick, as `EntitySyncs.Turn.order`.
            order: u8,
            /// Its entities, tracked at the range their owner declared: null for a kind that adds
            /// them with `track` as they come.
            tracking: ?Tracking.Spec,
            /// Writes the entries `changes` names, in key order.
            write_data: *const fn (kind: *Kind, entries: *Entries, data: Data, changes: DataChanges) anyerror!void,
            /// Where the entity in a slot is: asked only on the ticks something of it goes.
            body: *const fn (kind: *Kind, slot: u32) Body,
            /// What the entity in a slot is: asked only to spawn it.
            identity: *const fn (kind: *Kind, slot: u32) Identity,
            /// How its clients move it between what they are sent. No default: every kind says.
            client: Client,
            /// The slots the tick visits, in order and `batch` at most at once: each one of the
            /// kind's goes through `update`, and any other is passed over.
            visit: *const fn (kind: *Kind, slots: []const u32) anyerror!void,
            batch: usize = 1,
            /// Before the tick begins, and once all of it went.
            prepare: ?*const fn (kind: *Kind) anyerror!void = null,
            finish: ?*const fn (kind: *Kind) anyerror!void = null,
            /// What tracking finding one of its entities gone from memory does, for a kind with more
            /// to it than its removal going to whoever has it.
            gone: ?*const fn (kind: *Kind, slot: u32) anyerror!void = null,
            /// Room for one entity's data packet, when it can be more than 256 bytes.
            data_bytes: ?*const fn (kind: *Kind, slot: u32) usize = null,
            /// Whether the data is written for each recipient apart, as `entries.recipient` says.
            personalized: ?*const fn (kind: *const Kind) bool = null,
            /// What the entity in a slot carries, for a kind whose entities carry others: asked of
            /// every entity visited.
            passengers: ?*const fn (kind: *Kind, slot: u32) Passengers = null,
            /// What the entity in a slot wears and holds, for a kind of living entities: asked to
            /// pair it, and on the ticks its subject says some changed.
            equipment: ?*const fn (kind: *Kind, slot: u32) Equipment = null,
        };

        /// What decides whether an entity has anything to send this tick, read every tick. Its
        /// id is its slot's, and whether its audience changed tracking's.
        pub const Subject = struct {
            /// Entity.hasImpulse: the server alone changed how it moves, as a hit, a knock or a
            /// push. A change of its data that changes how its clients step it is one too. It goes
            /// now, whatever its interval.
            impulse: bool = false,
            /// Entity.hurtMarked: its velocity goes now.
            hurt_marked: bool = false,
            /// Its clients step it against what they cannot know, as their own copies of the other
            /// entities it meets. Once it is no longer, it goes, where clients step it.
            uncertain: bool = false,
            /// Null when it is known not to have changed since it was last sent.
            data: ?Data,
            /// The equipment slots whose stacks changed this tick, as
            /// LivingEntity.detectEquipmentUpdates finds them: they go to its viewers at once.
            equipment_changed: u6 = 0,
            /// Nothing of it changes until its kind says so, as a stuck arrow: it
            /// is not visited on its interval, so the move of nothing ServerEntity sends every 60
            /// ticks and its resync every 400 updates, which tell a client nothing, are left out.
            /// Its kind calls `stir` when it moves again.
            resting: bool = false,
            /// Ticks since the entity began, which ServerEntity.tickCount counts from as vanilla
            /// makes one when the entity is added: its interval falls on these ticks. Read only when
            /// its view begins.
            age: u64 = 0,
        };

        /// What an entity is: read only to spawn it.
        pub const Identity = struct {
            uuid: u128,
            /// Its type, as the registry numbers it.
            entity_type: u32,
            /// The spawn packet's data field.
            object_data: ObjectData = .{ .value = 0 },
        };

        /// Where an entity is: read only on the ticks something of it goes.
        pub const Body = struct {
            position: [3]f64,
            velocity: [3]f64,
            yaw: f32,
            pitch: f32,
            head_yaw: f32 = 0,
            on_ground: bool,
        };

        /// ServerEntity's state for one entity.
        const View = struct {
            id: u64 = 0,
            /// VecDeltaCodec's base, the position deltas are measured from.
            base: [3]f64 = .{ 0, 0, 0 },
            yaw: i8 = 0,
            pitch: i8 = 0,
            head_yaw: i8 = 0,
            /// Whether its head turned since its view began: until then every viewer has it as its
            /// spawn gave it, so catching up leaves it out, as for items, whose heads never turn.
            head_turned: bool = false,
            velocity: [3]f64 = .{ 0, 0, 0 },
            /// The tick ServerEntity.tickCount counts from: the ticks since it, wrapping, are the
            /// entity's age when its view began and every tick since.
            started: u64 = 0,
            teleport_delay: u32 = 0,
            was_on_ground: bool = false,
            /// Whether its kind said it rests, as it was last visited: where it is does not move
            /// with the ticks its clients count, so a client found off by some is not owed it.
            resting: bool = false,
            /// Where clients step it: the tick every viewer was last put right, and whether its
            /// clients were stepping it against what they cannot know.
            corrected: u64 = 0,
            uncertain: bool = false,
            /// Where clients step it: the server stopped ticking it while it moved, and its clients
            /// stepped it on alone, so what they have is not known until it ticks again.
            frozen: bool = false,
            data: Data = .{},
            /// What its viewers were last told it carries.
            passengers: Passengers = .{},
            /// What those behind on it missed, all of them together: some part while any is behind,
            /// and none once none is.
            owed: Parts = .{},
            /// The base all of those have, while they are known to have the same: where the entity was
            /// for them when they fell behind, as they are sent no move since.
            owed_base: [3]f64 = .{ 0, 0, 0 },
            owed_based: bool = false,
        };

        /// The next tick an entity's interval falls on, and its place in that turn of the wheel.
        const Due = struct { tick: u64 = 0, next: u32 = none, previous: u32 = none, scheduled: bool = false };

        const Held = struct { slot: u32 = 0, id: u64 = 0, event: Event = .{ .status = 0 } };
        const Pending = struct { slot: u32, event: Event };

        pub const Configuration = EntitySyncs.Configuration;
        pub const Dependencies = struct { players: *const Players, sessions: *sessions.Service, packets: *packets.Packets, pool: *entities.Pool, slots: usize, directory: *const entities.Directory, places: *const entities.Places };

        deps: Dependencies,
        /// Who has each entity, from when it starts: nothing is sent before.
        tracking: *Tracking = undefined,
        running: bool = false,
        /// What the kind supplies.
        spec: Spec,
        /// By slot, what its viewers were last sent: in the pool, not written out with it.
        views: entities.Array(View),
        /// Ticks this kind has sent.
        tick_count: u64 = 0,
        words: usize,
        /// Rows of players: spawned, removed, current, caught up, owed whole, one alone, a class's
        /// viewers, and those told by their own riding.
        rows: []usize,
        /// Players refused something this tick for want of room, and how many: what they are owed
        /// waits for next tick. And whether the output itself had none.
        full: []usize,
        full_count: usize = 0,
        /// Players in a session and playing this tick, whom sends go to.
        playing_count: usize = 0,
        /// What was asked to be sent of the entity being updated, whoever it went to.
        asked: Parts = .{},
        /// The base its viewers had as its update began: those of a catch-up's, once it sends them.
        base_before: ?[3]f64 = null,
        delivery: Delivery,
        /// Deltas of entities that go to the same players, admitted for all of them at once.
        /// Whatever goes out alone sends them first, so each player has its packets in order.
        batch: delivery_module.Batch(Queued),
        /// Whether the entity under way is being removed for some players this tick, whom row 1
        /// holds: they are sent nothing more of it, as their removal settles when the batch goes.
        leaving: bool = false,
        /// Events in the order they befell, each with the players still owed it: a ring.
        held: []Held,
        held_rows: []usize,
        held_first: usize = 0,
        held_count: usize = 0,
        /// Events befallen since its turn last came, in order: they go to whoever has their
        /// entity when it comes, as tracking moves on between.
        pending: []Pending,
        pending_count: usize = 0,
        /// What changed, who is owed whole, and by turn of the wheel the entities whose interval
        /// falls then: only these are visited, as nothing else has anything to send.
        visit: Visit,
        /// The trackers whose changes visit its entities: one for each range its kinds have, and
        /// those asked for before it started.
        trackers: [Tracking.max_trackers]Tracking.TrackerId = undefined,
        tracker_count: usize = 0,
        waiting: [Tracking.max_trackers]Tracking.Spec = undefined,
        waiting_count: usize = 0,
        dues: entities.Array(Due),
        wheel: [wheel_ticks]u32 = @splat(none),
        /// Whom a data packet written for each recipient apart reached and missed, gathered.
        personal: []usize,
        /// A running hash of every packet asked to be sent and whom to, when tests trace it.
        traced: u64 = 0,
        tracing: bool,
        /// Where clients step its entities otherwise than the server: what each class of them has.
        models: ?Models,
        /// Where clients step its entities: whether each viewer's client stepped as the server
        /// did, and the entities whose clients stepped them against what they cannot know.
        drift: ?Drift,
        unsure: ?IndexSet,

        pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies, spec: Spec) !Self {
            if (config.events == 0) return error.InvalidEventCapacity;
            if (spec.batch == 0 or spec.batch > max_batch) return error.InvalidConfiguration;
            const simulated = spec.client == .simulates;
            const words = Tracking.rowWordsOf(deps.players.records.len);
            var self: Self = .{
                .deps = deps,
                .spec = spec,
                .personal = try allocator.alloc(usize, deps.players.records.len),
                .views = try .init(allocator, deps.pool),
                .words = words,
                .rows = try allocator.alloc(usize, 8 * words),
                .full = try allocator.alloc(usize, words),
                .delivery = try .init(allocator, deps.players, deps.packets, deps.sessions),
                .batch = try .init(allocator, deps.players, deps.packets, deps.sessions, words),
                .held = try allocator.alloc(Held, config.events),
                .held_rows = try allocator.alloc(usize, config.events * words),
                .pending = try allocator.alloc(Pending, config.events),
                .tracing = config.trace_sends,
                .models = switch (spec.client) {
                    .simulates => |simulation| if (simulation.models) |models| try .init(allocator, models, .{ .players = deps.players, .pool = deps.pool, .slots = deps.slots, .roundings = roundings }) else null,
                    .unpredictable => null,
                },
                .drift = if (simulated) try .init(allocator, deps.players.records.len) else null,
                .unsure = if (simulated) try .init(allocator, @max(1, deps.slots)) else null,
                .visit = try .init(allocator, deps.pool, deps.slots),
                .dues = try .init(allocator, deps.pool),
            };
            @memset(self.full, 0);
            @memset(self.held_rows, 0);
            if (spec.tracking) |tracked| try self.track(tracked);
            return self;
        }

        /// A kind's sync, made as the kind begins and run by `EntitySyncPass` in its turn.
        pub fn register(allocator: std.mem.Allocator, syncs: *EntitySyncs, spec: Spec) !*Self {
            const self = try allocator.create(Self);
            const owned = syncs.deps.entities;
            self.* = try .init(allocator, syncs.config, .{ .players = syncs.deps.players, .sessions = syncs.deps.sessions, .packets = syncs.deps.packets, .pool = &owned.pool, .slots = owned.directory.capacity(), .directory = &owned.directory, .places = &owned.places }, spec);
            try syncs.add(.{ .context = self, .order = spec.order, .start = startTurn, .tick = tickTurn, .turned = turnedTurn });
            return self;
        }

        fn startTurn(context: *anyopaque, tracking: *Tracking) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.start(tracking);
        }

        fn tickTurn(context: *anyopaque) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.tick();
        }

        fn turnedTurn(context: *anyopaque, slot: u32) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.ticksTurned(slot);
        }

        /// An entity started or stopped ticking: one its clients step is visited, so it stops
        /// sending or puts its viewers right. One it has no view of has nothing sent yet.
        fn ticksTurned(self: *Self, slot: u32) void {
            if (self.spec.client != .simulates or slot >= self.views.len) return;
            const id = self.views.at(slot).id;
            if (id == 0 or id != self.deps.directory.entry(slot).id) return;
            self.visit.mark(slot);
        }

        /// Its entities' audiences are tracking's from here on: the trackers asked for so far
        /// are registered, in the order they were asked for.
        pub fn start(self: *Self, tracking: *Tracking) !void {
            assert(!self.running);
            self.tracking = tracking;
            if (self.models) |*models| models.tracking = tracking;
            self.running = true;
            for (self.waiting[0..self.waiting_count]) |tracked| try self.track(tracked);
            self.waiting_count = 0;
        }

        /// Entities of more kinds visit it too, as a kind of several ranges has a tracker for each.
        pub fn track(self: *Self, tracked: Tracking.Spec) !void {
            if (!self.running) {
                if (self.waiting_count == self.waiting.len) return error.TooManyTrackers;
                self.waiting[self.waiting_count] = tracked;
                self.waiting_count += 1;
                return;
            }
            if (self.tracker_count == self.trackers.len) return error.TooManyTrackers;
            const tracker = try self.tracking.register(tracked);
            self.trackers[self.tracker_count] = tracker;
            self.tracker_count += 1;
        }

        /// Whether any client has the entity in a slot.
        pub fn viewed(self: *const Self, slot: u32) bool {
            return self.running and self.tracking.known(slot).any();
        }

        /// One tick of the kind's ServerEntities: what befell them goes first, then those gone,
        /// then every one visited, then what is queued.
        pub fn tick(self: *Self) !void {
            const kind = self.spec.kind;
            errdefer self.abandon();
            if (self.spec.prepare) |prepare| try prepare(kind);
            try self.holdPending();
            try self.begin();
            for (self.trackers[0..self.tracker_count]) |tracker| {
                var changes = self.tracking.changesOf(tracker);
                while (changes.next()) |change| if (change.gone) {
                    if (self.spec.gone) |gone_from| try gone_from(kind, change.slot) else try self.gone(change.slot);
                };
            }
            var visiting = try self.collect();
            var slots: [max_batch]u32 = undefined;
            while (true) {
                var count: usize = 0;
                while (count < self.spec.batch) : (count += 1) slots[count] = visiting.next() orelse break;
                if (count == 0) break;
                try self.spec.visit(kind, slots[0..count]);
            }
            try self.finish();
            if (self.spec.finish) |finished| try finished(kind);
        }

        fn row(self: *Self, at: usize) []usize {
            return self.rows[at * self.words ..][0..self.words];
        }

        fn heldRow(self: *Self, at: usize) []usize {
            return self.held_rows[at * self.words ..][0..self.words];
        }

        fn set(self: *const Self, words: []const usize) bit_sets.Set {
            return .{ .words = words, .capacity = self.deps.players.records.len };
        }

        fn put(words: []usize, player: usize) void {
            words[player / 64] |= @as(usize, 1) << @intCast(player % 64);
        }

        fn any(words: []const usize) bool {
            for (words) |word| if (word != 0) return true;
            return false;
        }

        /// A tick begins: what befell entities since the last goes first, in order.
        fn begin(self: *Self) !void {
            errdefer self.batch.abandon();
            @memset(self.full, 0);
            self.full_count = 0;
            self.playing_count = 0;
            for (self.deps.players.activeSlots()) |index| {
                const player = &self.deps.players.records[index];
                self.playing_count += @intFromBool(player.handle != null and player.playing());
            }
            if (self.models) |*models| models.refresh();
            if (self.drift) |*drift| for (drift.check(self.deps.players, self.tick_count)) |moved| self.resync(moved);
            try self.sendHeld();
        }

        /// A viewer's client fell behind the server or ran ahead of it, as all do when the server loses
        /// ticks: either way what it computed of each
        /// entity is that many ticks off, and its tick counts in another phase. It is owed each
        /// whole, as its class has it.
        fn resync(self: *Self, moved: Drift.Shift) void {
            if (self.models) |*models| models.shift(moved.player, moved.ticks);
            const alone = self.row(5);
            @memset(alone, 0);
            put(alone, moved.player);
            for (0..self.views.len) |at| {
                const slot: u32 = @intCast(at);
                if (self.views.at(slot).id == 0 or !self.tracking.known(slot).contains(moved.player)) continue;
                // One resting or frozen is as its clients have it, or is put right as it ticks.
                if (self.views.at(slot).resting or self.views.at(slot).frozen) continue;
                self.behind(slot, self.set(alone), .whole, null);
            }
            std.log.debug("event=client_resync player={d} ticks={d}", .{ moved.player, moved.ticks });
        }

        /// A tick ends: what is queued goes.
        fn finish(self: *Self) !void {
            defer {
                self.tick_count += 1;
                if (self.models) |*models| models.advance();
            }
            errdefer self.batch.abandon();
            try self.flushQueued();
        }

        /// Gives up what is queued, as a failed tick does.
        fn abandon(self: *Self) void {
            self.batch.abandon();
        }

        /// The view of a slot, in memory until let go, made empty if it had none.
        fn viewOf(self: *Self, slot: u32) !*View {
            try self.views.ensureFilled(@as(usize, slot) + 1, .{});
            return self.views.at(slot);
        }

        /// What its viewers were last sent of an entity's data, for a kind that read only part of
        /// it anew.
        pub fn sentData(self: *const Self, slot: u32) Data {
            if (slot >= self.views.len) return .{};
            return self.views.at(slot).data;
        }

        /// The tick the entity's view began, which its interval counts from: ServerEntity.tickCount
        /// is the ticks since.
        pub fn started(self: *const Self, slot: u32) u64 {
            return self.views.at(slot).started;
        }

        // Visits.

        /// What clients have of the entity in a slot changed, its data or an impulse: it is visited
        /// next tick whatever its interval says.
        pub fn mark(self: *Self, slot: u32) void {
            self.visit.mark(slot);
        }

        /// An entity at rest moves again: it is visited next tick, and on its interval after.
        pub fn stir(self: *Self, slot: u32) void {
            const visit = &self.visit;
            if (slot < self.dues.len and self.dues.at(slot).scheduled) return;
            visit.mark(slot);
        }

        /// Every entity with a view is visited next tick, as when how all of them show changed.
        pub fn markAll(self: *Self) void {
            for (0..self.views.len) |at| if (self.views.at(at).id != 0) self.visit.mark(@intCast(at));
        }

        /// The slots to send this tick, each once, by entity id: those tracking changed an
        /// audience of, those marked, those a viewer is owed whole, and those whose interval falls
        /// now. Nothing else has anything to send. Walked while the tick's sends go: one owed only
        /// to viewers who had no room for something earlier this tick is passed over, as it would
        /// be refused too, and offered again next tick.
        fn collect(self: *Self) !Visiting {
            const visit = &self.visit;
            // Models judged apart from their entity this tick, or a viewer's class without one.
            if (self.models) |*models| for (models.owing.values()) |slot| visit.mark(@intCast(slot));
            // Those whose clients stepped them against what they cannot know: whether they still do.
            if (self.unsure) |*unsure| for (unsure.values()) |slot| visit.mark(@intCast(slot));
            var at = self.wheel[self.tick_count % wheel_ticks];
            while (at != none) {
                const due = self.dues.at(at);
                if (due.tick == self.tick_count) visit.mark(at);
                at = due.next;
            }
            assert(self.tracker_count > 0);
            try visit.collect(self.tracking, self.trackers[0..self.tracker_count], self.deps.directory);
            return .{ .sync = self };
        }

        /// A tick's visit, from `collect`.
        pub const Visiting = struct {
            sync: *Self,
            taken: usize = 0,
            owed: usize = 0,

            /// The next slot to visit, or null once none is left.
            pub fn next(self: *Visiting) ?u32 {
                const sync = self.sync;
                const visit = &sync.visit;
                while (true) {
                    // Every one owed now waits on a viewer without room: only those taken are left.
                    const owed_left = self.owed < visit.owed_order.len and !sync.everyoneFull();
                    if (self.taken == visit.count and !owed_left) return null;
                    const owed = if (owed_left) visit.owed_order.at(self.owed).* else null;
                    if (self.taken < visit.count) {
                        const slot = visit.order[self.taken].slot;
                        if (owed == null or visit.order[self.taken].id <= owed.?.id) {
                            self.taken += 1;
                            // One taken for its audience alone, tracking offering it again to those
                            // who had no room, waits as an owed one does.
                            if (!visit.isMarked(slot) and !sync.roomFor(slot)) continue;
                            return slot;
                        }
                    }
                    self.owed += 1;
                    const entry = owed.?;
                    // Taken this tick already, settled since, or owed only to those with no room.
                    if (visit.isTaken(entry.slot) or !visit.isOwed(entry.slot)) continue;
                    if (!sync.roomFor(entry.slot)) continue;
                    return entry.slot;
                }
            }
        };

        /// Whether any player an entity has something for had room for everything sent them this
        /// tick: those it is owed to, and those tracking spawns or removes it for. One gone goes.
        fn roomFor(self: *const Self, slot: u32) bool {
            const tracking = self.tracking;
            const stale = tracking.stale(slot);
            const change = tracking.changed(slot);
            if (change) |found| if (found.gone) return true;
            for (self.full, 0..) |full, at| {
                var wanting = stale.wordAt(at);
                if (change) |found| wanting |= found.spawn.wordAt(at) | found.remove.wordAt(at);
                if (wanting & ~full != 0) return true;
            }
            return false;
        }

        /// No player has room for more this tick: the output has none, or each was refused some.
        fn everyoneFull(self: *const Self) bool {
            return self.full_count != 0 and self.full_count >= self.playing_count;
        }

        /// Players had no room for something: what they are owed waits for next tick.
        fn noteFull(self: *Self, players: bit_sets.Set) void {
            var each = players.iterator();
            while (each.next()) |player| {
                const bit = @as(usize, 1) << @intCast(player % 64);
                if (self.full[player / 64] & bit != 0) continue;
                self.full[player / 64] |= bit;
                self.full_count += 1;
            }
        }

        /// An entity visited: due again when its interval next falls, and owed while a viewer is.
        fn visited(self: *Self, slot: u32, view: *View, resting: bool, joining: bool) !void {
            const visit = &self.visit;
            if (self.tracking.stale(slot).any()) visit.owe(slot) else visit.settle(slot);
            // One no client has, or is being spawned for, has nothing to send on its interval, one
            // at rest nothing new, and one frozen nothing at all: tracking's change, its kind
            // stirring it, or its turns starting bring it back.
            if (resting or view.frozen or !(joining or self.tracking.known(slot).any())) {
                self.unschedule(slot);
                return;
            }
            // One its clients step has no interval: only its backstop is due.
            const next = switch (self.spec.client) {
                .simulates => @max(self.tick_count + 1, view.corrected + backstop_ticks),
                .unpredictable => |unpredictable| self.tick_count + unpredictable.update_interval - (self.tick_count -% view.started) % unpredictable.update_interval,
            };
            try self.dues.ensureFilled(@as(usize, slot) + 1, .{});
            const due = self.dues.at(slot);
            if (!due.scheduled or due.tick != next) {
                self.unschedule(slot);
                due.tick = next;
                const turn = &self.wheel[next % wheel_ticks];
                due.next = turn.*;
                due.previous = none;
                if (turn.* != none) self.dues.at(turn.*).previous = slot;
                turn.* = slot;
                due.scheduled = true;
            }
        }

        fn unschedule(self: *Self, slot: u32) void {
            if (slot >= self.dues.len) return;
            const due = self.dues.at(slot);
            if (!due.scheduled) return;
            if (due.previous != none) self.dues.at(due.previous).next = due.next else self.wheel[due.tick % wheel_ticks] = due.next;
            if (due.next != none) self.dues.at(due.next).previous = due.previous;
            due.scheduled = false;
        }

        /// The view of a slot goes, its place in the wheel and what it was owed with it.
        fn drop(self: *Self, slot: u32) void {
            if (slot >= self.views.len) return;
            self.unschedule(slot);
            self.visit.settle(slot);
            self.views.at(slot).* = .{};
            if (self.models) |*models| models.forget(slot);
            if (self.unsure) |*unsure| unsure.remove(slot);
        }

        /// Who has the entity and is not behind: who its deltas go to.
        fn current(self: *Self, slot: u32) bit_sets.Set {
            const known = self.tracking.known(slot);
            const stale = self.tracking.stale(slot);
            const words = self.row(2);
            for (words, 0..) |*word, at| word.* = known.wordAt(at) & ~stale.wordAt(at);
            if (self.leaving) for (words, self.row(1)) |*word, removing| {
                word.* &= ~removing;
            };
            return self.set(words);
        }

        /// Players missed parts of an entity: they are owed them, and it is visited again, however
        /// late the miss is found. `base` is the one those not behind before have
        /// now, if that is known.
        fn behind(self: *Self, slot: u32, players: bit_sets.Set, parts: Parts, base: ?[3]f64) void {
            assert(parts.any());
            // A view outlives its entity when a client forgets every entity at once: tracking lets
            // the slot go then, and it may be another kind's now. Its viewers are not this view's,
            // and that kind's own view is what they are owed by.
            const holder = self.deps.directory.entry(slot);
            if (!holder.retired and holder.id != self.views.at(slot).id) return;
            const tracking = self.tracking;
            const known = tracking.known(slot);
            const stale = tracking.stale(slot);
            var already = false;
            var joining = false;
            for (0..self.words) |at| {
                already = already or stale.wordAt(at) != 0;
                joining = joining or players.wordAt(at) & known.wordAt(at) & ~stale.wordAt(at) != 0;
            }
            tracking.missed(slot, players);
            // Those that no longer have it are owed nothing of it.
            if (!already and !joining) return;
            const view = self.views.at(slot);
            if (joining) {
                const same = if (base) |at| !already or (view.owed_based and std.meta.eql(at, view.owed_base)) else false;
                view.owed_based = same;
                if (same) view.owed_base = base.?;
            }
            // Parts owed before only while someone was behind.
            view.owed = if (already) view.owed.with(parts) else parts;
            self.visit.owe(slot);
        }

        /// One entity's tick of ChunkMap.TrackedEntity and ServerEntity: removals and spawns as
        /// tracking asks, then what changed, then the whole of it to whoever missed some.
        /// The spec's `body` is asked only on the ticks something of it goes, and its `identity`
        /// only to spawn it.
        pub fn update(self: *Self, slot: u32, subject: Subject) !void {
            const tracking = self.tracking;
            const id = self.deps.directory.entry(slot).id;
            const view = try self.viewOf(slot);
            var body: ?Body = null;
            if (view.id != id) {
                assert(!tracking.known(slot).any());
                self.unschedule(slot);
                body = self.spec.body(self.spec.kind, slot);
                view.* = fresh(id, subject, body.?);
                view.started = self.tick_count -% subject.age;
                view.corrected = self.tick_count;
            }
            // Removals first; spawns after its changes went to those who have it, so new viewers
            // are shown it as everyone now has it. Data written for each recipient apart pairs as
            // vanilla orders it, all of it first.
            const change = tracking.changed(slot);
            if (change) |value| {
                if (self.personalized()) try self.pairing(slot, self.spec.identity(self.spec.kind, slot), view, value, &body) else try self.leave(slot, value);
            }
            const known = self.current(slot);
            // Those behind already, to be caught up at the end: none of what is queued from here on
            // is for them. One that falls behind meanwhile may yet take some of it.
            for (self.row(3), 0..) |*word, at| word.* = tracking.stale(slot).wordAt(at);
            self.asked = .{};
            self.base_before = if (self.spec.client == .unpredictable) view.base else null;
            // LivingEntity.tick broadcast what it wears as it changed, before ServerEntity sends.
            if (subject.equipment_changed != 0) {
                try self.deliver(known, .{ .equipment = .{ .id = entities.Entities.networkOfSlot(slot), .mask = subject.equipment_changed } });
            }
            // ServerEntity.sendChanges begins with what it carries, if that changed.
            if (self.spec.passengers) |carried| {
                const now_carried = carried(self.spec.kind, slot);
                if (!now_carried.eql(view.passengers)) {
                    try self.queue(slot, self.withoutRiders(known, view.passengers, now_carried), .{ .passengers = .{ .id = entities.Entities.networkOfSlot(slot), .passengers = now_carried } });
                    view.passengers = now_carried;
                }
            }
            // Data known not to have changed is not compared.
            const now = subject.data orelse view.data;
            const changes: DataChanges = if (subject.data) |data| .between(view.data, data) else .{};
            switch (self.spec.client) {
                .simulates => try self.sendSimulated(slot, subject, &body, view, now, changes, known),
                .unpredictable => |unpredictable| {
                    // ServerEntity.sendChanges: on its interval, an impulse or changed data, its
                    // movement, velocity, data and head; a hurt entity's velocity at once.
                    if ((self.tick_count -% view.started) % unpredictable.update_interval == 0 or subject.impulse or changes.any()) {
                        try self.sendDue(slot, known, self.bodyOf(slot, &body), subject.impulse, unpredictable.track_deltas, view, now, changes);
                    }
                    if (subject.hurt_marked) {
                        try self.queue(slot, known, .{ .velocity = .{ .id = entities.Entities.networkOfSlot(slot), .velocity = self.bodyOf(slot, &body).velocity } });
                    }
                },
            }
            // Those behind were sent none of it, so they are owed it too.
            const asked = self.asked;
            if (asked.any() and tracking.stale(slot).any()) view.owed = view.owed.with(asked);
            if (change) |value| if (!self.personalized()) try self.join(slot, self.spec.identity(self.spec.kind, slot), view, value, &body);
            if (tracking.stale(slot).any()) try self.catchUp(slot, view, &body) else view.owed = .{};
            self.leaving = false;
            // Viewers spawning it now are known once the batch goes: they count as having it.
            const joining = if (change) |value| value.spawn.any() else false;
            view.resting = subject.resting;
            try self.visited(slot, view, subject.resting, joining);
        }

        /// Those who have it but the players who mounted or dismounted it, who are told by their own
        /// riding: ServerEntity.mountedOrDismounted.
        fn withoutRiders(self: *Self, known: bit_sets.Set, was: Passengers, now: Passengers) bit_sets.Set {
            const told = self.row(7);
            for (told, 0..) |*word, at| word.* = known.wordAt(at);
            for ([2]Passengers{ was, now }, [2]Passengers{ now, was }) |side, other| for (side.slice()) |id| {
                if (other.has(id) or id <= 0 or id > entities.Entities.player_ids) continue;
                const player: usize = @intCast(id - 1);
                told[player / @bitSizeOf(usize)] &= ~(@as(usize, 1) << @intCast(player % @bitSizeOf(usize)));
            };
            return self.set(told);
        }

        /// Where the entity in a slot is, asked of its kind once a tick at most.
        fn bodyOf(self: *Self, slot: u32, body: *?Body) Body {
            if (body.* == null) body.* = self.spec.body(self.spec.kind, slot);
            return body.*.?;
        }

        /// Every class of viewer a kind its clients step has.
        fn allClasses(self: *const Self) Classes {
            return if (self.models) |*models| models.all() else 1;
        }

        fn modelOfBody(body: Body) Model {
            return .{ .position = body.position, .velocity = body.velocity, .on_ground = body.on_ground };
        }

        fn exactOfModel(id: i32, model: Model, body: Body) Exact {
            return .{ .id = id, .position = model.position, .velocity = model.velocity, .yaw = body.yaw, .pitch = body.pitch, .on_ground = model.on_ground };
        }

        /// One its clients step: those of its classes that would look apart from it are put
        /// right, and every class is when the server alone changed it, when its clients were
        /// stepping it against what they cannot know and no longer are, when it ticks again after
        /// it was frozen, or when its backstop is due; then its data, after what it changed. Where
        /// the server does not tick it, nothing of how it moves goes. Kinds whose clients step
        /// them have no head of their own.
        fn sendSimulated(self: *Self, slot: u32, subject: Subject, body: *?Body, view: *View, now: Data, changes: DataChanges, known: bit_sets.Set) !void {
            const taken: Models.Owed = if (self.models) |*models| models.takeOwed(slot) else .{};
            if (!self.deps.places.ticksSlot(slot)) {
                // Its clients step one that moves on alone: they are put right once it ticks.
                view.frozen = view.frozen or !subject.resting;
                view.uncertain = false;
                self.unsure.?.remove(slot);
            } else {
                const resumed = view.frozen;
                view.frozen = false;
                var owed = taken.classes;
                const settled = view.uncertain and !subject.uncertain;
                view.uncertain = subject.uncertain;
                if (subject.uncertain) self.unsure.?.insert(slot) else self.unsure.?.remove(slot);
                const due = !subject.resting and self.tick_count -% view.corrected >= backstop_ticks;
                const forced = taken.forced or subject.impulse or subject.hurt_marked or settled or resumed or due;
                if (forced) owed = self.allClasses();
                if (owed != 0) try self.correct(slot, view.id, known, self.bodyOf(slot, body), owed, forced, view);
            }
            if (changes.any()) {
                try self.queue(slot, known, .{ .metadata = .{ .id = entities.Entities.networkOfSlot(slot), .data = now, .changes = changes } });
                view.data = now;
            }
        }

        /// How a class of clients is put right.
        const Fix = union(enum) {
            none,
            /// A motion packet: where it is stands, how it moves is the entity's, as the class's
            /// protocol rounds it.
            motion: [3]f64,
            /// A relative move from its clients' base to where the entity is but for the move's
            /// rounding, and its motion: the cheapest that moves them.
            relative: struct { delta: [3]i16, position: [3]f64 },
            /// A position sync, which puts them and their base where the entity is, and its motion:
            /// for clients whose bases may differ, or are too far off.
            rebase,
            /// The exact state, which is the entity to the bit.
            exact,
        };

        /// The cheapest packets that bring clients holding `held` within the tolerance of the
        /// entity, or `forced`, as near to it as a packet can but for a relative move's rounding,
        /// their motion sent whatever they hold. A class without a model, whose clients may hold
        /// anything, is sent it exactly.
        fn choose(held: ?Model, truth: Model, rounding: u8, forced: bool, tolerance: f64) Fix {
            const model = held orelse return .exact;
            const velocity = rounded(rounding, truth.velocity);
            const placed = model.on_ground == truth.on_ground and std.mem.eql(u64, @ptrCast(&model.position), @ptrCast(&truth.position));
            if (forced and placed and model.settled) return if (std.mem.eql(u64, @ptrCast(&model.velocity), @ptrCast(&velocity))) .none else .{ .motion = velocity };
            if (!forced and !model.apart(truth, tolerance, false)) return .none;
            // Its motion alone only where it is already where the entity is, as after a landing its
            // client bounced from: a model off from its client would leave any place it is off by
            // until it is moved, which puts both right. And only where its last step left it
            // in place: a client a tick behind has yet to make that step, and its motion alone would
            // reach it before it lands.
            const near = for (model.position, truth.position) |held_axis, actual| {
                if (@abs(held_axis - actual) > motion_reach) break false;
            } else true;
            if (near and !forced and model.settled) {
                const moved: Model = .{ .position = model.position, .velocity = velocity, .on_ground = model.on_ground };
                if (model.on_ground == truth.on_ground and !moved.apart(truth, tolerance, false)) return .{ .motion = velocity };
            }
            // Moved, and its motion with it: neither left to what the model makes of its clients,
            // which a client that once went its own way would keep.
            if (model.based) if (relativeMove(model.base, truth.position)) |move| {
                const next: Model = .{ .position = move.position, .velocity = velocity, .on_ground = truth.on_ground };
                if (!next.apart(truth, tolerance, false)) return .{ .relative = .{ .delta = move.delta, .position = move.position } };
            };
            const synced: Model = .{ .position = truth.position, .velocity = velocity, .on_ground = truth.on_ground };
            if (!synced.apart(truth, tolerance, false)) return .rebase;
            return .exact;
        }

        /// The viewers of the classes owed a correction are put right, those alike together: the
        /// same model and protocol rounding take the same packet. `forced`, every class is brought
        /// as near to the entity as a packet can.
        fn correct(self: *Self, slot: u32, id: u64, known: bit_sets.Set, body: Body, owed: Classes, forced: bool, view: *View) !void {
            const network = entities.Entities.networkOfSlot(slot);
            const truth = modelOfBody(body);
            const exact = exactOfModel(network, truth, body);
            if (forced) view.corrected = self.tick_count;
            const models = &(self.models orelse {
                // Its clients step it as the server does, from what they were sent.
                return self.queue(slot, known, .{ .exact = exact });
            });
            var left = owed & models.present(slot, known);
            while (left != 0) {
                const first: u8 = @ctz(left);
                const held = models.modelOf(slot, id, first);
                const rounding = models.roundingOf(first);
                var alike: Classes = 0;
                const viewers = self.row(6);
                @memset(viewers, 0);
                var each = left;
                while (each != 0) : (each &= each - 1) {
                    const class: u8 = @ctz(each);
                    const other = models.modelOf(slot, id, class);
                    // Without a model, the packet is the exact one whatever the rounding.
                    if (held != null and models.roundingOf(class) != rounding) continue;
                    if ((other == null) != (held == null) or (other != null and !other.?.eql(held.?))) continue;
                    alike |= @as(Classes, 1) << @intCast(class);
                    const of_class = models.viewersOf(slot, class, known, self.row(5));
                    for (viewers, 0..) |*word, at| word.* |= of_class.wordAt(at);
                }
                left &= ~alike;
                switch (choose(held, truth, rounding, forced, models.config.tolerance)) {
                    .none => {},
                    .motion => |velocity| {
                        try self.queue(slot, self.set(viewers), .{ .velocity = .{ .id = network, .velocity = truth.velocity } });
                        var moved = held.?;
                        moved.velocity = velocity;
                        try models.assign(slot, id, alike, moved);
                    },
                    .relative => |move| {
                        try self.queue(slot, self.set(viewers), .{ .relative_motion = .{ .id = network, .delta = move.delta, .on_ground = truth.on_ground, .velocity = truth.velocity } });
                        try models.assign(slot, id, alike, .{ .position = move.position, .velocity = rounded(rounding, truth.velocity), .on_ground = truth.on_ground, .on_ground_no_blocks = held.?.on_ground_no_blocks, .base = move.position, .based = true });
                    },
                    .rebase => {
                        try self.queue(slot, self.set(viewers), .{ .sync_motion = .{ .id = network, .position = truth.position, .velocity = truth.velocity, .yaw = body.yaw, .pitch = body.pitch, .on_ground = truth.on_ground } });
                        try models.assign(slot, id, alike, .{ .position = truth.position, .velocity = rounded(rounding, truth.velocity), .on_ground = truth.on_ground, .on_ground_no_blocks = held.?.on_ground_no_blocks, .base = truth.position, .based = true });
                    },
                    .exact => {
                        try self.queue(slot, self.set(viewers), .{ .exact = exact });
                        // Where it is and how it moves, but the flag its client keeps for itself, and
                        // its base, which a teleport leaves.
                        var sent = truth;
                        if (held) |model| {
                            sent.on_ground_no_blocks = model.on_ground_no_blocks;
                            sent.base = model.base;
                            sent.based = model.based;
                        }
                        try models.assign(slot, id, alike, sent);
                    },
                }
            }
        }

        /// An entity gone from memory: only its removal is left, for whoever has it.
        pub fn gone(self: *Self, slot: u32) !void {
            const change = self.tracking.changed(slot) orelse return;
            const removed = self.row(1);
            @memset(removed, 0);
            try self.remove(slot, change.remove, removed);
            self.tracking.confirm(slot, self.tracking.nobody(), self.set(removed));
            // Whom the removal missed still have it, and tracking offers it them again.
            // Its view goes once no client has it: until then it is what they were last sent.
            if (!self.tracking.known(slot).any()) self.drop(slot);
        }

        /// The slot is let go: what is queued of it goes first, as it settles by its slot.
        pub fn forget(self: *Self, slot: u32) !void {
            try self.flushQueued();
            self.drop(slot);
        }

        /// Removals and spawns sent at once, as data written for each recipient apart needs.
        fn pairing(self: *Self, slot: u32, identity: Identity, view: *const View, change: Tracking.Change, body: *?Body) !void {
            const spawned = self.row(0);
            const removed = self.row(1);
            @memset(spawned, 0);
            @memset(removed, 0);
            try self.remove(slot, change.remove, removed);
            if (change.spawn.any()) switch (self.spec.client) {
                .unpredictable => try self.pair(slot, identity, view, change.spawn, spawned, null, false),
                .simulates => {
                    var groups = try self.spawnGroups(slot, view.id, change.spawn, self.bodyOf(slot, body));
                    while (try groups.next()) |group| try self.pair(slot, identity, view, group.viewers, spawned, group.shown, group.exact);
                },
            };
            self.tracking.confirm(slot, self.set(spawned), self.set(removed));
        }

        /// Removals, but not before an event a client is owed of it, in the batch: tracking hears
        /// who took each when the batch goes.
        fn leave(self: *Self, slot: u32, change: Tracking.Change) !void {
            const leaving = self.row(1);
            @memcpy(leaving, self.withoutOwed(slot, change.remove));
            if (!any(leaving)) return;
            _ = try self.queueControl(slot, self.set(leaving), .remove, .{ .remove = entities.Entities.networkOfSlot(slot) });
            self.leaving = true;
        }

        /// Spawns in the batch, so many entities spawning for the same players go at once, each
        /// as its viewers were just sent it.
        fn join(self: *Self, slot: u32, identity: Identity, view: *const View, change: Tracking.Change, body: *?Body) !void {
            const spawned = self.row(0);
            for (spawned, 0..) |*word, at| word.* = change.spawn.wordAt(at);
            if (!any(spawned)) return;
            switch (self.spec.client) {
                .unpredictable => try self.queueSpawn(slot, identity, view, self.set(spawned), null, false),
                .simulates => {
                    var groups = try self.spawnGroups(slot, view.id, self.set(spawned), self.bodyOf(slot, body));
                    while (try groups.next()) |group| try self.queueSpawn(slot, identity, view, group.viewers, group.shown, group.exact);
                },
            }
        }

        /// The new viewers of one its clients step, by what each is to be sent. A class whose
        /// clients have it already is joined as they have it, which an exact state after the
        /// spawn gives; one that has none is sent it as it is, which the spawn alone gives but for
        /// its protocol's rounding of the velocity, and that is what the class then has. Without
        /// models it is sent as it is. Their tick counts begin now, so they are all in this tick's
        /// phase.
        const SpawnGroups = struct {
            sync: *Self,
            slot: u32,
            id: u64,
            recipients: bit_sets.Set,
            body: Body,
            set: u8 = 0,
            done: bool = false,

            const Group = struct { viewers: bit_sets.Set, shown: Exact, exact: bool };

            fn next(self: *SpawnGroups) !?Group {
                const sync = self.sync;
                const network = entities.Entities.networkOfSlot(self.slot);
                const truth = modelOfBody(self.body);
                const models = &(sync.models orelse {
                    if (self.done) return null;
                    self.done = true;
                    return .{ .viewers = self.recipients, .shown = exactOfModel(network, truth, self.body), .exact = false };
                });
                while (self.set < models.sets) {
                    const class = models.startingClass(self.set);
                    self.set += 1;
                    const viewers = models.viewersOf(self.slot, class, self.recipients, sync.row(6));
                    if (!viewers.any()) continue;
                    if (models.modelOf(self.slot, self.id, class)) |model| {
                        // Spawned where the class has it, their base is there: the class keeps one
                        // only where its own is there too.
                        if (!model.based or !std.mem.eql(u64, @ptrCast(&model.base), @ptrCast(&model.position))) try models.assign(self.slot, self.id, @as(Classes, 1) << @intCast(class), model.unbased());
                        return .{ .viewers = viewers, .shown = exactOfModel(network, model, self.body), .exact = true };
                    }
                    // What the spawn gives: where it is, its velocity rounded, and in the air, its
                    // base where it is.
                    try models.assign(self.slot, self.id, @as(Classes, 1) << @intCast(class), .{ .position = truth.position, .velocity = rounded(models.roundingOf(class), truth.velocity), .on_ground = false, .base = truth.position, .based = true });
                    return .{ .viewers = viewers, .shown = exactOfModel(network, truth, self.body), .exact = false };
                }
                return null;
            }
        };

        fn spawnGroups(self: *Self, slot: u32, id: u64, recipients: bit_sets.Set, body: Body) !SpawnGroups {
            if (self.models) |*models| try models.began(slot, recipients);
            return .{ .sync = self, .slot = slot, .id = id, .recipients = recipients, .body = body };
        }

        /// Of the players an entity leaves, those not owed an event of it first: row 4.
        fn withoutOwed(self: *Self, slot: u32, players: bit_sets.Set) []usize {
            const pending = self.row(4);
            for (pending, 0..) |*word, at| word.* = players.wordAt(at);
            for (0..self.held_count) |offset| {
                const at = (self.held_first + offset) % self.held.len;
                if (self.held[at].slot != slot) continue;
                for (pending, self.heldRow(at)) |*word, owed| word.* &= ~owed;
            }
            return pending;
        }

        fn remove(self: *Self, slot: u32, players: bit_sets.Set, removed: []usize) !void {
            const pending = self.withoutOwed(slot, players);
            try self.deliver(self.set(pending), .{ .remove = entities.Entities.networkOfSlot(slot) });
            self.delivery.markReached(removed);
        }

        /// ServerEntity.sendPairingData, batched: the entity as last sent and its data that
        /// differs from the defaults, one group each player takes whole or not at all.
        /// One its clients step is shown as `shown`, with that exact state after it when `exact`.
        fn queueSpawn(self: *Self, slot: u32, identity: Identity, view: *const View, recipients: bit_sets.Set, shown: ?Exact, exact_after: bool) !void {
            if (!try self.queueSpawnAlone(slot, identity, view, recipients, shown, exact_after)) return;
            // ServerEntity.sendPairingData: what it wears, then what it carries.
            try self.pairEquipment(slot, recipients);
            if (view.passengers.count > 0) try self.queue(slot, recipients, .{ .passengers = .{ .id = entities.Entities.networkOfSlot(slot), .passengers = view.passengers } });
        }

        /// The spawn and data of `queueSpawn`, and whether they went into the batch.
        fn queueSpawnAlone(self: *Self, slot: u32, identity: Identity, view: *const View, recipients: bit_sets.Set, shown: ?Exact, exact_after: bool) !bool {
            const id = entities.Entities.networkOfSlot(slot);
            const spawn = spawnOf(id, identity, view, shown);
            const changes = DataChanges.fromDefaults(view.data);
            if (self.tracing) self.traceSend(recipients, .{ .spawn = spawn });
            if (!changes.any() and !exact_after) return self.queueControl(slot, recipients, .spawn, .{ .spawn = spawn });
            if (self.tracing and changes.any()) self.traceSend(recipients, .{ .metadata = .{ .id = id, .data = view.data, .changes = changes } });
            const exact = shown orelse exactOf(id, view);
            if (self.tracing and exact_after) self.traceSend(recipients, .{ .exact = exact });
            const queued: Queued = .{ .slot = slot, .purpose = .spawn };
            const data = .{ id, view.data, changes, &self.spec, @as(?u128, null) };
            for (0..2) |_| {
                // The packets and the bundle around them.
                const count: usize = 1 + @as(usize, @intFromBool(changes.any())) + @intFromBool(exact_after);
                switch (try self.batch.prepare(recipients, count + 2, self, settleQueued)) {
                    .ready => {},
                    // No one to take it now: tracking offers it again next tick.
                    .nobody => return false,
                }
                const sent = if (!exact_after)
                    try self.batch.sendGroup(queued, .{ .{ spawnLegacy, spawnPacked }, writeMetadata }, .{ .{spawn}, data }, &.{ 128, self.dataBytes(slot) })
                else if (changes.any())
                    try self.batch.sendGroup(queued, .{ .{ spawnLegacy, spawnPacked }, writeMetadata, writeExact }, .{ .{spawn}, data, .{exact} }, &.{ 128, self.dataBytes(slot), 128 })
                else
                    try self.batch.sendGroup(queued, .{ .{ spawnLegacy, spawnPacked }, writeExact }, .{ .{spawn}, .{exact} }, &.{ 128, 128 });
                if (sent) return true;
                try self.flushQueued();
            }
            // Refused after the batch went: they have no room.
            self.noteFull(recipients);
            return false;
        }

        /// The entity as last sent, to the bit but for its turn, which views keep packed.
        fn exactOf(id: i32, view: *const View) Exact {
            return .{ .id = id, .position = view.base, .velocity = view.velocity, .yaw = unpack(view.yaw), .pitch = unpack(view.pitch), .on_ground = view.was_on_ground };
        }

        /// ClientboundAddEntityPacket of the entity as last sent, or as `shown`.
        fn spawnOf(id: i32, identity: Identity, view: *const View, shown: ?Exact) Spawn {
            const exact = shown orelse return .{ .id = id, .uuid = identity.uuid, .kind = identity.entity_type, .data = identity.object_data, .position = view.base, .velocity = view.velocity, .yaw = view.yaw, .pitch = view.pitch, .head_yaw = view.head_yaw };
            return .{ .id = id, .uuid = identity.uuid, .kind = identity.entity_type, .data = identity.object_data, .position = exact.position, .velocity = exact.velocity, .yaw = packDegrees(exact.yaw), .pitch = packDegrees(exact.pitch), .head_yaw = view.head_yaw };
        }

        /// A spawn without data, or a removal, in the batch: tracking hears who took it when the
        /// batch goes, and offers it again next tick to whoever did not.
        fn queueControl(self: *Self, slot: u32, recipients: bit_sets.Set, purpose: Purpose, outgoing: Outgoing) !bool {
            if (self.tracing and purpose == .remove) self.traceSend(recipients, outgoing);
            const queued: Queued = .{ .slot = slot, .purpose = purpose };
            for (0..2) |_| {
                switch (try self.batch.prepare(recipients, 1, self, settleQueued)) {
                    .ready => {},
                    .nobody => break,
                }
                const sent = switch (outgoing) {
                    .spawn => |value| try self.batch.send(queued, .{ spawnLegacy, spawnPacked }, .{value}, 128),
                    .remove => |value| try self.batch.send(queued, writeRemove, .{value}, 32),
                    else => unreachable,
                };
                if (sent) return true;
                try self.flushQueued();
            }
            // A removal that could not go leaves its players with the entity, sent nothing more of it.
            if (purpose == .remove) {
                const owed = self.row(4);
                @memset(owed, 0);
                var each = recipients.iterator();
                while (each.next()) |player| if (self.deps.players.records[player].handle != null) put(owed, player);
                self.behind(slot, self.set(owed), .whole, null);
            }
            return false;
        }

        fn fresh(id: u64, subject: Subject, body: Body) View {
            return .{
                .id = id,
                .base = body.position,
                .yaw = packDegrees(body.yaw),
                .pitch = packDegrees(body.pitch),
                .head_yaw = packDegrees(body.head_yaw),
                .velocity = body.velocity,
                .was_on_ground = body.on_ground,
                .data = subject.data orelse .{},
            };
        }

        /// ServerEntity.sendPairingData: the entity as last sent, and its data that differs from
        /// the defaults. Those the spawn was queued for go into `spawned`.
        fn pair(self: *Self, slot: u32, identity: Identity, view: *const View, recipients: bit_sets.Set, spawned: []usize, shown: ?Exact, exact_after: bool) !void {
            const id = entities.Entities.networkOfSlot(slot);
            try self.deliver(recipients, .{ .spawn = spawnOf(id, identity, view, shown) });
            self.delivery.markReached(spawned);
            const changes = DataChanges.fromDefaults(view.data);
            if (changes.any()) try self.deliver(recipients, .{ .metadata = .{ .id = id, .data = view.data, .changes = changes } });
            try self.pairEquipment(slot, recipients);
            if (exact_after) try self.deliver(recipients, .{ .exact = shown orelse exactOf(id, view) });
        }

        /// ServerEntity.sendPairingData for a living entity: what it wears and holds, if anything.
        fn pairEquipment(self: *Self, slot: u32, recipients: bit_sets.Set) !void {
            const equipment = self.spec.equipment orelse return;
            const held = equipment(self.spec.kind, slot).held;
            if (held != 0) try self.deliver(recipients, .{ .equipment = .{ .id = entities.Entities.networkOfSlot(slot), .mask = held } });
        }

        /// Players that missed parts of an entity are sent those, as last sent to everyone, in the
        /// batch. They count as having them from here on, as anyone sent a change does: one the
        /// batch then misses is behind on that part again. Each part costs about what the change
        /// missed did, so a client short of room for a while is not owed more than it can take.
        fn catchUp(self: *Self, slot: u32, view: *View, body: *?Body) !void {
            const tracking = self.tracking;
            const stale = tracking.stale(slot);
            assert(stale.any());
            const caught = self.row(3);
            var anyone = false;
            // Those its removal is queued for are sent nothing more of it.
            for (caught, self.row(1), 0..) |*word, removing, index| {
                word.* &= stale.wordAt(index) & ~(if (self.leaving) removing else 0);
                anyone = anyone or word.* != 0;
            }
            if (!anyone) return;
            assert(view.owed.any());
            const owed = resent(view.owed, view.head_turned, self.spec.passengers != null);
            tracking.caughtUp(slot, self.set(caught));
            if (!tracking.stale(slot).any()) view.owed = .{};
            // What a packet of these misses leaves its client with, until one sets it anew.
            const from = if (view.owed_based) view.owed_base else null;
            self.base_before = from;
            defer self.base_before = null;
            const id = entities.Entities.networkOfSlot(slot);
            if (owed.place or (owed.velocity and self.spec.client == .simulates)) {
                try self.catchUpPlace(slot, id, view, body, self.set(caught), owed, from);
            } else if (owed.velocity) {
                try self.queue(slot, self.set(caught), .{ .velocity = .{ .id = id, .velocity = view.velocity } });
            }
            if (owed.data and DataChanges.all.any()) try self.queue(slot, self.set(caught), .{ .metadata = .{ .id = id, .data = view.data, .changes = .all } });
            if (owed.head) try self.queue(slot, self.set(caught), .{ .head = .{ .id = id, .yaw = view.head_yaw } });
            if (owed.passengers) try self.queue(slot, self.set(caught), .{ .passengers = .{ .id = id, .passengers = view.passengers } });
            if (owed.equipment and self.spec.equipment != null) {
                // Every slot, as one may have come empty.
                try self.deliver(self.set(caught), .{ .equipment = .{ .id = id, .mask = std.math.maxInt(u6) } });
            }
        }

        fn catchUpPlace(self: *Self, slot: u32, id: i32, view: *const View, body: *?Body, caught: bit_sets.Set, owed: Parts, from: ?[3]f64) !void {
            if (self.spec.client == .unpredictable) {
                if (from) |base| if (relativeMove(base, view.base)) |move| {
                    // As the move missed went, and its motion with it if that was missed too.
                    try self.queue(slot, caught, .{ .move_look = .{ .id = id, .delta = move.delta, .yaw = view.yaw, .pitch = view.pitch, .on_ground = view.was_on_ground } });
                    if (owed.velocity) try self.queue(slot, caught, .{ .velocity = .{ .id = id, .velocity = view.velocity } });
                    return;
                };
                return self.queue(slot, caught, .{ .sync = .{ .id = id, .position = view.base, .velocity = view.velocity, .yaw = unpack(view.yaw), .pitch = unpack(view.pitch), .on_ground = view.was_on_ground } });
            }
            const now = self.bodyOf(slot, body);
            const models = &(self.models orelse return self.queue(slot, caught, .{ .exact = exactOfModel(id, modelOfBody(now), now) }));
            // Removals queued go first, so those they reached are not sent this.
            try self.flushQueued();
            var classes = models.present(slot, caught);
            while (classes != 0) : (classes &= classes - 1) {
                const class: u8 = @ctz(classes);
                // As its class has it, unless that is not known or would look apart, as the
                // correction it was owed reached none of its viewers: then as it is.
                const held = models.modelOf(slot, view.id, class);
                const model = if (held != null and !held.?.apart(modelOfBody(now), models.config.tolerance, false)) held.? else fresh: {
                    try models.assign(slot, view.id, @as(Classes, 1) << @intCast(class), modelOfBody(now));
                    break :fresh modelOfBody(now);
                };
                try self.queue(slot, models.viewersOf(slot, class, caught, self.row(6)), .{ .exact = exactOfModel(id, model, now) });
                // A teleport leaves the base of each where it was, and those behind may have
                // missed moves that set the rest's: the class's base is not known.
                if (model.based) try models.assign(slot, view.id, @as(Classes, 1) << @intCast(class), model.unbased());
            }
        }

        fn unpack(angle: i8) f32 {
            return @as(f32, @floatFromInt(angle)) * 360.0 / 256.0;
        }

        fn sendDue(self: *Self, slot: u32, known: bit_sets.Set, subject: Body, impulse: bool, track_deltas: bool, view: *View, now: Data, changes: DataChanges) !void {
            const yaw = packDegrees(subject.yaw);
            const pitch = packDegrees(subject.pitch);
            const turned = @abs(@as(i32, yaw) - view.yaw) >= 1 or @abs(@as(i32, pitch) - view.pitch) >= 1;
            view.teleport_delay += 1;
            // One where it was last sent moved by nothing, which spares the rounding.
            const encoded: [3]i64 = if (std.meta.eql(subject.position, view.base)) .{ 0, 0, 0 } else .{ encode(subject.position[0]) - encode(view.base[0]), encode(subject.position[1]) - encode(view.base[1]), encode(subject.position[2]) - encode(view.base[2]) };
            const delta: [3]f64 = .{ @as(f64, @floatFromInt(encoded[0])) / 4096.0, @as(f64, @floatFromInt(encoded[1])) / 4096.0, @as(f64, @floatFromInt(encoded[2])) / 4096.0 };
            const moved = delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2] >= @as(f64, @as(f32, 7.6293945e-6));
            const position_due = moved or (self.tick_count -% view.started) % 60 == 0;
            var sent_position = false;
            var sent_rotation = false;
            const far = for (encoded) |component| {
                if (component < -32768 or component > 32767) break true;
            } else false;
            const Movement = enum { none, sync, position, rotation, both };
            var movement: Movement = .none;
            if (far or view.teleport_delay > 400 or view.was_on_ground != subject.on_ground) {
                view.was_on_ground = subject.on_ground;
                view.teleport_delay = 0;
                movement = .sync;
                sent_position = true;
                sent_rotation = true;
            } else if (!position_due or !turned) {
                if (position_due) {
                    movement = .position;
                    sent_position = true;
                } else if (turned) {
                    movement = .rotation;
                    sent_rotation = true;
                }
            } else {
                movement = .both;
                sent_position = true;
                sent_rotation = true;
            }
            const id = entities.Entities.networkOfSlot(slot);
            var velocity_due = false;
            if (impulse or track_deltas) {
                const difference: [3]f64 = .{ subject.velocity[0] - view.velocity[0], subject.velocity[1] - view.velocity[1], subject.velocity[2] - view.velocity[2] };
                const squared = difference[0] * difference[0] + difference[1] * difference[1] + difference[2] * difference[2];
                const length = subject.velocity[0] * subject.velocity[0] + subject.velocity[1] * subject.velocity[1] + subject.velocity[2] * subject.velocity[2];
                velocity_due = squared > 1.0e-7 or (squared > 0 and length == 0);
            }
            if (velocity_due) {
                view.velocity = subject.velocity;
                try self.queue(slot, known, .{ .velocity = .{ .id = id, .velocity = view.velocity } });
            }
            const short: [3]i16 = .{ @truncate(encoded[0]), @truncate(encoded[1]), @truncate(encoded[2]) };
            switch (movement) {
                .none => {},
                .sync => try self.queue(slot, known, .{ .sync = .{ .id = id, .position = subject.position, .velocity = subject.velocity, .yaw = subject.yaw, .pitch = subject.pitch, .on_ground = subject.on_ground } }),
                .position => try self.queue(slot, known, .{ .relative = .{ .id = id, .delta = short, .on_ground = subject.on_ground } }),
                .rotation => try self.queue(slot, known, .{ .look = .{ .id = id, .yaw = yaw, .pitch = pitch, .on_ground = subject.on_ground } }),
                .both => try self.queue(slot, known, .{ .move_look = .{ .id = id, .delta = short, .yaw = yaw, .pitch = pitch, .on_ground = subject.on_ground } }),
            }
            // What follows goes to those that took the move, or fell behind by it.
            if (sent_position) {
                view.base = subject.position;
                self.tracking.history.record(id, subject.position);
            }
            if (changes.any()) {
                try self.queue(slot, known, .{ .metadata = .{ .id = id, .data = now, .changes = changes } });
                view.data = now;
            }
            if (sent_rotation) {
                view.yaw = yaw;
                view.pitch = pitch;
            }
            const head = packDegrees(subject.head_yaw);
            if (@abs(@as(i32, head) - view.head_yaw) >= 1) {
                try self.queue(slot, known, .{ .head = .{ .id = id, .yaw = head } });
                view.head_yaw = head;
                view.head_turned = true;
            }
        }

        // Events.

        /// What befell the entity in a slot, for whoever has it when its turn comes: sent then,
        /// before its removal, and again to whoever had no room for it. Past the events pending,
        /// those go to whoever has their entities now.
        pub fn hold(self: *Self, slot: u32, event: Event) !void {
            if (!self.running) return;
            if (self.pending_count == self.pending.len) try self.holdPending();
            self.pending[self.pending_count] = .{ .slot = slot, .event = event };
            self.pending_count += 1;
        }

        fn holdPending(self: *Self) !void {
            defer self.pending_count = 0;
            for (self.pending[0..self.pending_count]) |pending| try self.holdNow(pending.slot, pending.event);
        }

        /// An event for whoever has its entity now. Past the events held, what is held goes now,
        /// and then the oldest is let go.
        fn holdNow(self: *Self, slot: u32, event: Event) !void {
            const known = self.tracking.known(slot);
            if (!known.any()) return;
            if (self.held_count == self.held.len) try self.sendHeld();
            if (self.held_count == self.held.len) {
                self.held_first = (self.held_first + 1) % self.held.len;
                self.held_count -= 1;
            }
            const at = (self.held_first + self.held_count) % self.held.len;
            self.held_count += 1;
            for (self.heldRow(at), 0..) |*word, index| word.* = known.wordAt(index);
            // Whose it is, as the slot may be another's by the time it goes.
            self.held[at] = .{ .slot = slot, .id = self.views.at(slot).id, .event = event };
        }

        /// Held events to whoever is owed them, in order: one with no room for an event gets no
        /// later one until it has room.
        fn sendHeld(self: *Self) !void {
            if (self.held_count == 0) return;
            try self.flushQueued();
            const blocked = self.row(4);
            @memset(blocked, 0);
            const pending = self.row(3);
            for (0..self.held_count) |offset| {
                const at = (self.held_first + offset) % self.held.len;
                const held = self.held[at];
                const owed = self.heldRow(at);
                // Its entity is gone and its slot another's: no one is owed it now.
                if (self.views.at(held.slot).id != held.id) {
                    @memset(owed, 0);
                    continue;
                }
                // Only those who still have it: one that reconnected since never saw it.
                const known = self.tracking.known(held.slot);
                for (owed, 0..) |*word, index| word.* &= known.wordAt(index);
                for (pending, owed, blocked) |*word, value, stop| word.* = value & ~stop;
                if (!any(pending)) continue;
                const id = entities.Entities.networkOfSlot(held.slot);
                try self.deliver(self.set(pending), switch (held.event) {
                    .status => |status| .{ .status = .{ .id = id, .status = status } },
                    .animation => |animation| .{ .animation = .{ .id = id, .animation = animation } },
                    .damage => |damage| .{ .damage = .{ .id = id, .type_id = damage.type_id, .cause = damage.cause } },
                    .collect => |taken| .{ .collect = .{ .id = id, .collector = taken.collector, .count = taken.count } },
                });
                for (self.delivery.reachedPlayers()) |player| owed[player / 64] &= ~(@as(usize, 1) << @intCast(player % 64));
                // Whoever left has nothing owed.
                var each = self.set(owed).iterator();
                while (each.next()) |player| if (self.deps.players.records[player].handle == null) {
                    owed[player / 64] &= ~(@as(usize, 1) << @intCast(player % 64));
                };
            }
            // Those sent to everyone leave from the front.
            while (self.held_count > 0 and !any(self.heldRow(self.held_first))) {
                self.held_first = (self.held_first + 1) % self.held.len;
                self.held_count -= 1;
            }
            // Whom an event missed stay owed it in its row.
        }

        // Sending.

        /// Sends a packet to a set of players now, noting who got it and who missed it: what was
        /// queued goes first.
        fn deliver(self: *Self, recipients: bit_sets.Set, outgoing: Outgoing) !void {
            try self.flushQueued();
            const delivery = &self.delivery;
            if (!recipients.any()) {
                delivery.reached_count = 0;
                return;
            }
            if (self.tracing) self.traceSend(recipients, outgoing);
            switch (outgoing) {
                .status => |value| try delivery.send(recipients, writeStatus, .{ value.id, value.status }, 32),
                .remove => |value| try delivery.send(recipients, writeRemove, .{value}, 32),
                .spawn => |value| try delivery.send(recipients, .{ spawnLegacy, spawnPacked }, .{value}, 128),
                .metadata => |value| try self.deliverData(recipients, value.id, value.data, value.changes),
                .velocity => |value| try delivery.send(recipients, .{ writeVelocityLegacy, writeVelocityPacked }, .{ value.id, value.velocity }, 64),
                .sync => |value| try delivery.send(recipients, write_sync, .{ value.id, value.position, value.velocity, value.yaw, value.pitch, value.on_ground }, 128),
                .exact => |value| try delivery.send(recipients, writeExact, .{value}, 128),
                .relative => |value| try delivery.send(recipients, write_relative, .{ value.id, value.delta, value.on_ground }, 32),
                .relative_motion => |value| try delivery.sendGroup(recipients, .{ write_relative, .{ writeVelocityLegacy, writeVelocityPacked } }, .{ .{ value.id, value.delta, value.on_ground }, .{ value.id, value.velocity } }, &.{ 32, 64 }),
                .sync_motion => |value| try delivery.sendGroup(recipients, .{ write_sync, .{ writeVelocityLegacy, writeVelocityPacked } }, .{ .{ value.id, value.position, value.velocity, value.yaw, value.pitch, value.on_ground }, .{ value.id, value.velocity } }, &.{ 128, 64 }),
                .look => |value| try delivery.send(recipients, write_look, .{ value.id, value.yaw, value.pitch, value.on_ground }, 32),
                .move_look => |value| try delivery.send(recipients, write_move_look, .{ value.id, value.delta, value.yaw, value.pitch, value.on_ground }, 32),
                .head => |value| try delivery.send(recipients, writeHead, .{ value.id, value.yaw }, 32),
                .damage => |value| try delivery.send(recipients, writeDamage, .{ value.id, value.type_id, value.cause }, 32),
                .animation => |value| try if (Players.Animation.isSwing(value.animation))
                    delivery.send(recipients, Players.write_swing, .{ value.id, value.animation }, 32)
                else
                    delivery.send(recipients, Players.write_animation, .{ value.id, value.animation }, 32),
                .collect => |value| try delivery.send(recipients, writeCollect, .{ value.id, value.collector, value.count }, 32),
                .passengers => |value| try delivery.send(recipients, writePassengers, .{ value.id, value.passengers }, 64),
                .equipment => |value| try self.deliverEquipment(recipients, value.id, value.mask),
            }
            const parts = partsOf(outgoing);
            self.asked = self.asked.with(parts);
        }

        /// What of an entity a packet puts right.
        fn partsOf(outgoing: Outgoing) Parts {
            return switch (outgoing) {
                .sync, .exact, .relative, .relative_motion, .sync_motion, .look, .move_look => .{ .place = true },
                .velocity => .{ .velocity = true },
                .head => .{ .head = true },
                .metadata => .{ .data = true },
                .equipment => .{ .equipment = true },
                .passengers => .{ .passengers = true },
                .status, .remove, .spawn, .damage, .animation, .collect => .{},
            };
        }

        /// Folds a packet asked to be sent, and whom to, into the trace when tests ask for one.
        fn traceSend(self: *Self, recipients: bit_sets.Set, outgoing: Outgoing) void {
            if (!self.tracing) return;
            var hasher = std.hash.Wyhash.init(self.traced);
            hasher.update(std.mem.asBytes(&self.tick_count));
            hasher.update(&.{@backingInt(outgoing)});
            switch (outgoing) {
                inline else => |value| trace(&hasher, value),
            }
            var who = recipients.iterator();
            while (who.next()) |player| hasher.update(std.mem.asBytes(&player));
            self.traced = hasher.final();
        }

        /// Queues a delta of the entity in a slot for a set of players, with others for the same
        /// players: whom it misses learn so when the batch goes, and are owed it whole.
        fn queue(self: *Self, slot: u32, recipients: bit_sets.Set, outgoing: Outgoing) !void {
            const parts = partsOf(outgoing);
            assert(parts.any());
            self.asked = self.asked.with(parts);
            if (!recipients.any()) return;
            if (self.tracing) self.traceSend(recipients, outgoing);
            // Room the batch lacks sends what it holds; a second miss means its players have none.
            // A bundle's two packets, and its delimiters.
            const count: usize = switch (outgoing) {
                .relative_motion, .sync_motion => 4,
                else => 1,
            };
            for (0..2) |_| {
                switch (try self.batch.prepare(recipients, count, self, settleQueued)) {
                    .ready => {},
                    // None of them playing yet, or none with room: they are owed it all the same.
                    .nobody => break,
                }
                const queued: Queued = .{ .slot = slot, .purpose = .delta, .parts = parts, .base = self.baseOf(slot, parts) };
                const sent = switch (outgoing) {
                    .metadata => |value| if (self.personalized()) {
                        // Written for each recipient apart: it goes alone, so the batch takes the rest.
                        try self.flushQueued();
                        try self.deliverData(recipients, value.id, value.data, value.changes);
                        return;
                    } else try self.batch.send(queued, writeMetadata, .{ value.id, value.data, value.changes, &self.spec, @as(?u128, null) }, self.dataBytes(slot)),
                    .velocity => |value| try self.batch.send(queued, .{ writeVelocityLegacy, writeVelocityPacked }, .{ value.id, value.velocity }, 64),
                    .sync => |value| try self.batch.send(queued, write_sync, .{ value.id, value.position, value.velocity, value.yaw, value.pitch, value.on_ground }, 128),
                    .exact => |value| try self.batch.send(queued, writeExact, .{value}, 128),
                    .relative => |value| try self.batch.send(queued, write_relative, .{ value.id, value.delta, value.on_ground }, 32),
                    .relative_motion => |value| try self.batch.sendGroup(queued, .{ write_relative, .{ writeVelocityLegacy, writeVelocityPacked } }, .{ .{ value.id, value.delta, value.on_ground }, .{ value.id, value.velocity } }, &.{ 32, 64 }),
                    .sync_motion => |value| try self.batch.sendGroup(queued, .{ write_sync, .{ writeVelocityLegacy, writeVelocityPacked } }, .{ .{ value.id, value.position, value.velocity, value.yaw, value.pitch, value.on_ground }, .{ value.id, value.velocity } }, &.{ 128, 64 }),
                    .look => |value| try self.batch.send(queued, write_look, .{ value.id, value.yaw, value.pitch, value.on_ground }, 32),
                    .move_look => |value| try self.batch.send(queued, write_move_look, .{ value.id, value.delta, value.yaw, value.pitch, value.on_ground }, 32),
                    .head => |value| try self.batch.send(queued, writeHead, .{ value.id, value.yaw }, 32),
                    .passengers => |value| try self.batch.send(queued, writePassengers, .{ value.id, value.passengers }, 64),
                    else => unreachable,
                };
                if (sent) return;
                try self.flushQueued();
            }
            // Nothing went: those in a session are owed it whole.
            const owed = self.row(4);
            @memset(owed, 0);
            var each = recipients.iterator();
            while (each.next()) |player| if (self.deps.players.records[player].handle != null) put(owed, player);
            self.behind(slot, self.set(owed), parts, self.baseOf(slot, parts));
        }

        /// What a packet the batch held is for, and of which entity.
        const Purpose = enum { delta, spawn, remove };
        /// `base` is the one those it goes to have without it.
        const Queued = struct { slot: u32, purpose: Purpose, parts: Parts = .{}, base: ?[3]f64 = null };

        /// The base of those who miss a packet of these parts of the entity being updated, which
        /// holds no move sent before it in this update: every packet of an entity's update but the
        /// first to set its base goes to clients that took that one, or fell behind by it.
        fn baseOf(self: *const Self, slot: u32, parts: Parts) ?[3]f64 {
            if (self.spec.client != .unpredictable) return null;
            return if (parts.place) self.base_before else self.views.at(slot).base;
        }

        /// What a queued packet reached: whom a delta missed are behind; tracking hears who took a
        /// spawn or a removal.
        fn settleQueued(self: *Self, queued: Queued, accepted: bit_sets.Set, _: usize) !void {
            const tracking = self.tracking;
            switch (queued.purpose) {
                .delta => {
                    const missed = self.batch.missedOf(accepted);
                    if (missed.any()) {
                        self.noteFull(missed);
                        self.behind(queued.slot, missed, queued.parts, queued.base);
                    }
                    // One that missed what went before took this move: its base is not theirs.
                    if (queued.parts.place) {
                        const view = self.views.at(queued.slot);
                        const stale = tracking.stale(queued.slot);
                        if (view.owed_based) for (0..self.words) |at| {
                            if (stale.wordAt(at) & accepted.wordAt(at) != 0) view.owed_based = false;
                        };
                    }
                },
                .spawn => {
                    tracking.confirm(queued.slot, accepted, tracking.nobody());
                    // Those it missed had no room.
                    const missed = self.batch.missedOf(accepted);
                    if (missed.any()) self.noteFull(missed);
                },
                .remove => {
                    tracking.confirm(queued.slot, tracking.nobody(), accepted);
                    // Those it missed still have the entity and were sent nothing more of it: behind.
                    const missed = self.batch.missedOf(accepted);
                    if (missed.any()) {
                        self.noteFull(missed);
                        self.behind(queued.slot, missed, .whole, null);
                    }
                },
            }
        }

        fn flushQueued(self: *Self) !void {
            try self.batch.flush(self, settleQueued);
        }

        /// A packet to some of an entity's viewers.
        const Outgoing = union(enum) {
            status: struct { id: i32, status: u8 },
            remove: i32,
            spawn: Spawn,
            metadata: struct { id: i32, data: Data, changes: DataChanges },
            velocity: struct { id: i32, velocity: [3]f64 },
            sync: struct { id: i32, position: [3]f64, velocity: [3]f64, yaw: f32, pitch: f32, on_ground: bool },
            exact: Exact,
            relative: struct { id: i32, delta: [3]i16, on_ground: bool },
            /// A relative move and the motion after it, bundled: a client takes both on one frame, as
            /// it takes a teleport, or neither.
            relative_motion: struct { id: i32, delta: [3]i16, on_ground: bool, velocity: [3]f64 },
            /// A position sync and the motion after it, bundled.
            sync_motion: struct { id: i32, position: [3]f64, velocity: [3]f64, yaw: f32, pitch: f32, on_ground: bool },
            look: struct { id: i32, yaw: i8, pitch: i8, on_ground: bool },
            move_look: struct { id: i32, delta: [3]i16, yaw: i8, pitch: i8, on_ground: bool },
            head: struct { id: i32, yaw: i8 },
            damage: struct { id: i32, type_id: i32, cause: i32 },
            animation: struct { id: i32, animation: u8 },
            collect: struct { id: i32, collector: i32, count: i32 },
            passengers: struct { id: i32, passengers: Passengers },
            equipment: struct { id: i32, mask: u6 },
        };

        /// Room for one entity's data packet, as its kind says.
        fn dataBytes(self: *Self, slot: u32) usize {
            const bytes = self.spec.data_bytes orelse return 256;
            return bytes(self.spec.kind, slot);
        }

        fn personalized(self: *const Self) bool {
            const personal = self.spec.personalized orelse return false;
            return personal(self.spec.kind);
        }

        /// What a kind may write for each recipient apart.
        const Written = union(enum) {
            metadata: struct { data: Data, changes: DataChanges },
            equipment: struct { mask: u6, writer: EquipmentWriter },
        };

        /// An entity's data to a set of players: to all at once, or written for each apart, the
        /// delivery then saying whom all of them reached and missed.
        fn deliverData(self: *Self, recipients: bit_sets.Set, id: i32, data: Data, changes: DataChanges) !void {
            try self.deliverWritten(recipients, id, .{ .metadata = .{ .data = data, .changes = changes } });
        }

        /// What an entity wears in the slots of a mask, as its data goes: stacks are written for
        /// each recipient apart where its data is.
        fn deliverEquipment(self: *Self, recipients: bit_sets.Set, id: i32, mask: u6) !void {
            const writer = self.spec.equipment.?(self.spec.kind, entities.Entities.slotOfNetwork(id)).writer;
            try self.deliverWritten(recipients, id, .{ .equipment = .{ .mask = mask, .writer = writer } });
        }

        fn deliverWritten(self: *Self, recipients: bit_sets.Set, id: i32, written: Written) !void {
            const delivery = &self.delivery;
            if (!self.personalized()) return self.sendWritten(recipients, id, written, null);
            const reached = self.personal;
            var reached_count: usize = 0;
            const alone = self.row(5);
            var each = recipients.iterator();
            while (each.next()) |player| {
                @memset(alone, 0);
                put(alone, player);
                try self.sendWritten(self.set(alone), id, written, self.deps.players.records[player].uuid);
                for (delivery.reachedPlayers()) |at| {
                    reached[reached_count] = at;
                    reached_count += 1;
                }
            }
            @memcpy(delivery.reached[0..reached_count], reached[0..reached_count]);
            delivery.reached_count = reached_count;
        }

        /// Room for an equipment packet: six stacks with their components.
        const equipment_bytes = 4096;

        fn sendWritten(self: *Self, recipients: bit_sets.Set, id: i32, written: Written, recipient: ?u128) !void {
            switch (written) {
                .metadata => |value| try self.delivery.send(recipients, writeMetadata, .{ id, value.data, value.changes, &self.spec, recipient }, self.dataBytes(entities.Entities.slotOfNetwork(id))),
                .equipment => |value| try self.delivery.send(recipients, writeEquipment, .{ id, value.mask, value.writer, recipient }, equipment_bytes),
            }
        }

        /// ClientboundSetEquipmentPacket: the slots of the mask in EquipmentSlot's order.
        fn writeEquipment(packet: wire.play.toClient.packet_set_equipment.Writer, registry: packets.Registry, id: i32, mask: u6, writer: EquipmentWriter, recipient: ?u128) ![]u8 {
            assert(mask != 0);
            var equipments = try (try packet.entity(id)).slots(@popCount(mask));
            var each = mask;
            while (each != 0) : (each &= each - 1) {
                const at: u3 = @intCast(@ctz(each));
                const entry = (try equipments.next()).?;
                var item = try (try entry.first(at)).second();
                const done = try writer.write(writer.context, entities.Entities.slotOfNetwork(id), at, try item.begin(), registry, recipient);
                try equipments.advance(try item.advance(done));
            }
            return (try equipments.finish()).finish();
        }

        fn writeMetadata(packet: wire.play.toClient.packet_set_entity_data.Writer, registry: packets.Registry, id: i32, data: Data, changes: DataChanges, spec: *const Spec, recipient: ?u128) ![]u8 {
            // Counted first: a field of the data the entity does not have, as a species' own entries
            // another species lacks, is not written, so the changes do not say how many are.
            var counting: Entries = .{ .list = null, .protocol = packet.layoutProtocol(), .slot = entities.Entities.slotOfNetwork(id), .recipient = recipient, .registry = registry };
            try spec.write_data(spec.kind, &counting, data, changes);
            var list = try (try packet.id(id)).packedItems(counting.written);
            var entries: Entries = .{ .list = &list, .protocol = counting.protocol, .slot = counting.slot, .recipient = recipient, .registry = registry };
            try spec.write_data(spec.kind, &entries, data, changes);
            assert(entries.written == counting.written);
            return (try list.finish()).finish();
        }
    };
}

/// What replication sends of entities once they ticked, as turns in a fixed order: every kind's
/// sync, and what else goes between them. Kinds register theirs as they begin, so a kind comes and
/// goes with its own plugin. `EntitySyncPass` starts them once tracking is there and runs them.
pub const EntitySyncs = struct {
    pub const id = "lightning_rod:entity_syncs";
    pub const Configuration = struct {
        /// Events each kind holds at once for viewers not yet sent them, past which the oldest go.
        events: usize = 1024,
        /// Keep a hash of every packet each kind asks to be sent and whom to, for runs to be
        /// compared by.
        trace_sends: bool = false,
    };
    pub const Dependencies = struct { players: *Players, sessions: *sessions.Service, packets: *packets.Packets, entities: *entities.Entities };

    /// Something sent each tick in its place among the rest.
    pub const Turn = struct {
        context: *anyopaque,
        /// Its place, the lowest first: the kinds keep the order their replication ran in as
        /// plugins of their own, projectiles 10, orbs 20, mobs 30, boats 40, primed TNT 50,
        /// falling blocks 60, players' equipment 70, items 80.
        order: u8,
        tick: *const fn (context: *anyopaque) anyerror!void,
        /// Told who tracks entities, before the first tick.
        start: ?*const fn (context: *anyopaque, tracking: *Tracking) anyerror!void = null,
        /// Told an entity started or stopped ticking, as its column did or it moved.
        turned: ?*const fn (context: *anyopaque, slot: u32) void = null,
    };
    const max_turns = 16;

    config: Configuration,
    deps: Dependencies,
    turns: [max_turns]Turn = undefined,
    count: usize = 0,
    started: bool = false,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*EntitySyncs {
        if (config.events == 0) return error.InvalidEventCapacity;
        const self = try allocator.create(EntitySyncs);
        self.* = .{ .config = config, .deps = deps };
        deps.entities.places.turning = .{ .context = self, .function = turned };
        return self;
    }

    /// A turn of its own, in its order among the rest: two never share one.
    pub fn add(self: *EntitySyncs, turn: Turn) !void {
        if (self.started) return error.AlreadyStarted;
        if (self.count == max_turns) return error.TooManyTurns;
        var at = self.count;
        while (at > 0 and self.turns[at - 1].order > turn.order) : (at -= 1) self.turns[at] = self.turns[at - 1];
        if (at > 0 and self.turns[at - 1].order == turn.order) return error.TurnTaken;
        self.turns[at] = turn;
        self.count += 1;
    }

    /// The turns in order.
    pub fn all(self: *const EntitySyncs) []const Turn {
        return self.turns[0..self.count];
    }

    fn start(self: *EntitySyncs, tracking: *Tracking) !void {
        assert(!self.started);
        self.started = true;
        for (self.all()) |turn| if (turn.start) |begin| try begin(turn.context, tracking);
    }

    fn tick(self: *EntitySyncs) !void {
        for (self.all()) |turn| try turn.tick(turn.context);
    }

    fn turned(context: *anyopaque, slot: u32) void {
        const self: *EntitySyncs = @ptrCast(@alignCast(context));
        for (self.all()) |turn| if (turn.turned) |told| told(turn.context, slot);
    }
};

/// Runs the turns of `EntitySyncs` each tick, after tracking's second pass.
pub const EntitySyncPass = struct {
    pub const id = "lightning_rod:entity_sync_pass";
    pub const Configuration = struct {};
    pub const Dependencies = struct { syncs: *EntitySyncs, tracking: *Tracking };

    syncs: *EntitySyncs,

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*EntitySyncPass {
        const self = try allocator.create(EntitySyncPass);
        self.* = .{ .syncs = deps.syncs };
        try deps.syncs.start(deps.tracking);
        return self;
    }

    pub fn tick(self: *EntitySyncPass) !void {
        try self.syncs.tick();
    }
};

/// Hashes a value field by field, so padding and an empty optional's payload are left out.
fn trace(hasher: *std.hash.Wyhash, value: anytype) void {
    switch (@typeInfo(@TypeOf(value))) {
        .@"struct" => |info| inline for (info.field_names) |name| trace(hasher, @field(value, name)),
        .array => for (value) |item| trace(hasher, item),
        .optional => if (value) |inner| {
            hasher.update(&.{1});
            trace(hasher, inner);
        } else hasher.update(&.{0}),
        .@"union" => switch (value) {
            inline else => |inner, tag| {
                hasher.update(&.{@backingInt(tag)});
                trace(hasher, inner);
            },
        },
        .bool => hasher.update(&.{@intFromBool(value)}),
        else => hasher.update(std.mem.asBytes(&value)),
    }
}

/// MathHelper.packDegrees.
pub fn packDegrees(value: f32) i8 {
    return @truncate(floorFloat(value * 256.0 / 360.0));
}

/// MathHelper.floor of a float, as Java's int conversion takes it.
fn floorFloat(value: f32) i32 {
    const truncated: i32 = if (std.math.isNan(value)) 0 else if (value >= 2147483647.0) std.math.maxInt(i32) else if (value <= -2147483648.0) std.math.minInt(i32) else @intFromFloat(value);
    return if (value < @as(f32, @floatFromInt(truncated))) truncated - 1 else truncated;
}

/// VecDeltaCodec.encode: Math.round, ties toward positive infinity.
fn encode(value: f64) i64 {
    const scaled = value * 4096.0;
    const whole = @floor(scaled);
    return @as(i64, @intFromFloat(whole)) + @intFromBool(scaled - whole >= 0.5);
}

/// What a relative move from `base` to `position` carries, as VecDeltaCodec counts it, and where
/// its decode puts a client: an axis it does not move keeps the base's. Null where an axis is
/// past what a short holds.
fn relativeMove(base: [3]f64, position: [3]f64) ?struct { delta: [3]i16, position: [3]f64 } {
    var delta: [3]i16 = undefined;
    for (&delta, base, position) |*axis, from, to| {
        const moved = encode(to) - encode(from);
        if (moved < std.math.minInt(i16) or moved > std.math.maxInt(i16)) return null;
        axis.* = @intCast(moved);
    }
    var decoded = base;
    for (&decoded, base, delta) |*axis, from, moved| {
        if (moved != 0) axis.* = @as(f64, @floatFromInt(encode(from) + moved)) / 4096.0;
    }
    return .{ .delta = delta, .position = decoded };
}

/// ClientboundAddEntityPacket's fields, as last sent.
const Spawn = struct {
    id: i32,
    uuid: u128,
    kind: u32,
    data: ObjectData,
    position: [3]f64,
    velocity: [3]f64,
    yaw: i8,
    pitch: i8,
    head_yaw: i8,
};

fn spawnLegacy(packet: wire.play.toClient.packet_add_entity.Writer, registry: packets.Registry, spawn: Spawn) ![]u8 {
    const positioned = try (try (try (try (try (try packet.id(spawn.id)).uuid(spawn.uuid)).type(try registry.entityId(@intCast(spawn.kind)))).x(spawn.position[0])).y(spawn.position[1])).z(spawn.position[2]);
    const data = try (try (try (try positioned.xRot(spawn.pitch)).yRot(spawn.yaw)).yHeadRot(spawn.head_yaw)).data(try spawn.data.written(registry));
    return (try (try (try data.xa(shortVelocity(spawn.velocity[0]))).ya(shortVelocity(spawn.velocity[1]))).za(shortVelocity(spawn.velocity[2]))).finish();
}

fn shortVelocity(value: f64) i16 {
    return @intFromFloat(std.math.clamp(value, -3.9, 3.9) * 8000);
}

fn spawnPacked(packet: packed_wire.play.toClient.packet_add_entity.Writer, registry: packets.Registry, spawn: Spawn) ![]u8 {
    const positioned = try (try (try (try (try (try packet.id(spawn.id)).uuid(spawn.uuid)).type(try registry.entityId(@intCast(spawn.kind)))).x(spawn.position[0])).y(spawn.position[1])).z(spawn.position[2]);
    const rotated = try (try (try (try positioned.movement(.{ .x = spawn.velocity[0], .y = spawn.velocity[1], .z = spawn.velocity[2] })).xRot(spawn.pitch)).yRot(spawn.yaw)).yHeadRot(spawn.head_yaw);
    return (try rotated.data(try spawn.data.written(registry))).finish();
}

pub const write_relative = .{ writeRelative, writeRelativeSteps };
pub const write_look = .{ writeLook, writeLookGrounded };
pub const write_move_look = .{ writeMoveLook, writeMoveLookSteps };

fn writeRelative(packet: wire.play.toClient.packet_move_entity_pos.Writer, id: i32, delta: [3]i16, on_ground: bool) ![]u8 {
    return (try (try (try (try (try packet.entityId(id)).xa(delta[0])).ya(delta[1])).za(delta[2])).onGround(on_ground)).finish();
}

fn writeLook(packet: wire.play.toClient.packet_move_entity_rot.Writer, id: i32, yaw: i8, pitch: i8, on_ground: bool) ![]u8 {
    return (try (try (try (try packet.entityId(id)).yRot(yaw)).xRot(pitch)).onGround(on_ground)).finish();
}

fn writeMoveLook(packet: wire.play.toClient.packet_move_entity_pos_rot.Writer, id: i32, delta: [3]i16, yaw: i8, pitch: i8, on_ground: bool) ![]u8 {
    return (try (try (try (try (try (try (try packet.entityId(id)).xa(delta[0])).ya(delta[1])).za(delta[2])).yRot(yaw)).xRot(pitch)).onGround(on_ground)).finish();
}

/// From 26.3 a move may be steps over ticks, counted with whether it is on the ground ahead of
/// them. One move is no steps and its delta.
fn writeRelativeSteps(packet: wire_26_3.play.toClient.packet_move_entity_pos.Writer, id: i32, delta: [3]i16, on_ground: bool) ![]u8 {
    var moved = try (try (try packet.entityId(id)).flags(.{ .stepCount = 0, .onGround = on_ground })).delta();
    var linear = try (try moved.begin()).case_0();
    return (try moved.advance(try linear.advance(try (try (try (try linear.begin()).xa(delta[0])).ya(delta[1])).za(delta[2])))).finish();
}

/// From 26.3 whether it is on the ground goes ahead of where it looks.
fn writeLookGrounded(packet: wire_26_3.play.toClient.packet_move_entity_rot.Writer, id: i32, yaw: i8, pitch: i8, on_ground: bool) ![]u8 {
    return (try (try (try (try packet.entityId(id)).onGround(on_ground)).yRot(yaw)).xRot(pitch)).finish();
}

fn writeMoveLookSteps(packet: wire_26_3.play.toClient.packet_move_entity_pos_rot.Writer, id: i32, delta: [3]i16, yaw: i8, pitch: i8, on_ground: bool) ![]u8 {
    var moved = try (try (try packet.entityId(id)).flags(.{ .stepCount = 0, .onGround = on_ground })).delta();
    var linear = try (try moved.begin()).case_0();
    const placed = try moved.advance(try linear.advance(try (try (try (try linear.begin()).xa(delta[0])).ya(delta[1])).za(delta[2])));
    return (try (try placed.yRot(yaw)).xRot(pitch)).finish();
}

/// An entity's exact state: ClientboundTeleportEntityPacket, which sets where it is and how it
/// moves to the bit, and whether it is on the ground.
const Exact = struct { id: i32, position: [3]f64, velocity: [3]f64, yaw: f32, pitch: f32, on_ground: bool };

fn writeExact(packet: wire.play.toClient.packet_teleport_entity.Writer, exact: Exact) ![]u8 {
    var place = try (try packet.id(exact.id)).position();
    const placed = try place.advance(try packets.nested(.{Players.writeVec3}).write(try place.begin(), exact.position));
    var delta = try placed.deltaMovement();
    const moved = try delta.advance(try packets.nested(.{Players.writeVec3}).write(try delta.begin(), exact.velocity));
    return (try (try (try (try moved.yRot(exact.yaw)).xRot(exact.pitch)).relatives(0)).onGround(exact.on_ground)).finish();
}

pub const write_sync = .{ writeSync, writeSyncPath };

fn writeSync(packet: wire.play.toClient.packet_entity_position_sync.Writer, id: i32, position: [3]f64, velocity: [3]f64, yaw: f32, pitch: f32, on_ground: bool) ![]u8 {
    var place = try (try packet.id(id)).position();
    const placed = try place.advance(try packets.nested(.{Players.writeVec3}).write(try place.begin(), position));
    var delta = try placed.deltaMovement();
    const moved = try delta.advance(try packets.nested(.{Players.writeVec3}).write(try delta.begin(), velocity));
    return (try (try (try moved.yRot(yaw)).xRot(pitch)).onGround(on_ground)).finish();
}

/// From 26.3 where it is goes as a path, here of one point, and how it moves is not sent.
fn writeSyncPath(packet: wire_26_3.play.toClient.packet_entity_position_sync.Writer, id: i32, position: [3]f64, velocity: [3]f64, yaw: f32, pitch: f32, on_ground: bool) ![]u8 {
    _ = velocity;
    var path = try (try (try packet.id(id)).type(0)).data();
    var point = try (try path.begin()).case_linear();
    const placed = try path.advance(try point.advance(try packets.nested(.{Players.writeVec3}).write(try point.begin(), position)));
    return (try (try (try placed.yRot(yaw)).xRot(pitch)).onGround(on_ground)).finish();
}

fn writeVelocityLegacy(packet: wire.play.toClient.packet_set_entity_motion.Writer, id: i32, velocity: [3]f64) ![]u8 {
    return (try (try (try (try packet.id(id)).xa(shortVelocity(velocity[0]))).ya(shortVelocity(velocity[1]))).za(shortVelocity(velocity[2]))).finish();
}

fn writeVelocityPacked(packet: packed_wire.play.toClient.packet_set_entity_motion.Writer, id: i32, velocity: [3]f64) ![]u8 {
    return (try (try packet.id(id)).movement(.{ .x = velocity[0], .y = velocity[1], .z = velocity[2] })).finish();
}

fn writeHead(packet: wire.play.toClient.packet_rotate_head.Writer, id: i32, head: i8) ![]u8 {
    return (try (try packet.entityId(id)).yHeadRot(head)).finish();
}

fn writeStatus(packet: wire.play.toClient.packet_entity_event.Writer, id: i32, status: u8) ![]u8 {
    return (try (try packet.entityId(id)).eventId(@bitCast(status))).finish();
}

fn writeRemove(packet: wire.play.toClient.packet_remove_entities.Writer, id: i32) ![]u8 {
    const ids = try packet.entityIds(1);
    const entry = try ids.element(id);
    return (try entry.finish()).finish();
}

/// ClientboundSetPassengersPacket.
pub fn writePassengers(packet: wire.play.toClient.packet_set_passengers.Writer, id: i32, passengers: Passengers) ![]u8 {
    var list = try (try packet.vehicle(id)).passengers(passengers.count);
    for (passengers.slice()) |passenger| list = try list.element(passenger);
    return (try list.finish()).finish();
}

fn writeCollect(packet: wire.play.toClient.packet_take_item_entity.Writer, id: i32, collector: i32, count: i32) ![]u8 {
    return (try (try (try packet.itemId(id)).playerId(collector)).amount(count)).finish();
}

/// ClientboundDamageEventPacket. The cause and the direct cause are the same here, and no damage
/// has a position of its own.
fn writeDamage(packet: wire.play.toClient.packet_damage_event.Writer, id: i32, type_id: i32, cause: i32) ![]u8 {
    const typed = try (try (try (try packet.entityId(id)).sourceType(type_id)).sourceCauseId(cause)).sourceDirectId(cause);
    var position = try typed.sourcePosition();
    return (try position.advance(try (try position.begin()).none())).finish();
}
