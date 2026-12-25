//! Columns as players leave and come back: the host walks far enough that home leaves the tick and
//! memory, then back, with entities, block entities and pending ticks inside, edits on column
//! borders, and a guest who stays where the host left, so columns are shared and then not.

const std = @import("std");
const fuzz = @import("simulation_fuzz");
const World = fuzz.World;
const vanilla = fuzz.vanilla;

/// Block states set round home: block entities, what ticks soon, and what falls.
const states = [_][]const u8{ "minecraft:chest[facing=north,type=single,waterlogged=false]", "minecraft:furnace[facing=north,lit=false]", "minecraft:campfire[facing=north,lit=true,signal_fire=false,waterlogged=false]", "minecraft:hopper[enabled=true,facing=down]", "minecraft:water[level=0]", "minecraft:lava[level=0]", "minecraft:sand", "minecraft:gravel", "minecraft:redstone_torch[lit=true]", "minecraft:observer[facing=north,powered=false]", "minecraft:wheat[age=0]", "minecraft:oak_sapling[stage=0]" };
const eggs = [_][]const u8{ "minecraft:cow_spawn_egg", "minecraft:sheep_spawn_egg", "minecraft:chicken_spawn_egg" };
/// Blocks a tick the host walks, under the ten a client may move.
const stride = 9;
/// Out past the simulation and the view of eight columns, so home goes from memory.
const away = 200;

const Columns = struct {
    states: [states.len]u16 = undefined,
    eggs: [eggs.len]i32 = undefined,
    /// Where the host is along its trip: out, waiting there, back, or home.
    out: f64 = 0,
    going: enum { home, out, there, back } = .home,
    wait: usize = 0,

    fn begin(context: *anyopaque, _: *World) anyerror!void {
        const self: *Columns = @ptrCast(@alignCast(context));
        self.* = .{};
        for (&self.states, states) |*state, name| state.* = @intCast(fuzz.game_data.registry.blockStateId(name) orelse return error.UnknownState);
        for (&self.eggs, eggs) |*id, name| id.* = try fuzz.explorer.wireItem(name);
    }

    fn step(context: *anyopaque, world: *World) anyerror!void {
        const self: *Columns = @ptrCast(@alignCast(context));
        const host = world.host();
        switch (self.going) {
            .home => switch (world.below(100)) {
                0...19 => {
                    // On the border of two columns, or four.
                    var edits: [4]vanilla.BlockEdit = undefined;
                    const count = 1 + world.below(edits.len);
                    for (edits[0..count]) |*edit| {
                        const at = world.cell();
                        const x = at[0] - @mod(at[0], 16) + @as(i32, if (world.chance(50)) 15 else 16);
                        const z = if (world.chance(50)) at[1] else at[1] - @mod(at[1], 16) + @as(i32, if (world.chance(50)) 15 else 16);
                        edit.* = .{ .position = .{ .x = x, .y = fuzz.explorer.ground + @as(i32, @intCast(world.below(3))), .z = z }, .state = self.states[world.below(states.len)] };
                    }
                    try world.simulation.get(vanilla.WorldBlocks).set(world.world, edits[0..count], .{});
                    try world.note("border");
                },
                20...29 => {
                    try host.creativeSlot(36, self.eggs[world.below(eggs.len)], 1);
                    try host.carry(0);
                    try host.useOn(0, world.near(host, 0), 1, .{ 0.5, 1, 0.5 }, world.nextSequence());
                    try world.note("spawn");
                },
                30...32 => {
                    if (!world.join()) _ = world.leave();
                    try world.note("guest");
                },
                33...35 => {
                    self.going = .out;
                    try world.note("leave_home");
                },
                else => {},
            },
            .out => {
                self.out = @min(away, self.out + stride);
                if (self.out == away) {
                    self.going = .there;
                    self.wait = 5 + world.below(40);
                }
            },
            .there => {
                self.wait -= 1;
                if (self.wait == 0) self.going = .back;
            },
            .back => {
                self.out = @max(0, self.out - stride);
                if (self.out == 0) {
                    self.going = .home;
                    try world.note("home");
                }
            },
        }
        host.position[0] = fuzz.explorer.home[0] + self.out;
        host.position[2] = fuzz.explorer.home[2];
        host.on_ground = true;
    }
};

var columns: Columns = .{};

/// Inputs that failed. CI run 51410896668: a full disk failed a write to the chunk cache, and the
/// next start trusted the pages it had written ahead of the cache's header. CI run 51501968490: a
/// player's first batch went out in the last gap of events, its acknowledgement waited a tick to
/// reach streaming, and the settle check called that a stall. CI run 51694791350: a player who had
/// begun to join came into the world in the tick that ran out of memory, and the start that replayed
/// the others ran that tick without them.
const inputs = [_][]const u8{ @embedFile("inputs/cache_written_ahead.bytes"), @embedFile("inputs/ack_unseen.bytes"), @embedFile("inputs/joins_at_the_bound.bytes") };

pub fn create() ?fuzz.Explorer {
    return .{ .name = "columns", .context = &columns, .begin = Columns.begin, .step = Columns.step, .inputs = &inputs };
}
