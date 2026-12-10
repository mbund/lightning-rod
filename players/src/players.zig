const player_state = @import("player_state.zig");
const entities = @import("entities");
const game_data = @import("game_data");
const persistent_records = @import("records");
const std = @import("std");
const wire_26_2 = @import("wire_26_2");
const wire_26_3 = @import("wire_26_3");
const wire_1_21_5 = @import("wire_1_21_5");
const worlds = @import("worlds");
const sessions = @import("sessions");
const minecraft = @import("minecraft_model");
const minecraft_packets = @import("minecraft_packets");
const lightning_rod = @import("lightning_rod");
const assert = std.debug.assert;
const IndexSet = lightning_rod.system.IndexSet;
const Input = @import("input.zig").Input;
pub const ChatSession = @import("chat_session.zig").ChatSession;
const default_spawn: minecraft.Position = .{ .x = 0.5, .y = 65, .z = 0.5 };

pub const Players = struct {
    pub const id = "minecraft:players";
    /// BiomeManager.obfuscateSeed of the world seed, as the login packet tells clients: what both
    /// sides blend biome borders by. Worlds here keep no seed of their own, so it is zero.
    pub const hashed_seed: i64 = 0;
    pub const saved_size = player_state.encoded_size;
    /// The record format this build writes, its first byte.
    pub const saved_version = player_state.encoded_version;

    pub const Configuration = struct {
        maximum: usize = 32,
        render_distance: i32 = 32,
        simulation_distance: i32 = 8,
        world: ?u32 = null,
        brand: []const u8 = "Lightning Rod v0.1.0 (Vanilla)",
        /// Where a player with nothing saved appears. Without either, game rules choose.
        spawn: ?minecraft.Position = null,
        spawn_for_player: ?*const fn (*const Player) minecraft.Position = null,
        dig_observers: usize = 16,
        /// Whether moves are checked: one too far for a tick ("moved too quickly") or into a block
        /// is put back, as vanilla. A player may turn its own off (Player.movement_checks). Test
        /// clients that place themselves where they please turn it off.
        quick_moves_put_back: bool = true,
        /// The doImmediateRespawn game rule: clients respawn as they die, without the death screen.
        immediate_respawn: bool = false,
    };

    pub const Stage = player_state.Stage;

    pub const Dependencies = struct {
        record_workspaces: *persistent_records.Workspaces,
        sessions: *sessions.Service,
        packets: *minecraft_packets.Packets,
        input: *Input,
        storage: lightning_rod.storage.Space,
        worlds: *worlds.Worlds,
        entities: *entities.Entities,
    };

    /// What game rules decide for players that the protocol needs from the engine. Game
    /// rules depend on the players, so they hand these over while they start.
    pub const Rules = struct {
        context: *anyopaque,
        vtable: *const VTable,

        const VTable = struct {
            game_mode: *const fn (*anyopaque, usize) minecraft.GameMode,
            spawn_world: *const fn (*anyopaque) u32,
            spawn_point: *const fn (*anyopaque, *const Player) anyerror!?Spawn,
        };

        pub const Spawn = struct { position: minecraft.Position, rotation: minecraft.Rotation = .{ .yaw = 0, .pitch = 0 } };

        /// `game_mode` names what the client of the player in a slot shows, at login, on
        /// respawn and in player lists. `spawn_world` is where players with nothing saved
        /// appear, and `spawn_point` where in it, or null for the engine to choose.
        pub fn init(comptime Context: type, context: *Context, comptime game_mode: fn (*Context, usize) minecraft.GameMode, comptime spawn_world: fn (*Context) u32, comptime spawn_point: fn (*Context, *const Player) anyerror!?Spawn) Rules {
            const Adapter = struct {
                const vtable: VTable = .{ .game_mode = mode, .spawn_world = world, .spawn_point = point };
                fn mode(raw: *anyopaque, slot: usize) minecraft.GameMode {
                    return game_mode(@ptrCast(@alignCast(raw)), slot);
                }
                fn world(raw: *anyopaque) u32 {
                    return spawn_world(@ptrCast(@alignCast(raw)));
                }
                fn point(raw: *anyopaque, player: *const Player) anyerror!?Spawn {
                    return spawn_point(@ptrCast(@alignCast(raw)), player);
                }
            };
            return .{ .context = context, .vtable = &Adapter.vtable };
        }
    };

    /// Hears each batch of joins and departures after the engine applied it. A departed
    /// player's record is already empty.
    const PresenceObserver = struct {
        context: *anyopaque,
        call: *const fn (*anyopaque, []const sessions.Event) anyerror!void,
    };
    const presence_observers_max = 4;

    pub const Player = player_state.Player;

    deps: Dependencies,
    config: Configuration,
    /// The configured world new players appear in, before game rules are asked.
    spawn_world: ?u32,
    records: []Player,
    rules: ?Rules = null,
    presence_observers: [presence_observers_max]PresenceObserver = undefined,
    presence_observer_count: usize = 0,
    ticks: u64 = 0,
    connected: IndexSet = .{ .indices = &.{}, .positions = &.{} },
    /// Players are entities of the space, as vanilla's level holds its players: the one index of
    /// where they are, which every query of who is near reads. Its own, in tests made without one.
    entities: ?*entities.Entities = null,
    /// Each player's slot and entity while in its world.
    entity_slots: []u32 = &.{},
    entity_ids: []entities.Id = &.{},
    /// When each came into its world: vanilla's level keeps its players in that order.
    joined_at: []u64 = &.{},
    join_count: u64 = 0,
    /// Who hears accepted moves, in the order they asked: fall damage and hunger in vanilla.
    movement_observers: [movement_observers_max]MovementObserver = undefined,
    movement_observer_count: usize = 0,
    move_check: ?MoveCheck = null,
    teleport_gate: ?TeleportGate = null,
    /// What opens the inventory of the vehicle a player rides, as a chest boat's chest.
    vehicle_inventory: ?VehicleInventory = null,

    dig_handlers: []DigHandler,
    dig_count: usize = 0,

    /// Each slot's chat key, once its client sends one. Only a player Mojang vouched for gets
    /// one from Mojang, so only theirs are taken.
    chat_sessions: []?ChatSession = &.{},

    const movement_observers_max = 8;

    /// Where a player stood, and whether on the ground, before a move was taken.
    pub const Before = struct { position: minecraft.Position, on_ground: bool };

    const MovementObserver = struct {
        context: *anyopaque,
        vtable: *const VTable,
        const VTable = struct { call: *const fn (*anyopaque, sessions.Handle, minecraft.Movement, Before) anyerror!void };
    };
    pub const TeleportGate = struct {
        context: *anyopaque,
        vtable: *const VTable,

        const VTable = struct { ready: *const fn (*anyopaque, *const Player) bool };

        pub fn init(comptime Context: type, context: *Context, comptime ready: fn (*Context, *const Player) bool) TeleportGate {
            const Adapter = struct {
                const vtable: VTable = .{ .ready = invoke };
                fn invoke(raw: *anyopaque, player: *const Player) bool {
                    const typed: *Context = @ptrCast(@alignCast(raw));
                    return ready(typed, player);
                }
            };
            return .{ .context = context, .vtable = &Adapter.vtable };
        }
    };
    /// HasCustomInventoryScreen.openCustomInventoryScreen for the vehicle a player rides, which
    /// its client asks for with the inventory key.
    pub const VehicleInventory = struct {
        context: *anyopaque,
        open: *const fn (context: *anyopaque, slot: usize) anyerror!void,
    };
    const DigHandler = struct {
        context: *anyopaque,
        vtable: *const VTable,
        const VTable = struct { call: *const fn (*anyopaque, sessions.Handle, minecraft.Dig, std.mem.Allocator) anyerror!void };
    };

    pub fn initIndexes(self: *Players, allocator: std.mem.Allocator) !void {
        std.debug.assert(self.entity_slots.len == 0);
        if (self.records.len != 0) self.connected = try IndexSet.init(allocator, self.records.len);
        self.entity_slots = try allocator.alloc(u32, self.records.len);
        @memset(self.entity_slots, entities.directory.none);
        self.entity_ids = try allocator.alloc(entities.Id, self.records.len);
        self.joined_at = try allocator.alloc(u64, self.records.len);
        @memset(self.joined_at, 0);
        const owned = self.entities orelse owned: {
            // Made without a server's entities, as in tests: room for its players of its own.
            const pages = @max(64, self.records.len * 2048 / entities.pool.page_bytes + 64);
            const made = try entities.Entities.allocate(allocator, undefined, .{ .memory = pages * entities.pool.page_bytes }, undefined);
            self.entities = made;
            break :owned made;
        };
        try keepAmong(owned);
    }

    /// How players are kept among entities: somewhere, not ticked there; their moves within a
    /// column told by the players themselves; never stored with columns.
    fn keepAmong(owned: *entities.Entities) !void {
        try owned.declare(.{ .kinds = .of(&.{entity_kind}), .turns = .own, .log_moves = false, .stored = false, .near_index = true, .sleeps = .never, .tracking_range = 32 * 16 });
    }

    /// The players place themselves among these entities from now on: what tracks them reads
    /// the same. Those placed elsewhere before are placed here again.
    pub fn useEntities(self: *Players, owned: *entities.Entities) !void {
        if (self.entities == owned) return;
        self.entities = owned;
        // Indexes not made yet are made there.
        if (self.entity_slots.len == 0) return;
        try keepAmong(owned);
        @memset(self.entity_slots, entities.directory.none);
        try self.rebuildIndexes();
    }

    /// The kind players are among entities.
    pub const entity_kind: u32 = kind: {
        @setEvalBranchQuota(100_000);
        break :kind @intCast(game_data.registry.entityId("minecraft:player").?);
    };

    pub fn entityKind() u32 {
        return entity_kind;
    }

    /// The box a player stands in, in the space: vanilla's standing one. Whoever needs another
    /// pose's works it out.
    pub const entity_shape: entities.space.Shape = .{ .kind = 0, .half_width = 0.3, .height = 1.8 };

    /// Ids of players among entities, apart from every other entity's, which count up from one.
    pub const entity_id_base: entities.Id = 1 << 63;

    /// The player an entity among them is.
    pub fn playerOfEntity(entity: entities.Id) usize {
        assert(entity & entity_id_base != 0);
        return @intCast(entity & 0xffff_ffff);
    }

    pub fn rebuildIndexes(self: *Players) !void {
        for (0..self.records.len) |index| try self.updateIndexes(index);
    }

    /// A player's place among entities follows it: placed as it comes into its world, moved as it
    /// moves, gone as it leaves or its connection does.
    fn updateIndexes(self: *Players, index: usize) !void {
        assert(index < self.records.len);
        self.track(index);
        const owned = self.entities.?;
        const space = &owned.places.space;
        const player = self.records[index];
        const entity: ?entities.Id = if (player.handle) |handle| entity_id_base | (@as(entities.Id, handle.generation & 0x7fff_ffff) << 32) | index else null;
        const slot = self.entity_slots[index];
        if (slot != entities.directory.none and (entity == null or self.entity_ids[index] != entity.?)) {
            space.remove(self.entity_ids[index]);
            owned.leave(slot);
            self.entity_slots[index] = entities.directory.none;
        }
        const joined = entity orelse return;
        const position: [3]f64 = .{ player.position.x, player.position.y, player.position.z };
        if (self.entity_slots[index] == entities.directory.none) {
            const made = try owned.enter(joined, entityKind());
            // It takes its turns at its place among entities from the next pass, as vanilla's ServerPlayer
            // joins the entity tick list, and never stops while it is here.
            _ = try owned.places.order.joinSlot(made);
            var shape = entity_shape;
            shape.kind = entityKind();
            try space.insert(joined, player.world, position, shape);
            self.entity_slots[index] = made;
            self.entity_ids[index] = joined;
            self.join_count += 1;
            self.joined_at[index] = self.join_count;
        } else try space.move(self.entity_slots[index], player.world, position);
    }

    /// Players in the chunk columns at most `radius` from a point's on both axes, in its world.
    pub const Nearby = struct {
        found: entities.Space.Near,

        pub fn next(self: *Nearby) ?usize {
            const entry = self.found.next() orelse return null;
            return playerOfEntity(entry.id);
        }
    };

    pub fn nearby(self: *const Players, world: u32, position: minecraft.Position, radius: i32) Nearby {
        const center: entities.Column = .{ .world = world, .x = @intFromFloat(@floor(position.x / 16)), .z = @intFromFloat(@floor(position.z / 16)) };
        return .{ .found = self.entities.?.places.space.near(center, radius, .of(&.{entityKind()})) };
    }

    /// Players whose standing box meets a box, as vanilla's level finds entities of a class in
    /// one: section by section, and in each in the order they entered it. Standing is the largest
    /// pose, so a visit checks its own. `visit` takes each one's index and returns whether to stop.
    pub fn eachInBox(self: *Players, world: u32, box: entities.space.Box, context: anytype, comptime visit: fn (@TypeOf(context), usize) anyerror!bool) !void {
        const Adapter = struct {
            fn each(inner: @TypeOf(context), entry: entities.space.Entry) anyerror!bool {
                return visit(inner, playerOfEntity(entry.id));
            }
        };
        try self.entities.?.places.space.each(world, box, .of(&.{entity_kind}), context, Adapter.each);
    }

    /// Whether player `a` comes before `b` as vanilla's level finds entities in its sections: by
    /// column x, then z as SectionPos.asLong holds it, then section, then as each entered it. What
    /// breaks a tie a box search's first-found would.
    pub fn foundBefore(self: *const Players, a: usize, b: usize) bool {
        const space = &self.entities.?.places.space;
        const first = space.atSlot(self.entity_slots[a]).?;
        const second = space.atSlot(self.entity_slots[b]).?;
        const one = entities.space.columnOf(first.world, first.entry.position);
        const other = entities.space.columnOf(second.world, second.entry.position);
        if (one.x != other.x) return one.x < other.x;
        if (one.z != other.z) return entities.space.zOrder(one.z) < entities.space.zOrder(other.z);
        return entities.space.before(first.entry, second.entry);
    }

    /// Whether `a` came into its world before `b`: who of equals vanilla's level finds first.
    pub fn joinedBefore(self: *const Players, a: usize, b: usize) bool {
        return self.joined_at[a] < self.joined_at[b];
    }

    /// The chunks around them the player is sent, within the server's.
    pub fn viewDistanceOf(self: *const Players, player: Player) i32 {
        return @min(player.view_distance, self.config.render_distance);
    }

    /// Whether a point is within the player's view distance, by chunk column as `nearby` counts:
    /// what a query around the point at the server's distance finds, narrowed to who sees it.
    pub fn sees(self: *const Players, player: Player, position: minecraft.Position) bool {
        const reach: f64 = @floatFromInt(self.viewDistanceOf(player));
        return @abs(@floor(position.x / 16) - @floor(player.position.x / 16)) <= reach and @abs(@floor(position.z / 16) - @floor(player.position.z / 16)) <= reach;
    }

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Players {
        const position = config.spawn orelse default_spawn;
        // Players take the network ids up to entities.Entities.player_ids, entities those above.
        if (config.maximum == 0 or config.maximum > entities.Entities.player_ids or config.render_distance < 2 or config.render_distance > 32 or config.simulation_distance < 1 or config.dig_observers == 0 or config.dig_observers > 256)
            return error.InvalidConfiguration;
        if (config.brand.len == 0 or config.brand.len > 256) return error.InvalidConfiguration;

        inline for (.{ position.x, position.y, position.z }) |coordinate| {
            if (!std.math.isFinite(coordinate) or @abs(coordinate) > 30_000_000) return error.InvalidConfiguration;
        }

        const self = try allocator.create(Players);
        if (config.world) |world| if (deps.worlds.get(world) == null) return error.UnknownWorld;
        if (config.maximum != deps.sessions.config.connections) return error.PlayerCapacityMismatch;

        const records = try allocator.alloc(Player, deps.sessions.config.connections);

        for (records) |*player| player.* = .{};

        self.* = .{ .deps = deps, .config = config, .spawn_world = config.world, .records = records, .dig_handlers = try allocator.alloc(DigHandler, config.dig_observers), .entities = deps.entities };
        self.chat_sessions = try allocator.alloc(?ChatSession, records.len);
        @memset(self.chat_sessions, null);
        try self.initIndexes(allocator);
        try self.rebuildIndexes();
        try deps.input.onLifecycle(self, onLifecycle);
        try deps.input.on(.accept_teleportation, self, .{ onTeleportConfirm, onTeleportConfirmAt });
        try deps.input.on(.player_loaded, self, onPlayerLoaded);
        try deps.input.on(.move_player_pos, self, onPosition);
        try deps.input.on(.move_player_pos_rot, self, onPositionLook);
        try deps.input.on(.move_player_rot, self, onLook);
        try deps.input.on(.move_player_status_only, self, onGround);
        try deps.input.on(.client_tick_end, self, onTickEnd);
        try deps.input.on(.chunk_batch_received, self, onChunkBatchReceived);
        try deps.input.on(.player_command, self, onEntityAction);
        try deps.input.on(.client_information, self, onSettings);
        try deps.input.on(.player_input, self, onControls);
        try deps.input.on(.player_action, self, .{ onDig, onDigRenumbered });
        try deps.input.on(.chat_session_update, self, onChatSession);
        return self;
    }

    pub const allocate = init;

    /// Game rules hand over what they decide for players. Call once, while starting.
    pub fn setRules(self: *Players, rules: Rules) void {
        std.debug.assert(self.rules == null);
        self.rules = rules;
    }

    /// Calls `handler` with each batch of joins and departures once the engine has applied
    /// it, so state kept per slot follows the players. Call while starting.
    pub fn observePresence(self: *Players, comptime Context: type, context: *Context, comptime handler: fn (*Context, []const sessions.Event) anyerror!void) !void {
        if (self.presence_observer_count == presence_observers_max) return error.TooManyPresenceObservers;
        const Adapter = struct {
            fn call(raw: *anyopaque, events: []const sessions.Event) anyerror!void {
                return handler(@ptrCast(@alignCast(raw)), events);
            }
        };
        self.presence_observers[self.presence_observer_count] = .{ .context = context, .call = Adapter.call };
        self.presence_observer_count += 1;
    }

    /// The game mode the client of the player in a slot shows.
    pub fn gameMode(self: *const Players, slot: usize) minecraft.GameMode {
        std.debug.assert(slot < self.records.len);
        const rules = self.rules orelse return .creative;
        return rules.vtable.game_mode(rules.context, slot);
    }

    /// Input hands over each batch of joins and departures here, and presence observers
    /// hear the batch once the engine records are updated.
    pub fn onLifecycle(self: *Players, events: []const sessions.Event) !void {
        const table = persistent_records.Table.init(self.deps.storage, self.deps.record_workspaces.resources);
        var keys: [64][16]u8 = undefined;
        var values: [64][saved_size]u8 = undefined;
        var reads: [64]persistent_records.Get = undefined;
        var writes: [64]persistent_records.Write = undefined;
        var lengths: [64]?usize = undefined;
        var begin: usize = 0;
        while (begin < events.len) {
            const kind = std.meta.activeTag(events[begin]);
            std.debug.assert(kind != .input);
            var end = begin;
            while (end < events.len and end - begin < keys.len and std.meta.activeTag(events[end]) == kind) end += 1;
            const batch = events[begin..end];
            if (kind == .joined) {
                for (batch, 0..) |event, index| {
                    const joined = event.joined;
                    std.debug.assert(joined.handle.index < self.records.len and self.records[joined.handle.index].handle == null);
                    std.mem.writeInt(u128, &keys[index], joined.uuid, .little);
                    reads[index] = .{ .key = &keys[index], .destination = &values[index] };
                }
                try table.getBatch(reads[0..batch.len], lengths[0..batch.len]);
            }
            if (kind == .left) {
                var count: usize = 0;
                for (batch) |event| {
                    const handle = event.left;
                    const player = &self.records[handle.index];
                    std.debug.assert(std.meta.eql(player.handle, @as(?sessions.Handle, handle)));
                    const body = player.encode();
                    if (std.mem.eql(u8, &body, &player.saved)) continue;
                    values[count][0..body.len].* = body;
                    std.mem.writeInt(u128, &keys[count], player.uuid, .little);
                    writes[count] = .{ .key = &keys[count], .value = values[count][0..body.len] };
                    count += 1;
                }
                try table.putBatch(writes[0..count]);
            }
            for (batch, 0..) |event, index| {
                var saved: ?[]const u8 = null;
                if (kind == .joined) {
                    if (lengths[index]) |length| saved = values[index][0..length];
                    if (saved) |bytes| if (bytes.len != saved_size or bytes[0] != saved_version) return error.CorruptPlayer;
                }
                try self.applyLifecycle(event, saved);
            }
            for (self.presence_observers[0..self.presence_observer_count]) |observer| try observer.call(observer.context, batch);
            begin = end;
        }
    }

    fn applyLifecycle(self: *Players, event: sessions.Event, saved: ?[]const u8) !void {
        switch (event) {
            .joined => |joined| {
                std.debug.assert(joined.handle.index < self.records.len);
                const player = &self.records[joined.handle.index];
                std.debug.assert(player.handle == null);
                player.* = .{
                    .handle = joined.handle,
                    .uuid = joined.uuid,
                    .protocol = joined.protocol,
                    .name = joined.name,
                    .name_len = joined.name_len,
                    .configuring = !joined.ready,
                };
                // What the client's settings said while it configured.
                self.takeSettings(player, self.deps.sessions.profile(joined.handle));
                self.forgetChat(joined.handle.index);
                if (saved) |bytes| {
                    if (bytes.len != player.saved.len) return error.CorruptPlayer;
                    @memcpy(&player.saved, bytes);

                    var reader = std.Io.Reader.fixed(&player.saved);
                    const version = try reader.takeByte();
                    if (version != saved_version) return error.CorruptPlayer;
                    player.position = .{
                        .x = @bitCast(try reader.takeInt(u64, .little)),
                        .y = @bitCast(try reader.takeInt(u64, .little)),
                        .z = @bitCast(try reader.takeInt(u64, .little)),
                    };
                    player.rotation = .{ .yaw = @bitCast(try reader.takeInt(u32, .little)), .pitch = @bitCast(try reader.takeInt(u32, .little)) };
                    player.flags = @bitCast(try reader.takeByte());
                    const ground = try reader.takeByte();
                    if (ground > 1) return error.CorruptPlayer;

                    inline for (.{ player.position.x, player.position.y, player.position.z }) |value| {
                        if (!std.math.isFinite(value) or @abs(value) > 30_000_000) return error.CorruptPlayer;
                    }
                    player.rotation = normalizeRotation(player.rotation) catch return error.CorruptPlayer;

                    player.on_ground = ground == 1;

                    player.world = try reader.takeInt(u32, .little);
                    if (self.deps.worlds.get(player.world) == null) return error.UnknownWorld;
                } else try self.place(player);
                try self.updateIndexes(joined.handle.index);
            },
            .ready => |handle| {
                const player = &self.records[handle.index];
                std.debug.assert(player.handle != null and std.meta.eql(player.handle.?, handle));
                std.debug.assert(player.configuring);
                player.configuring = false;
                player.stage = .login;
                player.settled_life = 0;
                // Settings may have come after the player joined, while it still configured.
                self.takeSettings(player, self.deps.sessions.profile(handle));
            },
            .left => |handle| {
                const player = &self.records[handle.index];
                std.debug.assert(player.handle != null and std.meta.eql(player.handle.?, handle));
                player.* = .{};
                self.forgetChat(handle.index);
                try self.updateIndexes(handle.index);
            },
            .input => {},
        }
    }

    /// What a move is checked by before it is taken, where an anticheat or the game's rules see a
    /// move as the server would make it. One refused is put back.
    pub const MoveCheck = struct {
        context: *anyopaque,
        allows: *const fn (*anyopaque, sessions.Handle, minecraft.Position, minecraft.Position) bool,

        pub fn init(comptime Context: type, context: *Context, comptime allows: fn (*Context, sessions.Handle, minecraft.Position, minecraft.Position) bool) MoveCheck {
            const Adapter = struct {
                fn call(raw: *anyopaque, handle: sessions.Handle, from: minecraft.Position, to: minecraft.Position) bool {
                    return allows(@ptrCast(@alignCast(raw)), handle, from, to);
                }
            };
            return .{ .context = context, .allows = Adapter.call };
        }
    };

    /// Startup only.
    pub fn checkMoves(self: *Players, check: MoveCheck) !void {
        if (self.move_check != null) return error.DuplicateMoveCheck;
        self.move_check = check;
    }

    /// Startup only: the handler hears each accepted move after the record took it, with where
    /// the player stood before.
    pub fn observeMovement(self: *Players, comptime Context: type, context: *Context, comptime handler: fn (*Context, sessions.Handle, minecraft.Movement, Before) anyerror!void) !void {
        if (self.movement_observer_count == movement_observers_max) return error.MovementObserverCapacity;
        const Adapter = struct {
            const vtable: MovementObserver.VTable = .{ .call = @This().invoke };
            fn invoke(raw: *anyopaque, handle: sessions.Handle, movement: minecraft.Movement, before: Before) anyerror!void {
                try handler(@ptrCast(@alignCast(raw)), handle, movement, before);
            }
        };
        self.movement_observers[self.movement_observer_count] = .{ .context = context, .vtable = &Adapter.vtable };
        self.movement_observer_count += 1;
    }

    fn movedFrom(self: *Players, handle: sessions.Handle, movement: minecraft.Movement, before: Before) !void {
        for (self.movement_observers[0..self.movement_observer_count]) |observer| try observer.vtable.call(observer.context, handle, movement, before);
    }

    /// The gate opens after destination terrain is queued on the ordered connection.
    pub fn gateTeleports(self: *Players, gate: TeleportGate) void {
        std.debug.assert(self.teleport_gate == null);
        self.teleport_gate = gate;
    }

    /// Who opens vehicles' inventories: one owner.
    pub fn openVehicleInventories(self: *Players, opener: VehicleInventory) void {
        std.debug.assert(self.vehicle_inventory == null);
        self.vehicle_inventory = opener;
    }

    pub fn observeDig(self: *Players, context: anytype, comptime handler: anytype) !void {
        if (self.dig_count == self.dig_handlers.len) return error.DigObserverCapacity;
        const Adapter = struct {
            const vtable: DigHandler.VTable = .{ .call = @This().invoke };
            fn invoke(raw: *anyopaque, handle: sessions.Handle, dig: minecraft.Dig, temporary: std.mem.Allocator) anyerror!void {
                const typed: @TypeOf(context) = @ptrCast(@alignCast(raw));
                comptime if (@typeInfo(@TypeOf(handler)).@"fn".param_types.len != 3 and @typeInfo(@TypeOf(handler)).@"fn".param_types.len != 4)
                    @compileError("dig observer takes context, handle, Dig, and optionally temporary allocator");
                if (comptime @typeInfo(@TypeOf(handler)).@"fn".param_types.len == 3)
                    try @call(.auto, handler, .{ typed, handle, dig })
                else
                    try @call(.auto, handler, .{ typed, handle, dig, temporary });
            }
        };
        self.dig_handlers[self.dig_count] = .{
            .context = context,
            .vtable = &Adapter.vtable,
        };
        self.dig_count += 1;
    }

    fn onDig(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_player_action.Reader, temporary: std.mem.Allocator) !void {
        const action_id, const a = body.action() catch return error.InvalidPacket;
        const position, const b = a.pos() catch return error.InvalidPacket;
        const face, const c = b.data3d() catch return error.InvalidPacket;
        const sequence, const done = c.sequence() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        return self.handleDig(handle, action_id, .{ .x = position.x, .y = position.y, .z = position.z }, face, sequence, temporary);
    }

    /// From 26.3 the client may change the face it breaks, status 1, which moves those after it one
    /// on. Mining here keeps no face.
    fn onDigRenumbered(self: *Players, handle: sessions.Handle, body: wire_26_3.play.toServer.packet_player_action.Reader, temporary: std.mem.Allocator) !void {
        const action_id, const a = body.action() catch return error.InvalidPacket;
        const position, const b = a.pos() catch return error.InvalidPacket;
        const face, const c = b.data3d() catch return error.InvalidPacket;
        const sequence, const done = c.sequence() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        if (action_id == 1) return;
        return self.handleDig(handle, if (action_id == 0) 0 else action_id - 1, .{ .x = position.x, .y = position.y, .z = position.z }, face, sequence, temporary);
    }

    fn handleDig(self: *Players, handle: sessions.Handle, action_id: i32, position: minecraft.BlockPosition, face: i8, sequence: i32, temporary: std.mem.Allocator) !void {
        const request: minecraft.Dig = .{
            .action = std.enums.fromInt(minecraft.DigAction, action_id) orelse return error.InvalidPacket,
            .position = position,
            .face = face,
            .sequence = sequence,
        };
        for (self.dig_handlers[0..self.dig_count]) |listener| try listener.vtable.call(listener.context, handle, request, temporary);
    }

    fn onTeleportConfirm(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_accept_teleportation.Reader) !void {
        const teleport_id, const done = body.id() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        _ = self.acceptTeleport(handle, teleport_id);
    }

    /// From 26.3 the client says where it ended up. handleAcceptTeleportPacket refuses values that
    /// are not finite, then takes it as a move there, off the ground.
    fn onTeleportConfirmAt(self: *Players, handle: sessions.Handle, body: wire_26_3.play.toServer.packet_accept_teleportation.Reader) !void {
        const teleport_id, const a = body.id() catch return error.InvalidPacket;
        const x, const b = a.x() catch return error.InvalidPacket;
        const y, const c = b.y() catch return error.InvalidPacket;
        const z, const d = c.z() catch return error.InvalidPacket;
        const yaw, const e = d.yRot() catch return error.InvalidPacket;
        const pitch, const done = e.xRot() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        for ([_]f64{ x, y, z, yaw, pitch }) |value| if (!std.math.isFinite(value)) return error.InvalidPacket;
        if (!self.acceptTeleport(handle, teleport_id)) return;
        try self.applyMovement(handle, .{ .position = .{ .x = x, .y = y, .z = z }, .rotation = .{ .yaw = yaw, .pitch = pitch }, .on_ground = false, .horizontal_collision = false });
    }

    /// Whether this confirms the teleport the player waits on.
    fn acceptTeleport(self: *Players, handle: sessions.Handle, teleport_id: i32) bool {
        const player = &self.records[handle.index];
        if (player.stage != .awaiting_teleport or teleport_id != player.teleport_id) return false;
        player.stage = .ready;
        // handleAcceptTeleport: moves are measured from where it was sent.
        player.first_good = player.position;
        player.settled_life = player.life;
        player.arrivals +%= 1;
        return true;
    }

    /// The world players with nothing saved appear in. The configured world comes first,
    /// then the one game rules choose.
    pub fn spawnWorld(self: *const Players) !u32 {
        if (self.spawn_world) |world| return world;
        const rules = self.rules orelse return error.NoSpawnWorld;
        return rules.vtable.spawn_world(rules.context);
    }

    /// Chooses the world, position and rotation of a player with nothing saved, or one
    /// that respawns. The configured spawn comes first, then what game rules choose.
    pub fn place(self: *Players, player: *Player) !void {
        const rules = self.rules;
        player.world = try self.spawnWorld();
        if (self.deps.worlds.get(player.world) == null) return error.UnknownWorld;
        player.rotation = .{ .yaw = 0, .pitch = 0 };
        if (self.config.spawn_for_player) |select| {
            player.position = select(player);
        } else if (self.config.spawn) |position| {
            player.position = position;
        } else if (rules) |value| {
            const chosen = try value.vtable.spawn_point(value.context, player);
            player.position = if (chosen) |spawn| spawn.position else default_spawn;
            if (chosen) |spawn| player.rotation = spawn.rotation;
        } else player.position = default_spawn;
        inline for (.{ player.position.x, player.position.y, player.position.z }) |coordinate| {
            if (!std.math.isFinite(coordinate) or @abs(coordinate) > 30_000_000) return error.InvalidSpawnPosition;
        }
    }

    /// Brings a player back as a new life, at the spawn, with nothing of its last life
    /// kept. Game rules decide when a player may respawn.
    pub fn respawn(self: *Players, player: *Player) !void {
        std.debug.assert(player.inWorld() and player == &self.records[player.handle.?.index]);
        std.debug.assert(player.stage == .ready);
        player.life += 1;
        player.keep_respawn_data = false;
        player.teleport_id = if (player.teleport_id == std.math.maxInt(i32)) 1 else player.teleport_id + 1;
        try self.place(player);
        player.flags = .{};
        player.known_movement = @splat(0);
        player.on_ground = false;
        player.loaded = false;
        player.stage = .respawn;
        player.revision += 1;
        try self.updateIndexes(player.handle.?.index);
    }

    /// ServerGamePacketListenerImpl.handleClientTickEnd: a client tick without a move packet
    /// moved nothing.
    fn onTickEnd(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_client_tick_end.Reader) !void {
        body.finish() catch return error.InvalidPacket;
        const player = &self.records[handle.index];
        if (!player.moved) player.known_movement = @splat(0);
        player.moved = false;
        player.client_ticks += 1;
    }

    fn onChunkBatchReceived(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_chunk_batch_received.Reader) !void {
        const rate, const done = body.desiredChunksPerTick() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        const player = &self.records[handle.index];
        player.batches_received +%= 1;
        player.chunks_per_tick = if (std.math.isNan(rate)) 0.01 else std.math.clamp(rate, 0.01, 64);
    }

    fn onPlayerLoaded(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_player_loaded.Reader) !void {
        body.finish() catch return error.InvalidPacket;
        const player = &self.records[handle.index];
        if (!player.loaded) std.log.info("event=player_render_ready player={d}", .{handle.index});
        player.loaded = true;
    }

    fn onPosition(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_move_player_pos.Reader) !void {
        const x, const a = body.x() catch return error.InvalidPacket;
        const y, const b = a.y() catch return error.InvalidPacket;
        const z, const c = b.z() catch return error.InvalidPacket;
        const flags, const done = c.value() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        try self.applyMovement(handle, .{ .position = .{ .x = x, .y = y, .z = z }, .on_ground = flags.onGround, .horizontal_collision = flags.horizontalCollision });
    }

    fn onPositionLook(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_move_player_pos_rot.Reader) !void {
        const x, const a = body.x() catch return error.InvalidPacket;
        const y, const b = a.y() catch return error.InvalidPacket;
        const z, const c = b.z() catch return error.InvalidPacket;
        const yaw, const d = c.yRot() catch return error.InvalidPacket;
        const pitch, const e = d.xRot() catch return error.InvalidPacket;
        const flags, const done = e.value() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        try self.applyMovement(handle, .{ .position = .{ .x = x, .y = y, .z = z }, .rotation = .{ .yaw = yaw, .pitch = pitch }, .on_ground = flags.onGround, .horizontal_collision = flags.horizontalCollision });
    }

    fn onLook(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_move_player_rot.Reader) !void {
        const yaw, const a = body.yRot() catch return error.InvalidPacket;
        const pitch, const b = a.xRot() catch return error.InvalidPacket;
        const flags, const done = b.value() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        try self.applyMovement(handle, .{ .rotation = .{ .yaw = yaw, .pitch = pitch }, .on_ground = flags.onGround, .horizontal_collision = flags.horizontalCollision });
    }

    fn onGround(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_move_player_status_only.Reader) !void {
        const flags, const done = body.value() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        try self.applyMovement(handle, .{ .on_ground = flags.onGround, .horizontal_collision = flags.horizontalCollision });
    }

    fn applyMovement(self: *Players, handle: sessions.Handle, movement: minecraft.Movement) !void {
        const player = &self.records[handle.index];
        if (player.stage != .ready) return;
        var accepted = movement;
        if (movement.position) |position| {
            if (!std.math.isFinite(position.x) or !std.math.isFinite(position.y) or !std.math.isFinite(position.z) or @abs(position.x) > 30_000_000 or @abs(position.y) > 30_000_000 or @abs(position.z) > 30_000_000) return;
        }
        if (movement.rotation) |rotation| accepted.rotation = normalizeRotation(rotation) catch return;
        if (self.vehicleOf(handle.index) != null) {
            // ServerGamePacketListenerImpl.handleMovePlayer for a passenger: it turns, and its
            // vehicle places it. What it moved is what its vehicle moved.
            accepted.position = null;
            if (accepted.rotation) |rotation| player.rotation = rotation;
            player.revision += 1;
            try self.movedFrom(handle, accepted, .{ .position = player.position, .on_ground = player.on_ground });
            return;
        }
        if (accepted.position != null and player.first_good != null and self.config.quick_moves_put_back and player.movement_checks) {
            const position = accepted.position.?;
            const first_good = player.first_good.?;
            // handleMovePlayer: a move longer than ten blocks a move packet this tick, from where
            // the tick began, is put back where the player was. More than five packets a tick
            // count as one.
            player.move_packets += 1;
            const packets: f64 = if (player.move_packets > 5) 1 else @floatFromInt(player.move_packets);
            const dx = position.x - first_good.x;
            const dy = position.y - first_good.y;
            const dz = position.z - first_good.z;
            if (dx * dx + dy * dy + dz * dz > 100 * packets) {
                std.log.warn("event=player_moved_too_quickly player={d} x={d:.2} y={d:.2} z={d:.2}", .{ handle.index, dx, dy, dz });
                try self.teleport(player, player.world, player.position, player.rotation);
                return;
            }
            if (self.move_check) |check| if (!check.allows(check.context, handle, player.position, position)) {
                try self.teleport(player, player.world, player.position, player.rotation);
                return;
            };
        }
        const before: Before = .{ .position = player.position, .on_ground = player.on_ground };
        // ServerPlayer.lastKnownClientMovement: what this packet moved, nothing for one that
        // only turns.
        player.known_movement = if (accepted.position) |position| .{ position.x - player.position.x, position.y - player.position.y, position.z - player.position.z } else @splat(0);
        player.moved = true;
        if (accepted.position) |position| {
            player.position = position;
            try self.updateIndexes(handle.index);
        }
        if (accepted.rotation) |rotation| player.rotation = rotation;
        player.on_ground = movement.on_ground;
        player.revision += 1;
        try self.movedFrom(handle, accepted, before);
    }

    /// The client changed its settings in play. Only the skin layers it shows matter to others.
    fn onSettings(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_client_information.Reader) !void {
        _, const a = body.language() catch return error.InvalidPacket;
        const requested, const b = a.viewDistance() catch return error.InvalidPacket;
        const chat_mode, const c = b.chatVisibility() catch return error.InvalidPacket;
        _, const d = c.chatColors() catch return error.InvalidPacket;
        const skin_parts, _ = d.modelCustomisation() catch return error.InvalidPacket;
        const player = &self.records[handle.index];
        player.chat_mode = if (chat_mode >= 0 and chat_mode <= 2) @intCast(chat_mode) else 0;
        // Streaming and visibility read the distance from the record each tick.
        player.view_distance = self.viewDistance(std.math.cast(u8, requested) orelse 0);
        if (player.skin_parts == @as(u8, @bitCast(skin_parts))) return;
        player.skin_parts = @bitCast(skin_parts);
        player.revision += 1;
    }

    fn takeSettings(self: *const Players, player: *Player, profile: *const sessions.PlayerProfile) void {
        player.skin_parts = profile.skin_parts;
        player.view_distance = self.viewDistance(profile.view_distance);
        player.chat_mode = profile.chat_mode;
    }

    /// The chat key of the player in a slot, if its client sent one.
    pub fn chatSession(self: *const Players, slot: usize) ?*const ChatSession {
        if (slot >= self.chat_sessions.len) return null;
        if (self.chat_sessions[slot]) |*session| return session;
        return null;
    }

    /// Whether the player in a slot is told the server takes signed chat: whoever Mojang vouched
    /// for, as vanilla's enforce-secure-profile asks of online mode.
    pub fn securesChat(self: *const Players, handle: sessions.Handle) bool {
        return self.deps.sessions.profile(handle).authenticated;
    }

    /// The client's chat key, as vanilla's handleChatSessionUpdate takes it.
    fn onChatSession(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_chat_session_update.Reader) !void {
        const session_id, const a = body.sessionId() catch return error.InvalidPacket;
        const expires_at, const b = a.expiresAt() catch return error.InvalidPacket;
        const key, const c = b.key() catch return error.InvalidPacket;
        const key_signature, _ = c.keySignature() catch return error.InvalidPacket;
        // Vanilla's limits on the two fields.
        if (key.len > 512 or key_signature.len > 4096) return error.InvalidPacket;
        const player = &self.records[handle.index];
        // The client sends its key once it has the login packet, which the rest of joining follows.
        if (player.handle == null or player.configuring or player.stage == .login or handle.index >= self.chat_sessions.len) return;
        // Offline, no client has a key from Mojang to send, and none is taken.
        if (!self.securesChat(handle)) return;
        const current = &self.chat_sessions[handle.index];
        if (current.*) |*session| {
            if (session.sameKey(expires_at, key, key_signature)) return;
            if (expires_at < session.expires_at) return self.refuse(player, "multiplayer.disconnect.expired_public_key");
        }
        current.* = ChatSession.init(@bitCast(session_id), expires_at, key, key_signature) catch
            return self.refuse(player, "multiplayer.disconnect.invalid_public_key_signature");
        player.chat_revision +%= 1;
    }

    fn forgetChat(self: *Players, slot: usize) void {
        if (slot < self.chat_sessions.len) self.chat_sessions[slot] = null;
    }

    /// Disconnects a player with vanilla's reason, named by its translation key, and refuses
    /// the rest of its input.
    pub fn refuse(self: *Players, player: *const Player, reason: []const u8) error{Refused} {
        const handle = player.handle.?;
        std.log.warn("event=player_refused connection={d}:{d} reason={s}", .{ handle.index, handle.generation, reason });
        // The disconnect follows whatever is queued, so the client reads the reason first.
        _ = self.sendPacket(writeRefusal, player.protocol, handle, .{reason});
        self.deps.sessions.disconnect(handle);
        return error.Refused;
    }

    fn writeRefusal(packet: wire_1_21_5.play.toClient.packet_disconnect.Writer, key: []const u8) ![]u8 {
        var component: [256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&component);
        try writer.writeByte(10);
        try writer.writeByte(8);
        try writer.writeInt(u16, "translate".len, .big);
        try writer.writeAll("translate");
        try writer.writeInt(u16, @intCast(key.len), .big);
        try writer.writeAll(key);
        try writer.writeByte(0);
        return (try packet.reason(writer.buffered())).finish();
    }

    /// The distance a player is sent for what its client asked, zero meaning it has not said.
    pub fn viewDistance(self: *const Players, requested: u8) i32 {
        const asked: i32 = if (requested == 0) 2 else requested;
        return std.math.clamp(asked, 2, self.config.render_distance);
    }

    fn onEntityAction(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_player_command.Reader) !void {
        const entity_id, const a = body.id() catch return error.InvalidPacket;
        const action_id, const b = a.action() catch return error.InvalidPacket;
        _, const done = b.data() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        if (entity_id != handle.index + 1) return;
        const player = &self.records[handle.index];
        switch (std.enums.fromInt(minecraft.Action, action_id) orelse return error.InvalidPacket) {
            .start_sprinting => player.flags.sprinting = true,
            .stop_sprinting => player.flags.sprinting = false,
            // ServerGamePacketListenerImpl.handlePlayerCommand: the vehicle ridden opens its own.
            .open_vehicle_inventory => if (self.vehicleOf(handle.index) != null) if (self.vehicle_inventory) |opener| try opener.open(opener.context, handle.index),
            else => {},
        }
        player.revision += 1;
    }

    fn onControls(self: *Players, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_player_input.Reader) !void {
        const controls, const done = body.input() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        const player = &self.records[handle.index];
        player.flags.sneaking = controls.shift;
        player.revision += 1;
    }

    fn track(self: *Players, index: usize) void {
        std.debug.assert(self.connected.positions.len == self.records.len);
        if (self.records[index].inWorld()) {
            self.connected.insert(index);
        } else self.connected.remove(index);
    }

    pub fn activeSlots(self: *const Players) []const usize {
        return self.connected.values();
    }

    pub fn tick(self: *Players) !void {
        self.ticks += 1;
        for (self.activeSlots()) |index| {
            const player = &self.records[index];
            const handle = player.handle orelse continue;
            if (player.configuring) continue;
            // resetPosition: the next tick's moves are measured from here.
            player.first_good = player.position;
            player.move_packets = 0;
            // A teleport unconfirmed 20 ticks on is sent again, as a new one.
            if (player.stage == .awaiting_teleport and self.ticks - player.teleport_tick > 20) {
                player.teleport_id = if (player.teleport_id == std.math.maxInt(i32)) 1 else player.teleport_id + 1;
                player.stage = .teleport;
            }

            while (player.stage != .ready) {
                if (player.stage == .awaiting_teleport) break;

                if (player.stage == .brand) {
                    if (!self.sendPacket(writeBrand, player.protocol, handle, .{self.config.brand})) break;
                    player.stage = .tab;
                    continue;
                }

                if (player.stage == .tab) {
                    if (!self.sendPlayerAdd(player.protocol, handle, player.uuid, player.name[0..player.name_len], self.deps.sessions.profile(handle).textures(), self.chatSession(index), self.gameMode(index))) break;
                    player.stage = .teleport;
                    continue;
                }

                if (player.stage == .teleport) {
                    if (self.teleport_gate) |gate| if (!gate.vtable.ready(gate.context, player)) break;
                    if (!self.sendPacket(writeTeleport, player.protocol, handle, .{ player.teleport_id, player.position, player.rotation })) break;
                    player.stage = .awaiting_teleport;
                    player.teleport_tick = self.ticks;
                    continue;
                }

                const world = self.deps.worlds.get(player.world).?;
                const selected = self.deps.packets.definition(player.protocol) catch unreachable;

                if (player.stage == .respawn) {
                    const respawn_packet = .{ selected, world.dimension.name, world.name, @as(i8, @backingInt(self.gameMode(index))), @as(u8, if (player.keep_respawn_data) 3 else 0), self.deathPlace(player) };
                    if (!self.sendPacket(writeRespawn, player.protocol, handle, respawn_packet)) break;
                    player.stage = .teleport;
                    continue;
                }

                std.debug.assert(player.stage == .login);
                if (!self.sendPacket(writeLogin, player.protocol, handle, .{ selected, minecraft.Login{
                    .entity_id = @intCast(index + 1),
                    .world_names = self.deps.worlds.names,
                    .dimension_type = world.dimension.name,
                    .world_name = world.name,
                    .max_players = @intCast(self.config.maximum),
                    .view_distance = self.config.render_distance,
                    .simulation_distance = self.config.simulation_distance,
                    .hashed_seed = hashed_seed,
                    .gamemode = @backingInt(self.gameMode(index)),
                    .sea_level = 63,
                    .respawn_screen = !self.config.immediate_respawn,
                    .death = self.deathPlace(player),
                }, self.securesChat(handle) })) break;
                player.stage = .brand;
            }
        }
    }

    pub fn checkpoint(self: *Players, space: lightning_rod.storage.Space) !void {
        const table = persistent_records.Table.init(space, self.deps.record_workspaces.resources);
        var keys: [256][16]u8 = undefined;
        var writes: [256]persistent_records.Write = undefined;
        var count: usize = 0;
        errdefer space.fail();
        for (self.activeSlots()) |index| {
            const player = &self.records[index];
            if (count == writes.len) {
                try table.putBatch(writes[0..count]);
                count = 0;
            }
            const bytes = player.encode();
            if (std.mem.eql(u8, &bytes, &player.saved)) continue;
            player.saved = bytes;
            std.mem.writeInt(u128, &keys[count], player.uuid, .little);
            writes[count] = .{ .key = &keys[count], .value = &player.saved };
            count += 1;
        }
        if (count != 0) try table.putBatch(writes[0..count]);
    }

    pub fn sendPacket(self: *Players, comptime encode_packet: anytype, protocol: i32, recipient: sessions.Handle, arguments: anytype) bool {
        self.deps.packets.sendPacket(encode_packet, protocol, recipient, arguments, 2048) catch |err| switch (err) {
            error.Closed => return false,
            else => std.debug.panic("invalid server packet: {s}", .{@errorName(err)}),
        };
        return true;
    }

    /// Room for a player info packet adding one player: the textures value and signature with their
    /// length prefixes, the chat key, and under 128 bytes of id, actions, UUID, name and the rest.
    pub fn profilePacketBytes(textures: ?sessions.Textures, chat: ?*const ChatSession) usize {
        var total: usize = 128;
        if (textures) |value| total += 2 + value.value.len + 1 + 2 + value.signature.len;
        if (chat != null) total += 1 + ChatSession.encoded_max;
        return total;
    }

    pub fn sendPlayerAdd(self: *Players, protocol: i32, recipient: sessions.Handle, uuid: u128, name: []const u8, textures: ?sessions.Textures, chat: ?*const ChatSession, mode: minecraft.GameMode) bool {
        self.deps.packets.sendPacket(writePlayerAdd, protocol, recipient, .{ uuid, name, textures, chat, @as(i32, @backingInt(mode)) }, profilePacketBytes(textures, chat)) catch |err| switch (err) {
            error.Closed => return false,
            else => std.debug.panic("invalid server packet: {s}", .{@errorName(err)}),
        };
        return true;
    }

    fn writeBrand(packet: wire_1_21_5.play.toClient.packet_custom_payload.Writer, brand: []const u8) ![]u8 {
        if (brand.len > std.math.maxInt(i32)) return error.InvalidBrand;
        var length = brand.len;
        var prefix_bytes: usize = 1;
        while (length >= 128) : (length >>= 7) prefix_bytes += 1;

        const channel = try packet.channel("minecraft:brand");
        const payload, const done = try channel.dataUninitialized(prefix_bytes + brand.len);
        var writer = std.Io.Writer.fixed(payload);
        try writer.writeUleb128(@as(u32, @intCast(brand.len)));
        try writer.writeAll(brand);
        std.debug.assert(writer.buffered().len == payload.len);
        return done.finish();
    }

    pub fn writePlayerAdd(packet: wire_1_21_5.play.toClient.packet_player_info_update.Writer, uuid: u128, name: []const u8, textures: ?sessions.Textures, chat: ?*const ChatSession, mode: i32) ![]u8 {
        return writePlayerProfile(packet, uuid, name, textures, chat, mode, true);
    }

    pub fn writePlayerProfile(packet: wire_1_21_5.play.toClient.packet_player_info_update.Writer, uuid: u128, name: []const u8, textures: ?sessions.Textures, chat: ?*const ChatSession, mode: i32, is_listed: bool) ![]u8 {
        const action = try packet.actions(.{
            .add_player = true,
            .initialize_chat = true,
            .update_game_mode = true,
            .update_listed = true,
            .update_latency = true,
            .update_display_name = true,
            .update_hat = true,
            .update_list_order = true,
        });
        var entries = try action.entries(1);
        const entry = (try entries.next()).?;
        var player = try (try entry.profileId(uuid)).addPlayer();
        var present = try (try player.begin()).case_true();
        var properties = try (try (try present.begin()).name(name)).properties();
        const profile = try properties.advance(try minecraft_packets.nested(.{writeProperties}).write(try properties.begin(), textures));
        const named = try player.advance(try present.advance(profile));
        var chat_session = try named.initializeChat();
        var chat_present = try (try chat_session.begin()).case_true();
        const chat_data = try writeChatSession(try chat_present.begin(), chat);
        const chatted = try chat_session.advance(try chat_present.advance(chat_data));
        var gamemode = try chatted.updateGameMode();
        const game = try gamemode.advance(try (try gamemode.begin()).case_true(mode));
        var listed = try game.updateListed();
        const listing = try listed.advance(try (try listed.begin()).case_true(is_listed));
        var latency = try listing.updateLatency();
        const latency_value = try latency.advance(try (try latency.begin()).case_true(0));
        var display = try latency_value.updateDisplayName();
        var display_present = try (try display.begin()).case_true();
        const display_value = try display.advance(try display_present.advance(try (try display_present.begin()).none()));
        var priority = try display_value.updateListOrder();
        const priority_value = try priority.advance(try (try priority.begin()).case_true(0));
        var hat = try priority_value.updateHat();
        try entries.advance(try hat.advance(try (try hat.begin()).case_true(true)));
        return (try entries.finish()).finish();
    }

    fn writeTeleport(packet: wire_1_21_5.play.toClient.packet_player_position.Writer, teleport_id: i32, position: minecraft.Position, rotation: minecraft.Rotation) ![]u8 {
        var at = try (try packet.id(teleport_id)).position();
        const placed = try at.advance(try minecraft_packets.nested(.{writeVec3}).write(try at.begin(), .{ position.x, position.y, position.z }));
        var delta = try placed.deltaMovement();
        const moved = try delta.advance(try minecraft_packets.nested(.{writeVec3}).write(try delta.begin(), .{ 0, 0, 0 }));
        return (try (try (try moved.yRot(rotation.yaw)).xRot(rotation.pitch)).relatives(0)).finish();
    }

    /// A Vec3 as Vec3.STREAM_CODEC writes it, for the packets that carry positions and movements.
    pub fn writeVec3(packet: wire_1_21_5.Vec3.Writer, at: [3]f64) !wire_1_21_5.Vec3.Writer.Done {
        return (try (try packet.x(at[0])).y(at[1])).z(at[2]);
    }

    /// ClientboundAnimatePacket's actions as numbered until 26.3. From 26.3 it keeps only wake
    /// up and the two critical hits, renumbered, and a swing is ClientboundSwingAnimationPacket.
    pub const Animation = struct {
        pub const swing_main_hand: u8 = 0;
        pub const wake_up: u8 = 2;
        pub const swing_off_hand: u8 = 3;
        pub const critical_hit: u8 = 4;
        pub const magic_critical_hit: u8 = 5;

        pub fn isSwing(animation: u8) bool {
            return animation == swing_main_hand or animation == swing_off_hand;
        }
    };

    /// Any animation but a swing.
    pub const write_animation = .{ writeAnimate, writeAnimateRenumbered };
    pub const write_swing = .{ writeAnimate, writeSwing };

    fn writeAnimate(packet: wire_1_21_5.play.toClient.packet_animate.Writer, entity: i32, animation: u8) ![]u8 {
        return (try (try packet.id(entity)).action(@bitCast(animation))).finish();
    }

    fn writeAnimateRenumbered(packet: wire_26_3.play.toClient.packet_animate.Writer, entity: i32, animation: u8) ![]u8 {
        const action: u8 = switch (animation) {
            Animation.wake_up => 0,
            Animation.critical_hit => 1,
            Animation.magic_critical_hit => 2,
            else => unreachable,
        };
        return (try (try packet.id(entity)).action(@bitCast(action))).finish();
    }

    /// LivingEntity.swing from 26.3: the hand and how the held item swings. Every swing here is
    /// SwingAnimation.DEFAULT, a whack of six ticks.
    fn writeSwing(packet: wire_26_3.play.toClient.packet_swing_animation.Writer, entity: i32, animation: u8) ![]u8 {
        assert(Animation.isSwing(animation));
        const hand: i32 = if (animation == Animation.swing_off_hand) 1 else 0;
        return (try (try (try (try packet.entityId(entity)).hand(hand)).type(1)).duration(6)).finish();
    }

    const writeLogin = .{ writeLogin_1_21_5, writeLogin_26_2, writeLogin_26_3 };

    fn writeLogin_1_21_5(packet: wire_1_21_5.play.toClient.packet_login.Writer, selected: *const sessions.Protocol, login: minecraft.Login, secure: bool) ![]u8 {
        return writeLoginBody(packet, selected, login, secure, false, false);
    }

    fn writeLogin_26_2(packet: wire_26_2.play.toClient.packet_login.Writer, selected: *const sessions.Protocol, login: minecraft.Login, secure: bool) ![]u8 {
        return writeLoginBody(packet, selected, login, secure, true, false);
    }

    /// From 26.3 the game modes are varints and where the player died is a GlobalPos.
    fn writeLogin_26_3(packet: wire_26_3.play.toClient.packet_login.Writer, selected: *const sessions.Protocol, login: minecraft.Login, secure: bool) ![]u8 {
        return writeLoginBody(packet, selected, login, secure, true, true);
    }

    /// A player Mojang vouched for is told the server is in online mode, which 26.2 clients wait for
    /// before they make a chat key, and that it takes only signed chat.
    fn writeLoginBody(packet: anytype, selected: *const sessions.Protocol, login: minecraft.Login, secure: bool, comptime online_mode: bool, comptime global_pos: bool) ![]u8 {
        const dimension = try selected.registryId("minecraft:dimension_type", login.dimension_type);
        const entity = try packet.playerId(login.entity_id);
        const hardcore = try entity.hardcore(false);
        var world_names = try hardcore.levels(login.world_names.len);

        for (login.world_names) |name| world_names = try world_names.element(name);
        const names = try world_names.finish();
        const maximum = try names.maxPlayers(login.max_players);
        const view = try maximum.chunkRadius(login.view_distance);
        const simulation = try view.simulationDistance(login.simulation_distance);
        const debug = try simulation.reducedDebugInfo(false);
        const respawn_screen = try debug.showDeathScreen(login.respawn_screen);
        const crafting = try respawn_screen.doLimitedCrafting(false);
        // CommonPlayerSpawnInfo, as respawns carry it too.
        const named = try (try (try crafting.dimensionType(dimension)).dimension(login.world_name)).seed(login.hashed_seed);
        var death = try (try (try (try (try named.gameType(login.gamemode)).previousGameType(-1)).isDebug(false)).isFlat(false)).lastDeathLocation();
        const world_done = try (try (try death.advance(try writeDeath(try death.begin(), login.death, global_pos))).portalCooldown(0)).seaLevel(login.sea_level);
        const chat_policy = if (comptime online_mode) try world_done.onlineMode(secure) else world_done;
        return (try chat_policy.enforcesSecureChat(secure)).finish();
    }

    const writeRespawn = .{ Respawn(wire_1_21_5, false).write, Respawn(wire_26_3, true).write };

    /// From 26.3 the game modes are varints and where the player died is a GlobalPos.
    fn Respawn(comptime layout: type, comptime global_pos: bool) type {
        return struct {
            fn write(packet: layout.play.toClient.packet_respawn.Writer, selected: *const sessions.Protocol, dimension_name: []const u8, world_name: []const u8, mode: i8, keep_data: u8, death: ?minecraft.GlobalPosition) ![]u8 {
                const dimension = try selected.registryId("minecraft:dimension_type", dimension_name);
                const named = try (try (try packet.dimensionType(dimension)).dimension(world_name)).seed(0);
                var last_death = try (try (try (try (try named.gameType(mode)).previousGameType(-1)).isDebug(false)).isFlat(false)).lastDeathLocation();
                const placed = try (try (try last_death.advance(try writeDeath(try last_death.begin(), death, global_pos))).portalCooldown(0)).seaLevel(63);
                return (try placed.dataToKeep(@bitCast(keep_data))).finish();
            }
        };
    }

    /// A profile's properties: its textures, when it has them, as login success and player info
    /// both carry them.
    pub fn writeProperties(packet: wire_1_21_5.GameProfileProperties.Writer, textures: ?sessions.Textures) !wire_1_21_5.GameProfileProperties.Writer.Done {
        var properties = try packet.value(@intFromBool(textures != null));
        if (textures) |value| try properties.advance(try writeTexturesProperty((try properties.next()).?, value));
        return properties.finish();
    }

    /// A profile's textures property, naming its skin and cape, with Mojang's signature when
    /// there is one, as login success and player info both carry it.
    pub fn writeTexturesProperty(entry: anytype, textures: sessions.Textures) !@TypeOf(entry).Done {
        const valued = try (try entry.name("textures")).value(textures.value);
        var signature = try valued.signature();
        const present = try signature.begin();
        return signature.advance(if (textures.signature.len == 0) try present.none() else try present.some(textures.signature));
    }

    /// A player's chat key in a player info entry, or none, which clears what the client had.
    pub fn writeChatSession(choice: anytype, chat: ?*const ChatSession) !@TypeOf(choice).Done {
        const session = chat orelse return choice.none();
        var present = try choice.some();
        const keyed = try (try (try (try present.begin()).sessionId(session.id)).expiresAt(session.expires_at)).key(&session.key);
        return present.advance(try keyed.keySignature(session.keySignature()));
    }

    /// Where the player last died, as CommonPlayerSpawnInfo.lastDeathLocation tells its client.
    fn deathPlace(self: *const Players, player: *const Player) ?minecraft.GlobalPosition {
        const death = player.last_death orelse return null;
        const world = self.deps.worlds.get(death.world) orelse return null;
        return .{ .world = world.name, .at = death.position };
    }

    /// CommonPlayerSpawnInfo.lastDeathLocation: the world and block, or nothing.
    fn writeDeath(choice: anytype, death: ?minecraft.GlobalPosition, comptime global_pos: bool) !@TypeOf(choice).Done {
        const where = death orelse return choice.none();
        var present = try choice.some();
        if (comptime global_pos) return present.advance(try minecraft_packets.nested(.{writeGlobalPos}).write(try present.begin(), where));
        const named = try (try present.begin()).dimension(where.world);
        return present.advance(try named.pos(.{ .x = where.at[0], .y = @intCast(where.at[1]), .z = where.at[2] }));
    }

    /// GlobalPos: the world and the block, written in place before 26.3.
    fn writeGlobalPos(packet: wire_1_21_5.GlobalPos.Writer, where: minecraft.GlobalPosition) !wire_1_21_5.GlobalPos.Writer.Done {
        return (try packet.dimension(where.world)).pos(.{ .x = where.at[0], .y = @intCast(where.at[1]), .z = where.at[2] });
    }

    pub fn find(self: *Players, uuid: u128) ?*Player {
        for (self.records) |*player| if (player.inWorld() and player.uuid == uuid) return player;
        return null;
    }

    /// The slot of what a player rides, as the entities keep it: its client steers it, its kind
    /// places the player on it, and the player's own moves then turn it alone.
    pub fn vehicleOf(self: *const Players, index: usize) ?u32 {
        const slot = self.entitySlot(index) orelse return null;
        return self.entities.?.vehicleOf(slot);
    }

    /// The player's slot among the entities, while it is in its world.
    pub fn entitySlot(self: *const Players, index: usize) ?u32 {
        // Players made without the entities, in tests, are in none.
        if (self.entity_slots.len == 0) return null;
        const slot = self.entity_slots[index];
        return if (slot == entities.directory.none) null else slot;
    }

    /// A rider as its vehicle places it, Entity.positionRider: where it is, what it moved, and its
    /// place among entities, all following the vehicle.
    pub fn placeRider(self: *Players, slot: usize, position: minecraft.Position) !void {
        const player = &self.records[slot];
        assert(self.vehicleOf(slot) != null and player.inWorld());
        if (std.meta.eql(player.position, position)) return;
        player.position = position;
        try self.updateIndexes(slot);
        player.revision += 1;
    }

    pub fn teleport(self: *Players, player: *Player, world: u32, position: minecraft.Position, rotation: minecraft.Rotation) !void {
        if (!player.inWorld()) return error.PlayerNotReady;
        if (player.handle.?.index >= self.records.len or player != &self.records[player.handle.?.index]) return error.WrongSimulation;
        if (self.deps.worlds.get(world) == null) return error.UnknownWorld;

        inline for (.{ position.x, position.y, position.z }) |value|
            if (!std.math.isFinite(value) or @abs(value) > 30_000_000) return error.InvalidPosition;
        const normalized = normalizeRotation(rotation) catch return error.InvalidPosition;
        player.stage = if (player.stage == .respawn or player.world != world) .respawn else .teleport;
        player.keep_respawn_data = true;

        if (player.world != world) {
            player.loaded = false;
            player.life += 1;
        }

        player.world = world;
        player.position = position;
        try self.updateIndexes(player.handle.?.index);
        player.rotation = normalized;
        player.on_ground = false;
        player.revision += 1;
        player.teleport_id = if (player.teleport_id == std.math.maxInt(i32)) 1 else player.teleport_id + 1;
    }
};

fn normalizeRotation(rotation: minecraft.Rotation) error{InvalidRotation}!minecraft.Rotation {
    if (!std.math.isFinite(rotation.yaw) or !std.math.isFinite(rotation.pitch)) return error.InvalidRotation;
    const yaw = @mod(@as(f64, rotation.yaw), 360);
    return .{
        .yaw = @floatCast(if (yaw >= 180) yaw - 360 else yaw),
        .pitch = std.math.clamp(rotation.pitch, -90, 90),
    };
}

test "disconnect stages player state until the next complete checkpoint" {
    const record_workspaces = try persistent_records.Workspaces.init(std.testing.allocator, std.testing.io, .{});
    defer {
        record_workspaces.resources.deinit();
        std.testing.allocator.destroy(record_workspaces);
    }
    const InitialSpawn = struct {
        fn select(player: *const Players.Player) minecraft.Position {
            return .{ .x = @floatFromInt(player.uuid), .y = 65, .z = -32 };
        }
    };
    const io = std.testing.io;
    for ([_]bool{ false, true }) |previous_save| {
        var directory = std.testing.tmpDir(.{});
        defer directory.cleanup();
        var path_bytes: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_bytes, ".zig-cache/tmp/{s}/disconnect", .{directory.sub_path});
        const options: lightning_rod.storage.Store.Options = .{ .path = path };
        var store = try lightning_rod.storage.Store.init(std.testing.allocator, io, options);
        var open = true;
        defer if (open) store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const first = store.transaction();
        const space = try first.openSpace(Players.id);
        const dimensions = try worlds.Worlds.init(arena.allocator(), .{ .maximum = 1 }, .{ .storage = try first.openSpace("worlds") });
        const world = try dimensions.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 } });
        var records: [1]Players.Player = @splat(.{});
        // Players reads what sessions knew of a player as it joins; these know nothing.
        var no_sessions: sessions.Service = undefined;
        no_sessions.profiles = &.{};
        var players: Players = .{
            .deps = .{ .sessions = &no_sessions, .packets = undefined, .input = undefined, .storage = space, .worlds = dimensions, .record_workspaces = record_workspaces, .entities = undefined },
            .config = .{ .spawn_for_player = if (previous_save) InitialSpawn.select else null },
            .spawn_world = world,
            .records = &records,
            .dig_handlers = &.{},
        };
        try players.initIndexes(arena.allocator());
        try players.rebuildIndexes();
        const handle: sessions.Handle = .{ .index = 0, .generation = 1 };
        const joined: sessions.Event = .{ .joined = .{ .handle = handle, .uuid = 1, .protocol = 0, .name = @splat(0), .name_len = 1 } };
        try players.onLifecycle(&.{joined});
        try std.testing.expectEqualDeep(if (previous_save) InitialSpawn.select(&records[0]) else players.config.spawn orelse default_spawn, records[0].position);
        records[0].stage = .ready;
        // As the teleport that places a joining player is confirmed.
        records[0].first_good = records[0].position;
        if (previous_save) try players.checkpoint(space);
        _ = try store.commit(1);
        try store.waitDurable(store.lastCommit());

        const start = records[0].position;
        const position: minecraft.Position = .{ .x = start.x + 3, .y = start.y + 5, .z = start.z - 2 };
        const rotation: minecraft.Rotation = .{ .yaw = 45, .pitch = 30 };
        try players.applyMovement(handle, .{ .position = position, .rotation = rotation, .on_ground = true, .horizontal_collision = false });
        try players.onLifecycle(&.{.{ .left = handle }});
        try std.testing.expect(records[0].handle == null);
        try std.testing.expectEqual(@as(u64, 1), store.lastTick());
        try std.testing.expectEqual(@as(u64, 1), store.durableTick());
        try players.onLifecycle(&.{joined});
        try std.testing.expectEqualDeep(position, records[0].position);
        try std.testing.expectEqualDeep(rotation, records[0].rotation);
        try std.testing.expect(records[0].on_ground);
        try players.onLifecycle(&.{.{ .left = handle }});
        try players.checkpoint(space);
        _ = try store.commit(2);
        try store.waitDurable(store.lastCommit());

        store.deinit();
        open = false;
        store = try lightning_rod.storage.Store.init(std.testing.allocator, io, options);
        open = true;
        try std.testing.expectEqual(@as(u64, 2), store.durableTick());
        const reading = store.transaction();
        defer reading.fail();
        players.deps.storage = try reading.openSpace(Players.id);
        try players.onLifecycle(&.{joined});
        try std.testing.expectEqualDeep(position, records[0].position);
        try std.testing.expectEqualDeep(rotation, records[0].rotation);
        try std.testing.expect(records[0].on_ground);
    }
}

test "teleport preparation leaves the simulation running without sending a premature position" {
    const Gate = struct {
        calls: usize = 0,
        fn ready(self: *@This(), player: *const Players.Player) bool {
            std.debug.assert(player.stage == .teleport);
            self.calls += 1;
            return false;
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var rows = [_]Players.Player{.{ .handle = .{ .index = 0, .generation = 1 }, .stage = .teleport }};
    var players: Players = .{ .deps = undefined, .config = .{}, .spawn_world = 0, .records = &rows, .dig_handlers = &.{} };
    try players.initIndexes(arena.allocator());
    try players.rebuildIndexes();
    var gate: Gate = .{};
    players.gateTeleports(Players.TeleportGate.init(Gate, &gate, Gate.ready));
    try players.tick();
    try players.tick();
    try std.testing.expectEqual(@as(usize, 2), gate.calls);
    try std.testing.expectEqual(@as(u64, 2), players.ticks);
    try std.testing.expectEqual(Players.Stage.teleport, rows[0].stage);
}

test "rotation validation precedes movement and normalizes movement teleports and saved players" {
    const table_resources = try persistent_records.Resources.init(std.testing.allocator, std.testing.io, .{ .readers = 1, .writers = 1 });
    defer table_resources.deinit();
    var record_workspaces: persistent_records.Workspaces = .{ .resources = table_resources };
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_bytes: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_bytes, ".zig-cache/tmp/{s}/rotation", .{directory.sub_path});
    var store = try lightning_rod.storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const transaction = store.transaction();
    defer transaction.fail();
    const space = try transaction.openSpace(Players.id);
    const dimensions = try worlds.Worlds.init(arena.allocator(), .{ .maximum = 1 }, .{ .storage = try transaction.openSpace("worlds") });
    const world = try dimensions.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 } });
    const handle: sessions.Handle = .{ .index = 0, .generation = 1 };
    var records: [1]Players.Player = .{.{ .handle = handle, .uuid = 1, .world = world, .name = @splat(0), .stage = .ready }};
    // Players reads what sessions knew of a player as it joins; these know nothing.
    var no_sessions: sessions.Service = undefined;
    no_sessions.profiles = &.{};
    var players: Players = .{
        .deps = .{ .sessions = &no_sessions, .packets = undefined, .input = undefined, .storage = space, .worlds = dimensions, .record_workspaces = &record_workspaces, .entities = undefined },
        .config = .{},
        .spawn_world = world,
        .records = &records,
        .dig_handlers = &.{},
    };
    try players.initIndexes(arena.allocator());
    try players.rebuildIndexes();
    const Observer = struct {
        calls: usize = 0,
        last: minecraft.Movement = undefined,

        fn moved(self: *@This(), _: sessions.Handle, movement: minecraft.Movement, _: Players.Before) !void {
            self.calls += 1;
            self.last = movement;
        }
    };
    var observer: Observer = .{};
    try players.observeMovement(Observer, &observer, Observer.moved);
    const before = records[0];
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |invalid| {
        for ([_]minecraft.Rotation{ .{ .yaw = invalid, .pitch = 0 }, .{ .yaw = 0, .pitch = invalid } }) |rotation| {
            try players.applyMovement(handle, .{ .position = .{ .x = 100, .y = 70, .z = -32 }, .rotation = rotation, .on_ground = true, .horizontal_collision = false });
            try std.testing.expectEqualDeep(before, records[0]);
            try std.testing.expectEqual(@as(usize, 0), observer.calls);
        }
    }
    for ([_]f32{ -std.math.floatMax(f32), -40_000_000, -540, -180, 0, 180, 540, 40_000_000, std.math.floatMax(f32) }) |yaw| {
        try players.applyMovement(handle, .{ .rotation = .{ .yaw = yaw, .pitch = 1000 }, .on_ground = true, .horizontal_collision = false });
        try std.testing.expect(records[0].rotation.yaw >= -180 and records[0].rotation.yaw < 180);
        try std.testing.expectEqual(@as(f32, 90), records[0].rotation.pitch);
        try std.testing.expectEqualDeep(records[0].rotation, observer.last.rotation.?);
    }
    const position = records[0].position;
    try players.teleport(&records[0], world, position, .{ .yaw = 40_000_000, .pitch = -1000 });
    const normalized: minecraft.Rotation = .{ .yaw = 40, .pitch = -90 };
    try std.testing.expectEqualDeep(normalized, records[0].rotation);
    const teleported = records[0];
    try std.testing.expectError(error.InvalidPosition, players.teleport(&records[0], world, position, .{ .yaw = std.math.nan(f32), .pitch = 0 }));
    try std.testing.expectEqualDeep(teleported, records[0]);
    try players.checkpoint(space);
    try players.onLifecycle(&.{.{ .left = handle }});
    const joined: sessions.Event = .{ .joined = .{ .handle = handle, .uuid = 1, .protocol = 0, .name = @splat(0), .name_len = 1 } };
    try players.onLifecycle(&.{joined});
    try std.testing.expectEqualDeep(normalized, records[0].rotation);

    records[0].rotation = .{ .yaw = 40_000_000, .pitch = -1000 };
    const saved = records[0].encode();
    var key: [16]u8 = undefined;
    std.mem.writeInt(u128, &key, 1, .little);
    try persistent_records.Table.init(space, table_resources).put(&key, &saved);
    records[0] = .{};
    try players.onLifecycle(&.{joined});
    try std.testing.expectEqualDeep(normalized, records[0].rotation);

    var invalid = saved;
    // The ground byte sits before the four bytes of the world.
    invalid[invalid.len - 5] = 9;
    try persistent_records.Table.init(space, table_resources).put(&key, &invalid);
    records[0] = .{};
    try std.testing.expectError(error.CorruptPlayer, players.onLifecycle(&.{joined}));

}

test "a move too far from where the tick began is put back, as vanilla's moved too quickly" {
    const table_resources = try persistent_records.Resources.init(std.testing.allocator, std.testing.io, .{ .readers = 1, .writers = 1 });
    defer table_resources.deinit();
    var record_workspaces: persistent_records.Workspaces = .{ .resources = table_resources };
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_bytes: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_bytes, ".zig-cache/tmp/{s}/quick", .{directory.sub_path});
    var store = try lightning_rod.storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const transaction = store.transaction();
    defer transaction.fail();
    const dimensions = try worlds.Worlds.init(arena.allocator(), .{ .maximum = 1 }, .{ .storage = try transaction.openSpace("worlds") });
    const world = try dimensions.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 } });
    const handle: sessions.Handle = .{ .index = 0, .generation = 1 };
    var records: [1]Players.Player = .{.{ .handle = handle, .uuid = 1, .world = world, .name = @splat(0), .stage = .ready, .position = .{ .x = 5, .y = 65, .z = 0.5 }, .first_good = .{ .x = 5, .y = 65, .z = 0.5 } }};
    var no_sessions: sessions.Service = undefined;
    no_sessions.profiles = &.{};
    var players: Players = .{
        .deps = .{ .sessions = &no_sessions, .packets = undefined, .input = undefined, .storage = try transaction.openSpace(Players.id), .worlds = dimensions, .record_workspaces = &record_workspaces, .entities = undefined },
        .config = .{},
        .spawn_world = world,
        .records = &records,
        .dig_handlers = &.{},
    };
    try players.initIndexes(arena.allocator());
    try players.rebuildIndexes();
    // Four blocks a packet: the k-th is 4k from where the tick began, within ten blocks a packet
    // up to the fifth. The sixth counts as one packet, so it is too far.
    for (1..7) |k| {
        const step: f64 = @floatFromInt(4 * k);
        try players.applyMovement(handle, .{ .position = .{ .x = 5 + step, .y = 65, .z = 0.5 }, .on_ground = true, .horizontal_collision = false });
        if (k < 6) {
            try std.testing.expectEqual(5 + step, records[0].position.x);
            try std.testing.expectEqual(Players.Stage.ready, records[0].stage);
        } else {
            try std.testing.expectEqual(@as(f64, 25), records[0].position.x);
            try std.testing.expectEqual(Players.Stage.teleport, records[0].stage);
        }
    }
    // The next tick measures from where the player is, and a single long step is put back too.
    records[0].stage = .ready;
    records[0].first_good = records[0].position;
    records[0].move_packets = 0;
    try players.applyMovement(handle, .{ .position = .{ .x = 25, .y = 65 + 10.5, .z = 0.5 }, .on_ground = true, .horizontal_collision = false });
    try std.testing.expectEqual(@as(f64, 65), records[0].position.y);
    try std.testing.expectEqual(Players.Stage.teleport, records[0].stage);
    // A player that turned its checks off has the same step taken as sent.
    records[0].stage = .ready;
    records[0].first_good = records[0].position;
    records[0].move_packets = 0;
    records[0].movement_checks = false;
    try players.applyMovement(handle, .{ .position = .{ .x = 25, .y = 65 + 10.5, .z = 0.5 }, .on_ground = true, .horizontal_collision = false });
    try std.testing.expectEqual(@as(f64, 75.5), records[0].position.y);
    try std.testing.expectEqual(Players.Stage.ready, records[0].stage);
}

test "lifecycle batches preserve saved state and leave rejoin ordering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/lifecycle-batch", .{temporary.sub_path});
    var store = try lightning_rod.storage.Store.init(allocator, io, .{ .path = path, .io_mode = .standard });
    defer store.deinit();
    const resources = try persistent_records.Resources.init(allocator, io, .{ .readers = 1, .writers = 1 });
    defer resources.deinit();
    var workspaces: persistent_records.Workspaces = .{ .resources = resources };
    const space = try store.openSpace(Players.id);
    const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds") });
    const world = try dimensions.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 } });
    var rows: [3]Players.Player = @splat(.{});
    // Players reads what sessions knew of a player as it joins; these know nothing.
    var no_sessions: sessions.Service = undefined;
    no_sessions.profiles = &.{};
    var players: Players = .{
        .deps = .{ .sessions = &no_sessions, .packets = undefined, .input = undefined, .storage = space, .worlds = dimensions, .record_workspaces = &workspaces, .entities = undefined },
        .config = .{},
        .spawn_world = world,
        .records = &rows,
        .dig_handlers = &.{},
    };
    try players.initIndexes(arena.allocator());
    try players.rebuildIndexes();
    var joins: [3]sessions.Event = undefined;
    var departures: [3]sessions.Event = undefined;
    for (&joins, &departures, 0..) |*join, *departure, index| {
        const handle: sessions.Handle = .{ .index = @intCast(index), .generation = 1 };
        join.* = .{ .joined = .{ .handle = handle, .uuid = index + 1, .protocol = 0, .name = @splat(0), .name_len = 1 } };
        departure.* = .{ .left = handle };
    }
    try players.onLifecycle(&joins);
    for (&rows, 0..) |*row, index| {
        row.rotation.yaw = @floatFromInt(index + 1);
        row.position.x = @floatFromInt(index * 10);
    }
    try players.onLifecycle(&departures);
    try players.onLifecycle(&joins);
    for (rows, 0..) |row, index| {
        try std.testing.expectEqual(@as(f32, @floatFromInt(index + 1)), row.rotation.yaw);
        try std.testing.expectEqual(@as(f64, @floatFromInt(index * 10)), row.position.x);
    }
    rows[0].rotation.yaw = 8;
    rows[1].rotation.yaw = 7;
    try players.onLifecycle(&.{ departures[0], joins[0], departures[1], joins[1] });
    try std.testing.expectEqual(@as(f32, 8), rows[0].rotation.yaw);
    try std.testing.expectEqual(@as(f32, 7), rows[1].rotation.yaw);
}

test "incremental player spatial updates match direct neighborhood queries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var records: [64]Players.Player = @splat(.{});
    var players: Players = .{ .deps = undefined, .config = .{}, .spawn_world = 0, .records = &records, .dig_handlers = &.{} };
    try players.initIndexes(arena.allocator());
    try players.rebuildIndexes();
    var random = std.Random.DefaultPrng.init(0);
    for (0..2048) |_| {
        const index = random.random().uintLessThan(usize, records.len);
        records[index].handle = if (random.random().boolean()) .{ .index = @intCast(index), .generation = 1 } else null;
        records[index].world = random.random().uintLessThan(u32, 3);
        records[index].position = .{ .x = @as(f64, @floatFromInt(random.random().uintLessThan(u32, 64))) - 32, .y = 65, .z = @as(f64, @floatFromInt(random.random().uintLessThan(u32, 64))) - 32 };
        try players.updateIndexes(index);
        const world = random.random().uintLessThan(u32, 3);
        const position = records[random.random().uintLessThan(usize, records.len)].position;
        var expected: [64]bool = @splat(false);
        for (records, 0..) |player, at| {
            if (!player.inWorld() or player.world != world) continue;
            if (@abs(@floor(player.position.x / 16) - @floor(position.x / 16)) <= 1 and @abs(@floor(player.position.z / 16) - @floor(position.z / 16)) <= 1)
                expected[at] = true;
        }
        var actual: [64]bool = @splat(false);
        var nearby = players.nearby(world, position, 1);
        while (nearby.next()) |at| {
            try std.testing.expect(!actual[at]);
            actual[at] = true;
        }
        try std.testing.expectEqualSlices(bool, &expected, &actual);
        try std.testing.expectEqual(players.activeSlots().len, players.entities.?.places.space.countOf(.of(&.{Players.entityKind()})));
    }
}

test "nearby queries bound candidate work along either axis and retain inclusive boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var rows: [513]Players.Player = undefined;
    for (0..2) |axis| {
        for (&rows, 0..) |*player, index| player.* = .{
            .handle = .{ .index = @intCast(index), .generation = 1 },
            .uuid = index + 1,
            .position = .{ .x = if (axis == 0) @as(f64, @floatFromInt(index * 128)) else 0, .y = 65, .z = if (axis == 1) @as(f64, @floatFromInt(index * 128)) else 0 },
        };
        var players: Players = .{ .deps = undefined, .config = .{}, .spawn_world = 0, .records = &rows, .dig_handlers = &.{} };
        try players.initIndexes(arena.allocator());
        try players.rebuildIndexes();
        var visited: usize = 0;
        for (0..1024) |number| {
            const index = number % rows.len;
            var query = players.nearby(0, rows[index].position, 1);
            try std.testing.expectEqual(index, query.next().?);
            try std.testing.expectEqual(null, query.next());
            visited += query.found.visited;
        }
        try std.testing.expect(visited <= 4096);
        try expectNearby(players.nearby(1, rows[0].position, 32), &.{});
        const boundary: minecraft.Position = .{ .x = if (axis == 0) -16 else 0, .y = 65, .z = if (axis == 1) -16 else 0 };
        try expectNearby(players.nearby(0, boundary, 1), &.{0});
        try expectNearby(players.nearby(0, boundary, 0), &.{});
    }
}

test "full capacity spatial updates preserve neighborhoods through movement removal and rejoin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var rows: [513]Players.Player = undefined;
    for (&rows, 0..) |*row, index| row.* = .{
        .handle = .{ .index = @intCast(index), .generation = 1 },
        .uuid = index + 1,
        .position = .{ .x = @as(f64, @floatFromInt(index)) * 16 + 15.9, .y = 65, .z = 8 },
    };
    var players: Players = .{ .deps = undefined, .config = .{}, .spawn_world = 0, .records = &rows, .dig_handlers = &.{} };
    try players.initIndexes(arena.allocator());
    try players.rebuildIndexes();
    for (&rows, 0..) |*row, index| {
        row.position.x += 0.2;
        try players.updateIndexes(index);
    }
    for (rows, 0..) |row, index| try expectNearby(players.nearby(row.world, row.position, 0), &.{index});
    rows[255].handle = null;
    try players.updateIndexes(255);
    rows[255].handle = .{ .index = 255, .generation = 2 };
    try players.updateIndexes(255);
    var random = std.Random.DefaultPrng.init(20261025);
    for (0..2048) |step| {
        const index = random.random().uintLessThan(usize, rows.len);
        rows[index].handle = if (random.random().boolean()) .{ .index = @intCast(index), .generation = 3 } else null;
        rows[index].world = random.random().uintLessThan(u32, 3);
        rows[index].position.x = @floatFromInt(random.random().intRangeAtMost(i32, -512, 512));
        rows[index].position.z = @floatFromInt(random.random().intRangeAtMost(i32, -512, 512));
        try players.updateIndexes(index);
        if (step % 16 == 0) {
            var rebuilt: Players = .{ .deps = undefined, .config = .{}, .spawn_world = 0, .records = &rows, .dig_handlers = &.{} };
            try rebuilt.initIndexes(arena.allocator());
            try rebuilt.rebuildIndexes();
            for (rows) |row| {
                var expected: [513]bool = @splat(false);
                var actual: [513]bool = @splat(false);
                var before = rebuilt.nearby(row.world, row.position, 1);
                var after = players.nearby(row.world, row.position, 1);
                while (before.next()) |slot| expected[slot] = true;
                while (after.next()) |slot| actual[slot] = true;
                try std.testing.expectEqualSlices(bool, &expected, &actual);
            }
        }
    }
}

fn expectNearby(query: Players.Nearby, expected: []const usize) !void {
    var iterator = query;
    for (expected) |index| try std.testing.expectEqual(index, iterator.next().?);
    try std.testing.expectEqual(null, iterator.next());
}

test "player spatial indexes preserve slots beyond sixteen bits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const records = try allocator.alloc(Players.Player, 65_537);
    @memset(records, .{});
    records[65_536] = .{ .handle = .{ .index = 65_536, .generation = 1 }, .world = 4, .position = .{ .x = 8, .y = 65, .z = 8 } };
    var players: Players = .{ .deps = undefined, .config = .{ .maximum = records.len }, .spawn_world = 4, .records = records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    try expectNearby(players.nearby(4, records[65_536].position, 0), &.{65_536});
    records[65_536].position.x = 1024;
    try players.updateIndexes(65_536);
    try expectNearby(players.nearby(4, records[65_536].position, 0), &.{65_536});
    records[65_536].handle = null;
    try players.updateIndexes(65_536);
    try expectNearby(players.nearby(4, records[65_536].position, 0), &.{});
}
