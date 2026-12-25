//! Players as they play, by the packets a client sends, and as survival or creative: walking,
//! jumping, flying up and falling from it, mining and placing, eating, fighting, dying and
//! respawning, a guest coming and going, and an inventory filled to the last slot with stacks
//! dropped where it walks, so pickups meet a full one.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const World = fuzz.World;
const vanilla = fuzz.vanilla;

const blocks = [_][]const u8{ "dirt", "cobblestone", "oak_planks", "sand", "glass" };
const foods = [_][]const u8{ "beef", "bread", "golden_apple", "rotten_flesh", "apple" };
const junk = [_][]const u8{ "dirt", "stick", "string", "bone", "feather", "flint" };

const Players = struct {
    blocks: [blocks.len]i32 = undefined,
    foods: [foods.len]i32 = undefined,
    junk: [junk.len]i32 = undefined,
    sword: i32 = undefined,
    /// How high over the ground the host is, and how high it is going.
    height: f64 = 0,
    target: f64 = 0,
    heading: f64 = 0,
    /// Slots filled so far, round the inventory.
    filled: usize = 0,

    fn begin(context: *anyopaque, _: *World) anyerror!void {
        const self: *Players = @ptrCast(@alignCast(context));
        self.* = .{};
        for (&self.blocks, blocks) |*id, name| id.* = try item(name);
        for (&self.foods, foods) |*id, name| id.* = try item(name);
        for (&self.junk, junk) |*id, name| id.* = try item(name);
        self.sword = try item("iron_sword");
    }

    fn item(name: []const u8) !i32 {
        var buffer: [64]u8 = undefined;
        return fuzz.explorer.wireItem(try std.fmt.bufPrint(&buffer, "minecraft:{s}", .{name}));
    }

    fn hold(world: *World, id: i32, count: i32) !void {
        const host = world.host();
        try host.creativeSlot(36, id, count);
        try host.carry(0);
    }

    fn step(context: *anyopaque, world: *World) anyerror!void {
        const self: *Players = @ptrCast(@alignCast(context));
        const host = world.host();
        const records = world.simulation.get(fuzz.players.players.Players).records;
        const states = world.simulation.get(vanilla.PlayerStates);
        switch (world.below(100)) {
            0...1 => {
                // Survival, where falls hurt and food runs out, or creative again.
                if (records[0].handle != null) {
                    const mode: @TypeOf(states.of(&records[0]).gamemode) = if (world.chance(50)) .survival else .creative;
                    _ = states.setGameMode(&records[0], mode);
                }
                try world.note("mode");
            },
            2...4 => {
                if (!world.join()) _ = world.leave();
                try world.note("guest");
            },
            5...7 => {
                // Up, as a creative player flies, then down when it lets go.
                self.target = @floatFromInt(2 + world.below(24));
                try world.note("lift");
            },
            8...10 => {
                self.target = 0;
                try world.note("fall");
            },
            11...20 => {
                // Digging begun, given up or done, at a block in reach.
                try host.action(@intCast(world.below(3)), world.near(host, 0), 1, world.nextSequence());
                try world.note("dig");
            },
            21...30 => {
                try hold(world, self.blocks[world.below(blocks.len)], 64);
                try host.useOn(0, world.near(host, 0), @intCast(world.below(6)), .{ 0.5, 1, 0.5 }, world.nextSequence());
                try world.note("place");
            },
            31...35 => {
                try hold(world, self.foods[world.below(foods.len)], 16);
                try host.use(0, world.nextSequence());
                try world.note("eat");
            },
            36...37 => {
                // Eating let go of early.
                try host.action(5, .{ 0, 0, 0 }, 0, 0);
                try world.note("stop_eating");
            },
            38...45 => {
                const target = world.entityNear(host, 4) orelse return;
                try hold(world, self.sword, 1);
                try host.interact(target, .attack, 0);
                try host.swing(0);
                try world.note("attack");
            },
            46...48 => {
                try host.command(0);
                try world.note("respawn");
            },
            49...52 => {
                // Ten slots more filled, round the 36, so a few of these leave none free, then
                // stacks dropped near, which it walks back over. A tick holds sixteen packets.
                for (0..10) |_| {
                    try host.creativeSlot(@intCast(9 + self.filled % 36), self.junk[world.below(junk.len)], @intCast(1 + world.below(64)));
                    self.filled += 1;
                }
                try world.note("fill");
            },
            53...57 => {
                try host.action(if (world.chance(50)) 3 else 4, .{ 0, 0, 0 }, 0, 0);
                try world.note("drop");
            },
            else => {},
        }
        // A walk round home, and up or down a block a tick toward where it goes.
        self.heading += world.source.float(f64) * 0.8 - 0.4;
        host.position[0] = fuzz.explorer.home[0] + 5 * @cos(self.heading);
        host.position[2] = fuzz.explorer.home[2] + 5 * @sin(self.heading);
        host.yaw = world.source.float(f32) * 360;
        host.pitch = world.source.float(f32) * 120 - 60;
        if (self.height < self.target) self.height = @min(self.target, self.height + 1) else if (self.height > self.target) self.height = @max(self.target, self.height - 1.5);
        host.position[1] = fuzz.explorer.home[1] + self.height;
        host.on_ground = self.height == 0;
    }
};

var players: Players = .{};

/// Inputs that failed. CI run 51538394582: the terrain thread asked memory for frames after a
/// tick ended, which the next tick's end answers, and the settle check called that a stall. CI run
/// 51676525059: light owed to a player waited for a frame made of light handed from memory, and
/// nobody was told once it was made. CI on e6502471: a player logged in where another had been, and
/// the settle check held what that one last saw to the blocks.
const inputs = [_][]const u8{ @embedFile("inputs/asked_after_the_tick.bytes"), @embedFile("inputs/light_handed_to_a_frame.bytes"), @embedFile("inputs/answer_left_in_a_slot.bytes") };

pub fn create() ?fuzz.Explorer {
    return .{ .name = "players", .context = &players, .begin = Players.begin, .step = Players.step, .inputs = &inputs };
}
