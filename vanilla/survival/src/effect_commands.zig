//! The /effect command, as EffectCommands has it: give an effect for a time, at a strength,
//! with or without particles, or clear one effect or all of them, of the players named.

const std = @import("std");
const game_data = @import("game_data");
const commands = @import("commands");
const storage = @import("storage");
const Players = @import("players").players.Players;
const Random = @import("vanilla_content").random.Random;
const effects = @import("effects.zig");
const StatusEffects = @import("status_effects.zig").StatusEffects;

pub const EffectCommands = struct {
    pub const id = "minecraft:effect_commands";
    pub const Configuration = struct { seed: u64 = 0x656666656374 };
    pub const Dependencies = struct { commands: *commands.Commands, players: *Players, status_effects: *StatusEffects, storage: storage.Space };
    pub const permission: commands.Permission = .{ .name = "minecraft.command.effect", .description = "Give or clear player status effects" };
    const Action = enum { give, clear };
    const Arguments = struct {
        action: Action,
        target: ?[]const u8,
        effect: ?[]const u8,
        /// Seconds, or "infinite".
        seconds: ?[]const u8,
        amplifier: ?u8,
        hide_particles: ?bool,
    };
    /// EffectCommands' longest time, in seconds.
    const max_seconds = 1_000_000;

    deps: Dependencies,
    random: Random,
    targets: []usize,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*EffectCommands {
        const self = try allocator.create(EffectCommands);
        self.* = .{
            .deps = deps,
            .random = try Random.init(config.seed, deps.storage),
            .targets = try allocator.alloc(usize, deps.players.records.len),
        };
        _ = try deps.commands.register(self, commands.leaf(EffectCommands, Arguments, .{
            .name = "effect",
            .description = "Give or clear status effects",
            .permission = &permission,
            .handler = execute,
            .arguments = .{
                .action = .{},
                .target = .{ .kind = .players, .suggest = suggestPlayers },
                .effect = .{ .suggest = suggestEffects },
                .seconds = .{},
                .amplifier = .{ .minimum = 0, .maximum = 255 },
                .hide_particles = .{},
            },
        }));
        return self;
    }

    pub fn checkpoint(self: *EffectCommands, space: storage.Space) !void {
        try self.random.checkpoint(space);
    }

    fn effectOf(name: []const u8) ?u8 {
        if (std.mem.indexOfScalar(u8, name, ':') != null) return game_data.physics.effectId(name);
        var buffer: [64]u8 = undefined;
        const full = std.fmt.bufPrint(&buffer, "minecraft:{s}", .{name}) catch return null;
        return game_data.physics.effectId(full);
    }

    fn execute(self: *EffectCommands, context: commands.Context, args: Arguments) !void {
        const count = try self.select(context, args.target orelse "@s");
        if (count == 0) {
            context.reply("No player was found");
            return;
        }
        const effect: ?u8 = if (args.effect) |name| effectOf(name) orelse return error.InvalidArgument else null;
        var text: [160]u8 = undefined;
        var changed: usize = 0;
        switch (args.action) {
            .give => {
                const given = effect orelse return error.InvalidArgument;
                const instant = game_data.physics.effect(given).instantaneous;
                const duration: i32 = if (args.seconds) |seconds| duration: {
                    if (std.mem.eql(u8, seconds, "infinite")) break :duration effects.infinite;
                    const value = std.fmt.parseInt(i32, seconds, 10) catch return error.InvalidArgument;
                    if (value < 1 or value > max_seconds) return error.InvalidArgument;
                    break :duration if (instant) value else value * 20;
                } else if (instant) 1 else 600;
                const hide = args.hide_particles orelse false;
                for (self.targets[0..count]) |slot| {
                    if (try self.deps.status_effects.add(slot, .{ .effect = given, .amplifier = args.amplifier orelse 0, .duration = duration, .visible = !hide })) changed += 1;
                }
                if (changed == 0) return context.reply("Unable to apply this effect (target is either immune to effects, or has something stronger)");
                const name = game_data.physics.effect(given).name;
                context.reply(if (count == 1)
                    try std.fmt.bufPrint(&text, "Applied effect {s} to {s}", .{ name, self.nameOf(self.targets[0]) })
                else
                    try std.fmt.bufPrint(&text, "Applied effect {s} to {d} targets", .{ name, count }));
            },
            .clear => {
                for (self.targets[0..count]) |slot| {
                    const removed = if (effect) |which| try self.deps.status_effects.remove(slot, which) else try self.deps.status_effects.clear(slot);
                    if (removed) changed += 1;
                }
                if (changed == 0) return context.reply(if (effect == null) "Target has no effects to remove" else "Target doesn't have the requested effect");
                if (effect) |which| {
                    const name = game_data.physics.effect(which).name;
                    context.reply(if (count == 1)
                        try std.fmt.bufPrint(&text, "Removed effect {s} from {s}", .{ name, self.nameOf(self.targets[0]) })
                    else
                        try std.fmt.bufPrint(&text, "Removed effect {s} from {d} targets", .{ name, count }));
                } else context.reply(if (count == 1)
                    try std.fmt.bufPrint(&text, "Removed every effect from {s}", .{self.nameOf(self.targets[0])})
                else
                    try std.fmt.bufPrint(&text, "Removed every effect from {d} targets", .{count}));
            },
        }
    }

    fn nameOf(self: *EffectCommands, slot: usize) []const u8 {
        const player = &self.deps.players.records[slot];
        return player.name[0..player.name_len];
    }

    /// The players a target names: @s, @p, @r, @a, a name or a uuid.
    fn select(self: *EffectCommands, context: commands.Context, target: []const u8) !usize {
        const sender = self.deps.players.find(context.sender) orelse return error.InvalidArgument;
        const selector = target.len == 2 and target[0] == '@';
        if (std.mem.startsWith(u8, target, "@") and (!selector or std.mem.indexOfScalar(u8, "aspr", target[1]) == null)) return error.InvalidArgument;
        var uuid: ?u128 = null;
        if (target.len == 36) {
            var digits: [32]u8 = undefined;
            var offset: usize = 0;
            for (target, 0..) |byte, index| {
                if (index == 8 or index == 13 or index == 18 or index == 23) {
                    if (byte != '-') return error.InvalidArgument;
                } else {
                    digits[offset] = byte;
                    offset += 1;
                }
            }
            uuid = std.fmt.parseInt(u128, &digits, 16) catch return error.InvalidArgument;
        }
        var count: usize = 0;
        var nearest: f64 = std.math.inf(f64);
        var candidates: u64 = 0;
        for (self.deps.players.activeSlots()) |index| {
            const player = self.deps.players.records[index];
            if (!player.inWorld()) continue;
            if (selector) {
                if (target[1] == 's' and player.uuid != sender.uuid) continue;
                if (target[1] == 'p') {
                    if (player.world != sender.world) continue;
                    const dx = player.position.x - sender.position.x;
                    const dy = player.position.y - sender.position.y;
                    const dz = player.position.z - sender.position.z;
                    const distance = dx * dx + dy * dy + dz * dz;
                    if (distance >= nearest) continue;
                    nearest = distance;
                    self.targets[0] = index;
                    count = 1;
                    continue;
                }
                if (target[1] == 'r') {
                    candidates += 1;
                    if (self.random.source.random().uintLessThan(u64, candidates) == 0) {
                        self.targets[0] = index;
                        count = 1;
                    }
                    continue;
                }
            } else if (uuid) |value| {
                if (player.uuid != value) continue;
            } else if (!std.ascii.eqlIgnoreCase(player.name[0..player.name_len], target)) continue;
            self.targets[count] = index;
            count += 1;
        }
        return count;
    }

    fn suggestPlayers(self: *EffectCommands, context: commands.CompletionContext, output: *commands.Suggestions) void {
        for ([_][]const u8{ "@a", "@p", "@r", "@s" }) |selector| if (std.mem.startsWith(u8, selector, context.prefix)) {
            output.add(.{ .text = selector }) catch return;
        };
        for (self.deps.players.activeSlots()) |index| {
            const player = self.deps.players.records[index];
            const name = player.name[0..player.name_len];
            if (player.inWorld() and std.ascii.startsWithIgnoreCase(name, context.prefix)) output.add(.{ .text = name }) catch return;
        }
    }

    fn suggestEffects(_: *EffectCommands, context: commands.CompletionContext, output: *commands.Suggestions) void {
        for (0..effects.count) |effect| {
            const name = game_data.physics.effect(@intCast(effect)).name;
            if (std.mem.startsWith(u8, name, context.prefix) or std.mem.startsWith(u8, name["minecraft:".len..], context.prefix)) output.add(.{ .text = name }) catch return;
        }
    }
};
