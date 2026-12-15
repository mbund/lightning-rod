//! Vanilla's checks of a player's move against the world, as ServerGamePacketListenerImpl.handleMovePlayer
//! makes them: the server moves the player itself, and a move that ends somewhere the server's could
//! not, or in a block shape the player was not in already, is put back.

const std = @import("std");
const minecraft = @import("minecraft_model");
const sessions = @import("sessions");
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const Levels = @import("vanilla_bodies").levels.Levels;
const EntityCollisions = @import("vanilla_bodies").entity_collisions.EntityCollisions;
const body = @import("vanilla_bodies").body;

pub const PlayerMoves = struct {
    pub const id = "minecraft:player_moves";
    pub const Configuration = struct {};
    pub const Dependencies = struct { players: *Players, player_states: *PlayerStates, levels: *Levels, collisions: *EntityCollisions };

    /// The player's width, and the least height a pose gives it (swimming, crawling, gliding): the
    /// server keeps no pose yet, so the box is the one any pose holds, and no move a pose allows is
    /// refused. A move through a wall is, one through a ceiling at head height is not.
    pub const width: f32 = 0.6;
    pub const height: f32 = 0.6;
    /// Player's maxUpStep.
    const step: f32 = 0.6;
    /// handleMovePlayer's "moved wrongly": more than a quarter block from where the server moved it.
    const wrongly_squared = 0.0625;

    deps: Dependencies,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*PlayerMoves {
        const self = try allocator.create(PlayerMoves);
        self.* = .{ .deps = deps };
        try deps.players.checkMoves(.init(PlayerMoves, self, allows));
        try deps.players.observeMovement(PlayerMoves, self, playerMoved);
        return self;
    }

    /// A player who moved comes near what it may push or board, which is still no longer.
    fn playerMoved(self: *PlayerMoves, handle: sessions.Handle, movement: minecraft.Movement, _: Players.Before) !void {
        if (movement.position == null) return;
        const player = &self.deps.players.records[handle.index];
        const at = player.position;
        // Its standing box, the largest a pose gives it.
        const box = body.makeBox(.{ at.x, at.y, at.z }, width, 1.8);
        try self.deps.collisions.arrived(player.world, box);
    }

    fn allows(self: *PlayerMoves, handle: sessions.Handle, from: minecraft.Position, to: minecraft.Position) bool {
        const player = &self.deps.players.records[handle.index];
        const mode = self.deps.player_states.of(player).gamemode;
        // A spectator has no physics, and passes through anything.
        if (mode == .spectator) return true;
        const level = self.deps.levels.level(player.world);
        // What cannot be read now is not held against the player.
        const refused = refuses(&level, from, to, player.on_ground, mode == .creative) catch return true;
        if (refused == .wrongly) std.log.warn("event=player_moved_wrongly player={d}", .{handle.index});
        return refused == .no;
    }

    pub const Refusal = enum { no, into_blocks, wrongly };

    /// Why a move is put back, if it is. Vertical differences are not counted, as vanilla does not.
    pub fn refuses(level: *const body.Level, from: minecraft.Position, to: minecraft.Position, on_ground: bool, creative: bool) !Refusal {
        const before = body.makeBox(.{ from.x, from.y, from.z }, width, height);
        const after = body.makeBox(.{ to.x, to.y, to.z }, width, height);
        const context: body.Context = .{ .bottom = from.y };
        if (try body.collidesWithAnythingNew(level, before, after, context)) return .into_blocks;
        if (creative) return .no;
        const movement: [3]f64 = .{ to.x - from.x, to.y - from.y, to.z - from.z };
        const moved = try body.collide(level, before, movement, context, on_ground, step);
        const dx = movement[0] - moved[0];
        const dz = movement[2] - moved[2];
        // Moved wrongly counts only for a player whose box was clear: one stuck may get out.
        if (dx * dx + dz * dz > wrongly_squared and try body.noCollision(level, before, context)) return .wrongly;
        return .no;
    }
};
