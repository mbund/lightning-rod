//! /weather, as WeatherCommand: clear, rain or thunder, for as long as given or for a duration
//! drawn from the level's random as the weather cycle draws it.

const std = @import("std");
const commands = @import("commands");
const Weather = @import("weather.zig").Weather;
const LevelRandom = @import("level_random.zig").LevelRandom;
const time_commands = @import("time_commands.zig");
const Players = @import("players").players.Players;
const Chat = @import("chat").chat.Chat;

pub const WeatherCommands = struct {
    pub const id = "minecraft:weather_commands";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        commands: *commands.Commands,
        weather: *Weather,
        level_random: *LevelRandom,
        players: *Players,
        chat: *Chat,
    };

    pub const permission: commands.Permission = .{ .name = "minecraft.command.weather", .description = "Set the weather" };
    const Duration = struct { duration: ?i32 };
    const duration: commands.Argument(WeatherCommands, i32) = .{ .kind = .word, .parse = parseDuration, .suggest = suggestDuration, .minimum = 1 };

    deps: Dependencies,
    feedback: commands.feedback.Feedback,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*WeatherCommands {
        const self = try allocator.create(WeatherCommands);
        self.* = .{ .deps = deps, .feedback = try .init(allocator, .{ .commands = deps.commands, .players = deps.players, .chat = deps.chat }) };
        const root = try deps.commands.literal(.{ .name = "weather", .description = "Set the weather", .permission = &permission });
        _ = try root.add(self, commands.leaf(WeatherCommands, Duration, .{
            .name = "clear",
            .description = "Clear the weather, for a duration or a while",
            .handler = clear,
            .arguments = .{ .duration = duration },
        }));
        _ = try root.add(self, commands.leaf(WeatherCommands, Duration, .{
            .name = "rain",
            .description = "Make it rain, for a duration or a while",
            .handler = rain,
            .arguments = .{ .duration = duration },
        }));
        _ = try root.add(self, commands.leaf(WeatherCommands, Duration, .{
            .name = "thunder",
            .description = "Make it rain and thunder, for a duration or a while",
            .handler = thunder,
            .arguments = .{ .duration = duration },
        }));
        return self;
    }

    fn clear(self: *WeatherCommands, context: commands.Context, args: Duration) !void {
        try self.set(context, .clear, args.duration orelse Weather.rain_delay.sample(&self.deps.level_random.random), "Set the weather to clear");
    }

    fn rain(self: *WeatherCommands, context: commands.Context, args: Duration) !void {
        try self.set(context, .rain, args.duration orelse Weather.rain_duration.sample(&self.deps.level_random.random), "Set the weather to rain");
    }

    fn thunder(self: *WeatherCommands, context: commands.Context, args: Duration) !void {
        try self.set(context, .thunder, args.duration orelse Weather.thunder_duration.sample(&self.deps.level_random.random), "Set the weather to rain & thunder");
    }

    fn set(self: *WeatherCommands, context: commands.Context, kind: Weather.Kind, ticks: i32, message: []const u8) !void {
        self.deps.weather.set(kind, ticks);
        try self.feedback.success(context, &permission, message);
    }

    fn parseDuration(_: *WeatherCommands, _: commands.Context, text: []const u8) commands.ParseError!i32 {
        return time_commands.parseTicks(text);
    }

    fn suggestDuration(_: *WeatherCommands, context: commands.CompletionContext, output: *commands.Suggestions) void {
        time_commands.suggestTicks(context, output);
    }
};
