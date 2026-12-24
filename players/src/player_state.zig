const std = @import("std");
const sessions = @import("sessions");
const minecraft = @import("minecraft_model");
const game_data = @import("game_data");

/// What a player's status effects show of it as entity data: LivingEntity's swirl of effect
/// particles and whether they all are ambient, and Player's absorption. Whoever changes it
/// raises `revision`, and none of it is sent while that is zero.
pub const EffectLook = struct {
    pub const Particle = struct {
        /// The particle type, entity_effect for most effects.
        kind: @import("minecraft_packets").Particle,
        /// ARGB, which only minecraft:entity_effect carries.
        color: u32,
    };
    particles: [game_data.physics.effect_count]Particle = undefined,
    count: u8 = 0,
    ambient: bool = false,
    absorption: f32 = 0,
    revision: u32 = 0,

    /// The most one particle of the swirl takes on the wire: its type and its color.
    pub const max_particle_bytes = 3 + 4;

    pub fn slice(self: *const EffectLook) []const Particle {
        return self.particles[0..self.count];
    }
};

/// Version, position, rotation, entity flags, ground and world.
pub const encoded_size = 39;
pub const encoded_version = 4;

pub const Stage = enum {
    login,
    brand,
    tab,
    teleport,
    awaiting_teleport,
    ready,
    respawn,
};

/// A block in a world where a player died.
pub const Death = struct { world: u32, position: [3]i32 };

/// What the engine keeps for each connected player. Game rules keep their own state per
/// slot beside it.
pub const Player = struct {
    handle: ?sessions.Handle = null,
    /// Whether its moves are checked as vanilla checks them ("moved too quickly", into a block).
    /// Turned off by /movementchecks for a client that moves faster than vanilla lets it.
    movement_checks: bool = true,
    uuid: u128 = 0,
    world: u32 = 0,
    teleport_id: i32 = 1,
    keep_respawn_data: bool = false,
    protocol: i32 = 0,
    name: [16]u8 = undefined,
    name_len: u8 = 0,
    position: minecraft.Position = .{ .x = 0.5, .y = 65, .z = 0.5 },
    rotation: minecraft.Rotation = .{ .yaw = 0, .pitch = 0 },
    stage: Stage = .login,
    configuring: bool = false,
    /// Whether its client has its first chunks up, as it said or as it had time to.
    loaded: bool = false,
    loading_ticks: u8 = 0,
    on_ground: bool = false,
    flags: minecraft.EntityFlags = .{},
    /// Whether the player raises an item, and which hand holds it.
    living_flags: minecraft.LivingFlags = .{},
    effect_look: EffectLook = .{},
    /// What the client's last move packet moved the player, zero after a client tick without
    /// one: ServerPlayer.getKnownMovement.
    known_movement: [3]f64 = @splat(0),
    /// Whether a move packet came this client tick.
    moved: bool = false,
    /// Where the player stood as this tick's packets began, and the move packets since: what
    /// ServerGamePacketListenerImpl.resetPosition keeps to tell a move too quick.
    /// None until a tick or a confirmed teleport says, as for a player brought over by a reload.
    first_good: ?minecraft.Position = null,
    move_packets: u32 = 0,
    /// The tick the last teleport was sent in, which is sent again 20 ticks on, unconfirmed.
    teleport_tick: u64 = 0,
    /// The client ticks it ended since it began playing, as its ServerboundClientTickEndPacket
    /// says: what clients that compute entities themselves stepped them by.
    client_ticks: u64 = 0,
    /// The skin layers the player's client shows, one bit each, as its settings say.
    skin_parts: u8 = 0,
    /// Which chat the client shows, as its settings say: 0 everything, 1 only system messages, 2
    /// none.
    chat_mode: u8 = 0,
    /// Rises each time the player's chat key changes, so whoever shares it sees the change.
    chat_revision: u32 = 0,
    /// How many chunks around them the player is sent: what its client asked for, no fewer than 2
    /// and no more than the server sends anyone, as vanilla's ChunkMap.getPlayerViewDistance.
    /// Joining sets it, to 2 if the client has not said, as vanilla's ServerPlayer starts; a
    /// record that never joined has no limit of its own.
    view_distance: i32 = std.math.maxInt(i32),
    revision: u64 = 0,
    /// Whether blocks hide from the player what it cannot see. Spectators see through them.
    occluded: bool = true,
    /// Rises on every respawn and every change of world, as the client then forgets what
    /// it was shown.
    life: u32 = 1,
    /// Positions the client has confirmed since it joined. Whoever sends state once a
    /// player arrives watches it.
    arrivals: u32 = 0,
    /// The life in which the player first stood ready: from then on its client is in the world, as a
    /// teleport within it is on its way too.
    settled_life: u32 = 0,
    /// Batches of chunks the client said it took since it joined, and the chunks a tick it asked for
    /// with the last, as vanilla's PlayerChunkSender.onChunkBatchReceivedByClient keeps it: from 0.01
    /// to 64, and 0.01 for what is not a number.
    batches_received: u32 = 0,
    chunks_per_tick: f32 = 9,
    /// Where the player last died: ServerPlayer.lastDeathLocation, which the recovery compass
    /// points to. Kept for the connection, not saved.
    last_death: ?Death = null,
    saved: [encoded_size]u8 = @splat(0),

    pub fn encode(player: *const Player) [encoded_size]u8 {
        var bytes: [encoded_size]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        writer.writeByte(encoded_version) catch unreachable;
        inline for (.{ player.position.x, player.position.y, player.position.z }) |value|
            writer.writeInt(u64, @bitCast(value), .little) catch unreachable;
        inline for (.{ player.rotation.yaw, player.rotation.pitch }) |value|
            writer.writeInt(u32, @bitCast(value), .little) catch unreachable;
        writer.writeByte(@bitCast(player.flags)) catch unreachable;
        writer.writeByte(@intFromBool(player.on_ground)) catch unreachable;
        writer.writeInt(u32, player.world, .little) catch unreachable;
        std.debug.assert(writer.end == bytes.len);
        return bytes;
    }

    pub fn inWorld(self: Player) bool {
        return self.handle != null;
    }

    /// Whether the client is in its world, to be shown what is there: ready, or between the two ends
    /// of a teleport within the world, through which it keeps what it has and is sent the rest as ever.
    pub fn playing(self: Player) bool {
        return self.stage == .ready or (self.settled_life == self.life and !self.configuring and (self.stage == .teleport or self.stage == .awaiting_teleport));
    }

    pub fn inPlay(self: Player) bool {
        return self.handle != null and !self.configuring and self.stage != .login and self.stage != .brand and self.stage != .tab;
    }
};
