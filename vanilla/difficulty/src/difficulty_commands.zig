//! /difficulty, as DifficultyCommand: alone it tells the difficulty, with one it sets it, even when
//! locked, and tells the operators.

const std = @import("std");
const commands = @import("commands");
const Players = @import("players").players.Players;
const Chat = @import("chat").chat.Chat;
const difficulty_module = @import("difficulty.zig");

const Difficulty = difficulty_module.Difficulty;
const Level = difficulty_module.Level;

pub const DifficultyCommands = struct {
    pub const id = "minecraft:difficulty_commands";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        commands: *commands.Commands,
        difficulty: *Difficulty,
        players: *Players,
        chat: *Chat,
    };

    pub const permission: commands.Permission = .{ .name = "minecraft.command.difficulty", .description = "Set and query the difficulty" };
    const Arguments = struct { difficulty: ?Level };

    deps: Dependencies,
    /// Room to tell the other operators what changed.
    notification: [128]u8 = undefined,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*DifficultyCommands {
        const self = try allocator.create(DifficultyCommands);
        self.* = .{ .deps = deps };
        _ = try deps.commands.register(self, commands.leaf(DifficultyCommands, Arguments, .{
            .name = "difficulty",
            .description = "Set or query the difficulty",
            .permission = &permission,
            .handler = run,
            .arguments = .{ .difficulty = .{} },
        }));
        return self;
    }

    fn run(self: *DifficultyCommands, context: commands.Context, args: Arguments) !void {
        const difficulty = self.deps.difficulty;
        var buffer: [64]u8 = undefined;
        const level = args.difficulty orelse return context.reply(try std.fmt.bufPrint(&buffer, "The difficulty is {s}", .{difficulty.level.display()}));
        if (level == difficulty.level) return context.reply(try std.fmt.bufPrint(&buffer, "The difficulty did not change; it is already set to {s}", .{level.display()}));
        difficulty.set(level);
        const message = try std.fmt.bufPrint(&buffer, "The difficulty has been set to {s}", .{level.display()});
        context.reply(message);
        const sender = self.deps.players.find(context.sender) orelse return;
        const broadcast = try std.fmt.bufPrint(&self.notification, "[{s}: {s}]", .{ sender.name[0..sender.name_len], message });
        for (self.deps.players.records) |player| {
            if (!player.inPlay() or player.uuid == context.sender or !self.deps.commands.permits(player.uuid, &permission)) continue;
            self.deps.chat.system(player.handle.?, broadcast);
        }
    }
};

comptime {
    // A plugin compiles only where referenced, so its tests reference it.
    _ = &DifficultyCommands.init;
}
