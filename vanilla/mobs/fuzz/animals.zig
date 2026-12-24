//! Animals as a player meets them, by the packets a client sends: cows and sheep let out of spawn
//! eggs, fed the food that breeds them, so pairs fall in love and their young grow up sooner,
//! followed while it is held, sheared, dyed, struck, and crowded into a pen of fences.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const World = fuzz.World;

const dyes = [_][]const u8{ "white", "orange", "magenta", "light_blue", "yellow", "lime", "pink", "gray", "light_gray", "cyan", "purple", "blue", "brown", "green", "red", "black" };

const Animals = struct {
    eggs: [2]i32 = undefined,
    wheat: i32 = undefined,
    shears: i32 = undefined,
    fence: i32 = undefined,
    dyes: [dyes.len]i32 = undefined,
    /// Where the host wanders, a few blocks round home, so what follows it moves.
    heading: f64 = 0,

    fn begin(context: *anyopaque, _: *World) anyerror!void {
        const self: *Animals = @ptrCast(@alignCast(context));
        self.* = .{};
        self.eggs = .{ try fuzz.explorer.wireItem("minecraft:cow_spawn_egg"), try fuzz.explorer.wireItem("minecraft:sheep_spawn_egg") };
        self.wheat = try fuzz.explorer.wireItem("minecraft:wheat");
        self.shears = try fuzz.explorer.wireItem("minecraft:shears");
        self.fence = try fuzz.explorer.wireItem("minecraft:oak_fence");
        for (&self.dyes, dyes) |*id, color| {
            var buffer: [64]u8 = undefined;
            id.* = try fuzz.explorer.wireItem(try std.fmt.bufPrint(&buffer, "minecraft:{s}_dye", .{color}));
        }
    }

    /// The item held from now on, in the first hotbar slot.
    fn hold(world: *World, item: i32) !void {
        const host = world.host();
        try host.creativeSlot(36, item, 64);
        try host.carry(0);
    }

    fn step(context: *anyopaque, world: *World) anyerror!void {
        const self: *Animals = @ptrCast(@alignCast(context));
        const host = world.host();
        // A slow wander round home, the food held drawing those near after it.
        self.heading += world.source.float(f64) * 0.6 - 0.3;
        host.position[0] = fuzz.explorer.home[0] + 4 * @cos(self.heading);
        host.position[2] = fuzz.explorer.home[2] + 4 * @sin(self.heading);
        host.yaw = world.source.float(f32) * 360;
        host.pitch = 30;
        switch (world.below(100)) {
            0...3 => {
                try hold(world, self.eggs[world.below(2)]);
                try host.useOn(0, world.near(host, 0), 1, .{ 0.5, 1, 0.5 }, world.nextSequence());
                try world.note("spawn");
            },
            4...17 => {
                const target = world.entityNear(host, 3) orelse return;
                try hold(world, self.wheat);
                try host.interact(target, .use, 0);
                try host.swing(0);
                try world.note("feed");
            },
            18...20 => {
                const target = world.entityNear(host, 3) orelse return;
                try hold(world, self.shears);
                try host.interact(target, .use, 0);
                try world.note("shear");
            },
            21...23 => {
                const target = world.entityNear(host, 3) orelse return;
                try hold(world, self.dyes[world.below(self.dyes.len)]);
                try host.interact(target, .use, 0);
                try world.note("dye");
            },
            24 => {
                const target = world.entityNear(host, 3) orelse return;
                try host.interact(target, .attack, 0);
                try host.swing(0);
                try world.note("strike");
            },
            25...28 => {
                // A fence on the ground near: enough of them pen in what is near.
                try hold(world, self.fence);
                try host.useOn(0, world.near(host, 0), 1, .{ 0.5, 1, 0.5 }, world.nextSequence());
                try world.note("fence");
            },
            29...34 => {
                try hold(world, self.wheat);
                try world.note("tempt");
            },
            else => {},
        }
    }
};

var animals: Animals = .{};

/// Inputs that failed. CI run 51538394582: the terrain thread asked memory for frames after a
/// tick ended, which the next tick's end answers, and the settle check called that a stall.
const inputs = [_][]const u8{@embedFile("inputs/asked_after_the_tick.bytes")};

pub fn create() ?fuzz.Explorer {
    return .{ .name = "animals", .context = &animals, .begin = Animals.begin, .step = Animals.step, .inputs = &inputs };
}
