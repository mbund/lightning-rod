const std = @import("std");
const nbt = @import("nbt");
const vanilla = @import("vanilla");
const fields = @import("nbt.zig");
const world_import = @import("import.zig");

fn rule(doc: nbt.Document, data: nbt.Node, name: []const u8) !bool {
    const rules = data.childNamed(doc.nodes, "GameRules") orelse return true;
    const value = rules.childNamed(doc.nodes, name) orelse return true;
    if (value.tag == .byte) return try value.byte() != 0;
    const string = try value.string();
    if (std.mem.eql(u8, string, "true")) return true;
    if (std.mem.eql(u8, string, "false")) return false;
    return error.InvalidGameRule;
}

/// The respawn radius in a world's own game rules file, data/minecraft/game_rules.dat, where
/// worlds keep their game rules once they no longer sit in level.dat, or none where it is unset.
pub fn respawnRadius(doc: nbt.Document) !?i32 {
    const data = doc.childNamed("data") orelse return error.InvalidGameRules;
    const value = data.childNamed(doc.nodes, "minecraft:respawn_radius") orelse return null;
    return std.math.cast(i32, try fields.integer(value)) orelse error.InvalidGameRules;
}

const Placed = struct { dimension: []const u8, definition: vanilla.Spawn.Definition };

/// Where players join, as level.dat keeps it: a `spawn` compound of a dimension, a position and a
/// yaw, as RespawnData.CODEC writes it in 26.x, or SpawnX, SpawnY, SpawnZ and SpawnAngle in the
/// overworld, as 1.21.x wrote it. Its radius is the respawn radius rule: from the game rules file
/// where the world has one, else level.dat's GameRules spawnRadius, else vanilla's 10. A level.dat
/// with neither form is refused, rather than given a spawn the world never had.
fn spawn(doc: nbt.Document, data: nbt.Node, respawn_radius: ?i32) !Placed {
    const rules = data.childNamed(doc.nodes, "GameRules");
    const old_radius = if (rules) |found| if (found.childNamed(doc.nodes, "spawnRadius")) |value| try std.fmt.parseInt(i32, try value.string(), 10) else null else null;
    const radius = respawn_radius orelse old_radius orelse 10;
    if (data.childNamed(doc.nodes, "spawn")) |compound| {
        const position = try (try fields.field(doc, compound, "pos")).intArray();
        if (position.len() != 3) return error.InvalidSpawn;
        return .{
            .dimension = try (try fields.field(doc, compound, "dimension")).string(),
            .definition = .{
                .position = .{ .x = position.get(0), .y = position.get(1), .z = position.get(2) },
                .angle = @floatCast(try fields.number(try fields.field(doc, compound, "yaw"))),
                .radius = radius,
            },
        };
    }
    if (data.childNamed(doc.nodes, "SpawnX") == null) return error.MissingSpawn;
    const angle: f32 = if (data.childNamed(doc.nodes, "SpawnAngle")) |value| @floatCast(try fields.number(value)) else 0;
    return .{
        .dimension = "minecraft:overworld",
        .definition = .{
            .position = .{
                .x = std.math.cast(i32, try fields.optionalInt(doc, data, "SpawnX", 0)) orelse return error.InvalidSpawn,
                .y = std.math.cast(i32, try fields.optionalInt(doc, data, "SpawnY", 64)) orelse return error.InvalidSpawn,
                .z = std.math.cast(i32, try fields.optionalInt(doc, data, "SpawnZ", 0)) orelse return error.InvalidSpawn,
            },
            .angle = angle,
            .radius = radius,
        },
    };
}

pub fn read(owner: *world_import.Import, doc: nbt.Document, data: nbt.Node, respawn_radius: ?i32) !void {
    const placed = try spawn(doc, data, respawn_radius);
    const world = owner.worlds.find(placed.dimension) orelse return error.InvalidSpawn;
    try owner.spawn.set(world.id, placed.definition);
    var clock: vanilla.Time = .{ .game_time = try fields.optionalInt(doc, data, "Time", 0), .day_time = try fields.optionalInt(doc, data, "DayTime", 0), .daylight_cycle = try rule(doc, data, "doDaylightCycle"), .resources = owner.workspace.resources };
    // The import commits as of tick zero, where the server begins.
    try clock.write(try owner.store.openSpace(vanilla.Time.id), 0);
    var setting = try difficulty(doc, data);
    setting.resources = owner.workspace.resources;
    try setting.checkpoint(try owner.store.openSpace(vanilla.Difficulty.id));
    const clear = try fields.optionalInt(doc, data, "clearWeatherTime", 0);
    const rain = try fields.optionalInt(doc, data, "rainTime", 0);
    const thunder = try fields.optionalInt(doc, data, "thunderTime", 0);
    if (clear < 0 or rain < 0 or thunder < 0) return error.InvalidWeather;
    var weather: vanilla.Weather = .{
        .weather_cycle = try rule(doc, data, "doWeatherCycle"),
        .clear_ticks = std.math.cast(i32, clear) orelse return error.InvalidWeather,
        .rain_ticks = std.math.cast(i32, rain) orelse return error.InvalidWeather,
        .thunder_ticks = std.math.cast(i32, thunder) orelse return error.InvalidWeather,
        .raining = try fields.optionalInt(doc, data, "raining", 0) != 0,
        .thundering = try fields.optionalInt(doc, data, "thundering", 0) != 0,
        .resources = owner.workspace.resources,
    };
    weather.rain_level = if (weather.raining) 1 else 0;
    weather.thunder_level = if (weather.thundering) 1 else 0;
    try weather.write(try owner.store.openSpace(vanilla.Weather.id), 0);
    try vanilla.WorldBorder.save(try owner.store.openSpace(vanilla.WorldBorder.id), owner.workspace.resources, try border(doc, data));
}

/// A number level.dat may hold as any numeric tag, as Dynamic.asDouble reads it.
fn numberOr(doc: nbt.Document, data: nbt.Node, name: []const u8, default: f64) !f64 {
    const value = data.childNamed(doc.nodes, name) orelse return default;
    return switch (value.tag) {
        .float, .double => try fields.number(value),
        else => @floatFromInt(try fields.integer(value)),
    };
}

/// WorldBorder.Settings.read: its center held within the largest radius, and the time a moving
/// border has left, kept in milliseconds, in ticks.
fn border(doc: nbt.Document, data: nbt.Node) !vanilla.WorldBorder.Settings {
    const radius = vanilla.world_border.max_radius;
    const size = try numberOr(doc, data, "BorderSize", vanilla.world_border.max_size);
    const milliseconds = try fields.optionalInt(doc, data, "BorderSizeLerpTime", 0);
    const remaining = @divTrunc(@max(milliseconds, 0), 50);
    const warning_blocks = try numberOr(doc, data, "BorderWarningBlocks", 5);
    const warning_time = try numberOr(doc, data, "BorderWarningTime", 15);
    return .{
        .center_x = std.math.clamp(try numberOr(doc, data, "BorderCenterX", 0), -radius, radius),
        .center_z = std.math.clamp(try numberOr(doc, data, "BorderCenterZ", 0), -radius, radius),
        .size = size,
        .damage_per_block = try numberOr(doc, data, "BorderDamagePerBlock", 0.2),
        .safe_zone = try numberOr(doc, data, "BorderSafeZone", 5),
        .warning_blocks = std.math.lossyCast(i32, warning_blocks),
        .warning_time = std.math.lossyCast(i32, warning_time),
        .target = if (remaining > 0) try numberOr(doc, data, "BorderSizeLerpTarget", size) else size,
        .remaining = remaining,
    };
}

/// The difficulty as level.dat keeps it: from 26.1 by name in difficulty_settings, before then as
/// LevelSettings.parse reads Difficulty, normal when missing and wrapped by id, and
/// DifficultyLocked.
fn difficulty(doc: nbt.Document, data: nbt.Node) !vanilla.Difficulty {
    if (data.childNamed(doc.nodes, "difficulty_settings")) |settings| {
        const name = try (settings.childNamed(doc.nodes, "difficulty") orelse return error.InvalidDifficulty).string();
        const level = std.meta.stringToEnum(vanilla.difficulty.Level, name) orelse return error.InvalidDifficulty;
        return .{ .level = level, .locked = try fields.optionalInt(doc, settings, "locked", 0) != 0 };
    }
    const id = try fields.optionalInt(doc, data, "Difficulty", 2);
    return .{ .level = @fromBackingInt(@intCast(@as(u2, @truncate(@as(u8, @bitCast(@as(i8, @truncate(id)))))))), .locked = try fields.optionalInt(doc, data, "DifficultyLocked", 0) != 0 };
}

const Layout = enum { compound, keys, none };

/// A level.dat's Data with its spawn in one layout, parsed into `nodes`.
fn levelData(bytes: []u8, nodes: []nbt.Node, layout: Layout) !struct { nbt.Document, nbt.Node } {
    var frames: [8]nbt.WriteFrame = undefined;
    var writer = nbt.Writer.init(bytes, &frames);
    try writer.beginNamedCompound("");
    try writer.beginNamedCompound("Data");
    try writer.putLong("Time", 90000);
    switch (layout) {
        .compound => {
            try writer.beginNamedCompound("spawn");
            try writer.putIntArray("pos", &.{ 16, 64, 80 });
            try writer.putFloat("yaw", 37.5);
            try writer.putFloat("pitch", 0);
            try writer.putString("dimension", "minecraft:overworld");
            try writer.endCompound();
        },
        .keys => {
            try writer.putInt("SpawnX", -123);
            try writer.putInt("SpawnY", 72);
            try writer.putInt("SpawnZ", 456);
            try writer.putFloat("SpawnAngle", 12.5);
            try writer.beginNamedCompound("GameRules");
            try writer.putString("spawnRadius", "7");
            try writer.endCompound();
        },
        .none => {},
    }
    try writer.endCompound();
    try writer.endCompound();
    var stack: [16]nbt.Frame = undefined;
    const doc = try nbt.scan_named(try writer.finish(), nodes, &stack);
    return .{ doc, doc.childNamed("Data").? };
}

test "the spawn is read from level.dat as 26.x and as 1.21.x keep it, and none is refused" {
    var bytes: [1024]u8 = undefined;
    var nodes: [64]nbt.Node = undefined;

    const compound, const compound_data = try levelData(&bytes, &nodes, .compound);
    const placed = try spawn(compound, compound_data, 3);
    try std.testing.expectEqualStrings("minecraft:overworld", placed.dimension);
    try std.testing.expectEqualDeep(vanilla.Spawn.Definition{ .position = .{ .x = 16, .y = 64, .z = 80 }, .angle = 37.5, .radius = 3 }, placed.definition);
    // No respawn radius rule anywhere is vanilla's default.
    try std.testing.expectEqual(@as(i32, 10), (try spawn(compound, compound_data, null)).definition.radius);

    const keys, const keys_data = try levelData(&bytes, &nodes, .keys);
    const old = try spawn(keys, keys_data, null);
    try std.testing.expectEqualStrings("minecraft:overworld", old.dimension);
    try std.testing.expectEqualDeep(vanilla.Spawn.Definition{ .position = .{ .x = -123, .y = 72, .z = 456 }, .angle = 12.5, .radius = 7 }, old.definition);
    // The game rules file is the newer place for the rule, and wins.
    try std.testing.expectEqual(@as(i32, 0), (try spawn(keys, keys_data, 0)).definition.radius);

    const none, const none_data = try levelData(&bytes, &nodes, .none);
    try std.testing.expectError(error.MissingSpawn, spawn(none, none_data, null));
}

test "the respawn radius is read from the game rules file, and none where it is unset" {
    var bytes: [256]u8 = undefined;
    var frames: [8]nbt.WriteFrame = undefined;
    var nodes: [16]nbt.Node = undefined;
    var stack: [8]nbt.Frame = undefined;
    for ([_]?i32{ 4, null }) |radius| {
        var writer = nbt.Writer.init(&bytes, &frames);
        try writer.beginNamedCompound("");
        try writer.beginNamedCompound("data");
        try writer.putByte("minecraft:keep_inventory", 0);
        if (radius) |value| try writer.putInt("minecraft:respawn_radius", value);
        try writer.endCompound();
        try writer.endCompound();
        try std.testing.expectEqual(radius, try respawnRadius(try nbt.scan_named(try writer.finish(), &nodes, &stack)));
    }
}
