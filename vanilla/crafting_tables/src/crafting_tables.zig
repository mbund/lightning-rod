//! CraftingTableBlock: opens a 3 by 3 crafting grid whose slots are the player's own, as
//! CraftingMenu's craftSlots are, and which go back to the player as the menu closes.
const std = @import("std");
const game_data = @import("game_data");
const inventories = @import("inventories");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const menu_click = @import("vanilla_inventory").menu_click;
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const BlockActions = @import("vanilla_blocks").block_actions.BlockActions;
const containers = @import("vanilla_containers").containers;
const Containers = containers.Containers;
const Key = containers.Key;

pub const CraftingTables = struct {
    pub const id = "minecraft:crafting_tables";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        containers: *Containers,
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
    };

    /// The result, then the grid.
    const slots = 10;

    deps: Dependencies,
    kind: Containers.KindId,
    state: u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*CraftingTables {
        const self = try allocator.create(CraftingTables);
        self.* = .{ .deps = deps, .kind = undefined, .state = @intCast(game_data.registry.block_crafting_table_default_state) };
        self.kind = try deps.containers.register(.{
            .name = id,
            .context = self,
            .menu = .{
                .rules = menu_click.crafting_rules,
                .slot = slot,
                .book = .{ .station = @intCast(game_data.registry.itemId("minecraft:crafting_table").?), .grid = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9 }, .width = 3 },
            },
        });
        try deps.actions.register(BlockActions.Handler.init(self, self.state, self.state, apply));
        // Not a block entity: its menus close as the block goes, as their stillValid finds it.
        try deps.world_blocks.on(.block_entity_removed, &.{self.state}, .init(CraftingTables, self, removed));
        return self;
    }

    fn apply(self: *CraftingTables, request: BlockActions.Request) !BlockActions.Result {
        switch (request.action) {
            .place, .remove => return .pass,
            .use => {
                const key: Key = .{ .world = request.player.world, .position = request.position };
                try self.deps.containers.open(request.player.handle.?.index, .{ .kind = self.kind, .key = key, .screen = "minecraft:crafting", .title = "container.crafting", .container_slots = slots });
                return .applied;
            },
        }
    }

    /// The result is the player's slot 0, never kept, and the grid the player's table slots.
    fn slot(_: *anyopaque, _: *const Containers.View, player: u128, at: usize) inventories.Slot {
        return .{ .owner = player, .index = if (at == 0) 0 else @intCast(PlayerInventory.table_grid_first + at - 1) };
    }

    fn removed(self: *CraftingTables, reaction: reactions.Reaction) !void {
        try self.deps.containers.closeAt(.{ .world = reaction.world, .position = reaction.position });
    }
};
