//! Entity.applyEffectsFromBlocks: what the block a body stands on does to it (Block.stepOn), then
//! what every block and fluid it moved through this tick does (Entity.checkInsideBlocks), with
//! InsideBlockEffectApplier.StepBasedCollector ordering the effects as vanilla does.
//!
//! Every kind of body shares it: a kind hands its body over as a `Subject`, the entity fields
//! the blocks read and change, and answers for the rest through a `Host`.

const std = @import("std");
const game_data = @import("game_data");
const mth = @import("mth.zig");
const body = @import("body.zig");
const mob_blocks = @import("mob_blocks.zig");
const Rain = @import("rain.zig").Rain;
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;
const DamageType = @import("damage_types.zig").DamageType;

const Box = body.Box;
const assert = std.debug.assert;

/// A body as the blocks see it: what they read of it as the tick's moves left it, and where
/// what they change lies, in the kind's own state.
pub const Subject = struct {
    world: u32,
    position: [3]f64,
    old_position: [3]f64,
    on_ground: bool,
    /// Entity.isRemoved: a removed body meets no block.
    removed: bool,
    width: f32,
    height: f32,
    velocity: *[3]f64,
    fall_distance: *f64,
    /// Entity.stuckSpeedMultiplier.
    stuck: *[3]f64,
    fire_ticks: *i32,
    ticks_frozen: *i32,
    in_powder_snow: *bool,
};

/// What can hold back the next move of a body that is not living: the blocks whose
/// makeStuckInBlock reaches it, Entity.stuckSpeedMultiplier as they leave it.
pub const Stuck = enum(u8) {
    none,
    cobweb,
    powder_snow,

    pub fn multiplier(self: Stuck) [3]f64 {
        return switch (self) {
            .none => .{ 0, 0, 0 },
            // WebBlock: 0.05F.
            .cobweb => .{ 0.25, @as(f32, 0.05), 0.25 },
            .powder_snow => .{ @as(f32, 0.9), 1.5, @as(f32, 0.9) },
        };
    }

    pub fn of(multiplier_value: [3]f64) Stuck {
        inline for (.{ Stuck.none, Stuck.cobweb, Stuck.powder_snow }) |each| {
            if (std.meta.eql(multiplier_value, each.multiplier())) return each;
        }
        unreachable;
    }
};

/// What a kind answers for its bodies, each function given the kind's own context.
pub fn Host(comptime Context: type) type {
    return struct {
        context: Context,
        /// The world the subject is in.
        level: *const body.Level,
        scratch: *Scratch,
        /// Entity.random, the subject's own.
        random: *JavaRandom,
        /// Level.random.
        level_random: *JavaRandom,
        /// The mobGriefing game rule.
        mob_griefing: bool,
        /// What rain falls on goes out: none where the level has no weather.
        rain: ?*Rain,
        /// Entity.isAlive: what has died meets no more blocks this tick.
        alive: *const fn (Context) bool,
        fire_immune: *const fn (Context) anyerror!bool,
        /// Entity.getOnPos at the depth asked.
        on_position: *const fn (Context, depth: f32) anyerror![3]i32,
        /// Entity.hurtServer: whether it hurt.
        hurt: *const fn (Context, DamageType, amount: f32) anyerror!bool,
        /// Entity.playSound of a sound event by name.
        play_sound: *const fn (Context, name: []const u8, volume: f32, pitch: f32) void,
        /// Level.destroyBlock without drops.
        destroy_block: *const fn (Context, [3]i32) anyerror!void,
        /// Level.destroyBlock with drops, for kinds whose blocks break that way: boats on lily pads.
        break_block: ?*const fn (Context, [3]i32) anyerror!void = null,
        /// Entity.onAboveBubbleColumn, for a kind with its own: Entity's, `aboveBubbleColumn`,
        /// otherwise.
        above_bubble_column: ?*const fn (Context, drag: bool, [3]i32) anyerror!void = null,
        /// For living subjects, which some blocks act on alone.
        living: ?Living = null,

        pub const Living = struct {
            /// Level.broadcastEntityEvent.
            entity_event: *const fn (Context, event: u8) void,
            /// The burning_time attribute, which LivingEntity.igniteForTicks scales fire by.
            burning_time: *const fn (Context) anyerror!f64,
            /// Entity.isSteppingCarefully: a sneaking player spares magma and turtle eggs.
            stepping_carefully: bool = false,
            /// A ServerPlayer: BaseFireBlock.fireIgnite adds to its fire, and Player.getFireImmuneTicks
            /// keeps it a second from catching.
            player: bool = false,
        };
    };
}

/// Entity.Movement: a stretch of a tick's travel, which block effects trace.
/// Entity.Movement: where a move went from and to, and what Entity.move was asked to move by,
/// which orders the axes the walk goes along one at a time. Merged and implied ones have none.
pub const Movement = struct { from: [3]f64, to: [3]f64, original: ?[3]f64 };

/// What a block does to the bodies that meet it, which the block's plugin registers for its
/// states (`Levels.registerBlocks`). The walk keeps what every block shares: fluids, the order
/// effects apply in, and the steps a move takes.
pub const Behaviour = struct {
    context: *anyopaque,
    /// Block.stepOn, for a body on the ground on the block.
    step_on: ?*const fn (*anyopaque, *Touch) anyerror!void = null,
    /// Which bodies standing on it the block may act on, which a resting body does not skip.
    steps_on: Reach = .any,
    /// BlockState.getEntityInsideCollisionShape met along the move, for a block whose inside is
    /// not the whole block.
    meets: ?*const fn (*anyopaque, *const Touch) anyerror!bool = null,
    /// BlockBehaviour.entityInside.
    inside: ?*const fn (*anyopaque, *Touch) anyerror!void = null,
    /// What the block queued around an effect (`Touch.before`), run in its turn.
    deferred: ?*const fn (*anyopaque, *Touch) anyerror!void = null,
};

/// Which bodies a block acts on.
pub const Reach = enum { any, living };

/// A body meeting a block, as the block's behaviour sees it: what it reads of the body and what
/// it may do to it.
pub const Touch = struct {
    subject: Subject,
    level: *const body.Level,
    state: u16,
    position: [3]i32,
    /// The move along which the body met the block.
    from: [3]f64,
    to: [3]f64,
    /// Whether the body ends in the block or came a block or more.
    precise: bool,
    level_random: *JavaRandom,
    mob_griefing: bool,
    living: bool,
    /// Entity.isSteppingCarefully.
    stepping_carefully: bool,
    /// Whether the host breaks blocks with drops.
    breaks: bool,
    host: *const anyopaque,
    calls: *const Calls,
    /// The effects of the walk, none for a step or a deferred action.
    collector: ?*Collector,
    behaviour: u8,

    /// Entity.hurtServer: whether it hurt.
    pub fn hurt(self: *Touch, damage: DamageType, amount: f32) !bool {
        return self.calls.hurt(self.host, damage, amount);
    }

    /// Entity.makeStuckInBlock.
    pub fn stuck(self: *Touch, multiplier: [3]f64) void {
        makeStuck(self.subject, multiplier);
    }

    /// InsideBlockEffectApplier.apply.
    pub fn apply(self: *Touch, effect: Effect) void {
        self.collector.?.apply(effect);
    }

    /// InsideBlockEffectApplier.runBefore with the block's own deferred action at this block.
    pub fn before(self: *Touch, effect: Effect) void {
        self.collector.?.runBefore(effect, .{ .block = .{ .behaviour = self.behaviour, .position = self.position } });
    }

    /// InsideBlockEffectApplier.runAfter with a hurt, as BaseFireBlock queues its burn.
    pub fn hurtAfter(self: *Touch, effect: Effect, damage: DamageType, amount: f32) void {
        self.collector.?.runAfter(effect, .{ .hurt = .{ .type = damage, .amount = amount } });
    }

    /// InsideBlockEffectApplier.runAfter with Entity.lavaHurt, as lava and its cauldron queue it.
    pub fn lavaHurtAfter(self: *Touch, effect: Effect) void {
        self.collector.?.runAfter(effect, .lava_hurt);
    }

    /// Entity.playSound.
    pub fn sound(self: *Touch, name: []const u8, volume: f32, pitch: f32) void {
        self.calls.sound(self.host, name, volume, pitch);
    }

    /// Level.broadcastEntityEvent, for living bodies.
    pub fn entityEvent(self: *Touch, event: u8) void {
        self.calls.entity_event(self.host, event);
    }

    /// Entity.isOnFire.
    pub fn burning(self: *Touch) !bool {
        return self.calls.on_fire(self.host, self.subject.fire_ticks.*);
    }

    /// Level.destroyBlock without drops.
    pub fn destroyBlock(self: *Touch, position: [3]i32) !void {
        return self.calls.destroy_block(self.host, position);
    }

    /// Whether the kind breaks with drops what breaks under it, as boats break lily pads.
    pub fn canBreak(self: *const Touch) bool {
        return self.breaks;
    }

    /// Level.destroyBlock with drops, for the kinds that break blocks so.
    pub fn breakBlock(self: *Touch, position: [3]i32) !void {
        return self.calls.break_block(self.host, position);
    }

    /// Entity.onAboveBubbleColumn, the kind's own where it has one.
    pub fn bubbleColumn(self: *Touch, drag: bool) !void {
        if (!try self.calls.above_bubble_column(self.host, drag, self.position)) aboveBubbleColumn(self.level_random, self.subject.velocity, drag);
    }

    /// Entity.collidedWithShapeMovingFrom: the body along its move meets one of the boxes.
    pub fn collided(self: *const Touch, boxes: []const Box) bool {
        return collidedMovingFrom(self.subject, self.from, self.to, boxes);
    }
};

/// What a touch asks of the kind's host, erased.
pub const Calls = struct {
    hurt: *const fn (*const anyopaque, DamageType, f32) anyerror!bool,
    sound: *const fn (*const anyopaque, []const u8, f32, f32) void,
    entity_event: *const fn (*const anyopaque, u8) void,
    on_fire: *const fn (*const anyopaque, i32) anyerror!bool,
    destroy_block: *const fn (*const anyopaque, [3]i32) anyerror!void,
    break_block: *const fn (*const anyopaque, [3]i32) anyerror!void,
    /// The kind's own Entity.onAboveBubbleColumn: whether it has one.
    above_bubble_column: *const fn (*const anyopaque, bool, [3]i32) anyerror!bool,
};

/// Vanilla keeps up to a hundred movements a tick, merging the oldest past that.
pub const maximum_movements = 100;

/// InsideBlockEffectType, in its order of application.
pub const Effect = enum(u2) { freeze, fire_ignite, lava_ignite, extinguish };

/// The deferred actions blocks queue around an effect.
const Action = union(enum) {
    effect: Effect,
    /// A hurt after an effect, as BaseFireBlock's after igniting.
    hurt: struct { type: DamageType, amount: f32 },
    lava_hurt,
    /// What a block queued, its behaviour's `deferred` at the block it queued from.
    block: struct { behaviour: u8, position: [3]i32 },
};

/// InsideBlockEffectApplier.StepBasedCollector, with room for what a tick of movement can
/// queue. Blocks queue at most one action before and after each effect at a time.
const Collector = struct {
    in_step: [4]bool = @splat(false),
    before: [4][8]Action = undefined,
    before_count: [4]u8 = @splat(0),
    after: [4][8]Action = undefined,
    after_count: [4]u8 = @splat(0),
    final: [128]Action = undefined,
    final_count: usize = 0,
    last_step: i32 = -1,
    /// Whether a block or fluid with an inside effect was within reach.
    acted: bool = false,

    /// Empty, without touching the arrays the counts guard.
    fn reset(self: *Collector) void {
        self.in_step = @splat(false);
        self.before_count = @splat(0);
        self.after_count = @splat(0);
        self.final_count = 0;
        self.last_step = -1;
        self.acted = false;
    }

    fn advanceStep(self: *Collector, step: i32) void {
        if (self.last_step == step) return;
        self.last_step = step;
        self.flush();
    }

    fn flush(self: *Collector) void {
        for (0..4) |index| {
            for (self.before[index][0..self.before_count[index]]) |action| self.push(action);
            self.before_count[index] = 0;
            if (self.in_step[index]) {
                self.in_step[index] = false;
                self.push(.{ .effect = @fromBackingInt(@intCast(index)) });
            }
            for (self.after[index][0..self.after_count[index]]) |action| self.push(action);
            self.after_count[index] = 0;
        }
    }

    fn push(self: *Collector, action: Action) void {
        // A tick of movement crosses a few dozen blocks at most.
        std.debug.assert(self.final_count < self.final.len);
        self.final[self.final_count] = action;
        self.final_count += 1;
    }

    fn apply(self: *Collector, effect: Effect) void {
        self.in_step[@backingInt(effect)] = true;
    }

    fn runBefore(self: *Collector, effect: Effect, action: Action) void {
        const index = @backingInt(effect);
        if (self.before_count[index] == self.before[index].len) return;
        self.before[index][self.before_count[index]] = action;
        self.before_count[index] += 1;
    }

    fn runAfter(self: *Collector, effect: Effect, action: Action) void {
        const index = @backingInt(effect);
        if (self.after_count[index] == self.after[index].len) return;
        self.after[index][self.after_count[index]] = action;
        self.after_count[index] += 1;
    }
};

/// What block effects work in, kept by the host so its arrays are not filled anew each tick.
pub const Scratch = struct {
    collector: Collector = .{},
    visited: Visited = .{},
    along: Visited = .{},
};

/// Entity.applyEffectsFromBlocks over the movements recorded this tick. Whether a block under
/// or around the subject could act on it, as resting bodies need none to.
pub fn apply(comptime Context: type, host: *const Host(Context), subject: Subject, recorded: []const Movement) !bool {
    // Release builds keep safety, which fills undefined memory: these movements are written
    // before they are read, and filling them every body's tick cost more than the rest.
    @setRuntimeSafety(false);
    var movements: [maximum_movements + 1]Movement = undefined;
    return Walk(Context).apply(host, subject, recorded, &movements);
}

/// Entity.isOnFire on the server.
pub fn onFire(comptime Context: type, host: *const Host(Context), fire_ticks: i32) !bool {
    return fire_ticks > 0 and !try host.fire_immune(host.context);
}

/// What block effects look for: fluids and the blocks that act on what is inside them.
pub const acting = mob_blocks.mark_fluid | mob_blocks.mark_inside;

/// Whether a body resting where it is meets nothing: no fluid and no block that acts on what is
/// inside it in the cells its box meets, shrunk as Entity.checkInsideBlocks shrinks it, which are
/// all a body at rest reads for its effects. Such a body's effects change nothing but what burns.
pub fn quietAt(level: *const body.Level, position: [3]f64, width: f32, height: f32) !bool {
    const cells = insideCells(position, position, width, height);
    if (try level.without(acting, cells[0], cells[1])) return true;
    // Its sections hold one somewhere: the cells say whether it is here.
    var z = cells[0][2];
    while (z <= cells[1][2]) : (z += 1) {
        var y = cells[0][1];
        while (y <= cells[1][1]) : (y += 1) {
            var x = cells[0][0];
            while (x <= cells[1][0]) : (x += 1) if (level.blocks.marks[try level.state(x, y, z)] & acting != 0) return false;
        }
    }
    return true;
}

/// The first and last cells Entity.checkInsideBlocks may visit for a body whose feet stay between
/// `low` and `high`: those its shrunk box meets anywhere there. A fluid's height reads the cell
/// above, but only for a cell that holds the fluid.
fn insideCells(low: [3]f64, high: [3]f64, width: f32, height: f32) [2][3]i32 {
    const from = body.makeBox(low, width, height).inflate(-shrink_f32, -shrink_f32, -shrink_f32);
    const to = body.makeBox(high, width, height).inflate(-shrink_f32, -shrink_f32, -shrink_f32);
    return .{ floorOf(from.min), floorOf(to.max) };
}

/// Entity.isInRain: rain on the block it is in or on the one at the top of its box.
pub fn inRain(rain: *Rain, level: *const body.Level, position: [3]f64, height: f64) !bool {
    const at: [3]i32 = .{ mth.floor(position[0]), mth.floor(position[1]), mth.floor(position[2]) };
    if (try rain.at(level, at)) return true;
    return rain.at(level, .{ at[0], mth.floor(position[1] + height), at[2] });
}

/// Entity.onAboveBubbleColumn as Entity has it: up or down at the column's top, and the
/// particles' draws from the level's random.
pub fn aboveBubbleColumn(level_random: *JavaRandom, velocity: *[3]f64, drag: bool) void {
    velocity[1] = if (drag) @max(-0.9, velocity[1] - 0.03) else @min(1.8, velocity[1] + 0.1);
    // Entity.sendBubbleColumnParticles draws from the level's random.
    for (0..2) |_| for (0..4) |_| {
        _ = level_random.nextDouble();
    };
}

const verify_skips = @import("builtin").mode == .debug;

/// Blocks visited this tick, which act once however many movements cross them.
const Visited = struct {
    positions: [256][3]i32 = undefined,
    count: usize = 0,

    fn add(self: *Visited, position: [3]i32) bool {
        for (self.positions[0..self.count]) |seen| if (std.meta.eql(seen, position)) return false;
        if (self.count == self.positions.len) return true;
        self.positions[self.count] = position;
        self.count += 1;
        return true;
    }
};

fn boxOf(subject: Subject, position: [3]f64) Box {
    return body.makeBox(position, subject.width, subject.height);
}

/// The walk over the blocks, for one kind's host.
fn Walk(comptime Context: type) type {
    return struct {
        const H = *const Host(Context);

        fn apply(host: H, subject: Subject, recorded: []const Movement, movements: *[maximum_movements + 1]Movement) !bool {
            assert(recorded.len <= maximum_movements);
            var count: usize = recorded.len;
            @memcpy(movements[0..count], recorded);
            if (count == 0) {
                movements[0] = .{ .from = subject.old_position, .to = subject.position, .original = null };
                count = 1;
            } else {
                const last = movements[count - 1].to;
                const dx = last[0] - subject.position[0];
                const dy = last[1] - subject.position[1];
                const dz = last[2] - subject.position[2];
                if (dx * dx + dy * dy + dz * dz > @as(f64, @as(f32, 9.9999994e-11))) {
                    movements[count] = .{ .from = last, .to = subject.position, .original = null };
                    count += 1;
                }
            }
            if (subject.removed) return true;
            var acted = false;
            if (subject.on_ground) acted = try stepOn(host, subject);
            const burning = try onFire(Context, host, subject.fire_ticks.*);
            const freezing = subject.ticks_frozen.* > 0;
            const fire_before = subject.fire_ticks.*;
            const collector = &host.scratch.collector;
            collector.reset();
            // With no fluid and no block that acts on a body inside it around the one ticking,
            // the walk finds nothing, which Debug still checks.
            const quiet = try quietAround(host, subject, movements[0..count]);
            if (!quiet or verify_skips) try checkInsideBlocks(host, subject, movements[0..count], collector);
            if (quiet) assert(collector.final_count == 0 and !collector.acted and collector.before_count[0] == 0);
            collector.flush();
            for (collector.final[0..collector.final_count]) |action| {
                if (!host.alive(host.context)) break;
                try run(host, subject, action);
            }
            // Entity.isInRain, then clearFire, which leaves nothing to do on what is not burning.
            if (subject.fire_ticks.* != 0) if (host.rain) |rain| {
                if (try inRain(rain, host.level, subject.position, subject.height)) subject.fire_ticks.* = 0;
            };
            if ((burning and !try onFire(Context, host, subject.fire_ticks.*)) or (freezing and subject.ticks_frozen.* <= 0)) {
                // Entity.playEntityOnFireExtinguishedSound.
                const pitch = 1.6 + (host.random.nextFloat() - host.random.nextFloat()) * 0.4;
                host.play_sound(host.context, "minecraft:entity.generic.extinguish_fire", 0.7, pitch);
            }
            const ignited = subject.fire_ticks.* > fire_before;
            // Entity.getFireImmuneTicks: none, but a player's second.
            const immune: i32 = if (host.living) |only| if (only.player) 20 else 0 else 0;
            if (!try onFire(Context, host, subject.fire_ticks.*) and !ignited) subject.fire_ticks.* = -immune;
            return acted or collector.acted;
        }

        /// Block.stepOn for the block under the subject, and whether that block does anything.
        fn stepOn(host: H, subject: Subject) !bool {
            const level = host.level;
            const at = try host.on_position(host.context, 0.2);
            const state = try level.state(at[0], at[1], at[2]);
            const index = level.blocks.get(state).behaviour;
            if (index == mob_blocks.no_behaviour) return false;
            const behaviour = &level.blocks.behaviours[index];
            const step = behaviour.step_on orelse return false;
            var touch = touchOf(host, subject, state, at, subject.position, subject.position, false, null, index);
            try step(behaviour.context, &touch);
            return behaviour.steps_on == .any or host.living != null;
        }

        /// A touch of the block at a position, which reaches the host through `calls`.
        fn touchOf(host: H, subject: Subject, state: u16, position: [3]i32, from: [3]f64, to: [3]f64, precise: bool, collector: ?*Collector, behaviour: u8) Touch {
            return .{
                .subject = subject,
                .level = host.level,
                .state = state,
                .position = position,
                .from = from,
                .to = to,
                .precise = precise,
                .level_random = host.level_random,
                .mob_griefing = host.mob_griefing,
                .living = host.living != null,
                .stepping_carefully = if (host.living) |only| only.stepping_carefully else false,
                .breaks = host.break_block != null,
                .host = host,
                .calls = &calls,
                .collector = collector,
                .behaviour = behaviour,
            };
        }

        const calls: Calls = .{
            .hurt = Erased.hurt,
            .sound = Erased.sound,
            .entity_event = Erased.entityEvent,
            .on_fire = Erased.burning,
            .destroy_block = Erased.destroyBlock,
            .break_block = Erased.breakBlock,
            .above_bubble_column = Erased.bubbleColumn,
        };

        const Erased = struct {
            fn of(erased: *const anyopaque) H {
                return @ptrCast(@alignCast(erased));
            }
            fn hurt(erased: *const anyopaque, damage: DamageType, amount: f32) anyerror!bool {
                const host = of(erased);
                return host.hurt(host.context, damage, amount);
            }
            fn sound(erased: *const anyopaque, name: []const u8, volume: f32, pitch: f32) void {
                const host = of(erased);
                host.play_sound(host.context, name, volume, pitch);
            }
            fn entityEvent(erased: *const anyopaque, event: u8) void {
                const host = of(erased);
                host.living.?.entity_event(host.context, event);
            }
            fn burning(erased: *const anyopaque, fire_ticks: i32) anyerror!bool {
                return onFire(Context, of(erased), fire_ticks);
            }
            fn destroyBlock(erased: *const anyopaque, position: [3]i32) anyerror!void {
                const host = of(erased);
                return host.destroy_block(host.context, position);
            }
            fn breakBlock(erased: *const anyopaque, position: [3]i32) anyerror!void {
                const host = of(erased);
                const breaks = host.break_block orelse return error.BlockNotBreakable;
                return breaks(host.context, position);
            }
            fn bubbleColumn(erased: *const anyopaque, drag: bool, position: [3]i32) anyerror!bool {
                const host = of(erased);
                const own = host.above_bubble_column orelse return false;
                try own(host.context, drag, position);
                return true;
            }
        };

        /// Whether no cell the movements could visit lies in a section that may hold a fluid or a
        /// block that acts on what is inside it.
        fn quietAround(host: H, subject: Subject, movements: []const Movement) !bool {
            var low: [3]f64 = movements[0].from;
            var high: [3]f64 = movements[0].from;
            for (movements) |movement| for ([2][3]f64{ movement.from, movement.to }) |point| for (0..3) |axis| {
                low[axis] = @min(low[axis], point[axis]);
                high[axis] = @max(high[axis], point[axis]);
            };
            const cells = insideCells(low, high, subject.width, subject.height);
            return host.level.without(acting, cells[0], cells[1]);
        }

        /// Entity.checkInsideBlocks over the tick's movements: each may take sixteen steps, split
        /// by axis in the order its original movement gives when it has one, and a movement that
        /// spends them all meets what is where it ended.
        fn checkInsideBlocks(host: H, subject: Subject, movements: []const Movement, collector: *Collector) !void {
            const visited = &host.scratch.visited;
            visited.count = 0;
            for (movements) |movement| {
                var from = movement.from;
                const delta: [3]f64 = .{ movement.to[0] - from[0], movement.to[1] - from[1], movement.to[2] - from[2] };
                var remaining: i32 = 16;
                if (movement.original != null and delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2] > 0) {
                    for (axisStepOrder(movement.original.?)) |axis| {
                        if (delta[axis] == 0) continue;
                        var to = from;
                        to[axis] += delta[axis];
                        remaining -= try checkSegment(host, subject, from, to, collector, visited, remaining);
                        from = to;
                    }
                } else {
                    remaining -= try checkSegment(host, subject, movement.from, movement.to, collector, visited, 16);
                }
                if (remaining <= 0) _ = try checkSegment(host, subject, movement.to, movement.to, collector, visited, 1);
            }
        }

        /// Entity.checkInsideBlocks for one segment, with BlockGetter.forEachBlockIntersectedBetween:
        /// the box where it starts, then the cells its leading corner crosses, then the box where it
        /// ends. Answers the steps it took.
        fn checkSegment(host: H, subject: Subject, from: [3]f64, to: [3]f64, collector: *Collector, visited: *Visited, max_steps: i32) !i32 {
            const distance = (from[0] - to[0]) * (from[0] - to[0]) + (from[1] - to[1]) * (from[1] - to[1]) + (from[2] - to[2]) * (from[2] - to[2]);
            const far_length: f64 = 1.0 - shrink_f32;
            var segment: Segment = .{
                .from = from,
                .to = to,
                .box = boxOf(subject, to).inflate(-shrink_f32, -shrink_f32, -shrink_f32),
                .far = distance > far_length * far_length,
                .max_steps = max_steps,
            };
            try walkBetween(host, subject, &segment, collector, visited);
            return segment.last_step + 1;
        }

        fn walkBetween(host: H, subject: Subject, segment: *Segment, collector: *Collector, visited: *Visited) !void {
            const box = segment.box;
            const delta: [3]f64 = .{ segment.to[0] - segment.from[0], segment.to[1] - segment.from[1], segment.to[2] - segment.from[2] };
            const still: f32 = @as(f32, 1.0e-5) * @as(f32, 1.0e-5);
            if (delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2] < @as(f64, still)) {
                // BlockPos.betweenClosed: x fastest, then y, then z.
                var z = mth.floor(box.min[2]);
                while (z <= mth.floor(box.max[2])) : (z += 1) {
                    var y = mth.floor(box.min[1]);
                    while (y <= mth.floor(box.max[1])) : (y += 1) {
                        var x = mth.floor(box.min[0]);
                        while (x <= mth.floor(box.max[0])) : (x += 1) {
                            if (!try visit(host, subject, .{ x, y, z }, 0, segment, collector, visited)) return;
                        }
                    }
                }
                return;
            }
            const seen = &host.scratch.along;
            seen.count = 0;
            const start = box.move(.{ -delta[0], -delta[1], -delta[2] });
            var corners: Corners = .init(floorOf(start.min), floorOf(start.max), delta);
            while (corners.next()) |position| {
                if (!try visit(host, subject, position, 0, segment, collector, visited)) return;
                _ = seen.add(position);
            }
            const steps = try travel(host, subject, delta, segment, collector, visited, seen);
            if (steps < 0) return;
            corners = .init(floorOf(box.min), floorOf(box.max), delta);
            while (corners.next()) |position| {
                if (!seen.add(position)) continue;
                if (!try visit(host, subject, position, steps + 1, segment, collector, visited)) return;
            }
        }

        /// BlockGetter.addCollisionsAlongTravel: the cells a corner of the box crosses on its way,
        /// each with the box behind it, at the step of the cell. Answers the steps, or -1 when
        /// the walk stopped.
        fn travel(host: H, subject: Subject, delta: [3]f64, segment: *Segment, collector: *Collector, visited: *Visited, seen: *Visited) !i32 {
            const target = segment.box;
            const size: [3]f64 = .{ target.max[0] - target.min[0], target.max[1] - target.min[1], target.max[2] - target.min[2] };
            const corner = furthestCorner(delta);
            var to_corner: [3]f64 = undefined;
            var from_corner: [3]f64 = undefined;
            var cell: [3]i32 = undefined;
            var sign: [3]i32 = undefined;
            var increment: [3]f64 = undefined;
            var next: [3]f64 = undefined;
            for (0..3) |axis| {
                // AABB.getCenter, Mth.lerp of a half.
                const center = target.min[axis] + 0.5 * (target.max[axis] - target.min[axis]);
                to_corner[axis] = center + size[axis] * 0.5 * @as(f64, @floatFromInt(corner[axis]));
                from_corner[axis] = to_corner[axis] - delta[axis];
                cell[axis] = mth.floor(from_corner[axis]);
                sign[axis] = if (delta[axis] > 0) 1 else if (delta[axis] < 0) -1 else 0;
                increment[axis] = if (sign[axis] == 0) std.math.floatMax(f64) else @as(f64, @floatFromInt(sign[axis])) / delta[axis];
                const fraction = from_corner[axis] - @floor(from_corner[axis]);
                next[axis] = increment[axis] * (if (sign[axis] > 0) 1.0 - fraction else fraction);
            }
            var iterations: i32 = 0;
            while (next[0] <= 1.0 or next[1] <= 1.0 or next[2] <= 1.0) {
                if (next[0] < next[1]) {
                    if (next[0] < next[2]) {
                        cell[0] += sign[0];
                        next[0] += increment[0];
                    } else {
                        cell[2] += sign[2];
                        next[2] += increment[2];
                    }
                } else if (next[1] < next[2]) {
                    cell[1] += sign[1];
                    next[1] += increment[1];
                } else {
                    cell[2] += sign[2];
                    next[2] += increment[2];
                }
                const hit = clipCell(cell, from_corner, to_corner) orelse continue;
                iterations += 1;
                var opposite: [3]i32 = undefined;
                for (0..3) |axis| {
                    const low: f64 = @floatFromInt(cell[axis]);
                    const near = mth.clampDouble(hit[axis], low + shrink_f32, low + 1.0 - shrink_f32);
                    opposite[axis] = mth.floor(near - size[axis] * @as(f64, @floatFromInt(corner[axis])));
                }
                var corners: Corners = .init(cell, opposite, delta);
                while (corners.next()) |position| {
                    if (!seen.add(position)) continue;
                    if (!try visit(host, subject, position, iterations, segment, collector, visited)) return -1;
                }
            }
            return iterations;
        }

        /// Entity.checkInsideBlocks' visitor for one block: the block's own effect when the body
        /// meets its inside shape, then its fluid's. A block is visited once it is met, so a later
        /// segment may still meet one an earlier passed by.
        fn visit(host: H, subject: Subject, position: [3]i32, step: i32, segment: *Segment, collector: *Collector, visited: *Visited) !bool {
            if (!host.alive(host.context)) return false;
            if (step >= segment.max_steps) return false;
            segment.last_step = step;
            const level = host.level;
            const state = try level.state(position[0], position[1], position[2]);
            const entry = level.blocks.get(state);
            if (entry.flags.air) return true;
            const physics = game_data.physics.get(state);
            if (entry.behaviour != mob_blocks.no_behaviour or physics.fluid != .none) collector.acted = true;
            const block_met = try meetsInside(host, subject, state, position, segment.from, segment.to);
            const fluid_met = physics.fluid != .none and try meetsFluid(host, subject, position, physics, segment.from, segment.to);
            if (!block_met and !fluid_met) return true;
            if (!visited.add(position)) return true;
            if (block_met) {
                collector.advanceStep(step);
                try entityInside(host, subject, state, position, segment, collector, segment.far or meetsBlock(segment.box, position));
            }
            if (fluid_met) {
                collector.advanceStep(step);
                // LavaFluid and WaterFluid.entityInside.
                if (physics.fluid == .lava) {
                    collector.apply(.lava_ignite);
                    collector.runAfter(.lava_ignite, .lava_hurt);
                } else {
                    collector.apply(.extinguish);
                }
            }
            return true;
        }

        /// BlockState.getEntityInsideCollisionShape: the whole block, but where the block's behaviour
        /// gives its own.
        fn meetsInside(host: H, subject: Subject, state: u16, position: [3]i32, from: [3]f64, to: [3]f64) !bool {
            const index = host.level.blocks.get(state).behaviour;
            if (index == mob_blocks.no_behaviour) return true;
            const behaviour = &host.level.blocks.behaviours[index];
            const meets = behaviour.meets orelse return true;
            var touch = touchOf(host, subject, state, position, from, to, false, null, index);
            return meets(behaviour.context, &touch);
        }

        /// Entity.collidedWithFluid: the fluid's box, its height in the block, met along the move.
        fn meetsFluid(host: H, subject: Subject, position: [3]i32, physics: game_data.physics_data.State, from: [3]f64, to: [3]f64) !bool {
            const above = try host.level.fluid(position[0], position[1] + 1, position[2]);
            const height: f64 = if (above.fluid == physics.fluid) 1.0 else physics.height();
            const origin: [3]f64 = .{ @floatFromInt(position[0]), @floatFromInt(position[1]), @floatFromInt(position[2]) };
            const fluid_box: Box = .{ .min = origin, .max = .{ origin[0] + 1, origin[1] + height, origin[2] + 1 } };
            return collidedMovingFrom(subject, from, to, &.{fluid_box});
        }

        /// BlockBehaviour.entityInside, for the blocks whose behaviour does something to what is inside
        /// them. Precise when the body ends in the block or came a block or more.
        fn entityInside(host: H, subject: Subject, state: u16, position: [3]i32, segment: *const Segment, collector: *Collector, precise: bool) !void {
            const index = host.level.blocks.get(state).behaviour;
            if (index == mob_blocks.no_behaviour) return;
            const behaviour = &host.level.blocks.behaviours[index];
            const acts = behaviour.inside orelse return;
            var touch = touchOf(host, subject, state, position, segment.from, segment.to, precise, collector, index);
            try acts(behaviour.context, &touch);
        }

        /// Entity.igniteForTicks, scaled for living bodies by burning_time as
        /// LivingEntity.igniteForTicks does.
        fn ignite(host: H, subject: Subject, base: i32) !void {
            const ticks = if (host.living) |only| std.math.lossyCast(i32, @ceil(@as(f64, @floatFromInt(base)) * try only.burning_time(host.context))) else base;
            if (subject.fire_ticks.* < ticks) subject.fire_ticks.* = ticks;
            subject.ticks_frozen.* = 0;
        }

        fn run(host: H, subject: Subject, action: Action) !void {
            switch (action) {
                .effect => |effect| switch (effect) {
                    .freeze => {
                        subject.in_powder_snow.* = true;
                        subject.ticks_frozen.* = @min(140, subject.ticks_frozen.* + 1);
                    },
                    // BaseFireBlock.fireIgnite.
                    .fire_ignite => if (!try host.fire_immune(host.context)) {
                        if (subject.fire_ticks.* < 0) {
                            subject.fire_ticks.* += 1;
                        } else if (host.living) |only| if (only.player) {
                            subject.fire_ticks.* += 1 + host.level_random.nextIntBounded(2);
                        };
                        if (subject.fire_ticks.* >= 0) try ignite(host, subject, 160);
                    },
                    // Entity.lavaIgnite.
                    .lava_ignite => if (!try host.fire_immune(host.context)) try ignite(host, subject, 300),
                    .extinguish => subject.fire_ticks.* = 0,
                },
                .hurt => |queued| _ = try host.hurt(host.context, queued.type, queued.amount),
                // Entity.lavaHurt, with its sound when it hurts.
                .lava_hurt => if (!try host.fire_immune(host.context)) {
                    if (try host.hurt(host.context, .lava, 4.0)) host.play_sound(host.context, "minecraft:entity.generic.burn", 0.4, 2.0 + host.random.nextFloat() * 0.4);
                },
                .block => |queued| {
                    const behaviour = &host.level.blocks.behaviours[queued.behaviour];
                    const position = queued.position;
                    const state = try host.level.state(position[0], position[1], position[2]);
                    var touch = touchOf(host, subject, state, position, subject.position, subject.position, false, null, queued.behaviour);
                    try behaviour.deferred.?(behaviour.context, &touch);
                },
            }
        }
    };
}

/// Entity.collidedWithShapeMovingFrom with AABB.collidedAlongVector: the box at the start swept
/// along the move meets one of the boxes.
fn collidedMovingFrom(subject: Subject, from: [3]f64, to: [3]f64, boxes: []const Box) bool {
    const start = boxOf(subject, from);
    const half: [3]f64 = .{ (start.max[0] - start.min[0]) * 0.5, (start.max[1] - start.min[1]) * 0.5, (start.max[2] - start.min[2]) * 0.5 };
    const center: [3]f64 = .{ (start.min[0] + start.max[0]) * 0.5, (start.min[1] + start.max[1]) * 0.5, (start.min[2] + start.max[2]) * 0.5 };
    const end: [3]f64 = .{ center[0] + to[0] - from[0], center[1] + to[1] - from[1], center[2] + to[2] - from[2] };
    for (boxes) |box| {
        const grown = box.inflate(half[0], half[1], half[2]);
        if (inside(grown, end) or inside(grown, center)) return true;
        if (clipBox(grown, center, end)) return true;
    }
    return false;
}

/// Entity.makeStuckInBlock.
fn makeStuck(subject: Subject, multiplier: [3]f64) void {
    subject.fall_distance.* = 0;
    subject.stuck.* = multiplier;
}

/// AABB.clip for a unit cell: where the segment enters it, if it does.
fn clipCell(cell: [3]i32, from: [3]f64, to: [3]f64) ?[3]f64 {
    const low: [3]f64 = .{ @floatFromInt(cell[0]), @floatFromInt(cell[1]), @floatFromInt(cell[2]) };
    const delta: [3]f64 = .{ to[0] - from[0], to[1] - from[1], to[2] - from[2] };
    var enter: f64 = 0;
    var leave: f64 = 1;
    for (0..3) |axis| {
        if (delta[axis] == 0) {
            if (from[axis] < low[axis] or from[axis] > low[axis] + 1) return null;
            continue;
        }
        var near = (low[axis] - from[axis]) / delta[axis];
        var far = (low[axis] + 1 - from[axis]) / delta[axis];
        if (near > far) std.mem.swap(f64, &near, &far);
        enter = @max(enter, near);
        leave = @min(leave, far);
        if (enter > leave) return null;
    }
    return .{ from[0] + delta[0] * enter, from[1] + delta[1] * enter, from[2] + delta[2] * enter };
}

fn inside(box: Box, point: [3]f64) bool {
    return point[0] >= box.min[0] and point[0] < box.max[0] and point[1] >= box.min[1] and point[1] < box.max[1] and point[2] >= box.min[2] and point[2] < box.max[2];
}

fn clipBox(box: Box, from: [3]f64, to: [3]f64) bool {
    const delta: [3]f64 = .{ to[0] - from[0], to[1] - from[1], to[2] - from[2] };
    var enter: f64 = 0;
    var leave: f64 = 1;
    for (0..3) |axis| {
        if (delta[axis] == 0) {
            if (from[axis] < box.min[axis] or from[axis] > box.max[axis]) return false;
            continue;
        }
        var near = (box.min[axis] - from[axis]) / delta[axis];
        var far = (box.max[axis] - from[axis]) / delta[axis];
        if (near > far) std.mem.swap(f64, &near, &far);
        enter = @max(enter, near);
        leave = @min(leave, far);
        if (enter > leave) return false;
    }
    return true;
}

/// The 1.0E-5F vanilla shrinks boxes and clamps corners by, as a double.
const shrink_f32: f64 = @as(f32, 1.0e-5);

/// A segment the inside walk takes: its ends, the box at its end, and the steps it may take.
const Segment = struct {
    from: [3]f64,
    to: [3]f64,
    box: Box,
    /// Whether it came a block or more, so every block it meets counts as precise.
    far: bool,
    max_steps: i32,
    last_step: i32 = 0,
};

fn floorOf(point: [3]f64) [3]i32 {
    return .{ mth.floor(point[0]), mth.floor(point[1]), mth.floor(point[2]) };
}

/// AABB.intersects(BlockPos): whether the box overlaps the block's cube.
fn meetsBlock(box: Box, position: [3]i32) bool {
    for (0..3) |axis| {
        const low: f64 = @floatFromInt(position[axis]);
        if (!(box.min[axis] < low + 1.0 and box.max[axis] > low)) return false;
    }
    return true;
}

/// Direction.axisStepOrder: y first, then the horizontal axis it moves along more.
fn axisStepOrder(movement: [3]f64) [3]usize {
    return if (@abs(movement[0]) < @abs(movement[2])) .{ 1, 2, 0 } else .{ 1, 0, 2 };
}

/// BlockGetter.getFurthestCorner, as 26.2 writes it.
fn furthestCorner(direction: [3]f64) [3]i32 {
    const sign: [3]i32 = .{
        if (direction[0] >= 0) 1 else -1,
        if (direction[1] >= 0) 1 else -1,
        if (direction[2] >= 0) 1 else -1,
    };
    const x = @abs(direction[0]);
    const y = @abs(direction[1]);
    const z = @abs(direction[2]);
    if (x <= y and x <= z) return .{ -sign[0], -sign[2], sign[1] };
    if (y <= z) return .{ sign[2], -sign[1], -sign[0] };
    return .{ -sign[1], sign[0], -sign[2] };
}

/// BlockPos.betweenCornersInDirection: the cells between two corners, from the one a direction
/// leaves, along its axes in Direction.axisStepOrder with the last innermost.
const Corners = struct {
    start: [3]i32,
    steps: [3][3]i32,
    last: [3]i32,
    index: [3]i32 = .{ 0, 0, 0 },
    done: bool = false,

    fn init(first: [3]i32, second: [3]i32, direction: [3]f64) Corners {
        var result: Corners = .{ .start = undefined, .steps = @splat(@splat(0)), .last = undefined };
        for (0..3) |axis| result.start[axis] = if (direction[axis] >= 0) @min(first[axis], second[axis]) else @max(first[axis], second[axis]);
        for (axisStepOrder(direction), 0..) |axis, order| {
            result.steps[order][axis] = if (direction[axis] >= 0) 1 else -1;
            result.last[order] = @max(first[axis], second[axis]) - @min(first[axis], second[axis]);
        }
        return result;
    }

    fn next(self: *Corners) ?[3]i32 {
        if (self.done) return null;
        var position = self.start;
        for (self.steps, self.index) |step, index| {
            for (0..3) |axis| position[axis] += step[axis] * index;
        }
        if (self.index[2] < self.last[2]) {
            self.index[2] += 1;
        } else if (self.index[1] < self.last[1]) {
            self.index[1] += 1;
            self.index[2] = 0;
        } else if (self.index[0] < self.last[0]) {
            self.index[0] += 1;
            self.index[1] = 0;
            self.index[2] = 0;
        } else self.done = true;
        return position;
    }
};
