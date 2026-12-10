const placement_behavior = @import("placement_behavior.zig");
const item_data = @import("vanilla_items").item_data;
const PlacementRegistry = @import("placement_registry.zig").PlacementRegistry;
const game_data = @import("game_data");
const std = @import("std");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const wire_1_21_5 = @import("wire_1_21_5");
const block_actions = @import("block_actions.zig");
const inventories = @import("inventories");
const chunks = @import("chunks");
const sessions = @import("sessions");
const worlds = @import("worlds");
const minecraft = @import("minecraft_model");
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const WorldBorder = @import("vanilla_world").world_border.WorldBorder;
const Input = @import("players").input.Input;
const Items = @import("vanilla_items").items.Items;
const ItemActions = @import("vanilla_items").item_actions.ItemActions;
const BlockChanges = @import("terrain").block_changes.BlockChanges;
const replaceable = @import("replaceable.zig");
const fluids = @import("fluids.zig");

const Chunks = chunks.Chunks;

pub const Placement = struct {
    pub const Registry = PlacementRegistry;
    pub const id = "minecraft:placement";

    pub const Configuration = struct {};

    pub const Dependencies = struct {
        definitions: *Registry,
        menus: *PlayerInventory,
        players: *Players,
        player_states: *PlayerStates,
        world_border: *WorldBorder,
        input: *Input,
        inventories: *inventories.Inventories,
        items: *Items,
        worlds: *worlds.Worlds,
        chunks: *Chunks,
        world_blocks: *WorldBlocks,
        blocks: *BlockChanges,
        actions: *block_actions.BlockActions,
        item_actions: *ItemActions,
    };

    deps: Dependencies,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Placement {
        replaceable.prepare();
        const self = try allocator.create(Placement);
        self.* = .{ .deps = deps };
        try deps.input.on(.use_item_on, self, onPlace);
        return self;
    }

    fn onPlace(self: *Placement, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_use_item_on.Reader) !void {
        const hand, const a = body.hand() catch return error.InvalidPacket;
        const target_position, const b = a.blockPos() catch return error.InvalidPacket;
        const face, const c = b.direction() catch return error.InvalidPacket;
        const cursor_x, const d = c.x() catch return error.InvalidPacket;
        const cursor_y, const e = d.y() catch return error.InvalidPacket;
        const cursor_z, const f = e.z() catch return error.InvalidPacket;
        const inside, const g = f.inside() catch return error.InvalidPacket;
        const border, const h = g.worldBorderHit() catch return error.InvalidPacket;
        const sequence, const done = h.sequence() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        const place: minecraft.Place = .{ .hand = hand, .position = .{ .x = target_position.x, .y = target_position.y, .z = target_position.z }, .face = face, .cursor = .{ cursor_x, cursor_y, cursor_z }, .inside = inside, .border = border, .sequence = sequence };
        const players = self.deps.players;
        const index = handle.index;
        const player = players.records[index];
        if (player.stage != .ready) return;
        const state = self.deps.player_states.of(&player);
        self.deps.blocks.acknowledge(&player, place.sequence);
        if (place.hand < 0 or place.hand > 1 or place.face < 0 or place.face > 5) return;
        if (!std.math.isFinite(place.cursor[0]) or !std.math.isFinite(place.cursor[1]) or !std.math.isFinite(place.cursor[2])) return;
        if (state.health <= 0) return;

        const dimension = self.deps.worlds.get(player.world).?.dimension;
        const minimum_y = dimension.minimumSection() * 16;
        if (place.position.y < minimum_y or place.position.y >= minimum_y + @as(i32, @intCast(dimension.sectionCount() * 16))) return;

        const hit_dx = @as(f64, @floatFromInt(place.position.x)) + 0.5 - player.position.x;
        const hit_dy = @as(f64, @floatFromInt(place.position.y)) + 0.5 - player.position.y - 1.62;
        const hit_dz = @as(f64, @floatFromInt(place.position.z)) + 0.5 - player.position.z;
        if (hit_dx * hit_dx + hit_dy * hit_dy + hit_dz * hit_dz > 36) return;
        // ServerLevel.mayInteract: nothing is used or placed against a block outside the border.
        if (!self.deps.world_border.containsBlock(player.world, place.position.x, place.position.z)) return;

        const slot: inventories.Slot = .{ .owner = player.uuid, .index = if (place.hand == 1) 45 else 36 + @as(u16, state.selected_slot) };
        const held = try self.deps.inventories.get(slot);
        const clicked: chunks.Position = .{ .x = place.position.x, .y = place.position.y, .z = place.position.z };
        const secondary = if (player.flags.sneaking and held.stack == null) (try self.deps.inventories.get(.{
            .owner = player.uuid,
            .index = if (place.hand == 0) 45 else 36 + @as(u16, state.selected_slot),
        })).stack else null;
        if (!player.flags.sneaking or (held.stack == null and secondary == null)) {
            const used = try self.deps.actions.apply(.{
                .action = .use,
                .player = &player,
                .position = clicked,
                .state = (try self.deps.world_blocks.read(1, player.world, .{clicked}))[0],
                .hit = place,
                .held = held.stack,
            });
            if (used != .pass) {
                if (used == .denied) try self.deps.blocks.correct(player.world, clicked);
                return;
            }
        }

        if (try self.deps.item_actions.apply(&player, place.hand, place) != .pass) return;
        if (state.gamemode != .creative and state.gamemode != .survival) return;
        // The block the held item places, as AbstractBlockState.canReplace compares it.
        const placing: ?u16 = if (held.stack) |stack| placing: {
            const pinned = try self.deps.items.acquire(stack);
            defer pinned.release();
            const placed = self.deps.definitions.states[pinned.view.kind];
            break :placing if (placed == 0) null else game_data.registry.block_state_to_block[placed];
        } else null;
        // ItemPlacementContext: a block that gives way is replaced where it is, and otherwise the
        // block goes against the clicked face.
        var position = place.position;
        if (!replaceable.canReplace((try self.deps.world_blocks.read(1, player.world, .{clicked}))[0], placing orelse std.math.maxInt(u16), player.flags.sneaking)) {
            const offset = [_][3]i32{ .{ 0, -1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, -1 }, .{ 0, 0, 1 }, .{ -1, 0, 0 }, .{ 1, 0, 0 } };
            position.x += offset[@intCast(place.face)][0];
            position.y += offset[@intCast(place.face)][1];
            position.z += offset[@intCast(place.face)][2];
        }
        if (position.y < minimum_y or position.y >= minimum_y + @as(i32, @intCast(dimension.sectionCount() * 16))) return;

        const dx = @as(f64, @floatFromInt(position.x)) + 0.5 - player.position.x;
        const dy = @as(f64, @floatFromInt(position.y)) + 0.5 - player.position.y - 1.62;
        const dz = @as(f64, @floatFromInt(position.z)) + 0.5 - player.position.z;
        if (dx * dx + dy * dy + dz * dz > 36) return;

        const pos: chunks.Position = .{ .x = position.x, .y = position.y, .z = position.z };
        const previous = (try self.deps.world_blocks.read(1, player.world, .{pos}))[0];
        var block: u16 = 0;
        var remaining = held.stack;
        if (held.stack) |stack| {
            const pinned = try self.deps.items.acquire(stack);
            defer pinned.release();
            var plan: placement_behavior.Plan = .{ .state = self.deps.definitions.states[pinned.view.kind] };
            if (self.deps.definitions.callbacks[pinned.view.kind]) |callback| {
                self.deps.menus.scratch.reset();
                const context: placement_behavior.Context = .{
                    .player = player.uuid,
                    .actor = &player,
                    .world = player.world,
                    .position = position,
                    .previous = previous,
                    .hit = place,
                    .item = .{ .stack = stack, .view = pinned.view },
                    .standard = plan,
                    .scratch = &self.deps.menus.scratch,
                };
                plan = try callback.call(&context) orelse .{ .state = 0 };
                try placement_behavior.validate(plan, stack.count);
            }
            block = fluids.placedIn(plan.state, previous);
            switch (plan.replacement) {
                .normal => if (state.gamemode != .creative) {
                    remaining = if (stack.count == plan.consume) null else .{ .item = stack.item, .count = stack.count - plan.consume };
                },
                .clear => remaining = null,
                .stack => |draft| {
                    if (draft.count > try self.deps.items.maximumDefinition(draft.kind, draft.components)) return error.InvalidPlacementPlan;
                    remaining = .{ .item = try item_data.define(self.deps.inventories, draft.kind, draft.components), .count = draft.count };
                },
            }
        }

        var allowed = block != 0 and replaceable.canReplace(previous, game_data.registry.block_state_to_block[block], player.flags.sneaking) and state.health > 0 and (state.gamemode == .creative or state.gamemode == .survival);
        const custom = if (allowed) try self.deps.actions.apply(.{
            .action = .place,
            .player = &player,
            .position = pos,
            .state = block,
            .hit = place,
        }) else .pass;

        if (custom == .denied) allowed = false;
        if (custom == .pass and allowed and obstructed(players, self.deps.player_states, player.world, pos, block)) allowed = false;

        if (!allowed) {
            try self.deps.blocks.correct(player.world, pos);
            self.deps.menus.changed(index);
            return;
        }

        if (custom == .pass) try self.deps.world_blocks.set(player.world, &.{.{ .position = pos, .state = block }}, .{});

        if (!std.meta.eql(held.stack, remaining)) {
            const changed = try self.deps.inventories.set(slot, held.revision, remaining);
            std.debug.assert(changed);
            self.deps.menus.changed(index);
        }
    }
};

/// BlockItem.canPlace's Level.isUnobstructed: whether a player other than a spectator stands
/// inside the collision boxes the state would have at a position.
pub fn obstructed(players: *Players, player_states: *PlayerStates, world: u32, position: chunks.Position, state: u16) bool {
    const x: f64 = @floatFromInt(position.x);
    const y: f64 = @floatFromInt(position.y);
    const z: f64 = @floatFromInt(position.z);
    const shape = game_data.registry.collision_shapes[game_data.registry.block_state_collision_shape[state]];
    var nearby = players.nearby(world, .{ .x = x + 0.5, .y = y, .z = z + 0.5 }, 1);
    while (nearby.next()) |index| {
        const player = players.records[index];
        if (!player.inWorld() or player.world != world or player_states.of(&player).gamemode == .spectator) continue;
        for (game_data.registry.collision_boxes[shape.offset..][0..shape.count]) |box| {
            if (player.position.x + 0.3 > x + @as(f64, @floatFromInt(box.min_x)) / 64 and player.position.x - 0.3 < x + @as(f64, @floatFromInt(box.max_x)) / 64 and
                player.position.y + 1.8 > y + @as(f64, @floatFromInt(box.min_y)) / 64 and player.position.y < y + @as(f64, @floatFromInt(box.max_y)) / 64 and
                player.position.z + 0.3 > z + @as(f64, @floatFromInt(box.min_z)) / 64 and player.position.z - 0.3 < z + @as(f64, @floatFromInt(box.max_z)) / 64) return true;
        }
    }
    return false;
}
