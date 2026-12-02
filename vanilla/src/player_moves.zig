//! Vanilla's checks of a player's move against the world, as ServerGamePacketListenerImpl.handleMovePlayer
//! makes them: a move into a block shape the player was not in already is put back.

const std = @import("std");
const minecraft = @import("minecraft_model");
const sessions = @import("sessions");
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const Levels = @import("vanilla_bodies").levels.Levels;
const body = @import("vanilla_bodies").body;

pub const PlayerMoves = struct {
    pub const id = "minecraft:player_moves";
    pub const Configuration = struct {};
    pub const Dependencies = struct { players: *Players, player_states: *PlayerStates, levels: *Levels };

    /// The player's width, and the least height a pose gives it (swimming, crawling, gliding): the
    /// server keeps no pose yet, so the box is the one any pose holds, and no move a pose allows is
    /// refused. A move through a wall is, one through a ceiling at head height is not.
    const width: f32 = 0.6;
    const height: f32 = 0.6;

    deps: Dependencies,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*PlayerMoves {
        const self = try allocator.create(PlayerMoves);
        self.* = .{ .deps = deps };
        try deps.players.checkMoves(.init(PlayerMoves, self, allows));
        return self;
    }

    fn allows(self: *PlayerMoves, handle: sessions.Handle, from: minecraft.Position, to: minecraft.Position) bool {
        const player = &self.deps.players.records[handle.index];
        // A spectator has no physics, and passes through anything.
        if (self.deps.player_states.of(player).gamemode == .spectator) return true;
        const level = self.deps.levels.level(player.world);
        const before = body.makeBox(.{ from.x, from.y, from.z }, width, height);
        const after = body.makeBox(.{ to.x, to.y, to.z }, width, height);
        // What cannot be read now is not held against the player.
        return !(body.collidesWithAnythingNew(&level, before, after, .{ .bottom = to.y }) catch return true);
    }
};
