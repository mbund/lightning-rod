const std = @import("std");
const lightning_rod = @import("lightning_rod");
const inventories = @import("inventories");
const entities = @import("entities");
const worlds = @import("worlds");
const chunks = @import("chunks");
const Batch = @import("world_blocks").Batch;
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const item_physics = @import("vanilla_item_entities").item_physics;
const ItemPhysics = item_physics.ItemPhysics;
const ItemMerging = @import("vanilla_item_entities").item_merging.ItemMerging;
const item_merging = @import("vanilla_item_entities").item_merging;
const item_state = @import("vanilla_item_entities").item;
const ItemPickup = @import("item_pickup.zig").ItemPickup;
const Players = @import("players").players.Players;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const Items = @import("vanilla_items").items.Items;
const Dimensions = @import("vanilla_content").dimensions.Dimensions;
const ClientRegistries = @import("vanilla_content").client_registries.ClientRegistries;
const hazards_module = @import("item_hazards.zig");
const ItemReplication = @import("item_replication.zig").ItemReplication;
const replication = @import("replication");

const Models = replication.models.Models;
const Model = replication.models.Model;
const Classes = replication.models.Classes;

const Level = @import("vanilla_bodies").body.Level;
const BlockEdits = @import("vanilla_bodies").block_edits.BlockEdits;
const DamageTypes = @import("vanilla_bodies").damage_types.DamageTypes;
const Rain = @import("vanilla_bodies").rain.Rain;
const assert = std.debug.assert;

pub const ItemTick = struct {
    pub const id = "minecraft:item_tick";

    pub const Configuration = struct {
        /// Seeds what pushes items out of blocks they are stuck in: vanilla's Entity.random.
        seed: u64 = 0x6974656d73,
        /// Send items as vanilla's ServerEntity does, for measuring against.
        vanilla_sync: bool = false,
    };

    pub const Dependencies = struct {
        dropped: *ItemEntities,
        physics: *ItemPhysics,
        merging: *ItemMerging,
        pickup: *ItemPickup,
        players: *Players,
        /// The world border items collide with, when the server has one.
        world_border: ?*WorldBorder = null,
        entities: *entities.Entities,
        inventories: *inventories.Inventories,
        items: *Items,
        worlds: *worlds.Worlds,
        dimensions: *Dimensions,
        client: *ClientRegistries,
        block_edits: *BlockEdits,
        rain: *Rain,
        damage_types: *DamageTypes,
        /// What sends items to clients: without it, as where items alone are tested, nothing does.
        syncs: ?*replication.entity_sync.EntitySyncs = null,
        generators: *lightning_rod.Generators,
    };

    deps: Dependencies,
    /// What went wrong disturbing client models from inside a block notification, told at the next
    /// tick.
    failure: ?anyerror = null,
    stepped: u64 = 0,
    merged: u64 = 0,
    /// The world the last item was in and whether its dimension is ultrawarm, as items come in
    /// runs of one world.
    last_world: ?u32 = null,
    last_ultrawarm: bool = false,
    hazards: hazards_module.Hazards,
    /// Where the items near one merging are, in order.
    nearby: []entities.space.Entry,
    random: std.Random.DefaultPrng,
    /// What clients are sent of items.
    sends: ?*ItemReplication = null,
    /// What clients have of items, which step them themselves: each item's models are stepped
    /// beside it, as their clients step it.
    client_models: ?*Models = null,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*ItemTick {
        const self = try allocator.create(ItemTick);
        self.* = .{
            .deps = deps,
            .hazards = try .init(allocator, .{
                .blocks = deps.physics.deps.blocks,
                .items = deps.items,
                .client = deps.client,
                .players = deps.players,
                .worlds = deps.worlds,
                .inventories = deps.inventories,
                .levels = deps.physics.deps.levels,
                .block_edits = deps.block_edits,
                .rain = deps.rain,
                .damage_types = deps.damage_types,
            }),
            .nearby = try allocator.alloc(entities.space.Entry, 1024),
            .random = .init(config.seed),
        };
        try deps.generators.keep(id ++ ".random", .xoshiro(&self.random));
        try deps.generators.keep(id ++ ".hazards.random", self.hazards.random.generator());
        try deps.generators.keep(id ++ ".hazards.level_random", self.hazards.level_random.generator());
        try deps.generators.keep(id ++ ".hazards.sound_seeds", .xoshiro(&self.hazards.sound_seeds));
        if (deps.syncs) |syncs| {
            const sends = try ItemReplication.init(allocator, config.vanilla_sync, .{ .dropped = deps.dropped, .entities = deps.entities, .inventories = deps.inventories, .items = deps.items, .syncs = syncs });
            self.sends = sends;
            self.client_models = sends.models();
        }
        try deps.physics.deps.levels.deps.world_blocks.follow(.init(ItemTick, self, blocksChanged));
        try deps.entities.addTicker(self.ticker());
        return self;
    }

    /// Items take their turns in the one tick order, one at a time: one merging changes the
    /// next.
    pub fn ticker(self: *ItemTick) entities.Entities.Ticker {
        return .init(ItemTick, self, ItemEntities.kinds, entities.Entities.whole_blocks);
    }

    /// ServerExplosion.hurtEntities for the item in a slot: ItemEntity.hurtServer, which may
    /// destroy it, then Entity.push, which its clients are sent as an impulse.
    pub fn explode(self: *ItemTick, at: u32, damage: @import("vanilla_bodies").damage_types.DamageType, amount: f32, push: [3]f64) !void {
        const dropped = self.deps.dropped;
        const entity = dropped.deps.entities.directory.entry(at).id;
        const view = try dropped.readAt(at);
        var metadata = view.metadata;
        if (!metadata.alive) return;
        const body = view.body;
        var subject: hazards_module.Subject = .{
            .world = body.world,
            .position = body.position,
            .old_position = body.position,
            .velocity = body.velocity,
            .on_ground = metadata.on_ground,
            .fire_ticks = metadata.fire_ticks,
            .ticks_frozen = metadata.ticks_frozen,
            .health = metadata.health,
            .slot = ItemEntities.slot(body),
        };
        _ = try self.hazards.hurt(&subject, damage, amount);
        metadata.health = subject.health;
        if (subject.removed) {
            const held = try self.deps.inventories.get(ItemEntities.slot(body));
            const removed = try self.deps.inventories.set(ItemEntities.slot(body), held.revision, null);
            assert(removed);
            try dropped.retire(entity, body, &metadata);
            return;
        }
        var pushed = body;
        for (&pushed.velocity, push) |*axis, added| axis.* += added;
        // Hurt, it sends its velocity again, and pushed it has an impulse that does too.
        metadata.revision += 1;
        if (dropped.track_sync) dropped.needs_sync.insert(at);
        try dropped.putAt(entity, at, metadata);
        try dropped.moveAt(entity, at, body, pushed);
    }

    /// Clients step their items before they hear of an edit: those whose step could read an
    /// edited block are sent as they are.
    fn blocksChanged(self: *ItemTick, batch: Batch) !void {
        const section = batch.section;
        const edits = batch.edits;
        if (!entities.space.holdsEntities(section.x, section.y, section.z)) return;
        const dropped = self.deps.dropped;
        const models = self.client_models orelse return;
        const near_low: [3]f64 = .{ @floatFromInt(section.x * 16 - 1), @floatFromInt(section.y * 16 - 1), @floatFromInt(section.z * 16 - 1) };
        const near: entities.space.Box = .{ .min = near_low, .max = .{ near_low[0] + 18, near_low[1] + 18, near_low[2] + 18 } };
        const Disturb = struct {
            models: *Models,
            entities: *entities.Entities,
            section: chunks.Section,
            edits: []const chunks.BlockEdit,
            fn visit(context: *const @This(), entry: entities.space.Entry) anyerror!bool {
                const velocity = if (context.entities.body(entry.slot)) |held| held.velocity else @as([3]f64, @splat(0));
                if (editsReach(context.section, context.edits, entry.position, velocity)) context.models.disturb(entry.slot);
                return false;
            }
        };
        const disturbing: Disturb = .{ .models = models, .entities = dropped.deps.entities, .section = section, .edits = edits };
        dropped.places.space.each(section.world, near, ItemEntities.kinds, &disturbing, Disturb.visit) catch |err| {
            self.failure = err;
        };
    }

    /// Whether an item's next step could read an edited block: one within a block of its box,
    /// swept by its motion. A great many edits at once stand for every block of the section.
    fn editsReach(section: chunks.Section, edits: []const chunks.BlockEdit, position: [3]f64, velocity: [3]f64) bool {
        if (edits.len > 64) return true;
        var reach_low: [3]f64 = undefined;
        var reach_high: [3]f64 = undefined;
        for (&reach_low, &reach_high, position, velocity, [3]f64{ 0.125, 0, 0.125 }, [3]f64{ 0.125, 0.25, 0.125 }) |*from, *to, at, moving, below, above| {
            from.* = at - below - @abs(moving) - 1;
            to.* = at + above + @abs(moving) + 1;
        }
        for (edits) |edit| {
            const block: [3]f64 = .{ @floatFromInt(section.x * 16 + @as(i32, edit.index & 15)), @floatFromInt(section.y * 16 + @as(i32, edit.index >> 8)), @floatFromInt(section.z * 16 + @as(i32, (edit.index >> 4) & 15)) };
            const meets = for (reach_low, reach_high, block) |from, to, corner| {
                if (corner + 1 < from or corner > to) break false;
            } else true;
            if (meets) return true;
        }
        return false;
    }

    /// Whether lava flows strongly in the world, as in the nether, which pushes items harder.
    fn ultrawarm(self: *ItemTick, world: u32) !bool {
        if (self.last_world != world) {
            const entry = self.deps.worlds.get(world) orelse return error.Corrupt;
            self.last_ultrawarm = if (self.deps.dimensions.get(entry.dimension.name)) |dimension| dimension.ultrawarm else false;
            self.last_world = world;
        }
        return self.last_ultrawarm;
    }

    /// Before entities tick.
    pub fn prepareTick(self: *ItemTick) !void {
        if (self.failure) |err| return err;
        try self.deps.physics.deps.levels.deps.world_blocks.catchUp();
    }

    /// Items next in the tick order, in place: a still one takes its closed form, the rest their
    /// full ticks, each as its turn comes, so what one does to the next is seen.
    pub fn tickRun(self: *ItemTick, stretch: entities.Entities.Stretch) !void {
        const rows = ItemEntities.Table.stretched(stretch);
        const items = rows.items(.item);
        const bodies = rows.items(.body);
        for (stretch.slots, 0..) |slot, index| {
            if (rows.still(index) and try self.stillTick(slot, &bodies[index], &items[index])) continue;
            items[index].rest = try self.tickOne(self.deps.entities.directory.entry(slot).id, slot) orelse continue;
            items[index].quiet = 0;
            rows.setStill(index, true);
        }
    }

    /// A still item's tick, ItemTick and ItemPhysics.advance with nothing to move it: `rest`, then
    /// its merge check, which looks only when items near it changed since it last found nothing,
    /// then its age. False for one that takes its full tick: one about to despawn.
    fn stillTick(self: *ItemTick, slot: u32, body: *entities.Body, item: *ItemEntities.Item) !bool {
        const dropped = self.deps.dropped;
        var metadata = item.metadata;
        assert(metadata.alive);
        if (metadata.age != -32768 and metadata.age >= 5999) return false;
        const started = body.*;
        var rested = started;
        ItemEntities.rest(&rested, &metadata, dropped.givenIdAt(slot), item.rest.speed, item.rest.friction);
        if (entities.verify) try self.verifyRest(slot, started, item.metadata, rested, metadata);
        body.* = rested;
        var restacked = false;
        self.stepped += 1;
        if (metadata.ticks % 40 == 0 and metadata.age != -32768 and metadata.age < 6000 and metadata.pickup_delay != 32767) {
            const around = dropped.revisionAround(rested.world, rested.position, merge_reach);
            if (around != item.quiet) {
                const merged = self.merged;
                var merging = rested;
                try self.mergeWithNeighbours(dropped.deps.entities.directory.entry(slot).id, &merging, &metadata);
                // Found nothing, it looks again only once something near changes. Merged, its
                // stack changed and its state is written as its full tick writes it.
                restacked = self.merged != merged;
                item.quiet = if (restacked) 0 else dropped.revisionAround(rested.world, rested.position, merge_reach);
            } else if (entities.verify) try self.verifyQuiet(slot, rested, metadata);
        }
        if (!metadata.alive) return true;
        if (metadata.age != -32768) metadata.age += 1;
        // ItemEntity.tick: needsSync, moving by a tenth of a block otherwise.
        if (dropped.track_sync) {
            var change: f64 = 0;
            for (rested.velocity, started.velocity) |now, was| change += (now - was) * (now - was);
            if (change > 0.01) dropped.needs_sync.insert(slot);
        }
        if (restacked) try dropped.putAt(dropped.deps.entities.directory.entry(slot).id, slot, metadata) else dropped.restAt(slot, metadata);
        return true;
    }

    /// How far around an item its merge check looks: ItemEntity.mergeWithNeighbours' box grown
    /// by 0.5 sideways.
    const merge_reach = 0.75;

    /// A still item's tick held to its full tick, run on copies: pushed by nothing, burning
    /// nothing, and moved as `rest` moved it.
    fn verifyRest(self: *ItemTick, slot: u32, body: entities.Body, metadata: ItemEntities.Metadata, rested: entities.Body, after: ItemEntities.Metadata) !void {
        const level = self.deps.physics.level(body.world);
        const warm = try self.ultrawarm(body.world);
        var pushed = body;
        const fluids = try self.deps.physics.push(&level, &pushed, warm);
        var subject: hazards_module.Subject = .{
            .world = body.world,
            .position = body.position,
            .old_position = body.position,
            .velocity = pushed.velocity,
            .on_ground = metadata.on_ground,
            .fire_ticks = metadata.fire_ticks,
            .ticks_frozen = metadata.ticks_frozen,
            .health = metadata.health,
            .slot = ItemEntities.slot(body),
        };
        try self.hazards.burn(&subject, false);
        var hooked: hazards_module.Hook = .{ .hazards = &self.hazards, .subject = &subject };
        var random = self.random;
        const advanced = try self.deps.physics.advanceRandomly(&level, self.deps.dropped.givenIdAt(slot), after.ticks, pushed, metadata.ground(), fluids, metadata.stuck.multiplier(), hooked.physics(), random.random());
        var again = advanced.body;
        const around = try self.deps.physics.push(&level, &again, warm);
        const agrees = fluids.water == 0 and fluids.lava == 0 and around.water == 0 and around.lava == 0 and std.meta.eql(advanced.body, rested) and
            std.meta.eql(again, rested) and std.meta.eql(advanced.ground, metadata.ground()) and !advanced.crossed_block and
            !subject.hurt and !subject.removed and subject.fire_ticks == 0 and subject.ticks_frozen == 0 and subject.health == metadata.health and
            (!advanced.moved or std.mem.allEqual(f64, &subject.stuck, 0));
        if (!agrees) {
            std.debug.print("still item {d} at {any} parts from its full tick: rested {any}, full {any} ground {any} fluids {any} {any}\n", .{ slot, body.position, rested, advanced.body, advanced.ground, fluids, around });
            @panic("a still item's tick parts from its full tick");
        }
    }

    /// A still item that skips its merge check would have merged with nothing: no item in its
    /// box takes a merge with it.
    fn verifyQuiet(self: *ItemTick, slot: u32, body: entities.Body, metadata: ItemEntities.Metadata) !void {
        const dropped = self.deps.dropped;
        const own = (try self.deps.inventories.get(ItemEntities.slot(body))).stack orelse return error.Corrupt;
        const maximum = try dropped.stackLimit(own);
        const mine: item_state.State = .{ .stack = own, .maximum_stack = maximum, .age = metadata.age, .pickup_delay = metadata.pickup_delay, .owner = metadata.owner };
        const within: entities.Feet = .{ .low = .{ body.position[0] - merge_reach, body.position[1] - 0.25, body.position[2] - merge_reach }, .high = .{ body.position[0] + merge_reach, body.position[1] + 0.25, body.position[2] + merge_reach } };
        const Look = struct {
            tick: *ItemTick,
            slot: u32,
            body: entities.Body,
            mine: item_state.State,
            fn visit(look: *@This(), candidate: entities.space.Entry) anyerror!bool {
                if (candidate.slot == look.slot) return false;
                const here = look.body.position;
                const at = candidate.position;
                if (@abs(here[0] - at[0]) >= 0.75 or @abs(here[1] - at[1]) >= 0.25 or @abs(here[2] - at[2]) >= 0.75) return false;
                const view = try look.tick.deps.dropped.readAt(candidate.slot);
                if (!view.metadata.alive) return false;
                const other = (try look.tick.deps.inventories.get(ItemEntities.slot(view.body))).stack orelse return error.Corrupt;
                if (!inventories.Stack.sameItem(look.mine.stack, other)) return false;
                const theirs: item_state.State = .{ .stack = other, .maximum_stack = look.mine.maximum_stack, .age = view.metadata.age, .pickup_delay = view.metadata.pickup_delay, .owner = view.metadata.owner };
                if (item_merging.wouldMerge(look.mine, theirs)) {
                    std.debug.print("still item {d} skipped a merge check that merges with {d}\n", .{ look.slot, candidate.slot });
                    @panic("a still item's skipped merge check would merge");
                }
                return false;
            }
        };
        var look: Look = .{ .tick = self, .slot = slot, .body = body, .mine = mine };
        try dropped.places.space.eachWithin(body.world, within, ItemEntities.kinds, self.nearby, &look, Look.visit);
    }

    pub fn finishTick(_: *ItemTick) !void {}

    /// ItemEntity.tick, and what the block it rests on takes from its slide when it left the item
    /// resting where it was, on that block alone, with nothing around acting on it: its next ticks
    /// are the closed form until something near changes.
    fn tickOne(self: *ItemTick, entity: entities.Id, at: u32) !?ItemEntities.Rest {
        const dropped = self.deps.dropped;
        const view = try dropped.readAt(at);
        var metadata = view.metadata;
        if (!metadata.alive) return null;
        var body = view.body;
        const level = self.deps.physics.level(body.world);
        // Visited but not ticked: moved this tick where nothing ticks.
        if (!dropped.places.ticks(ItemEntities.columnOf(body))) return null;
        const before = body.position;
        metadata.ticks +%= 1;

        // Entity.baseTick: pushed by currents, then burning down.
        var pushed = body;
        const fluids = try self.deps.physics.push(&level, &pushed, try self.ultrawarm(body.world));
        var subject: hazards_module.Subject = .{
            .world = body.world,
            .position = body.position,
            .old_position = body.position,
            .velocity = pushed.velocity,
            .on_ground = metadata.on_ground,
            .fire_ticks = metadata.fire_ticks,
            .ticks_frozen = metadata.ticks_frozen,
            .health = metadata.health,
            .slot = ItemEntities.slot(body),
        };
        const was_burning = metadata.fire_ticks > 0;
        // Entity.isInLava, which is false on an entity's first tick.
        try self.hazards.burn(&subject, metadata.ticks > 1 and fluids.lava > 0);
        var advanced: ItemPhysics.Result = .{ .body = pushed, .ground = metadata.ground(), .crossed_block = false };
        var hooked: hazards_module.Hook = .{ .hazards = &self.hazards, .subject = &subject };
        if (!subject.removed) {
            if (metadata.pickup_delay > 0 and metadata.pickup_delay != 32767) metadata.pickup_delay -= 1;
            advanced = try self.deps.physics.advanceRandomly(&level, self.deps.dropped.givenIdAt(at), metadata.ticks, pushed, metadata.ground(), fluids, metadata.stuck.multiplier(), hooked.physics(), self.random.random());
            if (advanced.moved) metadata.stuck = ItemEntities.Stuck.of(subject.stuck);
        }
        metadata.stand(advanced.ground);
        metadata.fire_ticks = subject.fire_ticks;
        metadata.ticks_frozen = @intCast(subject.ticks_frozen);
        metadata.health = subject.health;
        // Burning shows on the item, and a hurt item sends its velocity again.
        if (subject.hurt or was_burning != (metadata.fire_ticks > 0)) metadata.revision += 1;

        if (!std.meta.eql(body, advanced.body)) {
            try dropped.moveAt(entity, at, body, advanced.body);
            metadata.revision += 1;
            body = advanced.body;
        }
        const moved_revision = metadata.revision;

        if (subject.removed) {
            // ItemEntity.hurtServer: an item with no health left is destroyed.
            const held = try self.deps.inventories.get(ItemEntities.slot(body));
            const removed = try self.deps.inventories.set(ItemEntities.slot(body), held.revision, null);
            assert(removed);
            try dropped.retire(entity, body, &metadata);
            return null;
        }

        self.stepped += 1;
        const interval: u32 = if (advanced.crossed_block) 2 else 40;
        if (metadata.ticks % interval == 0 and metadata.age != -32768 and metadata.age < 6000 and metadata.pickup_delay != 32767) try self.mergeWithNeighbours(entity, &body, &metadata);

        if (metadata.alive and metadata.age != -32768) metadata.age += 1;
        // ItemEntity.tick's second Entity.updateWaterState, after moving and merging: pushed
        // again by the currents where it ended up.
        if (metadata.alive) {
            var again = body;
            const around = try self.deps.physics.push(&level, &again, try self.ultrawarm(body.world));
            // ItemEntity.tick: needsSync, in fluid or moving otherwise by a tenth of a block.
            if (dropped.track_sync) {
                const started = view.body.velocity;
                var change: f64 = 0;
                for (again.velocity, started) |now, was| change += (now - was) * (now - was);
                if (around.water > 0 or around.lava > 0 or change > 0.01) dropped.needs_sync.insert(at);
            }
            if (!std.meta.eql(again, body)) {
                try dropped.moveAt(entity, at, body, again);
                metadata.revision += 1;
                body = again;
            }
            // Its clients step it too: their models step beside it, and are held to it.
            if (self.client_models) |models| try self.stepModels(models, &level, entity, at, body, metadata.on_ground);
        }
        const world = self.deps.worlds.get(body.world) orelse return error.UnknownWorld;
        const void_y: f64 = @floatFromInt(world.dimension.minimumSection() * 16 - 64);

        if (metadata.alive and (metadata.age >= 6000 or body.position[1] < void_y)) {
            const held = try self.deps.inventories.get(ItemEntities.slot(body));
            const removed = try self.deps.inventories.set(ItemEntities.slot(body), held.revision, null);
            assert(removed);
            try dropped.retire(entity, body, &metadata);
        }

        if (!metadata.alive) return null;
        try dropped.putAt(entity, at, metadata);
        const restful = advanced.moved and advanced.ground.on and !advanced.crossed_block and std.meta.eql(before, body.position) and
            fluids.water == 0 and fluids.lava == 0 and metadata.fire_ticks == 0 and metadata.ticks_frozen == 0 and !subject.hurt and
            metadata.stuck == .none and (metadata.age == -32768 or metadata.age < 5999) and metadata.revision == moved_revision;
        return if (restful) try self.deps.physics.rest(&level, body) else null;
    }

    /// Steps an item's models, each as the clients holding it step the item, and has them judged
    /// against the item as it now is. Clients whose steps would differ, by their release's rules or
    /// by whether their own tick count moves an item at rest this tick, are stepped apart.
    fn stepModels(self: *ItemTick, models: *Models, level: *const Level, entity: entities.Id, slot: u32, body: entities.Body, on_ground: bool) !void {
        const entries = (try models.begin(slot, entity)) orelse return;
        const given = self.deps.dropped.givenIdAt(slot);
        const warm = try self.ultrawarm(body.world);
        for (entries) |entry| {
            var left = entry.classes;
            while (left != 0) {
                const first: u8 = @ctz(left);
                const way = stepWay(models, first, entry.model, given);
                var alike: Classes = 0;
                var each = left;
                while (each != 0) : (each &= each - 1) {
                    const class: u8 = @ctz(each);
                    if (stepWay(models, class, entry.model, given) == way) alike |= @as(Classes, 1) << @intCast(class);
                }
                left &= ~alike;
                var state = body;
                state.position = entry.model.position;
                state.velocity = entry.model.velocity;
                const fluids = try self.deps.physics.push(level, &state, warm);
                const stepped = try self.deps.physics.advanceClient(level, given, models.ticksOf(first), state, .{ .on = entry.model.on_ground, .no_blocks = entry.model.on_ground_no_blocks }, fluids, ItemPhysics.releaseOf(models.rulesOf(first)));
                var after = stepped.body;
                _ = try self.deps.physics.push(level, &after, warm);
                const model: Model = .{ .position = after.position, .velocity = after.velocity, .on_ground = stepped.ground.on, .on_ground_no_blocks = stepped.ground.no_blocks, .base = entry.model.base, .based = entry.model.based, .settled = std.mem.eql(u64, @ptrCast(&entry.model.position), @ptrCast(&after.position)) };
                // Each class, as whether its tick count moves the item next tick is its own.
                var each_alike = alike;
                while (each_alike != 0) : (each_alike &= each_alike - 1) {
                    const class: u8 = @ctz(each_alike);
                    models.put(model, @as(Classes, 1) << @intCast(class), standsStill(model, models.ticksOf(class) + 1, given));
                }
            }
        }
        models.judge(.{ .position = body.position, .velocity = body.velocity, .on_ground = on_ground });
    }

    /// Whether a client will not move an item next tick, its tick count then `ticks`: at rest on
    /// the ground, off its tick of four.
    fn standsStill(model: Model, ticks: u32, given: u32) bool {
        const across = model.velocity[0] * model.velocity[0] + model.velocity[2] * model.velocity[2];
        return model.on_ground and !(across > @as(f64, @as(f32, 0.00001))) and !item_physics.movesOnPhase(ticks, given);
    }

    /// What decides a class's step from a model: its rules, and, on the ground, whether its tick
    /// count moves it this tick. Classes alike in both step alike.
    fn stepWay(models: *const Models, class: u8, model: Model, given: u32) u8 {
        const rules = models.rulesOf(class);
        const gated = model.on_ground and item_physics.movesOnPhase(models.ticksOf(class), given);
        return rules * 2 + @intFromBool(gated or !model.on_ground);
    }

    /// ItemEntity.mergeWithNeighbours: the items in its box grown by 0.5 sideways, in vanilla's
    /// order, merge into it or it into them while its stack has room.
    fn mergeWithNeighbours(self: *ItemTick, entity: entities.Id, body: *entities.Body, metadata: *ItemEntities.Metadata) !void {
        // A full stack finds out when its stack is read, once there is something to merge with.
        // Only those within it merge: the rest are passed over before they are put in order.
        const within: entities.Feet = .{ .low = .{ body.position[0] - 0.75, body.position[1] - 0.25, body.position[2] - 0.75 }, .high = .{ body.position[0] + 0.75, body.position[1] + 0.25, body.position[2] + 0.75 } };
        var merging: struct { tick: *ItemTick, entity: entities.Id, body: *entities.Body, metadata: *ItemEntities.Metadata, own: ?Own = null } = .{ .tick = self, .entity = entity, .body = body, .metadata = metadata };
        try self.deps.dropped.places.space.eachWithin(body.world, within, ItemEntities.kinds, self.nearby, &merging, struct {
            fn visit(context: *@TypeOf(merging), candidate: entities.space.Entry) anyerror!bool {
                if (candidate.id == context.entity) return false;
                // The index knows where each is: those out of the box are not read.
                const at = candidate.position;
                const here = context.body.position;
                if (@abs(here[0] - at[0]) >= 0.75 or @abs(here[1] - at[1]) >= 0.25 or @abs(here[2] - at[2]) >= 0.75) return false;
                return switch (try context.tick.mergeWith(context.entity, context.body.*, context.metadata, &context.own, candidate)) {
                    .next => false,
                    .done => true,
                };
            }
        }.visit);
    }

    const Merge = enum { next, done };

    /// The merging item's stack, read once a neighbour is near enough to merge, and again once a
    /// merge changed it.
    const Own = struct { contents: inventories.Contents, maximum: u16 };

    /// One neighbour, as ItemEntity.tryToMerge takes it.
    fn mergeWith(self: *ItemTick, entity: entities.Id, body: entities.Body, metadata: *ItemEntities.Metadata, own: *?Own, candidate: entities.space.Entry) !Merge {
        const dropped = self.deps.dropped;
        const other_id = candidate.id;
        // The space gave its slot: it is not found again by its id.
        const view = try dropped.readAt(candidate.slot);
        var other_meta = view.metadata;
        const other = view.body;
        if (!other_meta.alive or other_meta.owner != metadata.owner or other_meta.age == -32768 or other_meta.age >= 6000 or other_meta.pickup_delay == 32767) return .next;
        assert(other.world == body.world);
        if (@abs(body.position[0] - other.position[0]) >= 0.75 or @abs(body.position[1] - other.position[1]) >= 0.25 or @abs(body.position[2] - other.position[2]) >= 0.75) return .next;
        if (own.* == null) {
            const contents = try self.deps.inventories.get(ItemEntities.slot(body));
            own.* = .{ .contents = contents, .maximum = try dropped.stackLimit(contents.stack orelse return error.Corrupt) };
        }
        const first = own.*.?.contents;
        const held = first.stack.?;
        const maximum = own.*.?.maximum;
        if (held.count >= maximum) return .done;
        const second = try self.deps.inventories.get(ItemEntities.slot(other));
        if (second.stack == null) return error.Corrupt;
        if (!inventories.Stack.sameItem(held, second.stack.?)) return .next;
        const merged = self.deps.merging.merge(
            .{ .stack = held, .maximum_stack = maximum, .age = metadata.age, .pickup_delay = metadata.pickup_delay, .owner = metadata.owner },
            .{ .stack = second.stack.?, .maximum_stack = maximum, .age = other_meta.age, .pickup_delay = other_meta.pickup_delay, .owner = other_meta.owner },
        ) orelse return .next;
        const remainder = if (merged.source) |source| source.stack else null;
        const committed = try self.deps.inventories.editMany(&.{
            .{ .slot = ItemEntities.slot(body), .revision = first.revision, .stack = if (merged.destination_is_first) merged.destination.stack else remainder },
            .{ .slot = ItemEntities.slot(other), .revision = second.revision, .stack = if (merged.destination_is_first) remainder else merged.destination.stack },
        });
        assert(committed);
        own.* = null;
        dropped.restacked(entity);
        dropped.restacked(other_id);
        metadata.revision += 1;
        other_meta.revision += 1;
        const destination = if (merged.destination_is_first) metadata else &other_meta;
        destination.age = merged.destination.age;
        destination.pickup_delay = merged.destination.pickup_delay;
        if (merged.source == null) {
            if (merged.destination_is_first) try dropped.retire(other_id, other, &other_meta) else try dropped.retire(entity, body, metadata);
        }
        try dropped.put(other_id, other_meta);
        self.merged += 1;
        if (!metadata.alive) return .done;
        const now_held = if (merged.destination_is_first) merged.destination.stack else remainder;
        if (now_held == null or now_held.?.count >= maximum) return .done;
        return .next;
    }
};
