//! Inventories as a player meets them, by the packets a client sends: chests, barrels, furnaces,
//! crafting tables and hoppers placed and opened, stacks taken, every kind of click on their
//! slots and the player's own, crafts taken, fuel and ore smelted, drags begun and left as the
//! menu closes. What it aims at is a stack made twice or lost, which the rows show.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const World = fuzz.World;

const containers = [_][]const u8{ "chest", "barrel", "furnace", "crafting_table", "hopper", "blast_furnace", "smoker" };
const stuff = [_][]const u8{ "cobblestone", "coal", "raw_iron", "oak_log", "oak_planks", "stick", "diamond", "sand", "iron_ingot", "bucket", "lava_bucket", "beef" };
/// A remembered container's place, to open it again: the last few placed.
const kept = 4;

const Inventories = struct {
    containers: [containers.len]i32 = undefined,
    stuff: [stuff.len]i32 = undefined,
    places: [kept][3]i32 = undefined,
    placed: usize = 0,

    fn begin(context: *anyopaque, _: *World) anyerror!void {
        const self: *Inventories = @ptrCast(@alignCast(context));
        self.* = .{};
        for (&self.containers, containers) |*id, name| id.* = try item(name);
        for (&self.stuff, stuff) |*id, name| id.* = try item(name);
    }

    fn item(name: []const u8) !i32 {
        var buffer: [64]u8 = undefined;
        return fuzz.explorer.wireItem(try std.fmt.bufPrint(&buffer, "minecraft:{s}", .{name}));
    }

    /// A slot of the open menu, its own and the player's: -999 for outside it now and then.
    fn slot(world: *World, slots: usize) i16 {
        if (world.chance(3)) return -999;
        return @intCast(world.below(slots));
    }

    fn step(context: *anyopaque, world: *World) anyerror!void {
        const self: *Inventories = @ptrCast(@alignCast(context));
        const host = world.host();
        const menu = world.menu();
        switch (world.below(100)) {
            0...4 => {
                // A container on the ground near, kept to open again.
                try host.creativeSlot(36, self.containers[world.below(containers.len)], 1);
                try host.carry(0);
                const at = world.near(host, 0);
                try host.useOn(0, at, 1, .{ 0.5, 1, 0.5 }, world.nextSequence());
                self.places[self.placed % kept] = .{ at[0], at[1] + 1, at[2] };
                self.placed += 1;
                try world.note("place");
            },
            5...14 => {
                if (self.placed == 0) return;
                // Opened with a stick, which places nothing.
                try host.creativeSlot(36, self.stuff[5], 1);
                try host.carry(0);
                const at = self.places[world.below(@min(self.placed, kept))];
                try host.useOn(0, at, @intCast(world.below(6)), .{ 0.5, 0.5, 0.5 }, world.nextSequence());
                try world.note("open");
            },
            15...24 => {
                // Stacks to move around, in the hotbar.
                try host.creativeSlot(36 + @as(i16, @intCast(world.below(9))), self.stuff[world.below(stuff.len)], @intCast(1 + world.below(64)));
                try world.note("take");
            },
            25...74 => {
                const kind: i32 = @intCast(world.below(7));
                const button: i8 = switch (kind) {
                    0, 1, 4 => @intCast(world.below(2)),
                    2 => if (world.chance(10)) 40 else @intCast(world.below(9)),
                    3 => 2,
                    // A drag's stage and button: begun, a slot added, ended.
                    5 => @intCast(world.below(3) + 4 * world.below(3)),
                    else => 0,
                };
                try host.click(menu.window, menu.state, slot(world, menu.slots), button, kind);
                try world.note("click");
            },
            75...79 => {
                // A drag begun and a slot or two added, then the menu closed on it.
                const slots = menu.slots;
                try host.click(menu.window, menu.state, -999, 0, 5);
                for (0..1 + world.below(2)) |_| try host.click(menu.window, menu.state, @intCast(world.below(slots)), 1, 5);
                try host.closeMenu(menu.window);
                try world.note("drag_closed");
            },
            80...84 => {
                // The result taken, one or all that can be made.
                try host.click(menu.window, menu.state, 0, 0, if (world.chance(50)) 1 else 0);
                try world.note("result");
            },
            85...89 => {
                try host.closeMenu(menu.window);
                try world.note("close");
            },
            90...92 => {
                // A stack or one of it dropped from the hand.
                try host.action(if (world.chance(50)) 3 else 4, .{ 0, 0, 0 }, 0, 0);
                try world.note("drop");
            },
            else => {},
        }
    }
};

var inventories: Inventories = .{};

/// Inputs that failed. CI run 51538394582: the terrain thread asked memory for frames after a
/// tick ended, which the next tick's end answers, and the settle check called that a stall.
const inputs = [_][]const u8{@embedFile("inputs/asked_after_the_tick.bytes")};

pub fn create() ?fuzz.Explorer {
    return .{ .name = "inventories", .context = &inventories, .begin = Inventories.begin, .step = Inventories.step, .inputs = &inputs };
}
