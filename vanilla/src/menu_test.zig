const std = @import("std");
const Domains = @import("domains").domains.Domains;
const Columns = @import("domains").columns.Columns;
const EntityColumns = @import("domains").entity_columns.EntityColumns;
const storage = @import("storage");
const test_levels = @import("test_levels.zig");
const DeterministicIo = storage.system.DeterministicIo;
const SimulatedDisk = storage.system.SimulatedDisk;
const metrics = @import("metrics");
const packets = @import("minecraft_packets");
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;
const game_data = @import("game_data");
const inventories = @import("inventories");
const InventoryFixture = @import("inventory_test_fixture.zig").InventoryFixture;
const item_data = @import("vanilla_items").item_data;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const Experience = @import("vanilla_survival").experience.Experience;
const EntitySyncs = @import("replication").entity_sync.EntitySyncs;
const ExperienceState = @import("vanilla_player").experience_state.State;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const Enchantments = @import("vanilla_items").enchantments.Enchantments;
const records = @import("records");
const chunks = @import("chunks");
const entities = @import("entities");
const Ticks = @import("ticks").ticks.Ticks;
const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
const Containers = @import("vanilla_containers").containers.Containers;
const Chests = @import("vanilla_chests").chests.Chests;
const FurnaceBlocks = @import("vanilla_furnaces").furnace_blocks.FurnaceBlocks;
const FurnaceState = @import("vanilla_furnaces").furnace_blocks.State;
const CraftingTables = @import("vanilla_crafting_tables").crafting_tables.CraftingTables;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Levels = @import("vanilla_bodies").levels.Levels;
const ContainerKey = @import("vanilla_containers").containers.Key;
const conservation = @import("menu_conservation_test.zig");

test {
    _ = conservation;
}

fn kind(name: []const u8) u32 {
    return @intCast(game_data.registry.itemId(name).?);
}

test "experience pickup mending and remaining orbs commit atomically across interrupted checkpoints" {
    for ([_]SimulatedDisk.Mode{ .discard, .torn, .torn_inverse }) |mode| try verifyAtomicExperience(mode);
}

fn verifyAtomicExperience(mode: SimulatedDisk.Mode) !void {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const path = "experience-atomic/world";
    var registry = try metrics.Registry.init(std.testing.allocator, std.testing.io, .{ .enabled = false });
    defer registry.deinit();
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    var entity: u64 = undefined;
    var repaired_item: inventories.Item = undefined;
    const options: storage.Store.Options = .{ .path = path, .io_mode = .standard };
    var store = try storage.Store.init(std.testing.allocator, deterministic.io(), options);
    var opened = true;
    defer if (opened) store.deinit();
    for (0..4) |phase| {
        if (phase > 0) {
            store = try storage.Store.init(std.testing.allocator, deterministic.io(), options);
            opened = true;
        }
        defer {
            store.deinit();
            opened = false;
            if (phase > 0) deterministic.disk.crash(.{ .mode = mode });
        }
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
        defer fixture.service.deinit();
        const experience = (try blockContainers(arena.allocator(), &store, &registry, fixture)).experience;
        const player = &fixture.players.records[0];
        player.position = .{ .x = 0.5, .y = 8, .z = 0.5 };
        const state = &fixture.player_states.records[0];
        state.gamemode = .survival;
        try fixture.players.rebuildIndexes();
        const hand: inventories.Slot = .{ .owner = player.uuid, .index = 36 };
        if (phase == 0) {
            var bytes: [128]u8 = undefined;
            var entries = [_]Enchantments.Entry{.{ .name = "minecraft:mending", .level = 1 }};
            const enchanted = try Enchantments.encode(&entries, &bytes);
            repaired_item = try item_data.define(fixture.ownership, kind("minecraft:diamond_pickaxe"), &.{.{ .key = item_data.key(.enchantments), .value = enchanted }});
            const damaged = try item_data.define(fixture.ownership, kind("minecraft:diamond_pickaxe"), &.{
                .{ .key = item_data.key(.enchantments), .value = enchanted },
                .{ .key = item_data.key(.damage), .value = &.{5} },
            });
            try std.testing.expect(try fixture.ownership.set(hand, 0, .{ .item = damaged, .count = 1 }));
            try experience.award(player.world, .{ 0.5, 8, 0.5 }, 7);
            const index = (try liveOrbs(experience))[0];
            entity = index;
            try setOrb(experience, index, "count", 3);
        } else {
            const table = records.Table.init(fixture.player_states.deps.storage, fixture.player_states.deps.record_workspaces.resources);
            const key = PlayerStates.experienceKey(player.uuid);
            var bytes: [ExperienceState.encoded_size]u8 = undefined;
            const length = (try table.get(&key, &bytes)).?;
            state.experience = try ExperienceState.decode(bytes[0..length]);
            const expected: i32 = if (phase == 3) 12 else 5;
            try std.testing.expectEqual(expected, state.experience.total);
            try std.testing.expectEqual(expected, state.experience.score);
            try std.testing.expectEqual(repaired_item, (try fixture.ownership.get(hand)).stack.?.item);
            const index = entity;
            try std.testing.expectEqual(@as(i32, if (phase == 3) 1 else 2), (try orbOf(experience, index)).count);
            try setBody(experience, index, "position", .{ 0.5, 8, 0.5 });
            try setBody(experience, index, "velocity", .{ 0, 0, 0 });
            if (phase == 3) continue;
        }
        try experience.deps.entities.tickAll();
        try std.testing.expectEqual(@as(i32, if (phase == 0) 5 else 12), state.experience.total);
        try fixture.players.checkpoint(fixture.players.deps.storage);
        try fixture.player_states.checkpoint(fixture.player_states.deps.storage);
        try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
        // Orb bodies are entities, saved with every other body.
        try fixture.bodies.checkpoint(fixture.bodies.deps.storage, .tick);
        try experience.checkpoint(experience.deps.storage);
        if (phase != 1) try store.waitDurable(try store.commit(if (phase == 0) 1 else 2));
    }
}

/// Containers with the kinds a world places: chests, furnaces and crafting tables, and what they
/// stand on.
const BlockScene = struct {
    base: *Containers,
    chests: *Chests,
    furnaces: *FurnaceBlocks,
    crafting_tables: *CraftingTables,
    chunks: *chunks.Chunks,
    experience: *Experience,
    actions: *BlockActions,
    world_blocks: *WorldBlocks,
    levels: *Levels,
    resources: *records.Workspaces,

    /// What the furnaces keep: those lit and what they cooked.
    fn checkpoint(self: *const BlockScene) !void {
        try self.base.checkpoint(self.furnaces.deps.storage);
    }
};

fn blockContainers(allocator: std.mem.Allocator, store: *storage.Store, registry: *metrics.Registry, fixture: InventoryFixture) !*BlockScene {
    const resources = fixture.workspaces;
    const terrain = try chunks.Chunks.init(allocator, store.io, .{ .edit_sections = 1, .simulation_sections = 64, .cache_sections = 128, .cache_groups = 4 }, .{ .storage = try store.openSpace("chunks"), .metrics = registry, .record_workspaces = resources });
    const domains = try Domains.init(allocator, .{}, .{ .players = fixture.players });
    const columns = try Columns.init(allocator, .{}, .{ .domains = domains, .record_workspaces = resources, .inputs = try test_levels.inputs(allocator) });
    const entity_columns = try EntityColumns.init(allocator, .{}, .{ .domains = domains, .columns = columns, .entities = fixture.bodies });
    // Orbs make sounds, which go to the players near them.
    const sender = try packets.Packets.init(allocator, .{ .sessions = fixture.service });
    fixture.players.deps.packets = sender;
    const physics = try test_levels.actingItemPhysics(allocator, fixture.definitions.blocks, terrain, fixture.players.deps.worlds, fixture.definitions.client, fixture.players);
    const experience = try Experience.init(allocator, .{}, .{
        .enchantments = fixture.definitions.enchantments,
        .dimensions = fixture.definitions.dimensions,
        .players = fixture.players,
        .player_states = fixture.player_states,
        .world_border = fixture.world_border,
        .entities = fixture.bodies,
        .physics = physics,
        .block_edits = try test_levels.blockEdits(allocator, physics, fixture.players),
        .rain = try test_levels.dryRain(allocator),
        .inventories = fixture.ownership,
        .inventory = fixture.menu,
        .storage = try store.openSpace("experience"),
        .record_workspaces = resources,
        .packets = sender,
        .digests = try test_levels.digests(allocator),
        .generators = try test_levels.generators(allocator),
        // Never started: nothing replicates orbs here.
        .syncs = try EntitySyncs.init(allocator, .{}, .{ .players = fixture.players, .sessions = fixture.service, .packets = sender, .entities = fixture.bodies }),
    });
    const world_blocks = physics.deps.levels.deps.world_blocks;
    const actions = try BlockActions.init(allocator, .{});
    const base = try Containers.init(allocator, .{}, .{
        .players = fixture.players,
        .domains = domains,
        .columns = columns,
        .player_states = fixture.player_states,
        .inventory = fixture.menu,
        .inventories = fixture.ownership,
        .world_blocks = world_blocks,
        .dropped = fixture.dropped,
        .levels = physics.deps.levels,
        .sessions = fixture.service,
        .packets = sender,
        .digests = try test_levels.digests(allocator),
    });
    const scene = try allocator.create(BlockScene);
    scene.* = .{
        .base = base,
        .chests = try Chests.init(allocator, .{
            .containers = base,
            .definitions = fixture.definitions.blocks,
            .actions = actions,
            .world_blocks = world_blocks,
            .ticks = try Ticks.init(allocator, .{ .memory = 2 * 1024 * 1024 }, .{ .domains = domains, .columns = columns, .record_workspaces = resources, .storage = try store.openSpace("ticks"), .inputs = try test_levels.inputs(allocator) }),
            .players = fixture.players,
            .player_states = fixture.player_states,
        }),
        .furnaces = try FurnaceBlocks.init(allocator, .{
            .containers = base,
            .furnaces = fixture.kinds.furnaces,
            .actions = actions,
            .world_blocks = world_blocks,
            .players = fixture.players,
            .player_states = fixture.player_states,
            .inventory = fixture.menu,
            .inventories = fixture.ownership,
            .experience = experience,
            .columns = columns,
            .storage = try store.openSpace(FurnaceBlocks.id),
            .record_workspaces = resources,
        }),
        .crafting_tables = try CraftingTables.init(allocator, .{ .containers = base, .actions = actions, .world_blocks = world_blocks }),
        .chunks = terrain,
        .experience = experience,
        .actions = actions,
        .world_blocks = world_blocks,
        .levels = physics.deps.levels,
        .resources = resources,
    };
    // Orbs and furnaces hear of the columns that load, and of those that tick, from the first tick on.
    // Their rows are asked for in one tick and here in the next, and what runs starts after it.
    for (0..3) |_| {
        domains.tick();
        try columns.tick();
        try entity_columns.tick();
        try columns.checkpoint(try store.openSpace(Columns.id));
        resources.release();
    }
    return scene;
}

/// A container mined as Mining breaks a block: its action passes, then the block goes, and what
/// it held drops as it does.
fn mine(containers: *const BlockScene, player: *const @import("players").players.Players.Player, position: chunks.Position, state: u16) !void {
    try std.testing.expectEqual(BlockActions.Result.pass, try containers.actions.apply(.{ .action = .remove, .player = player, .position = position, .state = state }));
    try containers.world_blocks.set(player.world, &.{.{ .position = position, .state = 0 }}, .{});
}

fn checkpointMenus(fixture: InventoryFixture, containers: *const BlockScene, store: *storage.Store) ![5]u64 {
    var ends: [5]u64 = undefined;
    try containers.chunks.checkpoint(try store.openSpace("chunks"));
    ends[0] = store.end;
    try containers.checkpoint();
    ends[1] = store.end;
    try fixture.bodies.checkpoint(fixture.bodies.deps.storage, .tick);
    ends[2] = store.end;
    try fixture.dropped.checkpoint(fixture.dropped.deps.storage);
    ends[3] = store.end;
    try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
    ends[4] = store.end;
    return ends;
}

const conserved_names = [_][]const u8{ "minecraft:bread", "minecraft:coal", "minecraft:oak_log", "minecraft:raw_iron", "minecraft:iron_ingot" };

fn addOwned(totals: *[conserved_names.len]u64, contents: []const inventories.Contents) !void {
    for (contents) |entry| if (entry.stack) |stack| {
        try std.testing.expect(stack.count > 0 and stack.count <= 64);
        const index = for (conserved_names, 0..) |name, index| {
            const id = item_data.defaultId(kind(name));
            if (id == stack.item) break index;
        } else return error.UnexpectedOwnedItem;
        totals[index] += stack.count;
    };
}

fn countOwned(fixture: InventoryFixture, keys: []const ContainerKey) ![conserved_names.len]u64 {
    var totals: [conserved_names.len]u64 = @splat(0);
    var slots: [56]inventories.Slot = undefined;
    var contents: [56]inventories.Contents = undefined;
    for (fixture.players.records) |player| {
        for (&slots, 0..) |*slot, index| slot.* = .{ .owner = player.uuid, .index = if (index < 46) @intCast(index) else if (index == 46) std.math.maxInt(u16) else @intCast(PlayerInventory.table_grid_first + index - 47) };
        try fixture.ownership.getMany(&slots, &contents);
        try std.testing.expect(contents[0].stack == null);
        try addOwned(&totals, &contents);
    }
    for (keys) |key| {
        for (slots[0..27], 0..) |*slot, index| slot.* = Containers.slot(key.world, key.position, @intCast(index));
        try fixture.ownership.getMany(slots[0..27], contents[0..27]);
        try addOwned(&totals, contents[0..27]);
    }
    var rows = fixture.dropped.rows();
    {
        while ((try rows.next())) |row| {
            if (!row.metadata.alive) continue;
            const body = (try fixture.bodies.getById(row.id)) orelse return error.MissingDroppedBody;
            const owned = try fixture.ownership.get(ItemEntities.slot(body));
            try std.testing.expect(owned.stack != null);
            try addOwned(&totals, &.{owned});
        }
    }
    return totals;
}

test "interrupted container saves recover a complete ownership snapshot" {
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        const io = deterministic.io();
        const path = "ownership";
        var wal_buffer: [272]u8 = undefined;
        const wal_path = try std.fmt.bufPrint(&wal_buffer, "{s}.wal", .{path});
        var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
        defer registry.deinit();
        var image: []u8 = undefined;
        var cuts: [9]u64 = undefined;
        var furnace_key: ContainerKey = undefined;
        var chest_key: ContainerKey = undefined;
        var saved_burn: u32 = undefined;
        {
            var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
            defer store.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
            const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
            defer fixture.service.deinit();
            const containers = try blockContainers(bounded.allocator(), &store, &registry, fixture);
            bounded.fail_index = bounded.alloc_index;
            fixture.players.records[1] = fixture.players.records[0];
            fixture.players.records[1].uuid = 2;
            fixture.player_states.records[1] = .{ .uuid = 2 };
            fixture.players.records[1].handle = .{ .index = 1, .generation = 1 };
            chest_key = .{ .world = fixture.players.records[0].world, .position = .{ .x = 2, .y = 1, .z = 0 } };
            furnace_key = .{ .world = chest_key.world, .position = .{ .x = 4, .y = 1, .z = 0 } };
            const chest = containers.chests.states.of(.north);
            try containers.chunks.setBlock(chest_key.world, chest_key.position, chest);
            try containers.chunks.setBlock(furnace_key.world, furnace_key.position, containers.furnaces.states.of(.north, false));
            for (fixture.players.records, fixture.player_states.records) |*player, *state| {
                state.gamemode = .survival;
                player.position = .{ .x = 2, .y = 1, .z = 3 };
                player.protocol = selected[0].number;
                try std.testing.expectEqual(BlockActions.Result.applied, try containers.actions.apply(.{ .action = .use, .player = player, .position = chest_key.position, .state = chest }));
                containers.base.views[player.handle.?.index].opened = true;
            }
            const bread: inventories.Stack = .{ .item = try fixture.items.define(conserved_names[0]), .count = 17 };
            const coal: inventories.Stack = .{ .item = try fixture.items.define(conserved_names[1]), .count = 6 };
            const log: inventories.Stack = .{ .item = try fixture.items.define(conserved_names[2]), .count = 1 };
            const iron: inventories.Stack = .{ .item = try fixture.items.define(conserved_names[3]), .count = 2 };
            const initial_slots = [_]inventories.Slot{
                Containers.slot(chest_key.world, chest_key.position, 0),
                Containers.slot(furnace_key.world, furnace_key.position, 0),
                Containers.slot(furnace_key.world, furnace_key.position, 1),
                .{ .owner = 1, .index = 65535 },
                .{ .owner = 1, .index = 1 },
                .{ .owner = 1, .index = PlayerInventory.table_grid_first },
            };
            const stacks = [_]inventories.Stack{ bread, iron, .{ .item = coal.item, .count = 1 }, coal, log, .{ .item = log.item, .count = 2 } };
            var edits: [initial_slots.len]inventories.Edit = undefined;
            for (initial_slots, stacks, &edits) |slot, stack, *edit| edit.* = .{ .slot = slot, .revision = (try fixture.ownership.get(slot)).revision, .stack = stack };
            try std.testing.expect(try fixture.ownership.editMany(&edits));
            try std.testing.expect(try containers.furnaces.activate(furnace_key));
            for (0..73) |_| try containers.base.tickBlockEntities();
            saved_burn = containers.furnaces.furnaceState(furnace_key.world, furnace_key.position).burn_left;
            _ = try checkpointMenus(fixture, containers, &store);
            try store.waitDurable(try store.commit(1));
            cuts[0] = store.end;
            const bob = fixture.players.records[1].handle.?;
            const window = containers.base.views[1].window;
            try containers.base.click(bob, .{ .window_id = window, .state_id = 0, .slot = 0, .button = 0, .mode = 0 });
            try containers.base.click(bob, .{ .window_id = window, .state_id = 0, .slot = -999, .button = 0, .mode = 0 });
            try containers.base.closeWindow(bob, window);
            try containers.base.closeWindow(fixture.players.records[0].handle.?, containers.base.views[0].window);
            try fixture.menu.closeMenu(0);
            try fixture.menu.closeMenu(1);
            try mine(containers, &fixture.players.records[0], chest_key.position, chest);
            for (0..127) |_| try containers.base.tickBlockEntities();
            const ends = try checkpointMenus(fixture, containers, &store);
            @memcpy(cuts[1..6], &ends);
            _ = try store.commit(2);
            cuts[6] = store.end - @sizeOf(storage.Page) / 2;
            cuts[7] = store.end - 1;
            cuts[8] = store.end;
            image = try std.testing.allocator.alloc(u8, @intCast(store.end));
            try std.testing.expectEqual(image.len, try store.wal.readPositionalAll(io, image, 0));
        }
        defer std.testing.allocator.free(image);
        for (cuts, 0..) |cut, index| {
            errdefer std.debug.print("container recovery cut={d} bytes={d}\n", .{ index, cut });
            {
                const file = try std.Io.Dir.cwd().createFile(io, wal_path, .{});
                defer file.close(io);
                try file.writePositionalAll(io, image[0..@intCast(cut)], 0);
            }
            var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
            defer store.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var bounded = std.testing.FailingAllocator.init(arena.allocator(), .{});
            const fixture = try InventoryFixture.init(bounded.allocator(), &store, &registry, &selected);
            defer fixture.service.deinit();
            const containers = try blockContainers(bounded.allocator(), &store, &registry, fixture);
            fixture.players.records[1] = fixture.players.records[0];
            fixture.players.records[1].uuid = 2;
            fixture.player_states.records[1] = .{ .uuid = 2 };
            fixture.players.records[1].handle = .{ .index = 1, .generation = 1 };
            fixture.player_states.records[0].gamemode = .survival;
            fixture.player_states.records[1].gamemode = .survival;
            bounded.fail_index = bounded.alloc_index;
            const complete = cut == image.len;
            try std.testing.expectEqual(@as(u64, if (complete) 2 else 1), store.lastTick());
            const totals = try countOwned(fixture, &.{ chest_key, furnace_key });
            try std.testing.expectEqualSlices(u64, &.{ 17, 6, 3, if (complete) 1 else 2, if (complete) 1 else 0 }, &totals);
            try std.testing.expectEqual(complete, ((try containers.world_blocks.read(1, chest_key.world, .{chest_key.position}))[0]) == 0);
            try std.testing.expectEqual(@as(usize, if (complete) 1 else 0), fixture.dropped.count());
            const counters = containers.furnaces.furnaceState(furnace_key.world, furnace_key.position);
            try std.testing.expectEqual(@as(u32, if (complete) 0 else 73), counters.cook);
            try std.testing.expectEqual(saved_burn - @as(u32, if (complete) 127 else 0), counters.burn_left);
            for (0..2) |player| {
                var slots: [47]inventories.Slot = undefined;
                var contents: [47]inventories.Contents = undefined;
                try fixture.menu.load(player, &slots, &contents);
                try std.testing.expect(contents[46].stack == null);
                for (contents[1..5]) |entry| try std.testing.expect(entry.stack == null);
            }
            const recovered = try countOwned(fixture, &.{ chest_key, furnace_key });
            try std.testing.expectEqualSlices(u64, &totals, &recovered);
        }
    }
}

test "furnaces go with their column and come back as they were, with what they cooked" {
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
    defer deterministic.deinit();
    const io = deterministic.io();
    var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
    defer registry.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = "furnaces", .io_mode = .standard });
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
    defer fixture.service.deinit();
    const containers = try blockContainers(arena.allocator(), &store, &registry, fixture);
    const base = containers.base;
    const Turn = struct {
        fn take(scene: *BlockScene, x: f64, space: storage.Space) !void {
            const player = &scene.base.deps.players.records[0];
            player.position.x = x;
            for (0..4) |_| {
                scene.base.deps.domains.tick();
                try scene.base.deps.columns.tick();
                scene.base.compact();
                try scene.base.checkpoint(space);
                try scene.base.deps.columns.checkpoint(space);
                scene.resources.release();
            }
        }
    };
    const world = fixture.players.records[0].world;
    // Lit in an order that is not that of their places.
    const keys = [_]ContainerKey{ .{ .world = world, .position = .{ .x = 9, .y = 5, .z = 0 } }, .{ .world = world, .position = .{ .x = 4, .y = -3, .z = 2 } } };
    for (keys, 1..) |key, burning| {
        try std.testing.expect(try containers.furnaces.activate(key));
        const state = Containers.stateOf(FurnaceState, &base.ticking(key).?.state);
        state.burn_left = @intCast(burning * 10);
        state.burn_total = 100;
    }
    for (0..3) |_| try containers.furnaces.recordCooking(keys[0], 0, null);
    try containers.furnaces.recordCooking(keys[0], 1, 0.5);
    const space = containers.furnaces.deps.storage;
    try Turn.take(containers, 8, space);
    try std.testing.expectEqual(2, base.active_count);

    try Turn.take(containers, 100_000, space);
    try std.testing.expectEqual(0, base.active_count);
    try std.testing.expectEqual(0, base.active.len);
    try std.testing.expectEqual(0, containers.furnaces.earned.len);

    try Turn.take(containers, 8, space);
    try std.testing.expectEqual(2, base.active_count);
    for (keys, 1..) |key, burning| try std.testing.expectEqual(@as(u32, @intCast(burning * 10)), containers.furnaces.furnaceState(key.world, key.position).burn_left);
    try std.testing.expectEqual(2, containers.furnaces.earned.len);
    try containers.furnaces.recordCooking(keys[0], 0, null);
    var cooked: u32 = 0;
    var each = containers.furnaces.earned.range(0, std.math.maxInt(u256));
    while (each.next()) |entry| cooked += entry.value.count;
    try std.testing.expectEqual(5, cooked);

    // One out is gone for good.
    try base.stop(keys[1]);
    try Turn.take(containers, 100_000, space);
    try Turn.take(containers, 8, space);
    try std.testing.expectEqual(1, base.active_count);
    try std.testing.expect(containers.furnaces.isLit(keys[0]) and !containers.furnaces.isLit(keys[1]));
}

const crafting = @import("vanilla_crafting").crafting;

var live_orbs: [256]u64 = undefined;

fn liveOrbs(experience: *Experience) ![]u64 {
    return experience.live(&live_orbs);
}

/// An orb as it stands; one gone is forgotten at the end of the tick it went, and reads as gone.
fn orbOf(experience: *Experience, entity: u64) !Experience.Orb {
    const found = (try experience.get(entity)) orelse return .{ .alive = false };
    return found.orb;
}

fn bodyOf(experience: *Experience, entity: u64) !@import("entities").Body {
    return ((try experience.get(entity)) orelse return error.UnknownExperienceOrb).body orelse error.OrbGone;
}

fn setOrb(experience: *Experience, entity: u64, comptime field: []const u8, value: anytype) !void {
    var orb = try orbOf(experience, entity);
    @field(orb, field) = value;
    try experience.put(entity, orb, null);
}

fn setBody(experience: *Experience, entity: u64, comptime field: []const u8, value: anytype) !void {
    var body = try bodyOf(experience, entity);
    @field(body, field) = value;
    try experience.put(entity, try orbOf(experience, entity), body);
}
