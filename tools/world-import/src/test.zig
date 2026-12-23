const std = @import("std");
const nbt = @import("nbt");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Players = @import("players").players.Players;
const game_data = @import("game_data");
const inventories = @import("inventories");
const entity_store = @import("entities");
const records = @import("records");
const chunks = @import("chunks");
const main = @import("main.zig");
const importer = @import("import.zig");

const player_uuid: u128 = 0xfedcba98765432108000123456789abc;

fn uuid(writer: *nbt.Writer, name: []const u8, value: u128) !void {
    var words: [4]i32 = undefined;
    for (&words, 0..) |*word, index| word.* = @bitCast(@as(u32, @truncate(value >> @intCast((3 - index) * 32))));
    try writer.putIntArray(name, &words);
}

fn vector(writer: *nbt.Writer, name: []const u8, values: [3]f64) !void {
    try writer.beginNamedList(name, .double, 3);
    for (values) |value| try writer.putDoubleElement(value);
    try writer.endList();
}

fn item(writer: *nbt.Writer, slot: ?i8, name: []const u8, count: i32) !void {
    if (slot) |value| try writer.putByte("Slot", value);
    try writer.putString("id", name);
    try writer.putInt("count", count);
}

fn region(directory: std.Io.Dir, io: std.Io, name: []const u8, x: i32, z: i32, bytes: []const u8) !void {
    const file = try directory.createFile(io, name, .{ .read = true, .truncate = false });
    defer file.close(io);
    var size = (try file.stat(io)).size;
    if (size == 0) {
        const header: [8192]u8 = @splat(0);
        try file.writePositionalAll(io, &header, 0);
        size = header.len;
    }
    const sectors = (bytes.len + 5 + 4095) / 4096;
    try file.setLength(io, size + sectors * 4096);
    var location: [4]u8 = undefined;
    std.mem.writeInt(u32, &location, @intCast(size / 4096 * 256 + sectors), .big);
    try file.writePositionalAll(io, &location, @as(u64, @intCast(@mod(x, 32) + @mod(z, 32) * 32)) * 4);
    var header: [5]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @intCast(bytes.len + 1), .big);
    header[4] = 3;
    try file.writePositionalAll(io, &header, size);
    try file.writePositionalAll(io, bytes, size + 5);
}

const Column = enum { chest, furnace, campfire, sign };

fn pendingTick(writer: *nbt.Writer, id: []const u8, at: [3]i32, delay: i32, priority: i32) !void {
    try writer.beginCompoundElement();
    try writer.putString("i", id);
    try writer.putInt("x", at[0]);
    try writer.putInt("y", at[1]);
    try writer.putInt("z", at[2]);
    try writer.putInt("t", delay);
    try writer.putInt("p", priority);
    try writer.endCompound();
}

fn terrain(directory: std.Io.Dir, io: std.Io, path: []const u8, kind: Column) !void {
    const furnace = kind == .furnace;
    const campfire = kind == .campfire;
    var bytes: [8192]u8 = undefined;
    var frames: [32]nbt.WriteFrame = undefined;
    var writer = nbt.Writer.init(&bytes, &frames);
    const x: i32 = switch (kind) {
        .chest => -1,
        .furnace => -2,
        .campfire => -3,
        .sign => -4,
    };
    try writer.beginNamedCompound("");
    try writer.putInt("DataVersion", 4440);
    try writer.putInt("xPos", x);
    try writer.putInt("zPos", -1);
    try writer.putString("Status", "minecraft:full");
    // Time players spent near it, which the furnace chunk has none of.
    if (kind == .chest) try writer.putLong("InhabitedTime", 4200);
    // Ticks pending when it was saved: leaves that were to decay, water still flowing in, and
    // lava overdue.
    if (furnace) {
        try writer.beginNamedList("block_ticks", .compound, 1);
        try pendingTick(&writer, "minecraft:oak_leaves", .{ -29, 70, -12 }, 1, 0);
        try writer.endList();
        try writer.beginNamedList("fluid_ticks", .compound, 2);
        try pendingTick(&writer, "minecraft:water", .{ -30, 64, -10 }, 3, 0);
        try pendingTick(&writer, "minecraft:flowing_lava", .{ -31, 63, -2 }, -2, 1);
        try writer.endList();
    }
    try writer.beginNamedList("sections", .compound, 1);
    try writer.beginCompoundElement();
    try writer.putByte("Y", 4);
    try writer.beginNamedCompound("block_states");
    try writer.beginNamedList("palette", .compound, 1);
    try writer.beginCompoundElement();
    try writer.putString("Name", switch (kind) {
        .chest => "minecraft:chest",
        .furnace => "minecraft:furnace",
        .campfire => "minecraft:soul_campfire",
        .sign => "minecraft:oak_sign",
    });
    try writer.beginNamedCompound("Properties");
    if (kind != .sign) try writer.putString("facing", "north");
    if (kind == .sign) {
        try writer.putString("rotation", "4");
        try writer.putString("waterlogged", "false");
    } else if (campfire) {
        try writer.putString("lit", "true");
        try writer.putString("signal_fire", "false");
        try writer.putString("waterlogged", "false");
    } else if (furnace) try writer.putString("lit", "true") else {
        try writer.putString("waterlogged", "false");
        try writer.putString("type", "single");
    }
    try writer.endCompound();
    try writer.endCompound();
    try writer.endList();
    try writer.endCompound();
    try writer.beginNamedCompound("biomes");
    try writer.beginNamedList("palette", .string, 2);
    try writer.putStringElement("minecraft:desert");
    try writer.putStringElement("minecraft:forest");
    try writer.endList();
    const biome_indices: [1]i64 = .{@bitCast(@as(u64, 0xaaaaaaaaaaaaaaaa))};
    try writer.putLongArray("data", &biome_indices);
    try writer.endCompound();
    try writer.endCompound();
    try writer.endList();
    try writer.beginNamedList("block_entities", .compound, 1);
    try writer.beginCompoundElement();
    try writer.putString("id", switch (kind) {
        .chest => "minecraft:chest",
        .furnace => "minecraft:furnace",
        .campfire => "minecraft:campfire",
        .sign => "minecraft:sign",
    });
    try writer.putInt("x", x * 16);
    try writer.putInt("y", 64);
    try writer.putInt("z", -16);
    if (kind == .sign) {
        // A string and a styled line, which vanilla saves as a list of compounds, the string
        // wrapped.
        try writer.beginNamedCompound("front_text");
        try writer.beginNamedList("messages", .compound, 4);
        try writer.beginCompoundElement();
        try writer.putString("", "hi");
        try writer.endCompound();
        try writer.beginCompoundElement();
        try writer.putString("text", "go");
        try writer.putString("color", "red");
        try writer.endCompound();
        for (0..2) |_| {
            try writer.beginCompoundElement();
            try writer.putString("", "");
            try writer.endCompound();
        }
        try writer.endList();
        try writer.putString("color", "blue");
        try writer.putByte("has_glowing_text", 1);
        try writer.endCompound();
        try writer.putByte("is_waxed", 1);
    } else {
        try writer.beginNamedList("Items", .compound, 1);
        try writer.beginCompoundElement();
        try item(&writer, if (campfire) 2 else 0, switch (kind) {
            .chest => "minecraft:bread",
            .furnace => "minecraft:iron_ore",
            .campfire => "minecraft:mutton",
            .sign => unreachable,
        }, if (campfire) 1 else 3);
        try writer.endCompound();
        try writer.endList();
    }
    if (furnace) {
        try writer.putShort("lit_time_remaining", 80);
        try writer.putShort("lit_total_time", 1600);
        try writer.putShort("cooking_time_spent", 50);
        try writer.putShort("cooking_total_time", 200);
        try writer.beginNamedCompound("RecipesUsed");
        try writer.putInt("minecraft:iron_ingot_from_smelting_iron_ore", 2);
        try writer.endCompound();
    }
    if (campfire) {
        // The third slot holds the food, the first counted down after its own was cooked.
        try writer.putIntArray("CookingTimes", &.{ 600, 0, 250, 0 });
        try writer.putIntArray("CookingTotalTimes", &.{ 600, 0, 600, 0 });
    }
    try writer.endCompound();
    try writer.endList();
    try writer.endCompound();
    try region(directory, io, path, x, -1, try writer.finish());
}

fn player(directory: std.Io.Dir, io: std.Io, unsupported: bool) !void {
    var bytes: [8192]u8 = undefined;
    var frames: [32]nbt.WriteFrame = undefined;
    var writer = nbt.Writer.init(&bytes, &frames);
    try writer.beginNamedCompound("");
    try uuid(&writer, "UUID", player_uuid);
    try writer.putString("Dimension", "minecraft:overworld");
    try vector(&writer, "Pos", .{ -15.5, 65, -15.5 });
    try writer.beginNamedList("Rotation", .float, 2);
    try writer.putFloatElement(30);
    try writer.putFloatElement(-15);
    try writer.endList();
    try writer.putInt("playerGameType", 1);
    try writer.putInt("SelectedItemSlot", 6);
    try writer.beginNamedCompound("abilities");
    try writer.putByte("flying", 1);
    try writer.endCompound();
    try writer.putFloat("Health", 18);
    try writer.putInt("XpLevel", 5);
    try writer.putFloat("XpP", 0.25);
    try writer.putInt("XpTotal", 60);
    try writer.beginNamedList("Inventory", .compound, 3);
    try writer.beginCompoundElement();
    try item(&writer, 0, "minecraft:bread", 3);
    try writer.endCompound();
    try writer.beginCompoundElement();
    try item(&writer, 100, "minecraft:diamond_boots", 1);
    try writer.beginNamedCompound("components");
    try writer.putInt("minecraft:damage", 7);
    try writer.beginNamedCompound("minecraft:enchantments");
    try writer.putInt("minecraft:mending", 1);
    try writer.endCompound();
    if (unsupported) {
        try writer.beginNamedCompound("minecraft:stored_enchantments");
        try writer.putInt("minecraft:mending", 1);
        try writer.endCompound();
    }
    try writer.beginNamedCompound("minecraft:custom_data");
    try writer.putLong("signed", -9007199254740993);
    try writer.putByteArray("bytes", &.{ 255, 0, 17 });
    try writer.endCompound();
    try writer.endCompound();
    try writer.endCompound();
    try writer.beginCompoundElement();
    try item(&writer, @bitCast(@as(u8, 150)), "minecraft:shield", 1);
    try writer.endCompound();
    try writer.endList();
    try writer.beginNamedCompound("recipeBook");
    try writer.putByte("isGuiOpen", 1);
    try writer.putByte("isFurnaceFilteringCraftable", 1);
    try writer.beginNamedList("recipes", .string, 1);
    try writer.putStringElement("minecraft:oak_planks");
    try writer.endList();
    try writer.beginNamedList("toBeDisplayed", .string, 1);
    try writer.putStringElement("minecraft:oak_planks");
    try writer.endList();
    try writer.endCompound();
    try writer.endCompound();
    var compressed = try std.Io.Writer.Allocating.initCapacity(std.testing.allocator, 65536);
    defer compressed.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&compressed.writer, &window, .gzip, .default);
    try compressor.writer.writeAll(try writer.finish());
    try compressor.finish();
    try directory.writeFile(io, .{ .sub_path = "source/playerdata/fedcba98-7654-3210-8000-123456789abc.dat", .data = compressed.written() });
}

fn level(directory: std.Io.Dir, io: std.Io) !void {
    var bytes: [8192]u8 = undefined;
    var frames: [32]nbt.WriteFrame = undefined;
    var writer = nbt.Writer.init(&bytes, &frames);
    try writer.beginNamedCompound("");
    try writer.beginNamedCompound("Data");
    try writer.putLong("Time", 90000);
    try writer.putLong("DayTime", 12345);
    try writer.putByte("Difficulty", 3);
    try writer.putByte("DifficultyLocked", 1);
    try writer.putInt("SpawnX", -123);
    try writer.putInt("SpawnY", 72);
    try writer.putInt("SpawnZ", 456);
    try writer.putFloat("SpawnAngle", 37.5);
    try writer.putInt("rainTime", 6000);
    try writer.putInt("thunderTime", 8000);
    try writer.putByte("raining", 1);
    // A border shrinking from 512 to 256, two seconds in, as level.dat keeps it.
    try writer.putDouble("BorderCenterX", 100.5);
    try writer.putDouble("BorderCenterZ", 300);
    try writer.putDouble("BorderSize", 512);
    try writer.putLong("BorderSizeLerpTime", 2010);
    try writer.putDouble("BorderSizeLerpTarget", 256);
    try writer.putDouble("BorderDamagePerBlock", 0.5);
    try writer.putDouble("BorderWarningBlocks", 8);
    try writer.beginNamedCompound("GameRules");
    try writer.putString("doDaylightCycle", "false");
    try writer.putString("doWeatherCycle", "false");
    try writer.putString("spawnRadius", "7");
    try writer.endCompound();
    try writer.endCompound();
    try writer.endCompound();
    var compressed = try std.Io.Writer.Allocating.initCapacity(std.testing.allocator, 65536);
    defer compressed.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&compressed.writer, &window, .gzip, .default);
    try compressor.writer.writeAll(try writer.finish());
    try compressor.finish();
    try directory.writeFile(io, .{ .sub_path = "source/level.dat", .data = compressed.written() });
}

fn entities(directory: std.Io.Dir, io: std.Io, unsupported: bool) !void {
    var bytes: [8192]u8 = undefined;
    var frames: [32]nbt.WriteFrame = undefined;
    var writer = nbt.Writer.init(&bytes, &frames);
    try writer.beginNamedCompound("");
    try writer.putInt("DataVersion", 4440);
    try writer.putIntArray("Position", &.{ -1, -1 });
    try writer.beginNamedList("Entities", .compound, if (unsupported) 6 else 5);
    for (0..2) |index| {
        try writer.beginCompoundElement();
        try writer.putString("id", if (index == 0) "minecraft:item" else "minecraft:experience_orb");
        try uuid(&writer, "UUID", 1000 + index);
        try vector(&writer, "Pos", .{ -15, 66, -15 });
        try vector(&writer, "Motion", .{ 0.1, 0.2, -0.1 });
        try writer.putShort("Age", 40);
        try writer.putShort("Health", 5);
        if (index == 0) {
            try writer.putShort("PickupDelay", 7);
            try uuid(&writer, "Owner", player_uuid);
            try writer.beginNamedCompound("Item");
            try item(&writer, null, "minecraft:bread", 3);
            try writer.endCompound();
        } else {
            try writer.putShort("Value", 7);
            try writer.putInt("Count", 2);
        }
        try writer.endCompound();
    }
    // A warm cow in love, a sheared red sheep, and a skeleton holding a bow it surely drops.
    for ([_][]const u8{ "minecraft:cow", "minecraft:sheep", "minecraft:skeleton" }, 0..) |name, index| {
        try writer.beginCompoundElement();
        try writer.putString("id", name);
        try uuid(&writer, "UUID", 2000 + index);
        try vector(&writer, "Pos", .{ -14.5, 66, -13.5 });
        try vector(&writer, "Motion", .{ 0, -0.0784, 0 });
        try writer.putFloat("Health", 8);
        try writer.putByte("OnGround", 1);
        switch (index) {
            0 => {
                try writer.putString("variant", "minecraft:warm");
                try writer.putInt("Age", -100);
                try writer.putInt("InLove", 50);
                try uuid(&writer, "LoveCause", player_uuid);
            },
            1 => {
                try writer.putByte("Color", 14);
                try writer.putByte("Sheared", 1);
            },
            else => {
                try writer.putByte("PersistenceRequired", 1);
                try writer.beginNamedCompound("equipment");
                try writer.beginNamedCompound("mainhand");
                try item(&writer, null, "minecraft:bow", 1);
                try writer.endCompound();
                try writer.endCompound();
                try writer.beginNamedCompound("drop_chances");
                try writer.putFloat("mainhand", 2);
                try writer.endCompound();
            },
        }
        try writer.endCompound();
    }
    if (unsupported) {
        try writer.beginCompoundElement();
        try writer.putString("id", "minecraft:pig");
        try writer.endCompound();
    }
    try writer.endList();
    try writer.endCompound();
    try region(directory, io, "source/entities/r.-1.-1.mca", -1, -1, try writer.finish());
}

fn fixture(directory: std.Io.Dir, io: std.Io, unsupported: bool) !void {
    try directory.createDirPath(io, "source/region");
    try directory.createDirPath(io, "source/entities");
    try directory.createDirPath(io, "source/playerdata");
    try directory.writeFile(io, .{ .sub_path = "source/entities/r.0.0.mca", .data = &.{} });
    try terrain(directory, io, "source/region/r.-1.-1.mca", .chest);
    try terrain(directory, io, "source/region/r.-1.-1.mca", .furnace);
    try terrain(directory, io, "source/region/r.-1.-1.mca", .campfire);
    try terrain(directory, io, "source/region/r.-1.-1.mca", .sign);
    try directory.createDirPath(io, "source/DIM-1/region");
    try directory.createDirPath(io, "source/DIM1/region");
    try terrain(directory, io, "source/DIM-1/region/r.-1.-1.mca", .chest);
    try terrain(directory, io, "source/DIM1/region/r.-1.-1.mca", .chest);
    try player(directory, io, false);
    try directory.createDirPath(io, "source/advancements");
    try directory.writeFile(io, .{
        .sub_path = "source/advancements/fedcba98-7654-3210-8000-123456789abc.json",
        .data =
        \\{"DataVersion":4440,"minecraft:recipes/building_blocks/oak_planks":{"criteria":{"has_logs":"2026-10-30 00:00:00 +0000","has_the_recipe":"2026-10-30 00:00:00 +0000"},"done":true}}
        ,
    });
    try level(directory, io);
    try entities(directory, io, unsupported);
}

test "Java world import reopens terrain players containers items and orbs through native storage" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try fixture(temporary.dir, io, false);
    var path_buffer: [4096]u8 = undefined;
    const path = path_buffer[0..try temporary.dir.realPath(io, &path_buffer)];
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const allocator = memory.allocator();
    const input = try std.fs.path.join(allocator, &.{ path, "source" });
    const output = try std.fs.path.join(allocator, &.{ path, "native" });
    const mapped = try main.offlineUuid(allocator, "ImportTest");
    const options: importer.Options = .{ .input = input, .output = output, .players = &.{.{ .original = player_uuid, .destination = mapped }} };
    try main.run(allocator, io, options);
    try std.testing.expectError(error.OutputAlreadyExists, main.run(allocator, io, options));
    var store = try lightning_rod.storage.Store.init(allocator, io, .{ .path = try std.fs.path.join(allocator, &.{ output, "world" }) });
    defer store.deinit();
    var metrics = try lightning_rod.metrics.Registry.init(allocator, io, .{ .enabled = false });
    defer metrics.deinit();
    var native = try importer.Import.init(allocator, io, options, &store, &metrics);
    const world = native.worlds.find("minecraft:overworld").?.id;
    try std.testing.expectEqualDeep(vanilla.Spawn.Definition{ .position = .{ .x = -123, .y = 72, .z = 456 }, .angle = 37.5, .radius = 7 }, try native.spawn.get(world));
    try std.testing.expectEqual(@as(u16, @intCast(game_data.registry.blockStateId("minecraft:chest[facing=north,type=single,waterlogged=false]").?)), try native.reader.getBlock(world, .{ .x = -16, .y = 64, .z = -16 }));
    {
        const section = try native.reader.acquire(.{ .world = world, .x = -1, .y = 4, .z = -1 });
        defer section.release();
        const biomes = section.biomes() orelse return error.MissingImportedBiomes;
        for (0..64) |index| try std.testing.expectEqual(@as(u16, @intCast(game_data.registry.biomeId(if (index % 2 == 0) "minecraft:desert" else "minecraft:forest").?)), biomes.get(@intCast(index)));
    }
    var key: [16]u8 = undefined;
    std.mem.writeInt(u128, &key, mapped, .little);
    var saved: [Players.saved_size]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, saved.len), try native.players.get(&key, &saved));
    const expected: Players.Player = .{ .position = .{ .x = -15.5, .y = 65, .z = -15.5 }, .rotation = .{ .yaw = 30, .pitch = -15 }, .world = world };
    try std.testing.expectEqualSlices(u8, &expected.encode(), &saved);
    var state_saved: [vanilla.PlayerStates.encoded_size]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, state_saved.len), try native.player_states.get(&key, &state_saved));
    const expected_state: vanilla.PlayerStates.State = .{ .health = 18, .gamemode = .creative, .selected_slot = 6, .flying = true };
    try std.testing.expectEqualSlices(u8, &expected_state.encode(), &state_saved);
    var points: [16]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 16), try native.player_states.get(&vanilla.PlayerStates.experienceKey(mapped), &points));
    const xp = try @TypeOf(expected_state.experience).decode(&points);
    try std.testing.expectEqual(@as(i32, 5), xp.level);
    try std.testing.expectEqual(@as(f32, 0.25), xp.progress);
    const digests = try allocator.create(lightning_rod.Digests);
    digests.* = .{};
    var at_start: lightning_rod.Inputs = .{};
    const clock = try vanilla.Time.init(allocator, .{}, .{ .storage = try store.openSpace(vanilla.Time.id), .record_workspaces = native.workspace, .inputs = &at_start, .digests = digests });
    try std.testing.expectEqual(@as(i64, 90000), clock.game_time);
    try std.testing.expectEqual(@as(i64, 12345), clock.day_time);
    try std.testing.expect(!clock.daylight_cycle);
    const weather = try vanilla.Weather.init(allocator, .{}, .{ .storage = try store.openSpace(vanilla.Weather.id), .record_workspaces = native.workspace, .inputs = &at_start, .digests = digests });
    try std.testing.expect(weather.raining and !weather.weather_cycle);
    try std.testing.expectEqual(@as(i32, 6000), weather.rain_ticks);
    var border_bytes: [128]u8 = undefined;
    const border_length = (try records.Value.init(try store.openSpace(vanilla.WorldBorder.id), native.workspace.resources).read(&border_bytes)).?;
    const border = try vanilla.WorldBorder.Settings.decode(border_bytes[0..border_length]);
    // The time left counts whole ticks.
    try std.testing.expectEqual(vanilla.WorldBorder.Settings{ .center_x = 100.5, .center_z = 300, .size = 512, .damage_per_block = 0.5, .warning_blocks = 8, .target = 256, .remaining = 40 }, border);
    var difficulty_bytes: [3]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, 3), try records.Value.init(try store.openSpace(vanilla.Difficulty.id), native.workspace.resources).read(&difficulty_bytes));
    try std.testing.expectEqualSlices(u8, &.{ 1, 3, 1 }, &difficulty_bytes);
    const inhabited_space = try store.openSpace(vanilla.LocalDifficulty.id);
    try std.testing.expectEqual(@as(?i64, 4200), try vanilla.LocalDifficulty.stored(inhabited_space, native.workspace.resources, .{ .world = world, .x = -1, .z = -1 }));
    try std.testing.expectEqual(@as(?i64, null), try vanilla.LocalDifficulty.stored(inhabited_space, native.workspace.resources, .{ .world = world, .x = -2, .z = -1 }));
    var book_key: [16]u8 = undefined;
    std.mem.writeInt(u128, &book_key, mapped, .big);
    var book_bytes: [4096]u8 = undefined;
    const book_length = (try native.recipes.get(&book_key, &book_bytes)).?;
    var book = std.Io.Reader.fixed(book_bytes[0..book_length]);
    try std.testing.expectEqualStrings("LRBOOK01", try book.take(8));
    try std.testing.expectEqual(@as(u8, 9), try book.takeByte());
    try std.testing.expectEqual(@as(u32, 1), try book.takeInt(u32, .big));
    var recipe_hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash("minecraft:oak_planks", &recipe_hash, .{});
    try std.testing.expectEqualSlices(u8, &recipe_hash, try book.take(32));
    try std.testing.expectEqual(@as(u8, 3), try book.takeByte());
    try std.testing.expectEqual(@as(u32, 2), try book.takeInt(u32, .big));
    for (0..2) |_| {
        const identity = try book.take(32);
        const known = for (native.content.book.unlocks.criteria) |criterion| {
            if (std.mem.eql(u8, identity, &criterion.identity)) break true;
        } else false;
        try std.testing.expect(known);
    }
    try std.testing.expectEqual(@as(u32, 1), try book.takeInt(u32, .big));
    std.crypto.hash.Blake3.hash("minecraft:recipes/building_blocks/oak_planks", &recipe_hash, .{});
    try std.testing.expectEqualSlices(u8, &recipe_hash, try book.take(32));
    try std.testing.expectEqual(book.end, book.seek);
    for ([_][]const u8{ "minecraft:the_nether", "minecraft:the_end" }) |name| {
        const dimension = native.worlds.find(name).?.id;
        try std.testing.expectEqual(@as(u16, @intCast(game_data.registry.blockStateId("minecraft:chest[facing=north,type=single,waterlogged=false]").?)), try native.reader.getBlock(dimension, .{ .x = -16, .y = 64, .z = -16 }));
    }
    const slots = [_]inventories.Slot{ .{ .owner = mapped, .index = 36 }, .{ .owner = mapped, .index = 8 }, .{ .owner = mapped, .index = 45 }, vanilla.Containers.slot(world, .{ .x = -16, .y = 64, .z = -16 }, 0) };
    var contents: [4]inventories.Contents = undefined;
    try native.inventories.getMany(&slots, &contents);
    try std.testing.expectEqual(@as(u16, 3), contents[0].stack.?.count);
    try std.testing.expectEqual(@as(u16, 3), contents[3].stack.?.count);
    const boots = try native.items.acquire(contents[1].stack.?);
    defer boots.release();
    try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId("minecraft:diamond_boots").?)), boots.view.kind);
    // Damage is the stack's, not the definition's.
    try std.testing.expectEqual(@as(inventories.Damage, @fromBackingInt(@intCast(7))), contents[1].stack.?.item.damage);
    try std.testing.expect(boots.view.value(.damage) == null);
    try std.testing.expectEqual(@as(u32, 1), try vanilla.Enchantments.level(boots.view, "minecraft:mending"));
    const custom = try vanilla.custom_data.Compound.init(boots.view.value(.custom_data).?);
    const signed = (try custom.get("signed")).?;
    try std.testing.expectEqual(@as(i64, -9007199254740993), std.mem.readInt(i64, signed.payload[0..8], .big));
    const furnace_key: vanilla.container_storage.Key = .{ .world = world, .position = .{ .x = -32, .y = 64, .z = -16 } };
    var furnace: [vanilla.furnace_state.encoded_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, furnace.len), try native.furnaces.states.get(&furnace_key.encode(), &furnace));
    const state = try vanilla.furnace_state.State.decode(&furnace);
    try std.testing.expectEqual(@as(u32, 50), state.cook);
    try std.testing.expectEqual(@as(u32, 80), state.burn_left);
    // The campfire keeps its food where it lay and what it had counted, the empty slots nothing.
    const campfire_key: vanilla.container_storage.Key = .{ .world = world, .position = .{ .x = -48, .y = 64, .z = -16 } };
    var campfire: [vanilla.campfire_state.encoded_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, campfire.len), try native.campfires.get(&campfire_key.encode(), &campfire));
    try std.testing.expectEqualDeep(vanilla.campfire_state.State{ .progress = .{ 0, 0, 250, 0 }, .time = .{ 0, 0, 600, 0 } }, try vanilla.campfire_state.State.decode(&campfire));
    const food = (try native.inventories.get(.{ .owner = campfire_key.owner(), .index = 2 })).stack.?;
    try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.itemId("minecraft:mutton").?)), try native.items.kind(food));
    // Clients see it lying there.
    var tag_bytes: [vanilla.campfire_state.data_max]u8 = undefined;
    var tag_values: [1]?[]const u8 = undefined;
    var tag_complete: [1]bool = undefined;
    var tag_read: records.PackedRead = .{ .bytes = &tag_bytes, .values = &tag_values, .complete = &tag_complete };
    try native.chunks.blockEntities(world, &.{campfire_key.position}, &tag_read);
    const mutton = .{ 10, 9, 0, 5 } ++ "Items" ++ .{ 10, 0, 0, 0, 1 } ++ .{ 1, 0, 4 } ++ "Slot" ++ .{2} ++ .{ 8, 0, 2 } ++ "id" ++ .{ 0, 16 } ++ "minecraft:mutton" ++ .{ 3, 0, 5 } ++ "count" ++ .{ 0, 0, 0, 1, 0, 0 };
    try std.testing.expectEqualSlices(u8, mutton, tag_values[0].?);
    // The sign is sent as written, its plain line unwrapped, and its back blank.
    const sign_bytes = try allocator.alloc(u8, vanilla.sign_text.data_max);
    var sign_read: records.PackedRead = .{ .bytes = sign_bytes, .values = &tag_values, .complete = &tag_complete };
    try native.chunks.blockEntities(world, &.{.{ .x = -64, .y = 64, .z = -16 }}, &sign_read);
    const sign = try vanilla.sign_text.Sign.decode(tag_values[0].?, try allocator.alloc(vanilla.sign_text.Frame, vanilla.sign_text.frames_max));
    try std.testing.expectEqualSlices(u8, "\x00\x02hi", sign.front.lines[0].payload);
    try std.testing.expectEqualSlices(u8, .{ 8, 0, 4 } ++ "text" ++ .{ 0, 2 } ++ "go" ++ .{ 8, 0, 5 } ++ "color" ++ .{ 0, 3 } ++ "red" ++ .{0}, sign.front.lines[1].payload);
    try std.testing.expect(sign.waxed and sign.front.glowing and sign.front.color == .blue and !sign.back.hasMessage());
    const dropped = try vanilla.ItemEntities.init(allocator, io, .{}, .{ .record_workspaces = native.workspace, .metrics = &metrics, .entities = native.entities, .inventories = native.inventories, .items = native.items, .worlds = native.worlds, .storage = try store.openSpace(vanilla.ItemEntities.id), .digests = digests });
    // The imported item comes into memory with its column, as near a player.
    try native.entities.columnsChanged(&.{.{ .world = world, .x = -1, .z = -1 }}, &.{});
    const metadata = try dropped.get(1);
    try std.testing.expectEqual(@as(?u128, mapped), metadata.owner);
    try std.testing.expectEqual(@as(u16, 7), metadata.pickup_delay);
    // The orb is kept as the orbs' store keeps it, under its column.
    var orb: vanilla.Experience.Kept.Record = undefined;
    const orb_column: entity_store.Column = .{ .world = world, .x = -1, .z = -1 };
    const orb_table = records.Table.init(try store.openSpace(vanilla.Experience.id), native.workspace.resources);
    try std.testing.expectEqual(@as(?usize, orb.rest.len), try orb_table.get(&entity_store.durable.key(0x30, orb_column, 2, .rest), &orb.rest));
    try std.testing.expectEqual(@as(?usize, orb.motion.len), try orb_table.get(&entity_store.durable.key(0x30, orb_column, 2, .motion), &orb.motion));
    const body = try entity_store.decode(orb.rest[0..entity_store.identity_bytes], orb.motion[0..entity_store.durable.Motion.bytes]);
    try std.testing.expectEqual(@as(u128, 1001), body.body.uuid);
    try std.testing.expectEqual(@as(u32, @intCast(game_data.registry.entityId("minecraft:experience_orb").?)), body.kind);
    // The mobs are kept as the mobs' store keeps them, under their column: a rest row's uuid from
    // its third byte and its first kin byte at 80.
    const mob_table = records.Table.init(try store.openSpace(vanilla.Mobs.id), native.workspace.resources);
    var warm: ?u8 = null;
    for (game_data.registry.named_registries) |named| {
        if (!std.mem.eql(u8, named.name, "minecraft:cow_variant")) continue;
        for (named.entries, 0..) |entry, index| if (std.mem.eql(u8, entry, "minecraft:warm")) {
            warm = @intCast(index);
        };
    }
    for ([_]u8{ warm.?, 14 | vanilla.SheepWool.sheared_bit, 0 }, 0..) |kin, index| {
        var record: [256]u8 = undefined;
        const mob_key = entity_store.durable.key(3, .{ .world = world, .x = -1, .z = -1 }, 3 + index, .rest);
        try std.testing.expect(try mob_table.get(&mob_key, &record) != null);
        try std.testing.expectEqual(@as(u128, 2000 + index), std.mem.readInt(u128, record[2..18], .little));
        try std.testing.expectEqual(kin, record[80]);
    }
    // The furnace column's pending ticks, blocks then fluids, the overdue one due at once, and their
    // kinds by name in the order first met.
    const tick_table = records.Table.init(try store.openSpace(vanilla.Ticks.id), native.workspace.resources);
    var tick_key: [12]u8 = undefined;
    std.mem.writeInt(u32, tick_key[0..4], world, .big);
    std.mem.writeInt(i32, tick_key[4..8], -2, .big);
    std.mem.writeInt(i32, tick_key[8..12], -1, .big);
    var tick_record: [17 + 3 * 24]u8 = undefined;
    try std.testing.expectEqual(@as(?usize, tick_record.len), try tick_table.get(&tick_key, &tick_record));
    try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, tick_record[13..17], .little));
    for ([_]u64{ 1, 3, 0 }, [_]u16{ 0, 1, 2 }, 0..) |trigger, kind, index| {
        const entry = tick_record[17 + index * 24 ..][0..24];
        try std.testing.expectEqual(kind, std.mem.readInt(u16, entry[5..7], .little));
        try std.testing.expectEqual(trigger, std.mem.readInt(u64, entry[8..16], .little));
    }
    try std.testing.expectEqual(@as(u8, 1), tick_record[17 + 2 * 24 + 7]);
    var names: [64]u8 = undefined;
    const names_length = (try tick_table.get("kinds", &names)).?;
    try std.testing.expectEqualSlices(u8, "\x10minecraft:leaves\x0fminecraft:water\x16minecraft:flowing_lava", names[0..names_length]);
    const bow = (try native.inventories.get(.{ .owner = 2002, .index = 0 })).stack.?;
    try std.testing.expectEqual(inventories.Item.plain(@intCast(game_data.registry.itemId("minecraft:bow").?)), bow.item);
}

/// A column whose one section, at y 64 to 79, is all `block`.
fn filled(directory: std.Io.Dir, io: std.Io, path: []const u8, x: i32, z: i32, block: []const u8) !void {
    var bytes: [1024]u8 = undefined;
    var frames: [16]nbt.WriteFrame = undefined;
    var writer = nbt.Writer.init(&bytes, &frames);
    try writer.beginNamedCompound("");
    try writer.putInt("DataVersion", 4440);
    try writer.putInt("xPos", x);
    try writer.putInt("zPos", z);
    try writer.putString("Status", "minecraft:full");
    try writer.beginNamedList("sections", .compound, 1);
    try writer.beginCompoundElement();
    try writer.putByte("Y", 4);
    try writer.beginNamedCompound("block_states");
    try writer.beginNamedList("palette", .compound, 1);
    try writer.beginCompoundElement();
    try writer.putString("Name", block);
    try writer.endCompound();
    try writer.endList();
    try writer.endCompound();
    try writer.beginNamedCompound("biomes");
    try writer.beginNamedList("palette", .string, 1);
    try writer.putStringElement("minecraft:plains");
    try writer.endList();
    try writer.endCompound();
    try writer.endCompound();
    try writer.endList();
    try writer.endCompound();
    try region(directory, io, path, x, z, try writer.finish());
}

test "an imported column's random tick counts are kept as the server counts them" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDirPath(io, "source/region");
    // Grass under grass dies, so each grass section counts all but its top layer, which has air
    // above and no dirt to spread to. Lava always counts. Stone never does.
    const blocks = [_][]const u8{ "minecraft:grass_block", "minecraft:grass_block", "minecraft:lava", "minecraft:stone" };
    const expected = [_]u16{ 4096 - 256, 4096 - 256, 4096, 0 };
    for (blocks, 0..) |block, index| try filled(temporary.dir, io, "source/region/r.0.0.mca", @intCast(index), 0, block);
    try level(temporary.dir, io);
    var path_buffer: [4096]u8 = undefined;
    const path = path_buffer[0..try temporary.dir.realPath(io, &path_buffer)];
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const allocator = memory.allocator();
    const options: importer.Options = .{ .input = try std.fs.path.join(allocator, &.{ path, "source" }), .output = try std.fs.path.join(allocator, &.{ path, "native" }) };
    try main.run(allocator, io, options);
    var store = try lightning_rod.storage.Store.init(allocator, io, .{ .path = try std.fs.path.join(allocator, &.{ options.output, "world" }) });
    defer store.deinit();
    var metrics = try lightning_rod.metrics.Registry.init(allocator, io, .{ .enabled = false });
    defer metrics.deinit();
    var native = try importer.Import.init(allocator, io, options, &store, &metrics);
    const world = native.worlds.find("minecraft:overworld").?;
    const minimum = world.dimension.minimumSection();
    const count: u8 = @intCast(world.dimension.sectionCount());
    const rules = try vanilla.randomTickRules(allocator, native.content.blocks);
    const fingerprint = rules.layer.fingerprint(vanilla.RandomTicks.id);
    // Each record holds the server's fingerprint and the revisions of the nine columns around now.
    var places: [blocks.len]chunks.Light.Column = undefined;
    var requests: [blocks.len]chunks.Light.Request = undefined;
    var asked: [blocks.len]chunks.topology.Column = undefined;
    for (&places, &requests, &asked, 0..) |*place, *request, *column, index| {
        place.* = .{ .world = world.id, .x = @intCast(index), .z = 0 };
        request.* = .{ .column = place.*, .minimum = minimum, .count = count };
        column.* = .{ .world = world.id, .x = @intCast(index), .z = 0, .minimum = minimum, .count = count };
    }
    var dependencies: [blocks.len]chunks.Light.Dependencies = undefined;
    try native.chunks.lightDependencies(&requests, &dependencies);
    const record_bytes = try allocator.alloc(u8, blocks.len * chunks.topology.record_max);
    var values: [blocks.len]?[]const u8 = undefined;
    var complete: [blocks.len]bool = undefined;
    var read: records.PackedRead = .{ .bytes = record_bytes, .values = &values, .complete = &complete };
    native.chunks.cache.backend.store.columnRecords(.layer, &places, &read);
    var kept_counts: [blocks.len][chunks.topology.sections_max]u16 = undefined;
    var kept_masks: [blocks.len][chunks.topology.sections_max]chunks.topology.Mask = undefined;
    var kept_acting: [blocks.len]u8 = undefined;
    for (values, dependencies, asked, 0..) |value, around, column, index| {
        try std.testing.expect(around.clean);
        kept_acting[index] = chunks.topology.decodeRecord(value orelse return error.NoRecordKept, fingerprint, around.revisions, column, &kept_counts[index], &kept_masks[index]) orelse return error.RecordNotCurrent;
        const section: usize = @intCast(4 - minimum);
        try std.testing.expectEqual(expected[index], kept_counts[index][section]);
    }
    // Counted again from the blocks under rules of another name, so no record is read, the
    // counts and masks are those kept.
    const recount = try native.chunks.openTopology(allocator, &rules.layer, "world-import test: recount", blocks.len, blocks.len * chunks.topology.sections_max);
    try std.testing.expectEqual(blocks.len, recount.request(&asked));
    native.chunks.attach();
    defer native.chunks.stop();
    var found: usize = 0;
    var masks: [chunks.topology.sections_max]chunks.topology.Mask = undefined;
    while (found < blocks.len) {
        _ = try native.chunks.pass();
        while (recount.take(&masks)) |answer| : (found += 1) {
            const index: usize = @intCast(answer.column.x);
            try std.testing.expectEqual(.counted, answer.result);
            try std.testing.expectEqualSlices(u16, kept_counts[index][0..count], answer.counts[0..count]);
            try std.testing.expectEqual(kept_acting[index], answer.masks);
            for (kept_masks[index][0..answer.masks], masks[0..answer.masks]) |kept, counted| try std.testing.expectEqualSlices(u64, &kept, &counted);
        }
    }
}

test "unsupported world data fails atomically or is counted with explicit permission" {
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try fixture(temporary.dir, io, true);
    var path_buffer: [4096]u8 = undefined;
    const path = path_buffer[0..try temporary.dir.realPath(io, &path_buffer)];
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const allocator = memory.allocator();
    const input = try std.fs.path.join(allocator, &.{ path, "source" });
    const output = try std.fs.path.join(allocator, &.{ path, "native" });
    try std.testing.expectError(error.UnsupportedWorldData, main.run(allocator, io, .{ .input = input, .output = output }));
    try std.testing.expect(!importer.exists(io, output));
    try std.testing.expect(!importer.exists(io, try std.fmt.allocPrint(allocator, "{s}.importing", .{output})));
    try main.run(allocator, io, .{ .input = input, .output = output, .skip_unsupported = true });
    const report = try temporary.dir.readFileAlloc(io, "native/import.json", allocator, .limited(1024 * 1024));
    const json = try std.json.parseFromSlice(std.json.Value, allocator, report, .{});
    try std.testing.expectEqual(@as(i64, 1), json.value.object.get("skipped").?.object.get("entity:minecraft:pig").?.integer);
}

test "world import respects the source world's session lock" {
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDir(io, "source", .default_dir);
    const file = try temporary.dir.createFile(io, "source/session.lock", .{ .read = true });
    defer file.close(io);
    var lock: std.os.linux.Flock = .{ .type = std.os.linux.F.WRLCK, .whence = 0, .start = 0, .len = 0, .pid = 0, ._unused = {} };
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.fcntl(file.handle, std.os.linux.F.SETLK, @intFromPtr(&lock))));
    var path_buffer: [4096]u8 = undefined;
    const path = path_buffer[0..try temporary.dir.realPath(io, &path_buffer)];
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const allocator = memory.allocator();
    const output = try std.fs.path.join(allocator, &.{ path, "native" });
    try std.testing.expectError(error.SourceWorldInUse, main.run(allocator, io, .{ .input = try std.fs.path.join(allocator, &.{ path, "source" }), .output = output }));
    try std.testing.expect(!importer.exists(io, output));
}

test "unsupported item components require explicit permission and appear in the report" {
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try fixture(temporary.dir, io, false);
    try player(temporary.dir, io, true);
    var path_buffer: [4096]u8 = undefined;
    const path = path_buffer[0..try temporary.dir.realPath(io, &path_buffer)];
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const allocator = memory.allocator();
    const input = try std.fs.path.join(allocator, &.{ path, "source" });
    const output = try std.fs.path.join(allocator, &.{ path, "native" });
    try std.testing.expectError(error.UnsupportedWorldData, main.run(allocator, io, .{ .input = input, .output = output }));
    try std.testing.expect(!importer.exists(io, output));
    try main.run(allocator, io, .{ .input = input, .output = output, .skip_unsupported = true });
    const report = try temporary.dir.readFileAlloc(io, "native/import.json", allocator, .limited(1024 * 1024));
    const json = try std.json.parseFromSlice(std.json.Value, allocator, report, .{});
    try std.testing.expectEqual(@as(i64, 1), json.value.object.get("skipped").?.object.get("item component:minecraft:stored_enchantments").?.integer);
}
