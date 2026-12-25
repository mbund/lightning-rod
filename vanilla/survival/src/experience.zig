const EnchantmentRegistry = @import("vanilla_items").enchantment_registry.EnchantmentRegistry;
const Dimensions = @import("vanilla_content").dimensions.Dimensions;
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const Reserved = lightning_rod.system.Reserved;
const storage = @import("storage");
const records = @import("records");
const entities = @import("entities");
const game_data = @import("game_data");
const sessions = @import("sessions");
const minecraft = @import("minecraft_model");
const inventories = @import("inventories");
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const ItemPhysics = @import("vanilla_item_entities").item_physics.ItemPhysics;
const BlockEdits = @import("vanilla_bodies").block_edits.BlockEdits;
const Rain = @import("vanilla_bodies").rain.Rain;
const orb_hazards = @import("orb_hazards.zig");
const OrbHazards = orb_hazards.OrbHazards;
const Level = @import("vanilla_bodies").body.Level;
const item_data = @import("vanilla_items").item_data;
const encoding = @import("protocol_support");
const xp = @import("vanilla_player").experience_state;
const packets = @import("minecraft_packets");
const wire = @import("wire_1_21_5");
const entity_sync = @import("replication").entity_sync;
const world_effects = @import("vanilla_world").world_effects;
const assert = std.debug.assert;

/// Experience orbs, each a record of its own beside its body, streamed through caches of any
/// size: none is ever refused for want of room. They tick in the tick list's order where the
/// domains tick, and are found by the area index, as items are.
pub const Experience = struct {
    pub const id = "minecraft:experience";
    pub const Configuration = struct {
        seed: u64 = 0x657870657269656e,
    };
    pub const Dependencies = struct {
        enchantments: *EnchantmentRegistry,
        dimensions: *Dimensions,
        players: *Players,
        player_states: *PlayerStates,
        world_border: *WorldBorder,
        entities: *entities.Entities,
        physics: *ItemPhysics,
        inventories: *inventories.Inventories,
        inventory: *PlayerInventory,
        storage: storage.Space,
        record_workspaces: *records.Workspaces,
        block_edits: *BlockEdits,
        rain: *Rain,
        packets: *packets.Packets,
        syncs: *entity_sync.EntitySyncs,
        generators: *lightning_rod.Generators,
        digests: *lightning_rod.Digests,
    };

    /// What holds an orb back on its next move: the blocks whose makeStuckInBlock reaches it.
    pub const Stuck = @import("vanilla_bodies").block_effects.Stuck;

    pub const Orb = struct {
        pub const encoded_size = 40;
        /// Entity.getTicksRequiredToFreeze.
        const max_ticks_frozen = 140;

        pub fn encode(orb: Orb) [encoded_size]u8 {
            var bytes: [encoded_size]u8 = @splat(0);
            bytes[0] = 4;
            std.mem.writeInt(i32, bytes[1..5], orb.value, .little);
            std.mem.writeInt(i32, bytes[5..9], orb.count, .little);
            std.mem.writeInt(u16, bytes[9..11], orb.age, .little);
            std.mem.writeInt(i16, bytes[11..13], orb.health, .little);
            // Whether it is on the ground, and on no block there.
            bytes[13] = @as(u8, @intFromBool(orb.on_ground)) | @as(u8, @intFromBool(orb.on_ground_no_blocks)) << 1;
            std.mem.writeInt(i16, bytes[14..16], orb.fire, .little);
            std.mem.writeInt(u32, bytes[16..20], orb.ticks, .little);
            bytes[20] = @backingInt(orb.stuck);
            bytes[21] = @intFromBool(orb.following != null);
            if (orb.following) |handle| {
                std.mem.writeInt(u32, bytes[22..26], @intCast(handle.index), .little);
                std.mem.writeInt(u32, bytes[26..30], handle.generation, .little);
            }
            std.mem.writeInt(u64, bytes[30..38], orb.revision, .little);
            bytes[38] = @intFromBool(orb.alive);
            bytes[39] = orb.ticks_frozen;
            return bytes;
        }

        pub fn decode(bytes: []const u8) !Orb {
            if (bytes.len != encoded_size or bytes[0] != 4) return error.CorruptExperienceOrb;
            // No block under it is only for one on the ground.
            if (bytes[13] > 3 or bytes[13] == 2) return error.CorruptExperienceOrb;
            var orb: Orb = .{
                .value = std.mem.readInt(i32, bytes[1..5], .little),
                .count = std.mem.readInt(i32, bytes[5..9], .little),
                .age = std.mem.readInt(u16, bytes[9..11], .little),
                .health = std.mem.readInt(i16, bytes[11..13], .little),
                .on_ground = bytes[13] & 1 != 0,
                .on_ground_no_blocks = bytes[13] & 2 != 0,
                .fire = std.mem.readInt(i16, bytes[14..16], .little),
                .alive = true,
            };
            if (bytes[20] > @backingInt(Stuck.powder_snow) or bytes[21] > 1 or bytes[38] > 1) return error.CorruptExperienceOrb;
            orb.ticks = std.mem.readInt(u32, bytes[16..20], .little);
            orb.stuck = @fromBackingInt(@intCast(bytes[20]));
            if (bytes[21] == 1) orb.following = .{ .index = std.mem.readInt(u32, bytes[22..26], .little), .generation = std.mem.readInt(u32, bytes[26..30], .little) };
            orb.revision = std.mem.readInt(u64, bytes[30..38], .little);
            orb.alive = bytes[38] == 1;
            if (bytes[39] > max_ticks_frozen) return error.CorruptExperienceOrb;
            orb.ticks_frozen = bytes[39];
            // ExperienceOrb.readAdditionalSaveData takes any age: one past 6000 goes at its first
            // tick. Only an age its tick could not count on from is refused.
            if (orb.alive and (orb.value <= 0 or orb.count <= 0 or orb.age == std.math.maxInt(u16) or orb.health <= 0)) return error.CorruptExperienceOrb;
            return orb;
        }

        value: i32 = 0,
        count: i32 = 1,
        age: u16 = 0,
        health: i16 = 5,
        fire: i16 = 0,
        /// Entity.ticksFrozen, which grows in powder snow and nothing but fire takes from an orb.
        ticks_frozen: u8 = 0,
        ticks: u32 = 0,
        following: ?sessions.Handle = null,
        alive: bool = true,
        on_ground: bool = false,
        /// Entity.onGroundNoBlocks: on the ground with nothing but an entity under it.
        on_ground_no_blocks: bool = false,
        stuck: Stuck = .none,
        /// Grows whenever viewers are owed the orb's motion again.
        revision: u64 = 0,
    };

    /// An orb in hand: copies of its state and body, written back when let go.
    pub const Held = struct {
        id: entities.Id,
        /// Its directory slot, found once by its id: the rest of its holding goes by it.
        slot: u32,
        orb: Orb,
        body: ?entities.Body,
        /// Where its body was when taken, for its place to follow it.
        was: ?entities.Body,
    };

    /// An orb in memory, and whether its rows no longer hold it.
    pub const Stored = struct {
        orb: Orb,
        dirty: bool = true,
        /// While it is still: what the block it lies on does to its slide.
        drag: ItemPhysics.Rest = .{ .speed = 1, .friction = 1 },
        /// While it is still, the revision of the orbs around it as of its last merge check,
        /// which folded nothing, and 0 before any: the same again, the check would find nothing.
        quiet: u64 = 0,
    };

    /// Orbs' rows: each its body and the rest of it.
    pub const Table = entities.KindTable(struct { body: entities.Body, stored: Stored });

    pub const kind = game_data.registry.entityId("minecraft:experience_orb").?;
    /// ExperienceOrb's size, 0.5 by 0.5.
    pub const shape: entities.Shape = .{ .kind = kind, .half_width = 0.25, .height = 0.5 };
    /// What lookups of orbs are after, among every kind in the space.
    pub const kinds: entities.Kinds = .of(&.{kind});
    const record_prefix = 0x30;
    /// ExperienceOrb.LIFETIME: the age an orb goes at, and so the most ticks one lies still through.
    pub const lifetime = 6000;
    /// Its rows: its motion, then its age and ticks, and its identity and the rest of its state,
    /// then what its still ticks go by. Lying still, its rows stand for its ticks there, so its
    /// counts going on write nothing.
    pub const Kept = entities.durable.Rows(.{ .prefix = record_prefix, .tail = 6, .rest = entities.identity_bytes + Orb.encoded_size - 6 + 16, .still = lifetime });

    /// An orb's rows as they would be written now, standing for the still ticks after `running`
    /// where it takes its turns, on `drag`. Its state's encoding is split: its age at 9 and its
    /// ticks at 16 follow the motion, the rest goes in the rest row.
    pub fn record(body: entities.Body, orb: Orb, drag: ItemPhysics.Rest, running: ?u64) Kept.Record {
        const encoded = orb.encode();
        var out: Kept.Record = undefined;
        entities.encode(kind, body, out.rest[0..entities.identity_bytes], out.motion[0..entities.durable.Motion.bytes]);
        const tail = out.motion[entities.durable.Motion.bytes..][0..6];
        tail[0..2].* = encoded[9..11].*;
        tail[2..6].* = encoded[16..20].*;
        const rest = out.rest[entities.identity_bytes..];
        rest[0..9].* = encoded[0..9].*;
        rest[9..14].* = encoded[11..16].*;
        rest[14..34].* = encoded[20..].*;
        // What still ticks go by, only where its rows stand for any.
        const still_at = rest[34..50];
        @memset(still_at, 0);
        if (running != null) {
            std.mem.writeInt(u64, still_at[0..8], @bitCast(drag.speed), .little);
            std.mem.writeInt(u64, still_at[8..16], @bitCast(drag.friction), .little);
        }
        Kept.anchor(&out, running);
        return out;
    }

    fn orbOf(from: *const Kept.Record) !Orb {
        var encoded: [Orb.encoded_size]u8 = undefined;
        const tail = from.motion[entities.durable.Motion.bytes..][0..6];
        const rest = from.rest[entities.identity_bytes..];
        encoded[0..9].* = rest[0..9].*;
        encoded[9..11].* = tail[0..2].*;
        encoded[11..16].* = rest[9..14].*;
        encoded[16..20].* = tail[2..6].*;
        encoded[20..].* = rest[14..34].*;
        return Orb.decode(&encoded);
    }

    fn dragOf(from: *const Kept.Record) !ItemPhysics.Rest {
        const still_at = from.rest[entities.identity_bytes + 34 ..][0..16];
        const drag: ItemPhysics.Rest = .{ .speed = @bitCast(std.mem.readInt(u64, still_at[0..8], .little)), .friction = @bitCast(std.mem.readInt(u64, still_at[8..16], .little)) };
        if (!std.math.isFinite(drag.speed) or !std.math.isFinite(drag.friction)) return error.CorruptExperienceOrb;
        return drag;
    }

    /// A still orb's tick, as far as its rows go: ExperienceOrb.tick's closed form for one lying
    /// still, but for the merge check, which folded nothing or its rows would have been written.
    pub fn still(body: *entities.Body, orb: *Orb, drag: ItemPhysics.Rest) void {
        lie(body, drag);
        age(orb);
    }

    /// `ticks` still ticks, as `still` takes them one by one. Its velocity shrinks every tick
    /// until it sits on a fixed point, often a denormal that costs a slow multiply each time,
    /// and a tick that leaves the velocity's bits as it found them leaves them so for every
    /// tick after: from there only counters move. It is looked for every sixteenth tick, as
    /// looking costs more than lying.
    pub fn stillFor(body: *entities.Body, orb: *Orb, drag: ItemPhysics.Rest, ticks: u64) void {
        var left = ticks;
        while (left > 0) {
            const velocity: [3]u64 = @bitCast(body.velocity);
            still(body, orb, drag);
            left -= 1;
            if (left % 16 == 0 and std.mem.eql(u64, &velocity, &@as([3]u64, @bitCast(body.velocity)))) break;
        }
        for (0..left) |_| age(orb);
    }

    fn age(orb: *Orb) void {
        orb.ticks +%= 1;
        if (orb.ticks % 20 == 0) orb.revision +%= 1;
        orb.age += 1;
    }

    const Death = struct { handle: ?sessions.Handle = null, life: u32 = 0 };

    pub const Sound = struct { handle: ?sessions.Handle = null, life: u32 = 0, ticks: u32 = 0, last: u32 = 0, volume: ?f32 = null, seed: i64 = 0 };
    deps: Dependencies,
    config: Configuration,
    allocator: std.mem.Allocator,
    /// Every orb near players, gone ones not yet forgotten included.
    orbs: Table,
    /// Where every entity in memory is, and the order they tick in, shared by every kind.
    places: *entities.Places,
    /// Room to copy ids and name columns into, for passes that change what they pass over.
    scratch: []entities.Id,
    random: std.Random.DefaultPrng,
    table: records.Table,
    /// Columns read from the store a run at a time, as they come into memory.
    /// Rows of its table, which come with their column.
    rows_here: records.Arriving = undefined,
    deaths: []Death,
    sounds: []Sound,
    /// Orbs gone since their records were last let go.
    retired: []entities.Id,
    /// What clients are sent of orbs: those whose motion's revision changed or which began or
    /// stopped burning are marked, not every orb visited.
    sync: *Sync = undefined,
    /// Orbs pushed since replication last looked, Entity.hasImpulse: their motion is sent at once.
    impulsed: lightning_rod.system.IndexSet,
    /// What each client was last sent of its own experience, and the players to send it to.
    connections: []Connection,
    tracked: lightning_rod.system.IndexSet,
    targets: []sessions.Service.Target,
    /// Who hears a sound, asked of the terrain together.
    audience: lightning_rod.system.bit_sets.Matrix,
    deliveries: []sessions.Service.Delivery,
    retired_count: usize = 0,
    nearby: []entities.space.Entry,
    /// What blocks do to orbs.
    hazards: OrbHazards,
    /// Each player as orbs last saw it, for still orbs to be stirred as one comes near.
    followed: []Followed,

    pub fn allocate(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Experience {
        if (deps.inventories.items.entries.len < 2) return error.InventoryCacheTooSmall;
        const self = try allocator.create(Experience);
        const table = records.Table.init(deps.storage, deps.record_workspaces.resources);
        const bound = deps.entities.directory.capacity();
        self.* = .{
            .deps = deps,
            .config = config,
            .allocator = allocator,
            .orbs = try .init(allocator, &deps.entities.pool, &deps.entities.directory, kinds),
            .places = &deps.entities.places,
            .scratch = try Reserved(entities.Id).places(allocator, bound),
            .deaths = try allocator.alloc(Death, deps.players.records.len),
            .sounds = try allocator.alloc(Sound, deps.players.records.len),
            .random = .init(config.seed),
            .table = table,
            .nearby = try allocator.alloc(entities.space.Entry, 1024),
            .retired = try Reserved(entities.Id).places(allocator, bound),
            .connections = try allocator.alloc(Connection, deps.players.records.len),
            .tracked = try .init(allocator, deps.players.records.len),
            .targets = try allocator.alloc(sessions.Service.Target, deps.players.records.len),
            .audience = try .init(allocator, 1, deps.players.records.len),
            .deliveries = try allocator.alloc(sessions.Service.Delivery, deps.players.records.len),
            .impulsed = try .init(allocator, deps.entities.directory.capacity()),
            .hazards = try .init(allocator, deps.players, deps.block_edits, deps.rain),
            .followed = try allocator.alloc(Followed, deps.players.records.len),
        };
        try deps.digests.register(.init(Experience, self, id, Experience.digest));
        @memset(self.deaths, .{});
        @memset(self.sounds, .{});
        @memset(self.connections, .{});
        @memset(self.followed, .{});
        try deps.generators.keep(id ++ ".random", .xoshiro(&self.random));
        try deps.generators.keep(id ++ ".hazards.random", self.hazards.random.generator());
        try deps.generators.keep(id ++ ".hazards.level_random", self.hazards.level_random.generator());
        try deps.generators.keep(id ++ ".hazards.sound_seeds", .xoshiro(&self.hazards.sound_seeds));
        try deps.entities.declare(.{ .kinds = kinds, .tracking_range = 6 * 16, .half_width = shape.half_width });
        self.sync = try Sync.register(allocator, deps.syncs, .{
            .kind = self,
            .order = 20,
            .tracking = .{ .kinds = kinds },
            .write_data = writeData,
            .body = syncBody,
            .identity = identity,
            .visit = visit,
            .prepare = sendExperience,
            .finish = sendSounds,
            // A client eases an orb toward what it is sent, and moves it toward its own view of
            // the nearest player. EntityType.EXPERIENCE_ORB's trackingTickInterval.
            .client = .{ .unpredictable = .{ .update_interval = 20 } },
        });
        try deps.entities.addTicker(.init(Experience, self, kinds, entities.Entities.whole_blocks));
        self.rows_here = try Kept.bring(deps.record_workspaces, self.table);
        try deps.entities.addColumnHolder(.init(Experience, self, loadColumns, unloadColumns));
        try self.orbs.register(self.deps.entities);
        self.orbs.core.owing = .init(Experience, self, owe);
        return self;
    }

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Experience {
        return allocate(allocator, config, deps);
    }

    /// The ids of the orbs near players, gone ones not yet forgotten included, by id. Good
    /// until an orb comes or goes, or this is asked again.
    pub fn ids(self: *Experience) []const entities.Id {
        return self.orbs.idsInto(self.scratch);
    }

    /// Takes orbs in hand, at most 16: copies, written back as each is let go.
    pub fn hold(self: *Experience, wanted: []const entities.Id, output: []Held) !void {
        assert(wanted.len == output.len and wanted.len <= 16);
        for (wanted, output) |entity, *held| {
            const at = self.orbs.slotOf(entity) orelse return error.UnknownExperienceOrb;
            const stored = self.orbs.group(at, "stored");
            const body: ?entities.Body = if (self.deps.entities.body(at)) |found| found.* else null;
            held.* = .{ .id = entity, .slot = at, .orb = stored.orb, .body = body, .was = body };
        }
    }

    /// Writes back what changed of an orb in hand and lets it go. Changed, it is still no longer.
    pub fn settle(self: *Experience, held: *Held) !void {
        const stored = self.orbs.group(held.slot, "stored");
        assert(self.deps.entities.directory.entry(held.slot).id == held.id);
        if (!std.meta.eql(stored.orb, held.orb) or !std.meta.eql(held.body, held.was)) self.deps.entities.stir(&.{held.slot});
        if (!std.meta.eql(stored.orb, held.orb)) {
            if (stored.orb.revision != held.orb.revision or (stored.orb.fire > 0) != (held.orb.fire > 0)) self.sync.mark(held.slot);
            stored.orb = held.orb;
            stored.dirty = true;
        }
        try self.placeBody(held);
    }

    /// Where an orb in hand moved goes to its body and its place, for those ticking after it to
    /// find it there, as they would one ticked alone.
    fn placeBody(self: *Experience, held: *Held) !void {
        const body = held.body orelse return;
        const was = held.was orelse return;
        if (std.meta.eql(body, was)) return;
        const kept = self.deps.entities.body(held.slot) orelse return error.UnknownExperienceOrb;
        kept.* = body;
        self.orbs.group(held.slot, "stored").dirty = true;
        try self.places.move(held.slot, body.world, body.position);
        held.was = body;
    }

    /// An orb as it is, for tests and for whoever looks at one at a time.
    pub fn get(self: *Experience, entity: entities.Id) !?struct { orb: Orb, body: ?entities.Body } {
        const at = self.orbs.slotOf(entity) orelse return null;
        const stored = self.orbs.group(at, "stored");
        return .{ .orb = stored.orb, .body = try self.deps.entities.getById(entity) };
    }

    /// One tick of an orb lying still, as ExperienceOrb.tick and advanceBody go with no one to
    /// follow and nothing in its cells: its fall builds and the block stops it, and its slide,
    /// too slow to move it, wears off.
    fn lie(body: *entities.Body, drag: ItemPhysics.Rest) void {
        body.velocity[1] -= 0.03;
        body.velocity[1] *= 0;
        body.velocity[0] *= drag.speed;
        body.velocity[2] *= drag.speed;
        body.velocity[0] *= drag.friction;
        body.velocity[1] *= drag.friction;
        body.velocity[2] *= drag.friction;
    }

    /// Changes an orb as given: its body moves its place with it.
    pub fn put(self: *Experience, entity: entities.Id, orb: Orb, body: ?entities.Body) !void {
        var held: [1]Held = undefined;
        try self.hold(&.{entity}, &held);
        held[0].orb = orb;
        if (body) |value| held[0].body = value;
        try self.settle(&held[0]);
    }

    /// What the orbs not gone are worth together.
    pub fn totalValue(self: *Experience) !i64 {
        var total: i64 = 0;
        for (self.ids()) |entity| {
            const stored = self.orbs.group(self.orbs.slotOf(entity).?, "stored").*;
            if (stored.orb.alive) total += @as(i64, stored.orb.value) * stored.orb.count;
        }
        return total;
    }

    // Replication: ServerEntity on the orb's interval, with each player's own experience bar
    // before and the level-up sounds earned after.

    fn visit(self: *Experience, slots: []const u32) !void {
        for (slots) |slot| {
            if (self.orbs.slotOf(self.deps.entities.directory.entry(slot).id) != slot) continue;
            const stored = self.orbs.group(slot, "stored");
            if (!stored.orb.alive) continue;
            try self.sync.update(slot, .{ .data = .{ .burning = stored.orb.fire > 0, .value = stored.orb.value }, .impulse = self.impulsed.contains(slot) });
        }
    }

    fn writeData(_: *Experience, entries: *entity_sync.Entries, data: Data, changes: Sync.DataChanges) !void {
        if (changes.contains(.burning)) try entries.putByte(0, if (data.burning) 1 else 0);
        if (changes.contains(.value)) try entries.putInt(8, data.value);
    }

    fn identity(self: *Experience, slot: u32) Sync.Identity {
        const state = self.deps.entities.body(slot).?;
        return .{ .uuid = state.uuid, .entity_type = self.deps.entities.directory.entry(slot).kind };
    }

    fn syncBody(self: *Experience, slot: u32) Sync.Body {
        const state = self.deps.entities.body(slot).?.*;
        return .{ .position = state.position, .velocity = state.velocity, .yaw = state.yaw, .pitch = state.pitch, .on_ground = self.orbs.group(slot, "stored").orb.on_ground };
    }

    /// What an orb synchronizes: its flags, of which only burning changes, and its value.
    const Data = struct {
        burning: bool = false,
        value: i32 = 0,
    };
    const Sync = entity_sync.Sync(Data, Experience);

    /// What a client was last sent of its own experience, as of which connection.
    const Connection = struct { generation: u32 = 0, life: u32 = 0, world: u32 = 0, ready: bool = false, sent: ?xp.State = null };

    /// Each player's experience bar, when it changed or the client is new to it.
    fn sendExperience(self: *Experience) !void {
        for (self.deps.players.activeSlots()) |at| self.tracked.insert(at);
        var tracked_offset: usize = 0;
        while (tracked_offset < self.tracked.values().len) {
            const at = self.tracked.values()[tracked_offset];
            const player = self.deps.players.records[at];
            const connection = &self.connections[at];
            const generation = if (player.handle) |handle| handle.generation else 0;
            const ready = player.stage == .ready and player.handle != null;
            if (connection.generation != generation or connection.life != player.life or connection.world != player.world or connection.ready != ready) {
                connection.* = .{ .generation = generation, .life = player.life, .world = player.world, .ready = ready };
            }
            if (player.handle == null) {
                self.tracked.remove(at);
                continue;
            }
            tracked_offset += 1;
            const handle = player.handle.?;
            if (player.stage != .ready or !player.loaded) continue;
            const points = self.deps.player_states.of(&player).experience;
            if (connection.sent == null or !std.meta.eql(connection.sent.?, points)) {
                self.deps.packets.sendPacket(writeExperience, player.protocol, handle, .{points}, 32) catch |err| switch (err) {
                    error.Closed => continue,
                    else => return err,
                };
                connection.sent = points;
            }
        }
    }

    /// Once orbs went: the pushes are told, and the level-up sounds players earned this tick go
    /// to those around who can see them.
    fn sendSounds(self: *Experience) !void {
        self.impulsed.clear();
        for (self.deps.players.activeSlots()) |source| {
            const sound = self.sounds[source];
            const volume = sound.volume orelse continue;
            const player = self.deps.players.records[source];
            var nearby = self.deps.players.nearby(player.world, player.position, 1);
            const audience = self.audience.row(0);
            audience.clear();
            var count: usize = 0;
            while (nearby.next()) |at| {
                const recipient = self.deps.players.records[at];
                if (recipient.stage != .ready or recipient.handle == null) continue;
                const dx = recipient.position.x - player.position.x;
                const dy = recipient.position.y - player.position.y;
                const dz = recipient.position.z - player.position.z;
                if (dx * dx + dy * dy + dz * dz >= 256) continue;
                assert(recipient.handle.?.index == at);
                self.targets[count] = .{ .handle = recipient.handle.?, .protocol = recipient.protocol };
                count += 1;
                if (at != source) audience.insert(at);
            }
            // Others hear it where the terrain shows them the player, all asked at once.
            self.sync.tracking.terrainFilter(player.world, .{
                .minimum = .{ @intFromFloat(@floor(player.position.x - 0.3)), @intFromFloat(@floor(player.position.y)), @intFromFloat(@floor(player.position.z - 0.3)) },
                .maximum = .{ @intFromFloat(@ceil(player.position.x + 0.3)), @intFromFloat(@ceil(player.position.y + 1.8)), @intFromFloat(@ceil(player.position.z + 0.3)) },
            }, audience);
            var kept: usize = 0;
            for (self.targets[0..count]) |target| {
                if (target.handle.index != source and !audience.view().contains(target.handle.index)) continue;
                self.targets[kept] = target;
                kept += 1;
            }
            count = kept;
            try self.deps.packets.fanout(writeLevelSound, self.targets[0..count], .{ player.position, volume, sound.seed }, 64, self.deliveries[0..count]);
            self.sounds[source].volume = null;
        }
    }

    /// Every orb's state and body, for telling two runs apart.
    /// Each with the encoding orbs were kept in before, so digests compare across that change.
    pub fn digest(self: *Experience) !u64 {
        var sum: u64 = 0;
        for (self.ids()) |entity| {
            const at = self.orbs.slotOf(entity).?;
            const stored = self.orbs.group(at, "stored").*;
            var hasher = std.hash.Wyhash.init(entity);
            var encoded = stored.orb.encode();
            encoded[0] = 2;
            hasher.update(&encoded);
            if (try self.deps.entities.getById(entity)) |body| entities.hashBody(&hasher, kind, body);
            sum +%= hasher.final();
        }
        return sum;
    }

    /// The orbs not gone, by id, as many as `output` holds.
    pub fn live(self: *Experience, output: []entities.Id) ![]entities.Id {
        var live_count: usize = 0;
        for (self.ids()) |entity| {
            const stored = self.orbs.group(self.orbs.slotOf(entity).?, "stored").*;
            if (!stored.orb.alive) continue;
            if (live_count == output.len) return error.WorkingSetTooLarge;
            output[live_count] = entity;
            live_count += 1;
        }
        const found = output[0..live_count];
        std.sort.pdq(entities.Id, found, {}, std.sort.asc(entities.Id));
        return found;
    }

    pub fn canAward(_: *const Experience, amount: i32) bool {
        return amount >= 0;
    }

    pub fn canAwardMany(_: *const Experience, amounts: []const i32) bool {
        for (amounts) |amount| if (amount < 0) return false;
        return true;
    }

    /// The id clients know an orb in memory by.
    pub fn networkId(self: *const Experience, entity: u64) i32 {
        return self.deps.entities.networkOf(entity).?;
    }

    /// The id it was given, the wire's: what vanilla's getId gives.
    pub fn givenId(self: *const Experience, entity: u64) u32 {
        return @intCast(self.networkId(entity));
    }

    /// Orbs of a box's columns in vanilla's order: x up, z from 0 up then the negative ones,
    /// and in each column its sections' order, as getEntitiesByType goes; `visit` returns
    /// whether to stop.
    fn eachNear(self: *Experience, world: u32, low: [3]f64, high: [3]f64, context: anytype, comptime each: fn (@TypeOf(context), entities.space.Entry) anyerror!bool) !void {
        // Every visit here takes only orbs within the box.
        try self.places.space.eachWithin(world, .{ .low = low, .high = high }, kinds, self.nearby, context, each);
    }

    pub fn award(self: *Experience, world: u32, position: [3]f64, amount: i32) !void {
        for (position) |component| assert(std.math.isFinite(component) and @abs(component) <= 30_000_000);
        if (self.deps.players.deps.worlds.get(world) == null) return error.UnknownWorld;
        if (amount < 0) return error.InvalidExperience;
        errdefer self.deps.storage.fail();
        const level = self.deps.physics.level(world);
        var left = amount;
        while (left > 0) {
            const value = xp.denomination(left);
            left -= value;
            const bucket = self.random.random().uintLessThan(u32, 40);
            // ExperienceOrb.tryMerge: the first orb nearby of the value and bucket takes it.
            const Search = struct {
                owner: *Experience,
                value: i32,
                bucket: u32,
                position: [3]f64,
                found: ?entities.Id = null,
                fn visit(search: *@This(), entry: entities.space.Entry) !bool {
                    const at = entry.position;
                    if (@abs(at[0] - search.position[0]) >= 0.75 or @abs(at[2] - search.position[2]) >= 0.75 or at[1] >= search.position[1] + 0.5 or at[1] <= search.position[1] - 1) return false;
                    if (@mod(@as(i64, entities.Entities.networkOfSlot(entry.slot)) - search.bucket, 40) != 0) return false;
                    const found = (try search.owner.get(entry.id)) orelse return false;
                    if (!found.orb.alive or found.orb.value != search.value or found.orb.count == std.math.maxInt(i32)) return false;
                    search.found = entry.id;
                    return true;
                }
            };
            var search: Search = .{ .owner = self, .value = value, .bucket = bucket, .position = position };
            try self.eachNear(world, .{ position[0] - 0.75, position[1] - 1, position[2] - 0.75 }, .{ position[0] + 0.75, position[1] + 0.5, position[2] + 0.75 }, &search, Search.visit);
            if (search.found) |entity| {
                const found = (try self.get(entity)).?;
                var orb = found.orb;
                orb.count += 1;
                orb.age = 0;
                try self.put(entity, orb, null);
                continue;
            }
            const random = self.random.random();
            const yaw = random.float(f32) * 360;
            const velocity: [3]f64 = .{ (random.float(f64) * 0.2 - 0.1) * 2, random.float(f64) * 0.2 * 2, (random.float(f64) * 0.2 - 0.1) * 2 };
            try self.create(&level, world, position, velocity, yaw, value);
        }
    }

    /// One orb of the whole value, as `new ExperienceOrb(level, x, y, z, value)` makes it, where
    /// award would split the value and merge into orbs nearby. Animals bred drop one this way.
    pub fn spawnOrb(self: *Experience, world: u32, position: [3]f64, value: i32) !void {
        for (position) |component| assert(std.math.isFinite(component) and @abs(component) <= 30_000_000);
        if (self.deps.players.deps.worlds.get(world) == null) return error.UnknownWorld;
        if (value <= 0) return error.InvalidExperience;
        errdefer self.deps.storage.fail();
        const level = self.deps.physics.level(world);
        const random = self.random.random();
        const yaw = random.float(f32) * 360;
        const velocity: [3]f64 = .{ (random.float(f64) * 0.2 - 0.1) * 2, random.float(f64) * 0.2 * 2, (random.float(f64) * 0.2 - 0.1) * 2 };
        try self.create(&level, world, position, velocity, yaw, value);
    }

    fn create(self: *Experience, level: *const Level, world: u32, position: [3]f64, velocity: [3]f64, yaw: f32, value: i32) !void {
        const expected = self.deps.entities.next_id;
        var body: entities.Body = .{ .uuid = @as(u128, expected) | (@as(u128, 0xe000) << 64), .world = world, .position = position, .velocity = velocity, .yaw = yaw };
        try self.deps.physics.placeOrb(level, &body);
        if (!entities.valid(body)) return error.InvalidEntity;
        const created = try self.deps.entities.reserveIds(1);
        assert(created == expected);
        _ = try self.orbs.enter(self.deps.entities, expected, shape, .{ .body = body, .stored = .{ .orb = .{ .value = value } } });
    }

    /// An orb went: its body and place go now, its record when no client knows of it.
    fn retire(self: *Experience, held: *Held) !void {
        assert(held.orb.alive);
        errdefer self.deps.storage.fail();
        if (self.orbs.slotOf(held.id)) |gone| self.orbs.ref(gone).field("body").removed = true;
        self.places.remove(held.id);
        held.orb.alive = false;
        held.body = null;
        held.was = null;
        self.retired[self.retired_count] = held.id;
        self.retired_count += 1;
    }

    pub fn damage(self: *Experience, entity: u64, amount: f32) !bool {
        assert(std.math.isFinite(amount) and amount >= 0);
        var held: [1]Held = undefined;
        self.hold(&.{entity}, &held) catch return false;
        defer self.settle(&held[0]) catch self.deps.storage.fail();
        return self.hurt(&held[0], amount);
    }

    /// ServerExplosion.hurtEntities for the orb in a slot: ExperienceOrb.hurtServer, then
    /// Entity.push, whose impulse sends its motion.
    pub fn explode(self: *Experience, slot: u32, amount: f32, push: [3]f64) !void {
        assert(std.math.isFinite(amount) and amount >= 0);
        var held: [1]Held = undefined;
        try self.hold(&.{self.deps.entities.directory.entry(slot).id}, &held);
        defer self.settle(&held[0]) catch self.deps.storage.fail();
        if (!try self.hurt(&held[0], amount)) return;
        if (!held[0].orb.alive) return;
        if (held[0].body) |*moved| {
            for (&moved.velocity, push) |*axis, added| axis.* += added;
        }
        self.impulsed.insert(slot);
        self.sync.mark(slot);
    }

    /// Whether the orb in a slot is in the world, as an explosion finds it.
    pub fn present(self: *const Experience, slot: u32) bool {
        return self.orbs.group(slot, "stored").orb.alive;
    }

    fn hurt(self: *Experience, held: *Held, amount: f32) !bool {
        if (!held.orb.alive) return false;
        held.orb.health = @intFromFloat(@max(@as(f32, std.math.minInt(i16)), @as(f32, @floatFromInt(held.orb.health)) - amount));
        if (held.orb.health <= 0) try self.retire(held);
        return true;
    }

    /// Lets go of a gone orb's record. Its slot, and with it the id clients know it by, stays
    /// until every client that had it was told it went.
    pub fn forget(self: *Experience, entity: entities.Id) !void {
        const at = self.orbs.slotOf(entity) orelse return error.UnknownExperienceOrb;
        assert(!self.orbs.group(at, "stored").orb.alive);
        var writer: Kept.Writer = .init(self.table);
        try writer.forget(entity, self.deps.entities.stored(at));
        try writer.flush();
        self.orbs.leave(self.deps.entities, at);
        self.places.remove(entity);
    }

    /// Before entities tick: players' pickup sounds count on, and orbs near players come into
    /// memory.
    pub fn prepareTick(self: *Experience) !void {
        errdefer self.deps.storage.fail();
        for (self.deps.players.activeSlots()) |index| {
            const player = self.deps.players.records[index];
            if (!std.meta.eql(self.sounds[index].handle, player.handle) or self.sounds[index].life != player.life) self.sounds[index] = .{ .handle = player.handle, .life = player.life };
            self.sounds[index].ticks +%= 1;
        }
        // Orbs hurt to death between ticks.
        try self.forgetRetired();
        // Where nothing follows the loaded domain, orbs follow the players themselves.
    }

    /// Orbs next in the tick order, in place: a still one takes its closed form, the rest their
    /// full ticks one at a time, each held as its turn comes, so a merge sees what came before.
    pub fn tickRun(self: *Experience, stretch: entities.Entities.Stretch) !void {
        errdefer self.deps.storage.fail();
        try self.noticeFollowers();
        const rows = Table.stretched(stretch);
        const stored = rows.items(.stored);
        const bodies = rows.items(.body);
        for (stretch.slots, 0..) |slot, index| {
            if (rows.still(index) and try self.stillTick(slot, &bodies[index], &stored[index])) continue;
            var held: [1]Held = undefined;
            try self.hold(&.{self.deps.entities.directory.entry(slot).id}, &held);
            const drag = drag: {
                errdefer self.settle(&held[0]) catch self.deps.storage.fail();
                break :drag try self.tickOne(&held[0], &held);
            };
            try self.settle(&held[0]);
            const resting = drag orelse continue;
            // A merge check this tick that folded nothing need not look again until orbs near change.
            const quiet = if (held[0].orb.ticks % 20 == 1) self.revisionAround(held[0].body.?) else 0;
            stored[index].drag = resting;
            stored[index].quiet = quiet;
            rows.setStill(index, true);
        }
    }

    /// The revision of the orbs within a merge check's reach of a place.
    fn revisionAround(self: *Experience, body: entities.Body) u64 {
        return self.places.space.revisionAround(body.world, body.position, merge_reach, kinds);
    }

    /// ExperienceOrb.scanForMerges' reach: a block every way.
    const merge_reach = 1;

    /// A still orb's tick, ExperienceOrb.tick with no one to follow and nothing in its cells:
    /// `lie`, its counts, and its motion owed again every 20 ticks. False for one that takes its
    /// full tick: one whose merge check must look, or one about to despawn.
    fn stillTick(self: *Experience, slot: u32, body: *entities.Body, stored: *Stored) !bool {
        var orb = stored.orb;
        assert(orb.alive and orb.following == null);
        if (orb.age + 1 >= lifetime) return false;
        var lain = body.*;
        still(&lain, &orb, stored.drag);
        if (orb.ticks % 20 == 1) {
            if (stored.quiet != self.revisionAround(body.*)) return false;
            if (entities.verify) try self.verifyQuiet(slot, body.*, orb);
        }
        if (entities.verify) try self.verifyLie(slot, body.*, stored.orb, lain);
        if (orb.ticks % 20 == 0) self.sync.mark(slot);
        body.velocity = lain.velocity;
        stored.orb = orb;
        return true;
    }

    /// A still orb's tick held to its full tick, run on copies: pushed by nothing, in nothing,
    /// followed by no one, and moved as `lie` moved it.
    fn verifyLie(self: *Experience, slot: u32, body: entities.Body, orb: Orb, lain: entities.Body) !void {
        const level = self.deps.physics.level(body.world);
        const world = self.deps.players.deps.worlds.get(body.world) orelse return error.CorruptExperienceOrb;
        var pushed = body;
        const fluids = try self.deps.physics.pushOrb(&level, &pushed, if (self.deps.dimensions.get(world.dimension.name)) |dimension| dimension.ultrawarm else false);
        const environment = try self.deps.physics.orbEnvironment(&level, pushed);
        pushed.velocity[1] -= 0.03;
        var subject: orb_hazards.Subject = .{ .world = body.world, .old_position = body.position, .health = orb.health, .fire_ticks = orb.fire, .ticks_frozen = orb.ticks_frozen };
        var hook: orb_hazards.Hook = .{ .hazards = &self.hazards, .level = &level, .subject = &subject };
        const advanced = try self.deps.physics.advanceOrb(&level, self.givenId(self.deps.entities.directory.entry(slot).id), orb.ticks +% 1, pushed, .{ .on = orb.on_ground, .no_blocks = orb.on_ground_no_blocks }, orb.stuck.multiplier(), hook.physics());
        const agrees = fluids.water == 0 and fluids.lava == 0 and !environment.solid and !environment.water and !environment.lava and orb.fire == 0 and
            self.nearestFollowable(body) == null and same(entities.Body, advanced.body, lain) and advanced.ground.on == orb.on_ground and
            advanced.ground.no_blocks == orb.on_ground_no_blocks and Stuck.of(subject.stuck) == orb.stuck and subject.fire_ticks == orb.fire and
            subject.ticks_frozen == orb.ticks_frozen and subject.health == orb.health;
        if (!agrees) {
            std.debug.print("still orb {d} at {any} parts from its full tick: lain {any}, full {any} ground {any} fluids {any} environment {any}\n", .{ slot, body.position, lain, advanced.body, advanced.ground, fluids, environment });
            @panic("a still orb's tick parts from its full tick");
        }
    }

    /// A still orb that skips its merge check would have folded nothing: no orb of its value in
    /// its bucket within a block.
    fn verifyQuiet(self: *Experience, slot: u32, body: entities.Body, orb: Orb) !void {
        const Look = struct {
            owner: *Experience,
            slot: u32,
            position: [3]f64,
            value: i32,
            fn visit(look: *@This(), entry: entities.space.Entry) !bool {
                if (entry.slot == look.slot) return false;
                const at = entry.position;
                if (@abs(at[0] - look.position[0]) >= 1 or @abs(at[1] - look.position[1]) >= 1 or @abs(at[2] - look.position[2]) >= 1) return false;
                if (@mod(@as(i64, entities.Entities.networkOfSlot(entry.slot)) - @as(i64, entities.Entities.networkOfSlot(look.slot)), 40) != 0) return false;
                const other = look.owner.orbs.group(entry.slot, "stored").orb;
                if (other.alive and other.value == look.value) {
                    std.debug.print("still orb {d} skipped a merge check that folds {d}\n", .{ look.slot, entry.slot });
                    @panic("a still orb's skipped merge check would fold");
                }
                return false;
            }
        };
        var look: Look = .{ .owner = self, .slot = slot, .position = body.position, .value = orb.value };
        const p = body.position;
        try self.eachNear(body.world, .{ p[0] - 1, p[1] - 1, p[2] - 1 }, .{ p[0] + 1, p[1] + 1, p[2] + 1 }, &look, Look.visit);
    }

    /// Still orbs follow no one while no player who could be followed comes within reach: each
    /// player who moved, or became followable, since the last look stirs those near it.
    fn noticeFollowers(self: *Experience) !void {
        for (self.deps.players.activeSlots()) |index| {
            const player = &self.deps.players.records[index];
            const state = self.deps.player_states.of(player);
            const now: Followed = .{ .handle = player.handle, .world = player.world, .position = player.position, .followable = state.gamemode != .spectator and state.health > 0 };
            const was = self.followed[index];
            if (std.meta.eql(was, now)) continue;
            self.followed[index] = now;
            if (!now.followable) continue;
            const at = now.position;
            const reach = follow_reach;
            try self.deps.entities.stirWithin(now.world, .{ .min = .{ at.x - reach, at.y - reach, at.z - reach }, .max = .{ at.x + reach, at.y + reach, at.z + reach } }, kinds);
        }
    }

    /// Where a player was when orbs last looked, and whether it could be followed.
    const Followed = struct { handle: ?sessions.Handle = null, world: u32 = 0, position: minecraft.Position = .{ .x = 0, .y = 0, .z = 0 }, followable: bool = false };

    /// How far an orb looks for a player to follow, and a hair more, as a box only touching it
    /// is within it too.
    const follow_reach = 8 + 1.0 / 64.0;

    /// After entities tick: what players took goes.
    pub fn finishTick(self: *Experience) !void {
        errdefer self.deps.storage.fail();
        try self.collect();
        try self.forgetRetired();
    }

    /// The records of orbs that went go too.
    fn forgetRetired(self: *Experience) !void {
        for (self.retired[0..self.retired_count]) |entity| try self.forget(entity);
        self.retired_count = 0;
    }

    fn unloadColumn(self: *Experience, column: entities.Column) anyerror!void {
        var writer: Kept.Writer = .init(self.table);
        var leaving_count: usize = 0;
        var walk = self.places.space.entries(column, kinds);
        while (walk.next()) |entry| {
            self.scratch[leaving_count] = entry.id;
            leaving_count += 1;
        }
        for (self.scratch[0..leaving_count]) |entity| {
            const at = self.orbs.slotOf(entity).?;
            const body = (try self.deps.entities.getById(entity)).?;
            if (entities.verify) try self.verifyStood(entity, at, body);
            try writer.save(entity, self.deps.entities.stored(at), entities.space.columnOf(body.world, body.position), &self.recordAt(at, body, false));
            self.orbs.leave(self.deps.entities, at);
            self.places.remove(entity);
        }
        try writer.flush();
    }

    fn loadColumns(self: *Experience, columns: []const entities.Column) anyerror!void {
        try Kept.load(self.rows_here, columns, Experience, self, loadColumn);
    }

    fn unloadColumns(self: *Experience, columns: []const entities.Column) anyerror!void {
        for (columns) |column| try self.unloadColumn(column);
    }

    fn loadColumn(self: *Experience, column: entities.Column, reader: *Kept.Reader) anyerror!void {
        while (try reader.next()) |found| {
            // Still in memory, moved to another column since it was saved: its rows were left behind.
            if (self.orbs.contains(found.id)) continue;
            const decoded = try entities.decode(found.record.rest[0..entities.identity_bytes], found.record.motion[0..entities.durable.Motion.bytes]);
            if (decoded.kind != kind) return error.CorruptExperienceOrb;
            var body = decoded.body;
            var orb = try orbOf(found.record);
            const drag = try dragOf(found.record);
            // Its rows stood for the still ticks it lay through since they were written.
            stillFor(&body, &orb, drag, try Kept.stillTicks(found.record, &self.deps.entities.store_runs, self.deps.entities.now()));
            const at = try self.orbs.enter(self.deps.entities, found.id, shape, .{ .body = body, .stored = .{ .orb = orb, .dirty = false, .drag = drag } });
            self.deps.entities.stored(at).* = Kept.said(found.record, column);
        }
    }

    /// Its rows as last written, taken through the still ticks they stand for as a fresh start
    /// takes them, held to the orb as it is: nothing changed it since they were written but its
    /// still ticks, or they would have been written again.
    fn verifyStood(self: *Experience, entity: entities.Id, at: u32, body: entities.Body) !void {
        const stored = self.orbs.group(at, "stored");
        if (stored.dirty) return;
        var kept: Kept.Record = undefined;
        if (!try Kept.fetch(self.table, entity, self.deps.entities.stored(at).*, &kept)) return;
        var stood = (try entities.decode(kept.rest[0..entities.identity_bytes], kept.motion[0..entities.durable.Motion.bytes])).body;
        var orb = try orbOf(&kept);
        const drag = try dragOf(&kept);
        stillFor(&stood, &orb, drag, try Kept.stillTicks(&kept, &self.deps.entities.store_runs, self.deps.entities.now()));
        const expected = record(stood, orb, drag, null);
        const actual = record(body, stored.orb, drag, null);
        if (!std.mem.eql(u8, &expected.motion, &actual.motion) or !std.mem.eql(u8, &expected.rest, &actual.rest))
            std.debug.panic("orb {d}'s rows taken through their still ticks part from it: {any} {any}, it is {any} {any}", .{ entity, stood, orb, body, stored.orb });
    }

    /// The rows of the orb in a slot as they would be written now: standing for its still ticks
    /// from now on where it takes its turns, for none where it does not.
    fn recordAt(self: *const Experience, at: u32, body: entities.Body, running: bool) Kept.Record {
        const stored = self.orbs.group(at, "stored");
        return record(body, stored.orb, stored.drag, if (running) self.deps.entities.now() else null);
    }

    /// An orb stirred, or starting or stopping its turns: its rows are written again.
    fn owe(self: *Experience, at: u32) void {
        self.orbs.group(at, "stored").dirty = true;
    }

    /// ExperienceOrb.tick. When it lay still, what its block does to its slide: it followed no
    /// one, drew nothing, changed nothing of itself but its counts, and its body only as `lie`
    /// does, in cells that do nothing to it and too slow to move. The ticks after it do the same
    /// until something near changes or its counts come to something.
    fn tickOne(self: *Experience, held: *Held, batch: []Held) !?ItemPhysics.Rest {
        const orb = &held.orb;
        if (!orb.alive) return null;
        const orb_before = orb.*;
        const random_before = self.random;
        var body = held.body orelse return error.CorruptExperienceOrb;
        const body_before = body;
        const level = self.deps.physics.level(body.world);
        // Entity.oldPosition: where the tick began.
        const start = body.position;
        // Visited but not ticked: moved this tick where nothing ticks.
        if (!self.places.ticks(entities.space.columnOf(body.world, body.position))) return null;
        const world = self.deps.players.deps.worlds.get(body.world) orelse return error.CorruptExperienceOrb;
        if (body.position[1] < @as(f64, @floatFromInt(world.dimension.minimum_section * 16)) - 64) {
            try self.retire(held);
            return null;
        }
        orb.ticks +%= 1;
        const fluids = try self.deps.physics.pushOrb(&level, &body, if (self.deps.dimensions.get(world.dimension.name)) |dimension| dimension.ultrawarm else false);
        const environment = try self.deps.physics.orbEnvironment(&level, body);
        if (orb.fire > 0) {
            // Entity.isInLava, never on its first tick.
            if (@mod(orb.fire, 20) == 0 and !(orb.ticks > 1 and fluids.lava > 0)) {
                held.body = body;
                _ = try self.hurt(held, 1);
                if (!orb.alive) return null;
            }
            orb.fire -= 1;
        }
        if (environment.water) {
            body.velocity[0] *= @as(f64, @as(f32, 0.99));
            body.velocity[1] = @min(body.velocity[1] + @as(f64, @as(f32, 0.0005)), @as(f64, @as(f32, 0.06)));
            body.velocity[2] *= @as(f64, @as(f32, 0.99));
        } else if (!environment.solid) body.velocity[1] -= 0.03;
        if (environment.lava) {
            const random = self.random.random();
            body.velocity = .{ (random.float(f32) - random.float(f32)) * @as(f32, 0.2), @as(f64, @as(f32, 0.2)), (random.float(f32) - random.float(f32)) * @as(f32, 0.2) };
        }
        held.body = body;
        if (orb.ticks % 20 == 1) try self.merge(held, batch);
        var target: ?usize = null;
        if (orb.following) |handle| {
            const player = self.deps.players.records[handle.index];
            if (std.meta.eql(player.handle, @as(?sessions.Handle, handle)) and player.world == body.world and self.deps.player_states.of(&player).gamemode != .spectator and distance(body.position, player.position) <= 64) target = handle.index;
        }
        if (target == null) target = self.nearestFollowable(body);
        orb.following = if (target) |player_index| self.deps.players.records[player_index].handle else null;
        if (target) |player_index| {
            const player = self.deps.players.records[player_index];
            const delta: [3]f64 = .{ player.position.x - body.position[0], player.position.y + @as(f64, @as(f32, if (player.flags.sneaking) 1.27 else 1.62)) / 2 - body.position[1], player.position.z - body.position[2] };
            const length = @sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]);
            if (length >= 1e-4) {
                const strength = (1 - length / 8) * (1 - length / 8) * 0.1 / length;
                for (&body.velocity, 0..) |*component, axis| component.* += delta[axis] * strength;
            }
        }
        if (target == null and environment.solid) {
            var moved = body;
            for (&moved.position, moved.velocity) |*position, velocity| position.* += velocity;
            if (try self.deps.physics.orbCollides(&level, moved)) {
                try self.deps.physics.escapeOrb(&level, &body, self.random.random());
                orb.revision +%= 1;
            }
        }
        var subject: orb_hazards.Subject = .{ .world = body.world, .old_position = start, .health = orb.health, .fire_ticks = orb.fire, .ticks_frozen = orb.ticks_frozen };
        var hook: orb_hazards.Hook = .{ .hazards = &self.hazards, .level = &level, .subject = &subject };
        const advanced = try self.deps.physics.advanceOrb(&level, self.givenId(held.id), orb.ticks, body, .{ .on = orb.on_ground, .no_blocks = orb.on_ground_no_blocks }, orb.stuck.multiplier(), hook.physics());
        orb.on_ground = advanced.ground.on;
        orb.on_ground_no_blocks = advanced.ground.no_blocks;
        held.body = advanced.body;
        orb.stuck = Stuck.of(subject.stuck);
        orb.fire = @intCast(subject.fire_ticks);
        orb.ticks_frozen = @intCast(subject.ticks_frozen);
        orb.health = subject.health;
        // Gone once its tick ends, as ExperienceOrb.hurtServer discards one.
        if (orb.health <= 0) {
            try self.retire(held);
            return null;
        }
        if (orb.ticks % 20 == 0) orb.revision +%= 1;
        orb.age += 1;
        if (orb.age >= 6000) {
            try self.retire(held);
            return null;
        }
        if (target != null or !advanced.ground.on) return null;
        if (!std.meta.eql(random_before, self.random)) return null;
        var counted = orb_before;
        counted.ticks = orb.ticks;
        counted.age = orb.age;
        if (!same(Orb, counted, orb.*)) return null;
        const after = held.body.?;
        const drag = try self.deps.physics.restOrb(&level, after) orelse return null;
        var lain = body_before;
        lie(&lain, drag);
        return if (same(entities.Body, lain, after)) drag else null;
    }

    /// The player an orb following no one takes to: the nearest within 8 blocks who could be
    /// followed, as ExperienceOrb.tick asks Level.getNearestPlayer over the level's players in
    /// the order they came, the first of equals.
    fn nearestFollowable(self: *Experience, body: entities.Body) ?usize {
        var target: ?usize = null;
        var closest: f64 = 64;
        var candidates = self.deps.players.nearby(body.world, .{ .x = body.position[0], .y = body.position[1], .z = body.position[2] }, 1);
        while (candidates.next()) |player_index| {
            const player = self.deps.players.records[player_index];
            const state = self.deps.player_states.of(&player);
            if (state.gamemode == .spectator or state.health <= 0) continue;
            const squared = distance(body.position, player.position);
            if (squared < closest or (squared == closest and target != null and self.deps.players.joinedBefore(player_index, target.?))) {
                closest = squared;
                target = player_index;
            }
        }
        return target;
    }

    /// Whether two values are the same to the bit, as a digest sees them: -0.0 is not 0.0.
    fn same(comptime T: type, a: T, b: T) bool {
        switch (@typeInfo(T)) {
            .float => {
                const Bits = @Int(.unsigned, @bitSizeOf(T));
                return @as(Bits, @bitCast(a)) == @as(Bits, @bitCast(b));
            },
            .@"struct" => |info| {
                if (info.layout == .@"packed") return std.meta.eql(a, b);
                inline for (info.field_names, info.field_types) |name, Field| if (!same(Field, @field(a, name), @field(b, name))) return false;
                return true;
            },
            .array => |info| {
                for (a, b) |x, y| if (!same(info.child, x, y)) return false;
                return true;
            },
            .optional => |info| {
                if (a == null or b == null) return a == null and b == null;
                return same(info.child, a.?, b.?);
            },
            else => return std.meta.eql(a, b),
        }
    }

    /// ExperienceOrb.scanForMerges: orbs of its value within a block, in the bucket of its id,
    /// in the order found, fold into it; one of the batch in hand is folded where it lies.
    fn merge(self: *Experience, held: *Held, batch: []Held) !void {
        const body = held.body.?;
        const Fold = struct {
            owner: *Experience,
            held: *Held,
            batch: []Held,
            fn visit(fold: *@This(), entry: entities.space.Entry) !bool {
                if (entry.id == fold.held.id) return false;
                const at = entry.position;
                const here = fold.held.body.?.position;
                if (@abs(at[0] - here[0]) >= 1 or @abs(at[1] - here[1]) >= 1 or @abs(at[2] - here[2]) >= 1) return false;
                if (@mod(@as(i64, entities.Entities.networkOfSlot(entry.slot)) - @as(i64, fold.owner.networkId(fold.held.id)), 40) != 0) return false;
                const in_batch = for (fold.batch) |*other| {
                    if (other.id == entry.id) break other;
                } else null;
                var separate: [1]Held = undefined;
                const other = in_batch orelse other: {
                    try fold.owner.hold(&.{entry.id}, &separate);
                    break :other &separate[0];
                };
                defer if (in_batch == null) fold.owner.settle(other) catch fold.owner.deps.storage.fail();
                if (!other.orb.alive or other.orb.value != fold.held.orb.value) return false;
                if (other.orb.count > std.math.maxInt(i32) - fold.held.orb.count) return false;
                fold.held.orb.count += other.orb.count;
                fold.held.orb.age = @min(fold.held.orb.age, other.orb.age);
                try fold.owner.retire(other);
                return false;
            }
        };
        var fold: Fold = .{ .owner = self, .held = held, .batch = batch };
        try self.eachNear(body.world, .{ body.position[0] - 1, body.position[1] - 1, body.position[2] - 1 }, .{ body.position[0] + 1, body.position[1] + 1, body.position[2] + 1 }, &fold, Fold.visit);
    }

    /// Players take what orbs they touch, one each tick of their delay; and those dying leave
    /// theirs.
    fn collect(self: *Experience) !void {
        for (self.deps.players.activeSlots()) |player_index| {
            const player = &self.deps.players.records[player_index];
            const state = self.deps.player_states.of(player);
            if (state.experience_delay > 0) state.experience_delay -= 1;
            if (state.health <= 0) {
                if (self.deaths[player_index].life != player.life or !std.meta.eql(self.deaths[player_index].handle, player.handle)) {
                    if (!self.deps.player_states.config.keep_inventory and state.gamemode != .spectator) {
                        try self.award(player.world, .{ player.position.x, player.position.y, player.position.z }, state.experience.deathReward());
                        state.experience = .{};
                    }
                    self.deaths[player_index] = .{ .handle = player.handle, .life = player.life };
                }
                continue;
            }
            if (player.stage != .ready or state.gamemode == .spectator or state.experience_delay != 0) continue;
            // Player.aiStep: of the orbs touched, one at random, Util.getRandom over them in
            // the order they are found: counted first, then the chosen one found again.
            const reach = 1.25 + @as(f64, @as(f32, 0.6)) / 2;
            const top = player.position.y + @as(f64, @as(f32, if (player.flags.sneaking) 1.5 else 1.8)) + 0.5;
            const Touch = struct {
                owner: *Experience,
                player: minecraft.Position,
                reach: f64,
                top: f64,
                count: usize = 0,
                wanted: ?usize = null,
                found: ?entities.Id = null,
                fn visit(touch: *@This(), entry: entities.space.Entry) !bool {
                    const at = entry.position;
                    if (@abs(at[0] - touch.player.x) >= touch.reach or @abs(at[2] - touch.player.z) >= touch.reach or at[1] + 0.5 <= touch.player.y - 0.5 or at[1] >= touch.top) return false;
                    if (touch.wanted) |wanted| if (touch.count == wanted) {
                        touch.found = entry.id;
                        return true;
                    };
                    touch.count += 1;
                    return false;
                }
            };
            const low: [3]f64 = .{ player.position.x - reach, player.position.y - 1, player.position.z - reach };
            const high: [3]f64 = .{ player.position.x + reach, top, player.position.z + reach };
            var counting: Touch = .{ .owner = self, .player = player.position, .reach = reach, .top = top };
            try self.eachNear(player.world, low, high, &counting, Touch.visit);
            if (counting.count == 0) continue;
            var choosing: Touch = .{ .owner = self, .player = player.position, .reach = reach, .top = top, .wanted = self.random.random().uintLessThan(usize, counting.count) };
            try self.eachNear(player.world, low, high, &choosing, Touch.visit);
            const entity = choosing.found orelse return error.CorruptExperienceOrb;
            var held: [1]Held = undefined;
            try self.hold(&.{entity}, &held);
            defer self.settle(&held[0]) catch self.deps.storage.fail();
            state.experience_delay = 2;
            self.givePoints(player_index, try self.repair(player_index, held[0].orb.value));
            held[0].orb.count -= 1;
            // Owed to whoever has the orb, before it goes for them.
            try self.sync.hold(self.deps.entities.directory.slotOf(entity).?, .{ .collect = .{ .collector = @intCast(player_index + 1), .count = 1 } });
            if (held[0].orb.count == 0) try self.retire(&held[0]);
        }
    }

    pub fn givePoints(self: *Experience, player: usize, amount: i32) void {
        assert(player < self.deps.players.records.len and self.deps.players.records[player].inWorld());
        if (self.deps.player_states.records[player].experience.pointsWithSound(amount)) |level| self.levelSound(player, level);
    }

    pub fn giveLevels(self: *Experience, player: usize, amount: i32) void {
        assert(player < self.deps.players.records.len and self.deps.players.records[player].inWorld());
        const state = &self.deps.player_states.records[player].experience;
        state.levels(amount);
        if (amount > 0 and @mod(state.level, 5) == 0) self.levelSound(player, state.level);
    }

    fn levelSound(self: *Experience, player: usize, level: i32) void {
        const sound = &self.sounds[player];
        if (@as(f32, @floatFromInt(sound.last)) >= @as(f32, @floatFromInt(sound.ticks)) - 100) return;
        sound.last = sound.ticks;
        sound.volume = @min(@as(f32, @floatFromInt(level)) / 30, 1) * 0.75;
        sound.seed = self.random.random().int(i64);
    }

    pub fn repair(self: *Experience, player_index: usize, amount: i32) !i32 {
        assert(amount > 0);
        assert(player_index < self.deps.players.records.len and self.deps.players.records[player_index].inWorld());
        const player = self.deps.players.records[player_index];
        var slots: [6]inventories.Slot = undefined;
        for ([_]u16{ 36 + @as(u16, self.deps.player_states.of(&player).selected_slot), 45, 8, 7, 6, 5 }, &slots) |at, *slot| slot.* = .{ .owner = player.uuid, .index = at };
        var contents: [6]inventories.Contents = undefined;
        try self.deps.inventories.getMany(&slots, &contents);
        var damages: [6]i32 = @splat(0);
        var default_damage: [6]bool = @splat(false);
        var repaired: [6]?inventories.Stack = undefined;
        const effects = &self.deps.enchantments.effects;
        const equipment_slots = [_]u3{ 0, 1, 5, 4, 3, 2 };
        for (contents, &repaired, 0..) |entry, *stack, index| {
            stack.* = entry.stack;
            const held = entry.stack orelse continue;
            const lease = try self.deps.inventories.acquireItem(held.item.definition);
            defer lease.release();
            const view = try item_data.View.parse(lease.read());
            if (view.kind >= game_data.registry.items.len) return error.Corrupt;
            if (view.value(.unbreakable) != null or !try effects.hasRepair(view, equipment_slots[index])) continue;
            var maximum: i32 = @intCast(self.deps.inventory.deps.items.deps.definitions.properties[view.kind].durability);
            default_damage[index] = maximum > 0;
            if (view.get(item_data.key(.max_damage))) |value| maximum = if (value.value) |bytes| (try encoding.read_varint(bytes))[0] else 0;
            if (maximum <= 0) continue;
            damages[index] = @intCast(held.item.damage.value() orelse 0);
        }
        var left = amount;
        while (left > 0) {
            var candidates: [6]usize = undefined;
            var count: usize = 0;
            for (damages, 0..) |value, index| if (value > 0) {
                candidates[count] = index;
                count += 1;
            };
            if (count == 0) break;
            const index = candidates[self.random.random().uintLessThan(usize, count)];
            const repairable = blk: {
                const lease = try self.deps.inventories.acquireItem(repaired[index].?.item.definition);
                defer lease.release();
                self.deps.inventory.scratch.reset();
                break :blk @max(0, try effects.modify(.{
                    .item = try item_data.View.parse(lease.read()),
                    .slot = equipment_slots[index],
                    .amount = @floatFromInt(left),
                    .channel = .repair,
                    .random = self.random.random(),
                }));
            };
            if (repairable == 0) {
                left = 0;
                break;
            }
            const durability = @min(@as(i64, repairable), damages[index]);
            damages[index] -= @intCast(durability);
            if (damages[index] == 0 and default_damage[index]) {
                repaired[index] = try item_data.clearOverride(self.deps.inventories, repaired[index].?, item_data.key(.damage));
            } else {
                var bytes: [5]u8 = undefined;
                const rest = try encoding.write_varint(&bytes, damages[index]);
                repaired[index] = try item_data.replace(self.deps.inventories, repaired[index].?, .{ .key = item_data.key(.damage), .value = bytes[0 .. bytes.len - rest.len] });
            }
            left -= @intCast(@divTrunc(durability * left, repairable));
        }
        var edits: [6]inventories.Edit = undefined;
        var count: usize = 0;
        var changed: u64 = 0;
        for (slots, contents, repaired) |slot, previous, next| {
            if (std.meta.eql(previous.stack, next)) continue;
            edits[count] = .{ .slot = slot, .revision = previous.revision, .stack = next };
            changed |= @as(u64, 1) << @intCast(slot.index);
            count += 1;
        }
        if (count > 0) {
            const committed = try self.deps.inventories.editMany(edits[0..count]);
            assert(committed);
            self.deps.inventory.changedSlots(player_index, changed);
        }
        return left;
    }

    pub fn checkpoint(self: *Experience, space: storage.Space) !void {
        errdefer space.fail();
        var writer: Kept.Writer = .init(self.table);
        for (self.ids()) |entity| {
            const at = self.orbs.slotOf(entity).?;
            const stored = self.orbs.group(at, "stored");
            if (!stored.orb.alive) {
                // Gone but not yet forgotten: its rows go now, and nothing comes back.
                try writer.forget(entity, self.deps.entities.stored(at));
                continue;
            }
            if (!stored.dirty) continue;
            const body = (try self.deps.entities.getById(entity)).?;
            try writer.save(entity, self.deps.entities.stored(at), entities.space.columnOf(body.world, body.position), &self.recordAt(at, body, self.deps.entities.runs(at)));
            stored.dirty = false;
        }
        try writer.flush();
    }
};

fn distance(position: [3]f64, player: minecraft.Position) f64 {
    return (position[0] - player.x) * (position[0] - player.x) + (position[1] - player.y) * (position[1] - player.y) + (position[2] - player.z) * (position[2] - player.z);
}

const level_up = "minecraft:entity.player.levelup";

fn writeExperience(packet: wire.play.toClient.packet_set_experience.Writer, value: xp.State) ![]u8 {
    return (try (try (try packet.experienceProgress(value.progress)).experienceLevel(value.level)).totalExperience(value.total)).finish();
}

fn writeLevelSound(packet: wire.play.toClient.packet_sound.Writer, mapping: packets.Registry, position: minecraft.Position, volume: f32, seed: i64) ![]u8 {
    var sound = try packet.sound();
    const selected = try packets.nested(.{world_effects.writeSoundHolder}).write(try sound.begin(), world_effects.SoundName{ .name = level_up, .id = world_effects.soundIdOf(mapping, level_up) });
    const category = try (try sound.advance(selected)).source(7);
    const located = try (try (try category.x(@intFromFloat(position.x * 8))).y(@intFromFloat(position.y * 8))).z(@intFromFloat(position.z * 8));
    return (try (try (try located.volume(volume)).pitch(1)).seed(seed)).finish();
}

test "an orb lying still for many ticks at once is where its ticks one by one take it" {
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    for (0..200) |trial| {
        const scale = std.math.pow(f64, 10, -@as(f64, @floatFromInt(random.uintLessThan(u32, 320))));
        var body: entities.Body = .{ .uuid = 1, .world = 0, .position = .{ 0.5, 65, 0.5 }, .velocity = .{ (random.float(f64) - 0.5) * scale, if (trial % 3 == 0) -0.03 else 0, (random.float(f64) - 0.5) * scale } };
        if (trial % 7 == 0) body.velocity = .{ 0, -0.0, 0 };
        var orb: Experience.Orb = .{ .value = 1, .count = 1, .ticks = random.int(u32), .age = random.uintLessThan(u16, 100), .revision = random.int(u32) };
        const drag: ItemPhysics.Rest = .{ .speed = 0.6, .friction = if (trial % 2 == 0) 0.98 else 0.989 };
        const ticks = random.uintLessThan(u64, Experience.lifetime - orb.age + 1);
        var stepped = body;
        var stepped_orb = orb;
        for (0..ticks) |_| Experience.still(&stepped, &stepped_orb, drag);
        Experience.stillFor(&body, &orb, drag, ticks);
        try std.testing.expectEqual(@as([3]u64, @bitCast(stepped.velocity)), @as([3]u64, @bitCast(body.velocity)));
        try std.testing.expectEqualDeep(stepped_orb, orb);
        try std.testing.expectEqualDeep(stepped, body);
    }
}
