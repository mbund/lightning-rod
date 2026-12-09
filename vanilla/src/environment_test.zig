const std = @import("std");
const vanilla = @import("lib.zig");
const Packets = @import("minecraft_packets").Packets;
const Worlds = @import("worlds").Worlds;
const Players = @import("players").players.Players;
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;
const commands = @import("commands");
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;

test "every client is told of its environment at once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const selected = [_]sessions.Protocol{.{
        .number = protocols.implementations[0].protocol_number,
        .registries = &.{.{ .name = "minecraft:world_clock", .entries = &.{ "minecraft:overworld", "minecraft:the_end" } }},
    }};
    const service = try sessions.Service.init(allocator, std.testing.io, undefined, .{ .connections = 2, .pages = 128, .page_bytes = 4096, .protocols = &selected });
    const packets = try Packets.init(allocator, .{ .sessions = service });
    const worlds = try Worlds.allocate(allocator, .{ .maximum = 1 });
    const world = try worlds.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16, .skylight = true } });
    var records: [2]Players.Player = undefined;
    for (&records, 0..) |*player, i| {
        player.* = .{ .handle = .{ .index = @intCast(i), .generation = 1 }, .uuid = i + 1, .world = world, .protocol = selected[0].number, .name = @splat(0), .name_len = 1, .stage = .ready };
        service.credit[i].store(@as(u64, 1) << 32 | sessions.Service.active, .release);
    }
    var players: Players = .{ .deps = .{ .entities = undefined, .sessions = service, .packets = packets, .input = undefined, .storage = undefined, .worlds = worlds, .record_workspaces = undefined }, .config = .{ .maximum = 2 }, .spawn_world = world, .records = &records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    const time = try vanilla.Time.allocate(allocator, .{});
    const weather = try vanilla.Weather.allocate(allocator, .{ .weather_cycle = false });
    const level_random = try vanilla.LevelRandom.init(allocator, .{});
    const environment = try vanilla.Environment.init(allocator, .{ .players = &players, .time = time, .weather = weather, .level_random = level_random });
    const Drain = struct {
        fn run(endpoint: *sessions.Service, expected: []const sessions.Handle) !usize {
            var count: usize = 0;
            while (endpoint.take()) |packet| {
                try std.testing.expect(packet.recipients.eqlSlice(expected));
                count += 1;
            }
            return count;
        }
    };
    try environment.tick();
    const healthy = try Drain.run(service, &.{ records[0].handle.?, records[1].handle.? });
    try std.testing.expectEqual(@as(usize, 6), healthy);
    const later_environment = try vanilla.Environment.init(allocator, .{ .players = &players, .time = time, .weather = weather, .level_random = level_random });
    // Both hear of it as it begins, and of what it sends every client as time goes on.
    const both = [_]sessions.Handle{ records[0].handle.?, records[1].handle.? };
    var sent: usize = 0;
    for (0..64) |_| {
        try later_environment.tick();
        sent += try Drain.run(service, &both);
    }
    try std.testing.expectEqual(@as(usize, 9), sent);
}

test "weather sets what it is told for as long, else for what the level's random draws" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const worlds = try Worlds.allocate(allocator, .{ .maximum = 1 });
    var records: [1]Players.Player = undefined;
    records[0] = .{ .handle = .{ .index = 0, .generation = 1 }, .uuid = 1, .world = 0, .protocol = 0, .name = @splat(0), .name_len = 1, .stage = .ready };
    var players: Players = .{ .deps = .{ .entities = undefined, .sessions = undefined, .packets = undefined, .input = undefined, .storage = undefined, .worlds = worlds, .record_workspaces = undefined }, .config = .{ .maximum = 1 }, .spawn_world = 0, .records = &records, .dig_handlers = &.{} };
    try players.initIndexes(allocator);
    try players.rebuildIndexes();
    const Operator = struct {
        reply: [256]u8 = undefined,
        len: usize = 0,

        fn allows(_: *@This(), uuid: u128, _: *const commands.Permission) bool {
            return uuid == 1;
        }

        fn write(self: *@This(), text: []const u8) void {
            @memcpy(self.reply[0..text.len], text);
            self.len = text.len;
        }

        fn run(self: *@This(), tree: *commands.Commands, input: []const u8) ![]const u8 {
            try tree.execute(.{ .sender = 1, .output = commands.Reply.init(self, write) }, input);
            return self.reply[0..self.len];
        }
    };
    var operator: Operator = .{};
    const tree = try commands.Commands.init(allocator, .{ .maximum_nodes = 16, .permission_policy = commands.Policy.init(&operator, Operator.allows) });
    const weather = try vanilla.Weather.allocate(allocator, .{});
    const level_random = try vanilla.LevelRandom.init(allocator, .{});
    _ = try vanilla.WeatherCommands.init(allocator, .{ .commands = tree, .weather = weather, .level_random = level_random, .players = &players, .chat = undefined });

    try std.testing.expectEqualStrings("Set the weather to rain", try operator.run(tree, "weather rain 30s"));
    try std.testing.expect(weather.raining and !weather.thundering);
    try std.testing.expectEqual([3]i32{ 0, 600, 600 }, [3]i32{ weather.clear_ticks, weather.rain_ticks, weather.thunder_ticks });
    try std.testing.expectEqualStrings("Set the weather to rain & thunder", try operator.run(tree, "weather thunder 1d"));
    try std.testing.expect(weather.raining and weather.thundering);
    try std.testing.expectEqual(@as(i32, 24000), weather.thunder_ticks);
    try std.testing.expectEqualStrings("Invalid argument. Use /help for usage.", try operator.run(tree, "weather clear 0"));
    try std.testing.expect(weather.thundering);

    // Without a duration, ServerLevel.RAIN_DELAY decides how long it stays clear.
    const seed = (vanilla.LevelRandom.Configuration{}).seed;
    var replay: JavaRandom = .init(@bitCast(seed));
    try std.testing.expectEqualStrings("Set the weather to clear", try operator.run(tree, "weather clear"));
    try std.testing.expect(!weather.raining and !weather.thundering);
    try std.testing.expectEqual([3]i32{ replay.nextIntBetweenInclusive(12000, 180000), 0, 0 }, [3]i32{ weather.clear_ticks, weather.rain_ticks, weather.thunder_ticks });
}
