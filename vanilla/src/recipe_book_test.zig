const item_properties = @import("vanilla_items").item_properties;
const item_packets = @import("vanilla_items").item_packets;
const vanilla_content = @import("vanilla_definitions").defaults;
const worlds = @import("worlds");
const VanillaWorlds = @import("vanilla_world").default_worlds.VanillaWorlds;
const inventories = @import("inventories");
const recipes = @import("vanilla_crafting").recipes;
const item_data = @import("vanilla_items").item_data;
const game_data = @import("game_data");
const std = @import("std");
const test_levels = @import("test_levels.zig");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const sessions = @import("sessions");
const RecipeBook = @import("vanilla_containers").recipe_book.RecipeBook;
const protocols = @import("minecraft_packets").protocols;
const chunks = @import("chunks");
const packets = @import("minecraft_packets");
const ItemContent = @import("vanilla_items").item_content.ItemContent;
const InventoryFixture = @import("inventory_test_fixture.zig").InventoryFixture;
const book_packets = @import("vanilla_crafting").recipe_book_packets;
const placement = @import("vanilla_crafting").recipe_placement;
const wire = @import("wire_1_21_5");
const item_components = @import("vanilla_items").item_components;
const native_nbt = @import("vanilla_content").native_nbt;

const ComputedName = struct {
    const Text = wire.TypedDataComponent.cases.value.custom_name.Payload;
    bytes: []const u8,

    fn present(_: *ComputedName, _: item_data.View, _: u128, _: ?item_data.Component) item_components.Presentation {
        return .added;
    }
    fn write(packet: Text.Writer, self: *ComputedName, _: item_components.WriteContext) !Text.Writer.Done {
        return packet.value(self.bytes);
    }
    fn read(packet: Text.Reader, self: *ComputedName, context: item_components.ReadContext) !Text.Reader.Done {
        const value, const done = try packet.value();
        if (!std.mem.eql(u8, value, self.bytes)) return error.InvalidComponent;
        context.retain.* = false;
        return done;
    }
};

test {
    _ = placement;
}

test "recipe book packets encode loaded recipes for every selected protocol" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/book", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    const fixture = try InventoryFixture.init(allocator, &store, &registry, &catalog.values);
    defer fixture.service.deinit();
    const sender = try packets.Packets.init(allocator, .{ .sessions = fixture.service });
    _ = try ItemContent.init(allocator, .{ .items = fixture.items, .packets = sender });
    const content = fixture.definitions.book;
    const displays = try book_packets.prepare(allocator, &content.table, fixture.items);
    const context: book_packets.Context = .{ .table = &content.table, .displays = displays, .items = fixture.items, .recipient = 1 };
    var maximum: usize = 0;
    for (displays) |display| maximum = @max(maximum, display.base_bytes);
    _ = try RecipeBook.init(allocator, .{ .packet_bytes = maximum + 16 }, .{
        .definitions = fixture.definitions.book,
        .players = fixture.players,
        .inventory = fixture.menus,
        .inventories = fixture.ownership,
        .items = fixture.items,
        .world_blocks = try blocksOf(allocator, try chunksOf(allocator, &store, &registry, fixture), &store, fixture.players.deps.record_workspaces),
        .input = fixture.input,
        .packets = sender,
        .storage = try store.openSpace("recipe_book"),
        .record_workspaces = fixture.players.deps.record_workspaces,
    });
    const label = try allocator.alloc(u8, 512);
    @memset(label, 'x');
    var computed: ComputedName = .{ .bytes = try native_nbt.encode(allocator, @as([]const u8, label)) };
    try fixture.items.components.on(.custom_name, &computed, .{
        .read = ComputedName.read,
        .write = ComputedName.write,
        .present = ComputedName.present,
        .maximum_extra_bytes = 1024,
    });
    try std.testing.expectError(error.RecipeDisplayTooLarge, content.registry.validate());
    maximum = 0;
    for (displays) |display| maximum = @max(maximum, try display.maximumBytes(fixture.items.components.extra_bytes));
    const buffer = try allocator.alloc(u8, maximum + 16);
    inline for (protocols.implementations) |Version| {
        for (content.table.book, 0..) |recipe, index| {
            if (!book_packets.available(displays[index], recipe, Version.Registry.canonical_item_to_wire, fixture.items, Version.protocol_number)) continue;
            const id: u32 = @intCast(index);
            const bound = (try displays[index].maximumBytes(fixture.items.components.extra_bytes)) + 16;
            const encoded = try sender.writePacket(book_packets.add, Version.protocol_number, buffer[0..bound], .{ context, &[_]u32{id}, &[_]u8{0}, false });
            const header = try Version.Protocol.play.toClient.readHeader(encoded);
            try (try (try Version.Protocol.play.toClient.readBody(.recipe_book_add, header)).scan()).finish();
        }
        _ = try sender.writePacket(book_packets.settings, Version.protocol_number, buffer, .{@as(u8, 0xa5)});
        _ = try sender.writePacket(book_packets.remove, Version.protocol_number, buffer, .{&[_]u32{0}});
        _ = try sender.writePacket(book_packets.properties, Version.protocol_number, buffer, .{&content.table});
        const ghost_bound = (try displays[0].maximumBytes(fixture.items.components.extra_bytes)) + 16;
        _ = try sender.writePacket(book_packets.ghost, Version.protocol_number, buffer[0..ghost_bound], .{ context, @as(i32, 0), @as(usize, 0) });
    }
}

test "late dimension overrides update fresh worlds and validate persisted geometry after initialization" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/late-dimension", .{directory.sub_path});
    for (0..2) |pass| {
        var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
        defer store.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const content = (try vanilla_content.prepare(allocator)).dimensions;
        const space = try store.openSpace("worlds");
        const catalog = try worlds.Worlds.init(allocator, .{ .maximum = 3 }, .{ .storage = space, .record_workspaces = try records.Workspaces.init(allocator, std.testing.io, .{}) });
        const defaults = try VanillaWorlds.init(allocator, .{ .registry_identity = undefined, .worlds = catalog, .dimensions = content });
        if (pass == 1) try std.testing.expectError(error.DimensionIdentityChanged, content.registry.validate());
        try content.addDefinitions(.{ .dimensions = &.{.{ .name = "minecraft:overworld", .definition = .{ .min_y = 0, .height = 256, .logical_height = 256 } }} });
        try content.registry.validate();
        const overworld = catalog.get(defaults.overworld).?;
        try std.testing.expectEqual(@as(i32, 0), overworld.dimension.minimum_section);
        try std.testing.expectEqual(@as(u16, 16), overworld.dimension.section_count);
        if (pass == 0) {
            try catalog.checkpoint(space);
            try store.waitDurable(try store.commit(1));
        }
    }
}

test "native item defaults reach every client while explicit components take precedence" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/item-defaults", .{directory.sub_path});
    var store = try storage.Store.init(std.testing.allocator, std.testing.io, .{ .path = path });
    defer store.deinit();
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var catalog = try protocols.Default.init(allocator);
    defer catalog.deinit(allocator);
    const fixture = try InventoryFixture.init(allocator, &store, &registry, &catalog.values);
    defer fixture.service.deinit();
    _ = try item_properties.ItemProperties.init(allocator, .{ .items = fixture.items });
    _ = try item_properties.Durability.init(allocator, .{ .items = fixture.items, .inventories = fixture.ownership, .enchantments = fixture.definitions.enchantments });
    try fixture.definitions.items.addDefinitions(.{ .items = &.{
        .{ .name = "minecraft:paper", .stack_size = 8 },
        .{ .name = "minecraft:iron_pickaxe", .durability = 40 },
        .{ .name = "minecraft:diamond_pickaxe", .durability = 0 },
    } });
    const Case = struct {
        name: []const u8,
        components: []const item_data.Component = &.{},
        stack_size: ?i32 = null,
        durability: ?i32 = null,
        removed: bool = false,
    };
    const cases = [_]Case{
        .{ .name = "minecraft:paper", .stack_size = 8 },
        .{ .name = "minecraft:diamond" },
        .{ .name = "minecraft:iron_pickaxe", .durability = 40 },
        .{ .name = "minecraft:diamond_pickaxe", .removed = true },
        .{ .name = "minecraft:paper", .components = &.{.{ .key = item_data.key(.max_stack_size), .value = &.{16} }}, .stack_size = 16 },
        .{ .name = "minecraft:iron_pickaxe", .components = &.{.{ .key = item_data.key(.max_damage), .value = &.{72} }}, .durability = 72 },
        .{ .name = "minecraft:diamond_pickaxe", .components = &.{.{ .key = item_data.key(.max_damage), .value = &.{99} }}, .durability = 99 },
        .{ .name = "minecraft:iron_pickaxe", .components = &.{.{ .key = item_data.key(.max_damage), .value = null }}, .removed = true },
    };
    for (cases) |case| {
        const kind: u32 = @intCast(game_data.registry.itemId(case.name).?);
        const item = try item_data.define(fixture.ownership, kind, case.components);
        const pinned = try fixture.ownership.acquireItem(item.definition);
        defer pinned.release();
        const view = try item_data.View.parse(pinned.read());
        const expected_limit = case.stack_size orelse game_data.registry.items[kind].stack_size;
        try std.testing.expectEqual(@as(u16, @intCast(expected_limit)), try fixture.items.maximum(view));
        inline for (protocols.Default.versions) |Version| {
            var bytes: [256]u8 = undefined;
            const packet = try Version.Protocol.play.toClient.write(&bytes).container_set_slot();
            const position = try (try (try packet.containerId(0)).stateId(1)).slot(0);
            var output = try position.itemStack();
            const destination = try output.begin();
            const start = destination._cursor.rest;
            const done = try item_packets.writeSlot(destination, .{
                .registry = .{ .entities = &.{}, .items = Version.Registry.canonical_item_to_wire, .blocks = &.{}, .block_states = &.{}, .block_state_bits = 0, .sounds = &.{}, .effects = &.{}, .attributes = &.{} },
                .items = fixture.items,
                .stack = .{ .item = item, .count = 1 },
                .recipient = 1,
                .view = view,
            });
            const length = start.len - done._cursor.rest.len;
            _ = (try output.advance(done)).finish();
            var reader = std.Io.Reader.fixed(start[0..length]);
            try std.testing.expectEqual(@as(u32, 1), try reader.takeLeb128(u32));
            try std.testing.expectEqual(@as(u32, @intCast(Version.Registry.canonical_item_to_wire[kind])), try reader.takeLeb128(u32));
            const added = try reader.takeLeb128(u32);
            const removed = try reader.takeLeb128(u32);
            try std.testing.expectEqual(@as(u32, @intFromBool(case.stack_size != null)) + @intFromBool(case.durability != null), added);
            try std.testing.expectEqual(@as(u32, @intFromBool(case.removed)), removed);
            for (0..added) |_| {
                const key = try fixture.items.components.dispatch.keyForTag(Version.protocol_number, try reader.takeLeb128(u32));
                const payload = reader.buffered();
                const value = try reader.takeLeb128(u32);
                try std.testing.expectEqual(case.components.len != 0, try fixture.items.components.retain(.{
                    .kind = kind,
                    .recipient = 1,
                    .component = .{ .key = key, .value = payload[0 .. payload.len - reader.bufferedLen()] },
                }));
                if (key == item_data.key(.max_stack_size)) {
                    try std.testing.expectEqual(@as(u32, @intCast(case.stack_size.?)), value);
                } else {
                    try std.testing.expectEqual(item_data.key(.max_damage), key);
                    try std.testing.expectEqual(@as(u32, @intCast(case.durability.?)), value);
                }
            }
            if (case.removed) {
                const key = try fixture.items.components.dispatch.keyForTag(Version.protocol_number, try reader.takeLeb128(u32));
                try std.testing.expectEqual(item_data.key(.max_damage), key);
                try std.testing.expectEqual(case.components.len != 0, try fixture.items.components.retain(.{
                    .kind = kind,
                    .recipient = 1,
                    .component = .{ .key = key, .value = null },
                }));
            }
            try std.testing.expectEqual(@as(usize, 0), reader.bufferedLen());
        }
    }
}

fn chunksOf(allocator: std.mem.Allocator, store: *storage.Store, registry: *metrics.Registry, fixture: InventoryFixture) !*chunks.Chunks {
    return chunks.Chunks.init(allocator, std.testing.io, .{ .edit_sections = 1, .simulation_sections = 16, .cache_sections = 64, .cache_groups = 1 }, .{
        .metrics = registry,
        .storage = try store.openSpace("recipe_chunks"),
        .record_workspaces = fixture.players.deps.record_workspaces,
    });
}

fn blocksOf(allocator: std.mem.Allocator, terrain: *chunks.Chunks, store: *storage.Store, workspaces: *records.Workspaces) !*WorldBlocks {
    return test_levels.worldBlocks(allocator, try @import("vanilla_definitions").defaults.blocks(allocator), terrain, try test_levels.testWorlds(allocator, try store.openSpace("recipe_worlds"), workspaces));
}
