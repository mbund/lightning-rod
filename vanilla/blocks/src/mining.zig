const EnchantmentRegistry = @import("vanilla_items").enchantment_registry.EnchantmentRegistry;
const MiningRegistry = @import("mining_registry.zig").MiningRegistry;
const loot_tables = @import("vanilla_items").loot;
const bit_sets = @import("lightning_rod").system.bit_sets;
const SpatialIndex = @import("players").player_spatial.Index;
const SpatialGroups = @import("players").player_spatial.Groups;
const IndexSet = @import("lightning_rod").system.IndexSet;
const Visibility = @import("replication").visibility.Visibility;
const game_data = @import("game_data");
const std = @import("std");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const metrics = @import("metrics");
const wire_1_21_5 = @import("wire_1_21_5");
const wire_26_3 = @import("wire_26_3");
const packets = @import("minecraft_packets");
const block_changes = @import("terrain").block_changes;
const block_actions = @import("block_actions.zig");
const chunks = @import("chunks");
const minecraft = @import("minecraft_model");
const inventories = @import("inventories");
const sessions = @import("sessions");
const worlds = @import("worlds");
const storage = @import("storage");
const Players = @import("players").players.Players;
const player_ticks = @import("players").player_ticks;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const Input = @import("players").input.Input;
const Items = @import("vanilla_items").items.Items;
const Durability = @import("vanilla_items").item_properties.Durability;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const BlockLoot = @import("block_loot.zig").BlockLoot;
const Levels = @import("vanilla_bodies").levels.Levels;
const StatusEffects = @import("vanilla_survival").status_effects.StatusEffects;
const effect_ids = @import("vanilla_survival").effects.ids;
const Streaming = @import("terrain").streaming.Streaming;

const Chunks = chunks.Chunks;

const Blocks = @import("vanilla_content").blocks.Blocks;
const EquipmentAttributes = @import("vanilla_items").equipment_attributes.EquipmentAttributes;
const Effects = @import("vanilla_world").world_effects.Effects;
const state_names = @import("vanilla_content").state_names;

const assert = std.debug.assert;

pub const Mining = struct {
    pub const Registry = MiningRegistry;
    pub const id = "minecraft:mining";

    pub const Configuration = struct { loot_scratch_bytes: usize = 64 * 1024 };

    pub const Dependencies = struct {
        enchantments: *EnchantmentRegistry,
        attributes: *EquipmentAttributes,
        block_definitions: *Blocks,
        definitions: *Registry,
        visibility: *Visibility,
        streaming: ?*Streaming = null,
        metrics: *metrics.Registry,
        storage: storage.Space,
        players: *Players,
        player_states: *PlayerStates,
        world_border: *WorldBorder,
        input: *Input,
        inventories: *inventories.Inventories,
        items: *Items,
        durability: *Durability,
        worlds: *worlds.Worlds,
        chunks: *Chunks,
        world_blocks: *WorldBlocks,
        menus: *PlayerInventory,
        loot: *BlockLoot,
        levels: *Levels,
        blocks: *block_changes.BlockChanges,
        actions: *block_actions.BlockActions,
        player_ticks: *player_ticks.PlayerTicks,
        status_effects: *StatusEffects,
    };

    const State = struct {
        generation: u32 = 0,
        teleport_id: i32 = 0,
        position: minecraft.BlockPosition = .{ .x = 0, .y = 0, .z = 0 },
        started: u64 = 0,
        active: bool = false,
        finishing: bool = false,
        stage: i8 = -1,
        selected_slot: u4 = 0,
        tool: BlockLoot.Tool = .{},
    };

    const View = struct {
        valid: bool = false,
        visibility_revision: u64 = 0,
        interested: bit_sets.Row = .{},
        watchers: bit_sets.Row = .{},
        current: bit_sets.Row = .{},
        pending: bit_sets.Row = .{},
        stage: i8 = -1,
        position: minecraft.BlockPosition = .{ .x = 0, .y = 0, .z = 0 },
    };

    const Observer = struct {
        generation: u32 = 0,
        life: u32 = 0,
        world: u32 = 0,
        ready: bool = false,
        cell: [2]i64 = @splat(0),
    };

    deps: Dependencies,
    actors: IndexSet,
    spatial_changes: SpatialIndex,
    neighborhoods: SpatialGroups,
    states: []State,
    views: []View,
    observers: []Observer,
    render_distance: i32 = 0,
    observer_checks: metrics.Counter,
    pair_checks: metrics.Counter,
    audience_checks: metrics.Counter,
    loot_scratch: std.heap.FixedBufferAllocator,
    selections: bit_sets.Matrix,
    scratch: bit_sets.Matrix,
    targets: []sessions.Service.Target,
    deliveries: []sessions.Service.Delivery,
    effects: Effects,
    /// Fire and soul fire, which BaseFireBlock breaks with a sound for all and no particles.
    fires: [2]u16,

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Mining {
        return allocate(allocator, configuration, deps);
    }

    pub fn allocate(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Mining {
        const self = try allocator.create(Mining);
        const states = try allocator.alloc(State, deps.players.records.len);
        @memset(states, .{});
        const views = try allocator.alloc(View, states.len);
        @memset(views, .{});
        const observers = try allocator.alloc(Observer, states.len);
        @memset(observers, .{});
        const selections = try bit_sets.Matrix.init(allocator, try std.math.mul(usize, states.len, 4), deps.players.records.len);
        for (views, 0..) |*view, index| {
            view.interested = selections.row(index * 4);
            view.watchers = selections.row(index * 4 + 1);
            view.pending = selections.row(index * 4 + 2);
            view.current = selections.row(index * 4 + 3);
        }
        self.* = .{
            .actors = try IndexSet.init(allocator, states.len),
            .spatial_changes = try SpatialIndex.init(allocator, try std.math.mul(usize, 2, states.len)),
            .neighborhoods = try SpatialGroups.init(allocator, states.len),
            .selections = selections,
            .scratch = try bit_sets.Matrix.init(allocator, 12, states.len),
            .targets = try allocator.alloc(sessions.Service.Target, states.len),
            .deliveries = try allocator.alloc(sessions.Service.Delivery, states.len),
            .deps = deps,
            .states = states,
            .views = views,
            .observers = observers,
            .observer_checks = try deps.metrics.counter(.{ .name = "mining.replication.observers", .description = "Player snapshots examined for mining audience changes" }),
            .pair_checks = try deps.metrics.counter(.{ .name = "mining.replication.pairs", .description = "Pending mining recipient states examined" }),
            .audience_checks = try deps.metrics.counter(.{ .name = "mining.replication.audience", .description = "Spatial candidates examined for mining audience changes" }),
            .loot_scratch = .init(try allocator.alloc(u8, configuration.loot_scratch_bytes)),
            .effects = try .init(allocator, deps.players),
            .fires = .{ state_names.block("minecraft:fire") orelse return error.UnknownBlock, state_names.block("minecraft:soul_fire") orelse return error.UnknownBlock },
        };
        try deps.players.observeDig(self, onDig);
        inline for (packets.protocols.implementations) |Version| {
            const Serverbound = Version.Protocol.play.toServer.PacketName;
            if (@hasField(Serverbound, "swing")) try deps.input.onVersion(Version, .swing, self, onSwing);
            if (@hasField(Serverbound, "punch")) try deps.input.onVersion(Version, .punch, self, onPunch);
        }
        try deps.player_ticks.on(.entity, .init(Mining, self, turn));
        try deps.player_ticks.on(.after_entities, .init(Mining, self, afterEntities));
        return self;
    }

    fn disclosed(self: *const Mining, source: usize, recipient: usize) bool {
        const streaming = self.deps.streaming orelse return true;
        const subject = &self.deps.players.records[source];
        const observer = &self.deps.players.records[recipient];
        return streaming.snapshotVisibility().boundsVisible(recipient, observer, subject.world, .{
            .minimum = .{ @intFromFloat(@floor(subject.position.x - 0.3)), @intFromFloat(@floor(subject.position.y)), @intFromFloat(@floor(subject.position.z - 0.3)) },
            .maximum = .{ @intFromFloat(@ceil(subject.position.x + 0.3)), @intFromFloat(@ceil(subject.position.y + 1.8)), @intFromFloat(@ceil(subject.position.z + 0.3)) },
        });
    }

    fn onSwing(self: *Mining, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_swing.Reader) !void {
        const hand, const done = body.hand() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        self.swing(handle, if (hand == 0) Players.Animation.swing_main_hand else Players.Animation.swing_off_hand);
    }

    /// From 26.3 handlePunch, which swings the main hand.
    fn onPunch(self: *Mining, handle: sessions.Handle, body: wire_26_3.play.toServer.packet_punch.Reader) !void {
        body.finish() catch return error.InvalidPacket;
        self.swing(handle, Players.Animation.swing_main_hand);
    }

    /// LivingEntity.swing: whoever sees the player sees its arm swing.
    fn swing(self: *Mining, handle: sessions.Handle, animation: u8) void {
        const players = self.deps.players;
        const player = players.records[handle.index];
        if (player.stage != .ready) return;
        var candidates = players.nearby(player.world, player.position, players.config.render_distance);
        const targets = self.targets;
        const deliveries = self.deliveries;
        var count: usize = 0;
        while (candidates.next()) |other| {
            if (!self.deps.visibility.player_entity.allows(handle, other)) continue;
            const observer = players.records[other];
            const recipient = observer.handle orelse continue;
            if (other == handle.index or observer.world != player.world or observer.stage != .ready) continue;
            if (!players.sees(observer, player.position)) continue;
            if (!self.disclosed(handle.index, other)) continue;
            targets[count] = .{ .handle = recipient, .protocol = observer.protocol };
            count += 1;
        }
        players.deps.packets.fanout(Players.write_swing, targets[0..count], .{ @as(i32, @intCast(handle.index + 1)), animation }, 2048, deliveries[0..count]) catch |err|
            std.debug.panic("invalid server packet: {s}", .{@errorName(err)});
    }

    fn evaluateBlock(self: *Mining, player: *const Players.Player, state: *State, block: u16, position: minecraft.BlockPosition, tool: ?inventories.Stack) !Registry.Result {
        self.loot_scratch.reset();
        var result = try self.deps.definitions.evaluateContext(self.deps.items, .{
            .actor = player,
            .world = player.world,
            .position = position,
            .state = block,
            .tool = tool,
            .tick = self.deps.players.ticks,
        }, (try state.tool.resolve(self.deps.items, tool)).kind, &self.loot_scratch);
        const player_index = player.handle.?.index;
        if (result.speed > 1) result.speed += @floatCast(try self.deps.attributes.value(player_index, "minecraft:mining_efficiency"));
        // MobEffectUtil.hasDigSpeed: haste or conduit power, the stronger, quicken digging, and
        // mining fatigue slows it.
        const effects = self.deps.status_effects;
        const haste = effects.amplifier(player_index, effect_ids.haste);
        const conduit = effects.amplifier(player_index, effect_ids.conduit_power);
        if (haste != null or conduit != null) {
            const level = @max(if (haste) |value| @as(i32, value) else 0, if (conduit) |value| @as(i32, value) else 0);
            result.speed *= 1.0 + @as(f32, @floatFromInt(level + 1)) * 0.2;
        }
        if (effects.amplifier(player_index, effect_ids.mining_fatigue)) |level| result.speed *= switch (level) {
            0 => 0.3,
            1 => 0.09,
            2 => 0.0027,
            else => 8.1e-4,
        };
        result.speed *= @floatCast(try self.deps.attributes.value(player_index, "minecraft:block_break_speed"));
        const eye_y = player.position.y + if (player.flags.sneaking) @as(f64, 1.27) else @as(f64, 1.62);
        const eye: chunks.Position = .{ .x = @intFromFloat(@floor(player.position.x)), .y = @intFromFloat(@floor(eye_y)), .z = @intFromFloat(@floor(player.position.z)) };
        const fluid = self.deps.block_definitions.properties[(try self.deps.world_blocks.read(1, player.world, .{eye}))[0]];
        if (fluid.fluid == .water) {
            const above = self.deps.block_definitions.properties[(try self.deps.world_blocks.read(1, player.world, .{.{ .x = eye.x, .y = eye.y + 1, .z = eye.z }}))[0]];
            const height: f64 = if (above.fluid == .water) 1 else fluid.height();
            if (eye_y < @as(f64, @floatFromInt(eye.y)) + height) result.speed *= @floatCast(try self.deps.attributes.value(player_index, "minecraft:submerged_mining_speed"));
        }
        return result;
    }

    fn onDig(self: *Mining, handle: sessions.Handle, dig: minecraft.Dig) !void {
        const action = dig.action;
        const position = dig.position;
        const sequence = dig.sequence;
        const players = self.deps.players;
        const player = players.records[handle.index];
        const status = self.deps.player_states.of(&player);
        if (player.stage != .ready or status.health == 0) return;
        const state = &self.states[handle.index];
        if (state.generation != handle.generation or state.teleport_id != player.teleport_id)
            state.* = .{ .generation = handle.generation, .teleport_id = player.teleport_id, .selected_slot = status.selected_slot };
        state.selected_slot = status.selected_slot;
        self.deps.blocks.acknowledge(&player, sequence);
        if (action == .cancel) {
            state.active = false;
            state.finishing = false;
            state.stage = -1;
            return;
        }
        if (action != .start and action != .finish) return;
        if (status.gamemode == .spectator or status.gamemode == .adventure) return;
        const dimension = self.deps.worlds.get(player.world).?.dimension;
        const minimum_y = dimension.minimumSection() * 16;
        if (position.y < minimum_y or position.y >= minimum_y + @as(i32, @intCast(dimension.sectionCount() * 16))) return;
        const dx = player.position.x - (@as(f64, @floatFromInt(position.x)) + 0.5);
        const dy = player.position.y + 1.62 - (@as(f64, @floatFromInt(position.y)) + 0.5);
        const dz = player.position.z - (@as(f64, @floatFromInt(position.z)) + 0.5);
        if (dx * dx + dy * dy + dz * dz > 36) return;
        // ServerPlayerGameMode.handleBlockBreakAction: nothing outside the border starts to break.
        if (action == .start and !self.deps.world_border.containsBlock(player.world, position.x, position.z)) return;
        const block = (try self.deps.world_blocks.read(1, player.world, .{.{ .x = position.x, .y = position.y, .z = position.z }}))[0];
        if (block == 0 or block >= game_data.registry.block_state_to_block.len) return;
        const slot: inventories.Slot = .{ .owner = player.uuid, .index = 36 + @as(u16, status.selected_slot) };
        const held = try self.deps.inventories.get(slot);
        const evaluation = try self.evaluateBlock(&player, state, block, position, held.stack);
        if (!evaluation.diggable or evaluation.hardness < 0) return;
        const delta = if (evaluation.hardness == 0) std.math.inf(f32) else evaluation.speed / evaluation.hardness / @as(f32, if (evaluation.harvest) 30 else 100) / @as(f32, if (player.on_ground) 1 else 5);
        const current_tick = players.ticks + 1;
        if (action == .start) {
            state.position = .{ .x = position.x, .y = position.y, .z = position.z };
            state.started = current_tick;
            state.active = true;
            state.finishing = false;
            // ServerPlayerGameMode.handleBlockBreakAction breaks creative and instant digs as the
            // packet is handled, so the moves after it find the block gone.
            if (status.gamemode == .creative or delta >= 1) try self.destroy(handle.index, state, block, evaluation, held);
        } else if (state.active and std.meta.eql(state.position, minecraft.BlockPosition{ .x = position.x, .y = position.y, .z = position.z })) {
            if (delta * @as(f32, @floatFromInt(current_tick - state.started + 1)) >= 0.7) {
                try self.destroy(handle.index, state, block, evaluation, held);
            } else state.finishing = true;
        }
    }

    /// ServerPlayerGameMode.destroyAndAck: the block a player dug is broken and its digging ends.
    /// A block an action denies is put back for the player.
    fn destroy(self: *Mining, index: usize, state: *State, block: u16, evaluation: Registry.Result, held: inventories.Contents) !void {
        const players = self.deps.players;
        const player = players.records[index];
        const handle = player.handle.?;
        const creative = self.deps.player_states.records[index].gamemode == .creative;
        const position: chunks.Position = .{ .x = state.position.x, .y = state.position.y, .z = state.position.z };
        const slot: inventories.Slot = .{ .owner = player.uuid, .index = 36 + @as(u16, state.selected_slot) };
        defer {
            state.active = false;
            state.finishing = false;
            state.stage = -1;
        }
        // ServerPlayerGameMode.destroyBlock: Level.removeBlock, so what the block
        // held drops first, then the tool wears, then Block.playerDestroy with the
        // tool as it was: hunger, the loot thrown, then the experience.
        const fire = std.mem.indexOfScalar(u16, &self.fires, game_data.registry.block_state_to_block[block]) != null;
        // BaseFireBlock.playerWillDestroy: the fire goes out with a sound everyone near hears.
        if (fire) self.effects.worldEvent(player.world, position, 1009, 0);
        self.loot_scratch.reset();
        const removed = try self.deps.actions.apply(.{
            .action = .remove,
            .player = &player,
            .position = position,
            .state = block,
        });
        if (removed == .denied) {
            try self.deps.blocks.correct(player.world, position);
            return;
        }
        if (removed == .pass or evaluation.replacement != 0) try self.deps.world_blocks.set(player.world, &.{.{ .position = position, .state = evaluation.replacement }}, .{});
        var worn = held.stack;

        if (!creative) {
            const tool = if (held.stack) |stack| try self.deps.items.acquire(stack) else null;
            defer if (tool) |prepared| prepared.release();
            // ItemStack.mineBlock.
            if (held.stack) |stack| {
                if (evaluation.hardness != 0 and evaluation.tool_damage > 0) worn = try self.deps.durability.wear(stack, .{
                    .amount = @intCast(evaluation.tool_damage),
                    .slot = 0,
                    .actor = &player,
                    .random = self.deps.levels.stdRandom(),
                    .scratch = &self.loot_scratch,
                });
            }
            if (evaluation.harvest and evaluation.diggable) {
                self.deps.player_states.exhaust(&player, 0.005);
                var stacks: [loot_tables.maximum_drops]inventories.Stack = undefined;
                var pops: [loot_tables.maximum_drops]BlockLoot.Pop = undefined;
                const found = try self.deps.loot.drops(.{ .world = player.world, .position = position, .state = block, .tool = if (tool) |prepared| prepared.view else null, .player = player.uuid }, &stacks);
                for (found, pops[0..found.len]) |stack, *thrown| thrown.* = .{ .position = position, .stack = stack };
                try self.deps.loot.pop(player.world, pops[0..found.len]);
                // BlockState.spawnAfterBreak: EnchantmentHelper.processBlockExperience.
                var experience = self.deps.loot.experience(block);
                if (state.tool.enchanted and evaluation.experience.enchantments) {
                    experience = @max(0, try self.deps.enchantments.effects.modify(.{
                        .item = tool.?.view,
                        .slot = 0,
                        .amount = @floatFromInt(experience),
                        .channel = .block_experience,
                        .random = self.deps.levels.stdRandom(),
                        .player = player.uuid,
                        .actor = &player,
                        .location = .{ .world = player.world, .position = .{ .x = @floatFromInt(position.x), .y = @floatFromInt(position.y), .z = @floatFromInt(position.z) } },
                        .scratch = &self.loot_scratch,
                    }));
                }
                try self.deps.loot.award(player.world, position, experience);
            }
        }

        if (!std.meta.eql(worn, held.stack)) {
            const committed = try self.deps.inventories.set(slot, held.revision, worn);
            assert(committed);
            self.deps.menus.changed(index);
        }

        // BaseFireBlock.spawnDestroyParticles: fire breaks without them.
        if (fire) return;
        var candidates = players.nearby(player.world, player.position, players.config.render_distance);
        const targets = self.targets;
        const deliveries = self.deliveries;
        var count: usize = 0;
        while (candidates.next()) |other| {
            if (!self.deps.visibility.player_entity.allows(handle, other)) continue;
            const observer = players.records[other];
            const recipient = observer.handle orelse continue;
            if (other == index or observer.world != player.world or observer.stage != .ready) continue;
            if (!players.sees(observer, player.position)) continue;
            if (!self.disclosed(index, other)) continue;
            if (self.deps.streaming) |streaming| {
                if (!streaming.snapshotVisibility().blockVisible(other, &observer, player.world, .{ position.x, position.y, position.z })) continue;
            }
            targets[count] = .{ .handle = recipient, .protocol = observer.protocol };
            count += 1;
        }
        players.deps.packets.fanout(writeWorldEvent, targets[0..count], .{ state.position, block }, 2048, deliveries[0..count]) catch |err|
            std.debug.panic("invalid server packet: {s}", .{@errorName(err)});
    }

    /// At its turn: who mining keeps track of, and none mines who cannot.
    pub fn tick(self: *Mining) !void {
        const players = self.deps.players;
        for (players.activeSlots()) |index| self.actors.insert(index);
        var retiring: usize = 0;
        while (retiring < self.actors.count) {
            const index = self.actors.indices[retiring];
            const view = &self.views[index];
            if (players.records[index].handle == null and self.observers[index].generation == 0 and !view.watchers.view().any() and !view.pending.view().any()) self.actors.remove(index) else retiring += 1;
        }
        for (self.actors.values()) |index| {
            const player = players.records[index];
            const status = &self.deps.player_states.records[index];
            if (player.handle == null or player.stage != .ready or status.health == 0 or status.gamemode == .spectator or status.gamemode == .adventure) {
                self.states[index].active = false;
                self.states[index].stage = -1;
            }
        }
    }

    /// ServerPlayerGameMode.tick, in ServerPlayer.tick at the player's place among entities: how far
    /// its digging has come, and the block broken once it is done.
    pub fn turn(self: *Mining, slots: []const usize) !void {
        errdefer self.deps.storage.fail();
        const players = self.deps.players;
        for (slots) |index| {
            const player = players.records[index];
            const state = &self.states[index];
            const status = &self.deps.player_states.records[index];
            if (player.handle == null or player.stage != .ready or status.health == 0 or status.gamemode == .spectator or status.gamemode == .adventure) {
                state.active = false;
                state.stage = -1;
                continue;
            }
            const handle = player.handle.?;
            assert(status.uuid == player.uuid);

            if (state.generation != handle.generation or state.teleport_id != player.teleport_id)
                state.* = .{
                    .generation = handle.generation,
                    .teleport_id = player.teleport_id,
                    .selected_slot = status.selected_slot,
                };

            state.selected_slot = status.selected_slot;
            if (!state.active and state.stage == -1) continue;
            const slot: inventories.Slot = .{ .owner = player.uuid, .index = 36 + @as(u16, state.selected_slot) };
            const held = try self.deps.inventories.get(slot);
            var stage: i8 = -1;
            if (state.active) {
                const position: chunks.Position = .{ .x = state.position.x, .y = state.position.y, .z = state.position.z };
                const block = (try self.deps.world_blocks.read(1, player.world, .{position}))[0];

                if (block == 0) state.active = false else {
                    const evaluation = try self.evaluateBlock(&player, state, block, state.position, held.stack);
                    if (!evaluation.diggable or evaluation.hardness < 0) state.active = false;
                    const progress = if (!evaluation.diggable or evaluation.hardness < 0) @as(f32, 0) else if (evaluation.hardness == 0) @as(f32, 1) else evaluation.speed / evaluation.hardness / @as(f32, if (evaluation.harvest) 30 else 100) / @as(f32, if (player.on_ground) 1 else 5) * @as(f32, @floatFromInt(players.ticks - state.started + 1));
                    stage = if (state.active) @intFromFloat(@min(9, @floor(progress * 10))) else -1;
                    // ServerPlayerGameMode.tick's delayed destroy: a dig its client finished before
                    // the server counted it done breaks once it is.
                    if (state.active and state.finishing and progress >= 1) {
                        try self.destroy(index, state, block, evaluation, held);
                        stage = -1;
                    }
                }
            }

            state.stage = stage;
        }
    }

    /// Once every player took its turn: how far each has dug, to those who see it.
    pub fn afterEntities(self: *Mining, _: []const usize) !void {
        errdefer self.deps.storage.fail();
        const players = self.deps.players;

        const changed = self.scratch.row(0);
        changed.clear();
        const spatial_changed = self.scratch.row(1);
        spatial_changed.clear();
        const replaced = self.scratch.row(2);
        replaced.clear();
        const connected = self.scratch.row(3);
        connected.clear();
        const ready = self.scratch.row(4);
        ready.clear();
        const available = self.scratch.row(5);
        available.clear();
        while (self.spatial_changes.active.count != 0) self.spatial_changes.update(self.spatial_changes.active.indices[self.spatial_changes.active.count - 1], null);
        const disclosure_changed = if (self.deps.streaming) |streaming| streaming.snapshotVisibility().changed_words.count != 0 or streaming.snapshotVisibility().reset.count != 0 else false;
        var regroup = disclosure_changed;
        for (self.actors.values()) |index| {
            const player = players.records[index];
            const previous = &self.observers[index];
            if (player.handle == null and previous.generation == 0) continue;
            const current: Observer = .{
                .generation = if (player.handle) |handle| handle.generation else 0,
                .life = player.life,
                .world = player.world,
                .ready = player.stage == .ready,
                .cell = .{ @intFromFloat(@floor(player.position.x / 16)), @intFromFloat(@floor(player.position.z / 16)) },
            };
            if (!std.meta.eql(previous.*, current)) changed.insert(index);
            if (previous.generation != current.generation or previous.world != current.world or !std.meta.eql(previous.cell, current.cell)) {
                spatial_changed.insert(index);
                if (previous.generation != 0) self.spatial_changes.update(index * 2, .{ .world = previous.world, .x = @intCast(previous.cell[0]), .z = @intCast(previous.cell[1]) });
                if (current.generation != 0) self.spatial_changes.update(index * 2 + 1, .{ .world = current.world, .x = @intCast(current.cell[0]), .z = @intCast(current.cell[1]) });
            }
            const view = self.views[index];
            regroup = regroup or (!view.valid and self.states[index].stage >= 0) or (view.valid and view.visibility_revision != self.deps.visibility.player_entity.revision(index));
            if (previous.generation != current.generation or previous.life != current.life or previous.world != current.world) replaced.insert(index);
            previous.* = current;
            if (player.handle) |handle| {
                connected.insert(index);
                if (current.ready) ready.insert(index);
                if (players.deps.sessions.reaches(handle)) available.insert(index);
            }
        }
        self.observer_checks.add(self.actors.count);
        const distance_changed = self.render_distance != players.config.render_distance;
        self.render_distance = players.config.render_distance;
        var pairs: usize = 0;
        var audience: usize = 0;
        defer self.pair_checks.add(pairs);
        defer self.audience_checks.add(audience);
        self.neighborhoods.clear();
        regroup = regroup or distance_changed or spatial_changed.view().any();
        if (regroup) for (self.actors.values()) |index| {
            const origin = self.observers[index];
            self.neighborhoods.add(index, .{ .world = origin.world, .x = @intCast(origin.cell[0]), .z = @intCast(origin.cell[1]) });
        };
        var center: ?SpatialIndex.Position = null;
        var captured = false;
        var affected = false;
        const order = if (regroup) self.neighborhoods.ordered() else self.actors.values();
        for (order) |index| {
            const state = self.states[index];
            const view = &self.views[index];
            if (state.stage < 0 and !view.watchers.view().any() and !view.pending.view().any()) {
                view.valid = false;
                continue;
            }
            const subject = players.records[index];
            const interested = self.scratch.row(6);
            interested.copy(view.interested.view());
            const visibility_revision = self.deps.visibility.player_entity.revision(index);
            const origin = self.observers[index];
            const next_center: SpatialIndex.Position = .{ .world = origin.world, .x = @intCast(origin.cell[0]), .z = @intCast(origin.cell[1]) };
            if (!std.meta.eql(center, @as(?SpatialIndex.Position, next_center))) {
                center = next_center;
                captured = false;
                affected = false;
                if (spatial_changed.view().any()) {
                    var changes = self.spatial_changes.query(next_center, self.render_distance);
                    affected = changes.next() != null;
                    audience += changes.visited;
                }
            }
            if (subject.handle) |handle| {
                if (!view.valid or distance_changed or affected or disclosure_changed or self.deps.streaming != null or view.visibility_revision != visibility_revision) {
                    const nearby = self.scratch.row(11);
                    if (!captured) {
                        nearby.clear();
                        var candidates = players.nearby(subject.world, subject.position, players.config.render_distance);
                        while (candidates.next()) |other| if (connected.view().contains(other) and players.sees(players.records[other], subject.position)) nearby.insert(other);
                        captured = true;
                    }
                    interested.copy(nearby.view());
                    interested.remove(index);
                    view.valid = true;
                }
                _ = self.deps.visibility.player_entity.filter(handle, interested.view(), interested);
                if (self.deps.streaming) |streaming| {
                    const snapshot = streaming.snapshotVisibility();
                    var recipients = interested.view().iterator();
                    while (recipients.next()) |other| {
                        const position = state.position;
                        if (!self.disclosed(index, other) or !snapshot.blockVisible(other, &players.records[other], subject.world, .{ position.x, position.y, position.z })) interested.remove(other);
                    }
                }
            } else interested.clear();
            view.visibility_revision = visibility_revision;
            const altered = self.scratch.row(7);
            const combined = self.scratch.row(8);
            altered.difference(interested.view(), view.interested.view());
            view.pending.unite(view.pending.view(), altered.view());
            combined.unite(interested.view(), view.watchers.view());
            altered.intersect(changed.view(), combined.view());
            view.pending.unite(view.pending.view(), altered.view());
            if (view.stage != state.stage or !std.meta.eql(view.position, state.position)) {
                view.pending.unite(view.pending.view(), combined.view());
                view.current.clear();
            }
            view.interested.copy(interested.view());
            view.stage = state.stage;
            view.position = state.position;
            combined.unite(view.pending.view(), view.watchers.view());
            const resets = self.scratch.row(9);
            resets.subtract(combined.view(), connected.view());
            altered.intersect(combined.view(), replaced.view());
            resets.unite(resets.view(), altered.view());
            var resetting = resets.view().iterator();
            while (resetting.next()) |other| {
                view.watchers.remove(other);
                view.current.remove(other);
            }
            view.pending.intersect(view.pending.view(), connected.view());
            view.pending.remove(index);
            const selected = self.scratch.row(10);
            selected.intersect(view.pending.view(), ready.view());
            selected.intersect(selected.view(), available.view());
            if (!selected.view().any()) continue;
            // Minecraft replaces and cancels crack animations by actor ID, regardless of the old position.
            for ([_]bool{ true, false }) |removing| {
                const targets = self.targets;
                const deliveries = self.deliveries;
                var count: usize = 0;
                var candidates = selected.view().iterator();
                pairs += selected.view().count();
                while (candidates.next()) |other| {
                    const wanted = interested.view().contains(other) and state.stage >= 0;
                    if (removing) {
                        if (wanted or !view.watchers.view().contains(other)) continue;
                    } else {
                        if (!wanted or view.current.view().contains(other)) continue;
                    }
                    const observer = players.records[other];
                    targets[count] = .{ .handle = observer.handle.?, .protocol = observer.protocol };
                    count += 1;
                }
                if (count == 0) continue;
                try players.deps.packets.fanout(writeBlockProgress, targets[0..count], .{ @as(i32, @intCast(index + 1)), state.position, if (removing) @as(i8, -1) else state.stage }, 2048, deliveries[0..count]);
                for (targets[0..count], deliveries[0..count]) |target, delivery| {
                    if (delivery != .queued) continue;
                    if (removing) {
                        view.watchers.remove(target.handle.index);
                        view.current.remove(target.handle.index);
                    } else {
                        view.watchers.insert(target.handle.index);
                        view.current.insert(target.handle.index);
                    }
                }
            }
            var completed = selected.view().iterator();
            pairs += selected.view().count();
            while (completed.next()) |other| {
                const wanted = interested.view().contains(other) and state.stage >= 0;
                if (if (wanted) view.current.view().contains(other) else !view.watchers.view().contains(other)) view.pending.remove(other);
            }
        }
    }

    fn writeWorldEvent(cursor: wire_1_21_5.play.toClient.packet_level_event.Writer, mapping: packets.Registry, position: minecraft.BlockPosition, block: u32) ![]u8 {
        const packet = try cursor.type(2001);
        const located = try packet.pos(.{ .x = @intCast(position.x), .y = @intCast(position.y), .z = @intCast(position.z) });
        return (try (try located.data(try mapping.blockState(@intCast(block)))).globalEvent(false)).finish();
    }

    fn writeBlockProgress(cursor: wire_1_21_5.play.toClient.packet_block_destruction.Writer, entity: i32, position: minecraft.BlockPosition, stage: i8) ![]u8 {
        const packet = try cursor.id(entity);
        const located = try packet.pos(.{ .x = @intCast(position.x), .y = @intCast(position.y), .z = @intCast(position.z) });
        return (try located.progress(stage)).finish();
    }
};
