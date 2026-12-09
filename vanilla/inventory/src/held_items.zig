//! What using an item on something does to the stack in hand: ItemStack.hurtAndBreak wears a tool,
//! ItemStack.consume uses one up. Neither happens in creative, whose infinite materials
//! ServerPlayerGameMode keeps as they were.

const std = @import("std");
const inventories = @import("inventories");
const item_actions = @import("vanilla_items").item_actions;
const Durability = @import("vanilla_items").item_properties.Durability;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const Levels = @import("vanilla_bodies").levels.Levels;
const PlayerInventory = @import("player_inventory.zig").PlayerInventory;

const assert = std.debug.assert;

pub const HeldItems = struct {
    pub const id = "minecraft:held_items";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        player_states: *PlayerStates,
        inventories: *inventories.Inventories,
        durability: *Durability,
        menus: *PlayerInventory,
        levels: *Levels,
    };

    deps: Dependencies,
    scratch: std.heap.FixedBufferAllocator,

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*HeldItems {
        const self = try allocator.create(HeldItems);
        self.* = .{ .deps = deps, .scratch = .init(try allocator.alloc(u8, 1024)) };
        return self;
    }

    fn slot(self: *HeldItems, context: *const item_actions.Context) inventories.Slot {
        const player = context.player;
        const index: u16 = if (context.hand == .off) 45 else 36 + @as(u16, self.deps.player_states.of(player).selected_slot);
        return .{ .owner = player.uuid, .index = index };
    }

    fn creative(self: *HeldItems, context: *const item_actions.Context) bool {
        return self.deps.player_states.of(context.player).gamemode == .creative;
    }

    /// ItemStack.hurtAndBreak by `amount`, with unbreaking drawn from the level's random.
    pub fn wear(self: *HeldItems, context: *const item_actions.Context, amount: i32) !void {
        if (self.creative(context)) return;
        const at = self.slot(context);
        const held = try self.deps.inventories.get(at);
        const stack = held.stack orelse return;
        self.scratch.reset();
        const worn = try self.deps.durability.wear(stack, .{
            .amount = amount,
            .slot = if (context.hand == .off) 1 else 0,
            .actor = context.player,
            .random = self.deps.levels.stdRandom(),
            .scratch = &self.scratch,
        });
        if (std.meta.eql(worn, held.stack)) return;
        const committed = try self.deps.inventories.set(at, held.revision, worn);
        assert(committed);
        self.deps.menus.changed(context.player.handle.?.index);
    }

    /// ItemStack.consume of one.
    pub fn consume(self: *HeldItems, context: *const item_actions.Context) !void {
        if (self.creative(context)) return;
        const at = self.slot(context);
        const held = try self.deps.inventories.get(at);
        const stack = held.stack orelse return;
        const left: ?inventories.Stack = if (stack.count > 1) .{ .item = stack.item, .count = stack.count - 1 } else null;
        const committed = try self.deps.inventories.set(at, held.revision, left);
        assert(committed);
        self.deps.menus.changed(context.player.handle.?.index);
    }
};
