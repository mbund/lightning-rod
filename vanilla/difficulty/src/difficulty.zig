//! The world's difficulty, as level.dat keeps it, and what clients are told of it: on joining, on
//! every respawn and change of world, as PlayerList and ServerPlayer send it, and to everyone when
//! it changes, as MinecraftServer.sendDifficultyUpdate does.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const records = @import("records");
const wire_1_21_5 = @import("wire_1_21_5");
const wire_1_21_6 = @import("wire_1_21_6");
const Players = @import("players").players.Players;

/// Difficulty, by its id.
pub const Level = enum(u2) {
    peaceful,
    easy,
    normal,
    hard,

    /// What vanilla's translations call it.
    pub fn display(self: Level) []const u8 {
        return switch (self) {
            .peaceful => "Peaceful",
            .easy => "Easy",
            .normal => "Normal",
            .hard => "Hard",
        };
    }
};

pub const Difficulty = struct {
    pub const id = "minecraft:difficulty";
    /// A dedicated server starts on easy, as server.properties says.
    pub const Configuration = struct { level: Level = .easy, locked: bool = false };
    pub const Dependencies = struct { players: *Players, storage: lightning_rod.storage.Space };

    const View = struct { generation: u32 = 0, life: u32 = 0, revision: u64 = 0, told: bool = false };

    level: Level,
    locked: bool,
    /// Rises with every change clients are told of.
    revision: u64 = 0,
    players: ?*Players = null,
    views: []View = &.{},

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Difficulty {
        const self = try allocate(allocator, configuration);
        self.players = deps.players;
        self.views = try allocator.alloc(View, deps.players.records.len);
        @memset(self.views, .{});
        var bytes: [3]u8 = undefined;
        if (try records.Value.init(deps.storage).read(&bytes)) |length| {
            if (length != bytes.len or bytes[0] != 1 or bytes[1] > 3 or bytes[2] > 1) return error.CorruptDifficulty;
            self.level = @fromBackingInt(@intCast(bytes[1]));
            self.locked = bytes[2] != 0;
        }
        return self;
    }

    /// The setting alone, for tools that write a world without serving it.
    pub fn allocate(allocator: std.mem.Allocator, configuration: Configuration) !*Difficulty {
        const self = try allocator.create(Difficulty);
        self.* = .{ .level = configuration.level, .locked = configuration.locked };
        return self;
    }

    pub fn set(self: *Difficulty, level: Level) void {
        if (level == self.level) return;
        self.level = level;
        self.revision +%= 1;
    }

    pub fn setLocked(self: *Difficulty, locked: bool) void {
        if (locked == self.locked) return;
        self.locked = locked;
        self.revision +%= 1;
    }

    pub fn tick(self: *Difficulty) void {
        const players = self.players.?;
        for (players.activeSlots()) |index| {
            const player = &players.records[index];
            const handle = player.handle orelse continue;
            const view = &self.views[index];
            if (view.generation != handle.generation) view.* = .{ .generation = handle.generation };
            if (player.configuring or player.stage != .ready) continue;
            if (view.told and view.life == player.life and view.revision == self.revision) continue;
            if (!players.sendPacket(.{ write_1_21_5, write_1_21_6 }, player.protocol, handle, .{ self.level, self.locked })) continue;
            view.* = .{ .generation = handle.generation, .life = player.life, .revision = self.revision, .told = true };
        }
    }

    pub fn checkpoint(self: *Difficulty, space: lightning_rod.storage.Space) !void {
        try records.Value.init(space).write(&.{ 1, @backingInt(self.level), @intFromBool(self.locked) });
    }

    fn write_1_21_5(packet: wire_1_21_5.play.toClient.packet_difficulty.Writer, level: Level, locked: bool) ![]u8 {
        return (try (try packet.difficulty(@backingInt(level))).difficultyLocked(locked)).finish();
    }

    fn write_1_21_6(packet: wire_1_21_6.play.toClient.packet_difficulty.Writer, level: Level, locked: bool) ![]u8 {
        return (try (try packet.difficulty(@backingInt(level))).difficultyLocked(locked)).finish();
    }
};

comptime {
    // A plugin compiles only where referenced, so its tests reference it.
    _ = &Difficulty.init;
    _ = &Difficulty.tick;
    _ = &Difficulty.checkpoint;
}
