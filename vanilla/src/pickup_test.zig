const vanilla_content = @import("vanilla_definitions").defaults;
const std = @import("std");
const test_levels = @import("test_levels.zig");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const entities = @import("entities");
const inventories = @import("inventories");
const worlds = @import("worlds");
const Items = @import("vanilla_items").items.Items;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const ItemPickup = @import("vanilla_inventory").item_pickup.ItemPickup;
const RecipeKinds = @import("recipe_kinds.zig").RecipeKinds;

const Snapshot = struct {
    slots: [2][37]?inventories.Stack = undefined,
    items: [3]?inventories.Stack = undefined,
    metadata: [3]ItemEntities.Metadata = undefined,
};

test "pickup batches preserve player priority item order and partial collection" {
    const Scenario = enum { survival, creative, owned, spectator, dead };
    for ([_]usize{ 47, 128 }) |capacity| for ([_]usize{ 2, 2049 }) |player_capacity| for (std.enums.values(Scenario)) |scenario| {
        var expected: Snapshot = undefined;
        for ([_]bool{ false, true }) |batched| {
            const io = std.testing.io;
            var temporary = std.testing.tmpDir(.{});
            defer temporary.cleanup();
            var path_buffer: [256]u8 = undefined;
            const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/pickup", .{temporary.sub_path});
            var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
            defer store.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
            defer registry.deinit();
            const workspaces = try records.Workspaces.init(allocator, io, .{});
            const ownership = try inventories.Inventories.init(allocator, io, .{ .format = @import("vanilla_items").item_data.format, .cache_slots = capacity, .cache_items = 2, .max_item_bytes = 1024 }, .{
                .metrics = &registry,
                .storage = try store.openSpace("inventory"),
                .record_workspaces = workspaces,
                .digests = try test_levels.digests(allocator),
            });
            const gameplay_definitions = try vanilla_content.prepare(allocator);
            const gameplay_definitions_kinds = try RecipeKinds.init(allocator, gameplay_definitions);
            const items = try Items.init(allocator, .{}, .{ .definitions = gameplay_definitions.items, .inventories = ownership, .registry_identity = undefined });
            const bread = try items.define("minecraft:bread");
            const stone = try items.define("minecraft:stone");
            const apple = try items.define("minecraft:apple");
            const bodies = try entities.Entities.init(allocator, io, .{}, .{ .metrics = &registry, .storage = try store.openSpace("bodies"), .record_workspaces = workspaces, .inputs = try test_levels.inputs(allocator) });
            const dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try store.openSpace("worlds"), .record_workspaces = workspaces });
            const world = try dimensions.create(.{ .name = "test:world", .dimension = .{ .name = "test:dimension", .minimum_section = 0, .section_count = 16 } });
            const dropped = try ItemEntities.init(allocator, io, .{}, .{
                .metrics = &registry,
                .record_workspaces = workspaces,
                .entities = bodies,
                .inventories = ownership,
                .items = items,
                .worlds = dimensions,
                .storage = try store.openSpace("metadata"),
                .digests = try test_levels.digests(allocator),
            });
            const player_records = try allocator.alloc(Players.Player, player_capacity);
            @memset(player_records, .{});
            const state_records = try allocator.alloc(PlayerStates.State, player_capacity);
            @memset(state_records, .{});
            const player_indices = [_]usize{ 0, player_capacity - 1 };
            var slots: [2][37]inventories.Slot = undefined;
            for (player_indices, &slots, 0..) |player_index, *destinations, index| {
                const player = &player_records[player_index];
                player.* = .{ .handle = .{ .index = player_index, .generation = 1 }, .uuid = index + 1, .world = world, .stage = .ready, .loaded = true, .position = .{ .x = 0, .y = 65, .z = 0 } };
                state_records[player_index] = .{ .uuid = player.uuid, .gamemode = .survival };
                var edits: [37]inventories.Edit = undefined;
                for (destinations, &edits, 0..) |*slot, *edit, at| {
                    slot.* = .{ .owner = player.uuid, .index = @intCast(if (at < 9) at + 36 else if (at == 36) 45 else at) };
                    edit.* = .{ .slot = slot.*, .revision = 0, .stack = .{ .item = if (at == 0) bread else if (at == 1) stone else apple, .count = if (at == 0) 63 else if (at == 1) @as(u16, if (index == 0) 63 else 62) else 64 } };
                }
                try std.testing.expect(try ownership.editMany(&edits));
            }
            switch (scenario) {
                .creative => state_records[0].gamemode = .creative,
                .spectator => state_records[0].gamemode = .spectator,
                .dead => state_records[0].health = 0,
                else => {},
            }
            var players: Players = .{ .deps = undefined, .config = .{}, .spawn_world = world, .records = player_records, .dig_handlers = &.{} };
            var player_states: PlayerStates = .{ .deps = undefined, .config = .{}, .records = state_records };
            try players.initIndexes(allocator);
            try players.rebuildIndexes();
            const menu = try PlayerInventory.init(allocator, .{}, .{
                .crafting = gameplay_definitions_kinds.crafting,
                .players = &players,
                .player_states = &player_states,
                .inventories = ownership,
                .items = items,
                .equipment = undefined,
                .dropped = dropped,
            });
            const pickup = try ItemPickup.init(allocator, .{ .players = &players, .player_states = &player_states, .menus = menu, .inventories = ownership, .entities = bodies, .items = items, .dropped = dropped });
            var ids: [3]entities.Id = undefined;
            var item_bodies: [3]entities.Body = undefined;
            for (&ids, &item_bodies, 0..) |*id, *body, index| {
                id.* = try dropped.create(world, .{ 0, 65, 0 }, @splat(0), .{ .item = if (index == 1) stone else bread, .count = if (index == 2) 1 else 2 });
                body.* = (try bodies.getById(id.*)).?;
                var metadata = try dropped.get(id.*);
                metadata.pickup_delay = 0;
                if (scenario == .owned and index == 0) metadata.owner = 2;
                try dropped.put(id.*, metadata);
            }
            if (batched) {
                try players.rebuildIndexes();
                try pickup.tick();
            } else {
                for (ids, item_bodies) |id, body| {
                    var metadata = try dropped.get(id);
                    for (player_indices) |player| {
                        var result: [1]ItemPickup.Result = undefined;
                        try pickup.collect(player, &.{.{ .source = ItemEntities.slot(body), .owner = metadata.owner }}, &result);
                        if (result[0].collected == 0) continue;
                        metadata.collector = @intCast(player + 1);
                        metadata.collected = result[0].collected;
                        metadata.collection += 1;
                        metadata.revision += 1;
                        if (result[0].remaining == null) {
                            try dropped.retire(id, body, &metadata);
                            break;
                        }
                        try dropped.put(id, metadata);
                    }
                }
            }
            var actual: Snapshot = undefined;
            for (slots, &actual.slots) |destinations, *stacks| {
                var contents: [37]inventories.Contents = undefined;
                try ownership.getMany(&destinations, &contents);
                for (contents, stacks) |value, *stack| stack.* = value.stack;
            }
            for (ids, item_bodies, &actual.metadata, &actual.items) |id, body, *metadata, *stack| {
                metadata.* = try dropped.get(id);
                stack.* = (try ownership.get(ItemEntities.slot(body))).stack;
            }
            if (batched) try std.testing.expectEqualDeep(expected, actual) else expected = actual;
        }
    };
}
