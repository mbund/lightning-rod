const std = @import("std");
const commands = @import("commands.zig");
const sessions = @import("sessions");
const Players = @import("players").players.Players;
const Chat = @import("chat").chat.Chat;

/// CommandSourceStack.sendSuccess with logging on: the sender reads the message, and every other
/// player in play who may run the command reads it in brackets under the sender's name.
pub const Feedback = struct {
    /// The longest message a command reports, which leaves room for the name and brackets.
    pub const max_message = 224;

    commands: *commands.Commands,
    players: *Players,
    chat: *Chat,
    /// One handle for every player slot, so one batch reaches them all.
    handles: []sessions.Handle,
    text: [max_message + 32]u8 = undefined,

    pub fn init(allocator: std.mem.Allocator, deps: struct {
        commands: *commands.Commands,
        players: *Players,
        chat: *Chat,
    }) !Feedback {
        return .{
            .commands = deps.commands,
            .players = deps.players,
            .chat = deps.chat,
            .handles = try allocator.alloc(sessions.Handle, deps.players.records.len),
        };
    }

    pub fn success(self: *Feedback, context: commands.Context, permission: *const commands.Permission, message: []const u8) !void {
        std.debug.assert(message.len <= max_message);
        context.reply(message);
        const sender = self.players.find(context.sender) orelse return;
        const text = try std.fmt.bufPrint(&self.text, "[{s}: {s}]", .{ sender.name[0..sender.name_len], message });
        var count: usize = 0;
        for (self.players.records) |player| {
            if (!player.inPlay() or player.uuid == context.sender or !self.commands.permits(player.uuid, permission)) continue;
            self.handles[count] = player.handle.?;
            count += 1;
        }
        if (count != 0) self.chat.systemMany(self.handles[0..count], text);
    }
};
