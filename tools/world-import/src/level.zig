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

/// What 26.x worlds keep in files of their own rather than in level.dat, read out of each file
/// before the next is loaded, as the reader loads every file into the same buffers. Each is none
/// where the world has no such file, as a 1.21.x world has none, which keeps them in level.dat.
pub const Separate = struct {
    /// data/minecraft/game_rules.dat
    rules: ?Rules = null,
    /// data/minecraft/world_clocks.dat
    clock: ?Clock = null,
    /// data/minecraft/weather.dat
    weather: ?Weather = null,
    /// dimensions/minecraft/overworld/data/minecraft/world_border.dat
    border: ?vanilla.WorldBorder.Settings = null,
};

/// The game rules the import carries, each none where the world leaves it unset.
pub const Rules = struct { respawn_radius: ?i32 = null, advance_time: ?bool = null, advance_weather: ?bool = null };

/// The overworld's clock, as ClockState.CODEC writes it, which keeps the day time.
pub const Clock = struct { total_ticks: i64, paused: bool };

/// The weather's countdowns, in ticks, and whether it rains and thunders.
pub const Weather = struct { clear: i64, rain: i64, thunder: i64, raining: bool, thundering: bool };

fn separateData(doc: nbt.Document) !nbt.Node {
    return doc.childNamed("data") orelse error.InvalidLevelData;
}

/// The rules of data/minecraft/game_rules.dat, kept by their names.
pub fn readRules(doc: nbt.Document) !Rules {
    const data = try separateData(doc);
    var found: Rules = .{};
    if (data.childNamed(doc.nodes, "minecraft:respawn_radius")) |value| found.respawn_radius = std.math.cast(i32, try fields.integer(value)) orelse return error.InvalidGameRule;
    if (data.childNamed(doc.nodes, "minecraft:advance_time")) |value| found.advance_time = try fields.integer(value) != 0;
    if (data.childNamed(doc.nodes, "minecraft:advance_weather")) |value| found.advance_weather = try fields.integer(value) != 0;
    return found;
}

/// The overworld's clock in data/minecraft/world_clocks.dat. A clock running at another rate than
/// the day's is refused, as the server keeps the day time alone.
pub fn readClock(doc: nbt.Document) !Clock {
    const overworld = try fields.field(doc, try separateData(doc), "minecraft:overworld");
    if (try fields.optionalFloat(doc, overworld, "rate", 1) != 1) return error.UnsupportedClockRate;
    return .{
        .total_ticks = try fields.integer(try fields.field(doc, overworld, "total_ticks")),
        .paused = try fields.optionalInt(doc, overworld, "paused", 0) != 0,
    };
}

/// The weather in data/minecraft/weather.dat.
pub fn readWeather(doc: nbt.Document) !Weather {
    const data = try separateData(doc);
    return .{
        .clear = try fields.optionalInt(doc, data, "clear_weather_time", 0),
        .rain = try fields.optionalInt(doc, data, "rain_time", 0),
        .thunder = try fields.optionalInt(doc, data, "thunder_time", 0),
        .raining = try fields.optionalInt(doc, data, "raining", 0) != 0,
        .thundering = try fields.optionalInt(doc, data, "thundering", 0) != 0,
    };
}

/// The overworld's border in its world_border.dat, as WorldBorder.Settings.CODEC writes it, every
/// field required: its time left to move in ticks, and its warning time in ticks, which the server
/// keeps in seconds.
pub fn readWorldBorder(doc: nbt.Document) !vanilla.WorldBorder.Settings {
    const data = try separateData(doc);
    const radius = vanilla.world_border.max_radius;
    const remaining = try fields.integer(try fields.field(doc, data, "lerp_time"));
    const size = try fields.number(try fields.field(doc, data, "size"));
    return .{
        .center_x = std.math.clamp(try fields.number(try fields.field(doc, data, "center_x")), -radius, radius),
        .center_z = std.math.clamp(try fields.number(try fields.field(doc, data, "center_z")), -radius, radius),
        .size = size,
        .damage_per_block = try fields.number(try fields.field(doc, data, "damage_per_block")),
        .safe_zone = try fields.number(try fields.field(doc, data, "safe_zone")),
        .warning_blocks = std.math.cast(i32, try fields.integer(try fields.field(doc, data, "warning_blocks"))) orelse return error.InvalidWorldBorder,
        .warning_time = std.math.cast(i32, @divTrunc(try fields.integer(try fields.field(doc, data, "warning_time")), 20)) orelse return error.InvalidWorldBorder,
        .target = if (remaining > 0) try fields.number(try fields.field(doc, data, "lerp_target")) else size,
        .remaining = @max(remaining, 0),
    };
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

/// The world's state as the import keeps it: from the 26.x files where the world has them, else
/// from level.dat as 1.21.x kept it.
const State = struct {
    game_time: i64,
    day_time: i64,
    daylight_cycle: bool,
    weather_cycle: bool,
    weather: Weather,
    border: vanilla.WorldBorder.Settings,
};

/// The day time is the overworld clock's, or DayTime, which PrimaryLevelData.parse reads as the
/// game time where it is missing. The day advances where the advance_time rule allows and the
/// clock is not paused, or where doDaylightCycle allows, and the weather likewise.
fn state(doc: nbt.Document, data: nbt.Node, separate: Separate) !State {
    const game_time = try fields.optionalInt(doc, data, "Time", 0);
    const advance_time = if (separate.rules) |found| found.advance_time orelse true else try rule(doc, data, "doDaylightCycle");
    return .{
        .game_time = game_time,
        .day_time = if (separate.clock) |found| found.total_ticks else try fields.optionalInt(doc, data, "DayTime", game_time),
        .daylight_cycle = advance_time and !(if (separate.clock) |found| found.paused else false),
        .weather_cycle = if (separate.rules) |found| found.advance_weather orelse true else try rule(doc, data, "doWeatherCycle"),
        .weather = separate.weather orelse .{
            .clear = try fields.optionalInt(doc, data, "clearWeatherTime", 0),
            .rain = try fields.optionalInt(doc, data, "rainTime", 0),
            .thunder = try fields.optionalInt(doc, data, "thunderTime", 0),
            .raining = try fields.optionalInt(doc, data, "raining", 0) != 0,
            .thundering = try fields.optionalInt(doc, data, "thundering", 0) != 0,
        },
        .border = separate.border orelse try border(doc, data),
    };
}

pub fn read(owner: *world_import.Import, doc: nbt.Document, data: nbt.Node, separate: Separate) !void {
    const placed = try spawn(doc, data, if (separate.rules) |found| found.respawn_radius else null);
    const world = owner.worlds.find(placed.dimension) orelse return error.InvalidSpawn;
    try owner.spawn.set(world.id, placed.definition);
    const saved = try state(doc, data, separate);
    var time: vanilla.Time = .{ .game_time = saved.game_time, .day_time = saved.day_time, .daylight_cycle = saved.daylight_cycle, .resources = owner.workspace.resources };
    // The import commits as of tick zero, where the server begins.
    try time.write(try owner.store.openSpace(vanilla.Time.id), 0);
    var setting = try difficulty(doc, data);
    setting.resources = owner.workspace.resources;
    try setting.checkpoint(try owner.store.openSpace(vanilla.Difficulty.id));
    const countdowns = saved.weather;
    if (countdowns.clear < 0 or countdowns.rain < 0 or countdowns.thunder < 0) return error.InvalidWeather;
    var sky: vanilla.Weather = .{
        .weather_cycle = saved.weather_cycle,
        .clear_ticks = std.math.cast(i32, countdowns.clear) orelse return error.InvalidWeather,
        .rain_ticks = std.math.cast(i32, countdowns.rain) orelse return error.InvalidWeather,
        .thunder_ticks = std.math.cast(i32, countdowns.thunder) orelse return error.InvalidWeather,
        .raining = countdowns.raining,
        .thundering = countdowns.thundering,
        .resources = owner.workspace.resources,
    };
    sky.rain_level = if (sky.raining) 1 else 0;
    sky.thunder_level = if (sky.thundering) 1 else 0;
    try sky.write(try owner.store.openSpace(vanilla.Weather.id), 0);
    try vanilla.WorldBorder.save(try owner.store.openSpace(vanilla.WorldBorder.id), owner.workspace.resources, saved.border);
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
            try writer.putLong("DayTime", 12345);
            try writer.putInt("rainTime", 6000);
            try writer.putInt("thunderTime", 8000);
            try writer.putByte("raining", 1);
            try writer.putDouble("BorderSize", 64);
            try writer.beginNamedCompound("GameRules");
            try writer.putString("spawnRadius", "7");
            try writer.putString("doDaylightCycle", "false");
            try writer.putString("doWeatherCycle", "false");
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

/// A 26.x file of its own: its fields in a `data` compound, as SavedData writes them.
fn separateFile(bytes: []u8, nodes: []nbt.Node, body: *const fn (*nbt.Writer) nbt.Error!void) !nbt.Document {
    var frames: [8]nbt.WriteFrame = undefined;
    var writer = nbt.Writer.init(bytes, &frames);
    try writer.beginNamedCompound("");
    try writer.beginNamedCompound("data");
    try body(&writer);
    try writer.endCompound();
    try writer.putInt("DataVersion", 5023);
    try writer.endCompound();
    var stack: [8]nbt.Frame = undefined;
    return nbt.scan_named(try writer.finish(), nodes, &stack);
}

const files = struct {
    fn rules(writer: *nbt.Writer) nbt.Error!void {
        try writer.putByte("minecraft:keep_inventory", 0);
        try writer.putInt("minecraft:respawn_radius", 4);
        try writer.putByte("minecraft:advance_time", 0);
    }
    fn noRules(writer: *nbt.Writer) nbt.Error!void {
        try writer.putByte("minecraft:keep_inventory", 0);
    }
    fn clock(writer: *nbt.Writer) nbt.Error!void {
        try writer.beginNamedCompound("minecraft:overworld");
        try writer.putLong("total_ticks", 30000);
        try writer.putByte("paused", 1);
        try writer.endCompound();
        try writer.beginNamedCompound("minecraft:the_end");
        try writer.putLong("total_ticks", 7);
        try writer.endCompound();
    }
    fn fastClock(writer: *nbt.Writer) nbt.Error!void {
        try writer.beginNamedCompound("minecraft:overworld");
        try writer.putLong("total_ticks", 30000);
        try writer.putFloat("rate", 2);
        try writer.endCompound();
    }
    fn weather(writer: *nbt.Writer) nbt.Error!void {
        try writer.putInt("rain_time", 125000);
        try writer.putByte("raining", 1);
        try writer.putByte("thundering", 0);
        try writer.putInt("thunder_time", 20000);
        try writer.putInt("clear_weather_time", 0);
    }
    fn worldBorder(writer: *nbt.Writer) nbt.Error!void {
        try writer.putDouble("center_x", 100.5);
        try writer.putDouble("center_z", 300);
        try writer.putDouble("damage_per_block", 0.5);
        try writer.putInt("warning_time", 300);
        try writer.putDouble("size", 512);
        try writer.putDouble("safe_zone", 5);
        try writer.putInt("warning_blocks", 8);
        try writer.putDouble("lerp_target", 256);
        try writer.putLong("lerp_time", 40);
    }
};

test "the 26.x files of game rules, clocks, weather and border are read as vanilla writes them" {
    var bytes: [1024]u8 = undefined;
    var nodes: [64]nbt.Node = undefined;
    try std.testing.expectEqualDeep(Rules{ .respawn_radius = 4, .advance_time = false }, try readRules(try separateFile(&bytes, &nodes, files.rules)));
    try std.testing.expectEqualDeep(Rules{}, try readRules(try separateFile(&bytes, &nodes, files.noRules)));
    try std.testing.expectEqualDeep(Clock{ .total_ticks = 30000, .paused = true }, try readClock(try separateFile(&bytes, &nodes, files.clock)));
    try std.testing.expectError(error.UnsupportedClockRate, readClock(try separateFile(&bytes, &nodes, files.fastClock)));
    try std.testing.expectEqualDeep(Weather{ .clear = 0, .rain = 125000, .thunder = 20000, .raining = true, .thundering = false }, try readWeather(try separateFile(&bytes, &nodes, files.weather)));
    try std.testing.expectEqualDeep(vanilla.WorldBorder.Settings{
        .center_x = 100.5,
        .center_z = 300,
        .size = 512,
        .damage_per_block = 0.5,
        .safe_zone = 5,
        .warning_time = 15,
        .warning_blocks = 8,
        .target = 256,
        .remaining = 40,
    }, try readWorldBorder(try separateFile(&bytes, &nodes, files.worldBorder)));
    // A border missing a field the codec requires is refused, not given vanilla's defaults.
    try std.testing.expectError(error.MissingNbtField, readWorldBorder(try separateFile(&bytes, &nodes, files.weather)));
}

test "the day, weather and border come from the 26.x files where a world has them, else level.dat" {
    var bytes: [1024]u8 = undefined;
    var nodes: [64]nbt.Node = undefined;
    const settings: vanilla.WorldBorder.Settings = .{ .size = 512 };
    const separate: Separate = .{
        .rules = .{ .advance_weather = false },
        .clock = .{ .total_ticks = 30000, .paused = false },
        .weather = .{ .clear = 0, .rain = 5, .thunder = 6, .raining = true, .thundering = true },
        .border = settings,
    };
    const compound, const compound_data = try levelData(&bytes, &nodes, .compound);
    const new = try state(compound, compound_data, separate);
    try std.testing.expectEqual(@as(i64, 90000), new.game_time);
    try std.testing.expectEqual(@as(i64, 30000), new.day_time);
    try std.testing.expect(new.daylight_cycle and !new.weather_cycle);
    try std.testing.expectEqualDeep(separate.weather.?, new.weather);
    try std.testing.expectEqualDeep(settings, new.border);
    // A paused clock stops the day as the rule does.
    var paused = separate;
    paused.clock.?.paused = true;
    try std.testing.expect(!(try state(compound, compound_data, paused)).daylight_cycle);
    // Without DayTime the day is the game time, as PrimaryLevelData.parse reads it.
    try std.testing.expectEqual(@as(i64, 90000), (try state(compound, compound_data, .{})).day_time);

    const keys, const keys_data = try levelData(&bytes, &nodes, .keys);
    const old = try state(keys, keys_data, .{});
    try std.testing.expectEqual(@as(i64, 12345), old.day_time);
    try std.testing.expect(!old.daylight_cycle and !old.weather_cycle);
    try std.testing.expectEqualDeep(Weather{ .clear = 0, .rain = 6000, .thunder = 8000, .raining = true, .thundering = false }, old.weather);
    try std.testing.expectEqual(@as(f64, 64), old.border.size);
}
