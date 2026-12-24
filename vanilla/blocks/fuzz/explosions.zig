//! Explosions where things are: TNT in chains and stacks lit beside chests, dropped stacks, animals
//! and sand over them, arrows shot into the blast, and sand let fall on what stands below.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const World = fuzz.World;
const vanilla = fuzz.vanilla;

const near = [_][]const u8{ "minecraft:chest[facing=north,type=single,waterlogged=false]", "minecraft:sand", "minecraft:gravel", "minecraft:obsidian", "minecraft:water[level=0]", "minecraft:oak_planks" };
const eggs = [_][]const u8{ "minecraft:cow_spawn_egg", "minecraft:sheep_spawn_egg", "minecraft:chicken_spawn_egg" };
const drops = [_][]const u8{ "minecraft:cobblestone", "minecraft:diamond", "minecraft:oak_log", "minecraft:tnt" };

const Explosions = struct {
    tnt: u16 = undefined,
    sand: u16 = undefined,
    near: [near.len]u16 = undefined,
    eggs: [eggs.len]i32 = undefined,
    drops: [drops.len]i32 = undefined,
    flint: i32 = undefined,
    bow: i32 = undefined,
    /// Ticks the bow is drawn for, before it is let go: none while it is not.
    drawn: usize = 0,
    /// The first block of the last TNT placed.
    lit: ?[3]i32 = null,

    fn begin(context: *anyopaque, _: *World) anyerror!void {
        const self: *Explosions = @ptrCast(@alignCast(context));
        self.* = .{};
        self.tnt = try state("minecraft:tnt[unstable=false]");
        self.sand = try state("minecraft:sand");
        for (&self.near, near) |*id, name| id.* = try state(name);
        for (&self.eggs, eggs) |*id, name| id.* = try fuzz.explorer.wireItem(name);
        for (&self.drops, drops) |*id, name| id.* = try fuzz.explorer.wireItem(name);
        self.flint = try fuzz.explorer.wireItem("minecraft:flint_and_steel");
        self.bow = try fuzz.explorer.wireItem("minecraft:bow");
    }

    fn state(name: []const u8) !u16 {
        return @intCast(fuzz.game_data.registry.blockStateId(name) orelse return error.UnknownState);
    }

    fn hold(world: *World, id: i32, count: i32) !void {
        const host = world.host();
        try host.creativeSlot(36, id, count);
        try host.carry(0);
    }

    fn step(context: *anyopaque, world: *World) anyerror!void {
        const self: *Explosions = @ptrCast(@alignCast(context));
        const host = world.host();
        if (self.drawn != 0) {
            self.drawn -= 1;
            if (self.drawn == 0) {
                try host.action(5, .{ 0, 0, 0 }, 0, 0);
                try world.note("shoot");
            }
            return;
        }
        switch (world.below(100)) {
            0...9 => {
                // A chain of TNT, or a stack, with what is beside it, sand over some.
                // In reach of the host, to be lit.
                var edits: [16]vanilla.BlockEdit = undefined;
                const near_host = world.near(host, 0);
                const at: [2]i32 = .{ near_host[0], near_host[2] };
                self.lit = .{ at[0], fuzz.explorer.ground, at[1] };
                const tall = world.chance(30);
                var count: usize = 0;
                for (0..2 + world.below(8)) |index| {
                    const i: i32 = @intCast(index);
                    edits[count] = .{ .position = .{ .x = at[0] + if (tall) 0 else i, .y = fuzz.explorer.ground + if (tall) i else 0, .z = at[1] }, .state = self.tnt };
                    count += 1;
                }
                for (0..world.below(4)) |_| {
                    edits[count] = .{ .position = .{ .x = at[0] + @as(i32, @intCast(world.below(5))) - 2, .y = fuzz.explorer.ground + @as(i32, @intCast(world.below(3))), .z = at[1] + @as(i32, @intCast(world.below(5))) - 2 }, .state = self.near[world.below(near.len)] };
                    count += 1;
                }
                try world.simulation.get(vanilla.WorldBlocks).set(world.world, edits[0..count], .{});
                try world.note("tnt");
            },
            10...19 => {
                // The last TNT placed lit, or now and then whatever is near.
                try hold(world, self.flint, 1);
                const at = if (world.chance(80)) self.lit orelse world.near(host, 0) else world.near(host, 0);
                try host.useOn(0, at, @intCast(world.below(6)), .{ 0.5, 0.5, 0.5 }, world.nextSequence());
                try world.note("light");
            },
            20...27 => {
                try hold(world, self.eggs[world.below(eggs.len)], 1);
                try host.useOn(0, world.near(host, 0), 1, .{ 0.5, 1, 0.5 }, world.nextSequence());
                try world.note("spawn");
            },
            28...34 => {
                try hold(world, self.drops[world.below(drops.len)], @intCast(1 + world.below(64)));
                try host.action(if (world.chance(50)) 3 else 4, .{ 0, 0, 0 }, 0, 0);
                try world.note("drop");
            },
            35...41 => {
                // Sand over an animal or what was dropped, if anything is near.
                const target = world.entityNear(host, 8) orelse return;
                _ = target;
                const at = world.near(host, 0);
                try world.simulation.get(vanilla.WorldBlocks).set(world.world, &.{.{ .position = .{ .x = at[0], .y = at[1] + 4 + @as(i32, @intCast(world.below(6))), .z = at[2] }, .state = self.sand }}, .{});
                try world.note("sand");
            },
            42...46 => {
                // A bow drawn toward the ground ahead, let go of some ticks later.
                try hold(world, self.bow, 1);
                host.yaw = world.source.float(f32) * 360;
                host.pitch = world.source.float(f32) * 40;
                try host.use(0, world.nextSequence());
                self.drawn = 3 + world.below(20);
                try world.note("draw");
            },
            else => {},
        }
    }
};

var explosions: Explosions = .{};

/// Inputs that failed. CI run 51538394582: the terrain thread asked memory for frames after a
/// tick ended, which the next tick's end answers, and the settle check called that a stall.
const inputs = [_][]const u8{@embedFile("inputs/asked_after_the_tick.bytes")};

pub fn create() ?fuzz.Explorer {
    return .{ .name = "explosions", .context = &explosions, .begin = Explosions.begin, .step = Explosions.step, .inputs = &inputs };
}
