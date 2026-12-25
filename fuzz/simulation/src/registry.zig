//! The explorer every fuzzer has: whatever is registered, drawn by its id, so content is fuzzed
//! the day it is registered. Any block state set on the ground, and any item a creative client
//! takes, used on a block, on nothing or on an entity, dug with, dropped or let go of, through the
//! packets a client sends. Entities come of the items: spawn eggs, boats, TNT lit, bows drawn.

const std = @import("std");
const vanilla = @import("vanilla");
const game_data = @import("game_data");
const explorer = @import("explorer.zig");
const World = explorer.World;
const Explorer = explorer.Explorer;

const states = game_data.registry.block_state_to_block.len;
const items = explorer.Release.Registry.wire_item_to_canonical.len;
/// The inventory menu's hotbar slots begin here.
const hotbar = 36;

const Registry = struct {
    steps: u64 = 0,

    fn begin(_: *anyopaque, _: *World) anyerror!void {}

    fn step(context: *anyopaque, world: *World) anyerror!void {
        const self: *Registry = @ptrCast(@alignCast(context));
        self.steps += 1;
        if (world.chance(30)) {
            // Up to eight edits in one call, as an explosion or a player's build makes them.
            var edits: [8]vanilla.BlockEdit = undefined;
            const count = 1 + world.below(edits.len);
            for (edits[0..count]) |*edit| {
                const at = world.cell();
                const up: i32 = @intCast(world.below(4));
                edit.* = .{ .position = .{ .x = at[0], .y = explorer.ground + up - 1, .z = at[1] }, .state = @intCast(world.below(states)) };
            }
            try world.simulation.get(vanilla.WorldBlocks).set(world.world, edits[0..count], .{});
            try world.note("blocks");
        }
        const player = world.host();
        if (world.chance(20)) {
            const slot: i16 = @intCast(world.below(9));
            try player.creativeSlot(hotbar + slot, @intCast(world.below(items)), @intCast(1 + world.below(64)));
            try player.carry(slot);
            try world.note("take");
        }
        if (!world.chance(40)) return;
        const hand: i32 = if (world.chance(15)) 1 else 0;
        player.yaw = world.source.float(f32) * 360;
        player.pitch = world.source.float(f32) * 180 - 90;
        switch (world.below(7)) {
            0, 1 => {
                const target = world.near(player, 0);
                const cursor: [3]f32 = .{ world.source.float(f32), world.source.float(f32), world.source.float(f32) };
                try player.useOn(hand, target, @intCast(world.below(6)), cursor, world.nextSequence());
                try world.note("use_on");
            },
            2 => {
                try player.use(hand, world.nextSequence());
                try world.note("use");
            },
            3, 4 => {
                const use = world.chance(60);
                const target = world.entityTarget() orelse return;
                try player.interact(target, if (use) .use else .attack, hand);
                try player.swing(hand);
                try world.note(if (use) "interact" else "attack");
            },
            5 => {
                // Digging begun, given up or done, at a block in reach.
                const target = world.near(player, 0);
                try player.action(@intCast(world.below(3)), target, @intCast(world.below(6)), world.nextSequence());
                try world.note("dig");
            },
            else => {
                // A stack or one of it dropped, use let go of, or the hands swapped.
                const kinds = [_]i32{ 3, 4, 5, 6 };
                try player.action(kinds[world.below(kinds.len)], .{ 0, 0, 0 }, 0, 0);
                try world.note("hand");
            },
        }
    }
};

var registry: Registry = .{};

/// Inputs that failed. CI on e6502471: an edit of the last tick had what a player sees decided anew
/// after it, and the settle check held the answer the tick had before to the new blocks.
const inputs = [_][]const u8{@embedFile("inputs/answer_not_taken.bytes")};

/// The registry explorer, one for every run.
pub fn create() Explorer {
    return .{ .name = "registry", .context = &registry, .begin = Registry.begin, .step = Registry.step, .inputs = &inputs };
}
