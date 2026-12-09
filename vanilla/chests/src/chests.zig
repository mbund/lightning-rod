//! ChestBlock and ChestBlockEntity: a chest joins a neighbour facing its way into a double chest,
//! opens unless a block sits on its lid, and lifts its lid while anyone looks in.
const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const inventories = @import("inventories");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const Event = @import("world_blocks").block_events.Event;
const reactions = @import("world_blocks").reactions;
const ticks = @import("ticks").ticks;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const menu_click = @import("vanilla_inventory").menu_click;
const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
const placement = @import("vanilla_blocks").placement;
const Blocks = @import("vanilla_content").blocks.Blocks;
const ChestStates = @import("chest_states.zig").ChestStates;
const Direction = @import("vanilla_blocks").direction.Direction;
const containers = @import("vanilla_containers").containers;
const Containers = containers.Containers;
const Key = containers.Key;

const chest_block = game_data.registry.block_state_to_block[game_data.registry.block_chest_default_state];

pub const Chests = struct {
    pub const id = "minecraft:chests";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        containers: *Containers,
        definitions: *Blocks,
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
        ticks: *ticks.Ticks,
        players: *Players,
        player_states: *PlayerStates,
    };

    deps: Dependencies,
    kind: Containers.KindId,
    states: ChestStates,
    tick_kind: ticks.Kind,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Chests {
        const self = try allocator.create(Chests);
        self.* = .{ .deps = deps, .kind = undefined, .states = try .init(), .tick_kind = undefined };
        self.kind = try deps.containers.register(.{
            .name = id,
            .context = self,
            .menu = .{ .rules = menu_click.container_rules, .opened = viewChanged, .closed = viewChanged },
        });
        self.tick_kind = try deps.ticks.register("minecraft:chest", .block, .init(Chests, self, recheckOpeners));
        try deps.world_blocks.onEvent(chest_block, .init(Chests, self, lidMoved));
        const block = game_data.registry.blocks[chest_block];
        try deps.actions.register(BlockActions.Handler.init(self, @intCast(block.min_state), @intCast(block.max_state), apply));
        var chests: [self.states.info.len]u16 = undefined;
        for (&chests, 0..) |*state, at| state.* = self.states.minimum + @as(u16, @intCast(at));
        try deps.world_blocks.on(.block_entity_removed, &chests, .init(Chests, self, removed));
        try deps.world_blocks.on(.shape, &chests, .init(Chests, self, shape));
        return self;
    }

    fn apply(self: *Chests, request: BlockActions.Request) !BlockActions.Result {
        const key: Key = .{ .world = request.player.world, .position = request.position };
        switch (request.action) {
            .place => {
                // ChestBlock.getStateForPlacement: facing the player.
                const face = Direction.fromYaw(request.player.rotation.yaw).opposite();
                var state = self.states.of(face);
                if (!request.player.flags.sneaking) {
                    // ChestBlock.getStateForPlacement: a single chest facing the same way clockwise
                    // makes this the left half, else one counter-clockwise the right. The partner
                    // takes its side in ChestBlock.updateShape as the set tells it.
                    const right = face.clockwise().step();
                    for ([_]i32{ 1, -1 }) |sign| {
                        const neighbor: chunks.Position = .{ .x = key.position.x + sign * right[0], .y = key.position.y, .z = key.position.z + sign * right[2] };
                        const other = (try self.deps.world_blocks.read(1, key.world, .{neighbor}))[0];
                        if (!self.states.is(other) or self.states.side(other) != .single or self.states.facing(other) != face) continue;
                        state = self.states.chest(state, if (sign == 1) .left else .right);
                        break;
                    }
                }
                if (placement.obstructed(self.deps.players, self.deps.player_states, key.world, key.position, state)) return .denied;
                try self.deps.world_blocks.set(key.world, &.{.{ .position = key.position, .state = state }}, .{});
                return .applied;
            },
            .use => {
                var above = key.position;
                above.y += 1;
                if (self.blocksLid((try self.deps.world_blocks.read(1, key.world, .{above}))[0])) return .denied;
                try self.open(request.player.handle.?.index, key, request.state);
                return .applied;
            },
            // What it held drops as the block goes, in the reaction its removal tells.
            .remove => return .pass,
        }
    }

    /// ChestBlock.isChestBlockedAt: a block whose bottom face is whole sits on the lid.
    fn blocksLid(self: *Chests, state: u16) bool {
        if (self.deps.definitions.transparent[state]) return false;
        const collision = game_data.registry.block_state_collision_shape[state];
        const face = game_data.registry.collisionLightFace(collision, 2);
        return std.mem.allEqual(u64, &face, std.math.maxInt(u64));
    }

    /// ChestBlock.getMenuProvider: a double chest shows both halves, left first, unless the other
    /// half's lid is blocked.
    fn open(self: *Chests, index: usize, key: Key, state: u16) !void {
        const partner = self.states.partner(state, key.position) orelse {
            try self.deps.containers.open(index, .{ .kind = self.kind, .key = key, .screen = "minecraft:generic_9x3", .title = "container.chest", .container_slots = Containers.chest_slots, .owners = &.{key.owner()} });
            return;
        };
        const other = (try self.deps.world_blocks.read(1, key.world, .{partner}))[0];
        if (!self.states.is(other) or self.states.facing(other) != self.states.facing(state)) return;
        var above = partner;
        above.y += 1;
        if (self.blocksLid((try self.deps.world_blocks.read(1, key.world, .{above}))[0])) return;
        const partner_owner = (Key{ .world = key.world, .position = partner }).owner();
        const owners: [2]u128 = if (self.states.side(state) == .right) .{ key.owner(), partner_owner } else .{ partner_owner, key.owner() };
        try self.deps.containers.open(index, .{ .kind = self.kind, .key = key, .screen = "minecraft:generic_9x6", .title = "container.chestDouble", .container_slots = 2 * Containers.chest_slots, .owners = &owners, .partner = partner });
    }

    /// ChestBlockEntity.preRemoveSideEffects drops its contents, unless the set skips block
    /// entities. Menus at it close, as their stillValid finds it gone.
    fn removed(self: *Chests, reaction: reactions.Reaction) !void {
        const key: Key = .{ .world = reaction.world, .position = reaction.position };
        try self.deps.containers.closeAt(key);
        if (reaction.flags.skip_block_entity) {
            var contents: [Containers.chest_slots]inventories.Contents = undefined;
            try self.deps.containers.empty(key.owner(), &contents);
        } else try self.deps.containers.dropContents(key.world, key.corner(), key.owner(), Containers.chest_slots);
    }

    /// ChestBlock.updateShape: a single chest joins a neighbour that joined it, and one whose
    /// partner is no longer a chest is single again.
    fn shape(self: *Chests, reaction: reactions.Reaction) !void {
        const state = reaction.state;
        const neighbour = reaction.other;
        const horizontal = reaction.direction != .up and reaction.direction != .down;
        var changed = state;
        if (self.states.is(neighbour) and horizontal) {
            const side = self.states.side(neighbour);
            if (self.states.side(state) == .single and side != .single and self.states.facing(state) == self.states.facing(neighbour) and self.connectedDirection(neighbour) == reaction.direction.opposite()) {
                changed = self.states.chest(state, if (side == .left) .right else .left);
            }
        } else if (self.connectedDirection(state) == reaction.direction) changed = self.states.chest(state, .single);
        if (changed == state) return;
        var flags = reaction.flags;
        flags.suppress_drops = false;
        try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = changed }}, flags, reaction.limit);
    }

    /// ChestBlock.getConnectedDirection: clockwise of its facing for the left half, else
    /// counter-clockwise, a single chest's too.
    fn connectedDirection(self: *const Chests, state: u16) reactions.Direction {
        const clockwise = self.states.side(state) == .left;
        return switch (self.states.facing(state)) {
            .north => if (clockwise) .east else .west,
            .east => if (clockwise) .south else .north,
            .south => if (clockwise) .west else .east,
            .west => if (clockwise) .north else .south,
            .down, .up => unreachable,
        };
    }

    /// ContainerOpenersCounter: a chest's lid follows how many look into it, each half's its own.
    fn viewChanged(context: *anyopaque, view: *const Containers.View) !void {
        const self: *Chests = @ptrCast(@alignCast(context));
        const keys = [_]Key{ view.key, .{ .world = view.key.world, .position = view.partner orelse view.key.position } };
        for (keys[0..if (view.partner == null) @as(usize, 1) else 2]) |key| try self.moveLid(key);
    }

    fn moveLid(self: *Chests, key: Key) !void {
        const count = self.deps.containers.viewers(key.owner());
        try self.deps.world_blocks.addEvents(&.{.{ .world = key.world, .position = key.position, .block = chest_block, .a = 1, .b = @intCast(@min(count, 127)) }});
        if (count > 0) try self.deps.ticks.schedule(.{ .world = key.world, .position = .{ .x = key.position.x, .y = key.position.y, .z = key.position.z }, .kind = self.tick_kind }, 5);
    }

    /// ContainerOpenersCounter.recheckOpeners: told again while anyone looks in, changed or not, so
    /// the lid is right for whoever was sent the chest since.
    fn recheckOpeners(self: *Chests, event: ticks.Event) !void {
        const key: Key = .{ .world = event.world, .position = .{ .x = event.position.x, .y = event.position.y, .z = event.position.z } };
        const state = (try self.deps.world_blocks.read(1, key.world, .{key.position}))[0];
        if (game_data.registry.block_state_to_block[state] == chest_block) try self.moveLid(key);
    }

    /// ChestBlockEntity.triggerEvent.
    fn lidMoved(_: *Chests, event: Event) !bool {
        return event.a == 1;
    }
};
