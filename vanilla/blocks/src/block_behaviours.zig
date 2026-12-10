//! What the blocks without a plugin of their own do to the bodies that meet them, Block.stepOn and
//! BlockBehaviour.entityInside, registered with the levels every kind of body ticks in.

const std = @import("std");
const game_data = @import("game_data");
const bodies = @import("vanilla_bodies");

const block_effects = bodies.block_effects;
const body = bodies.body;
const mth = bodies.mth;
const Box = body.Box;
const Touch = block_effects.Touch;
const Levels = bodies.levels.Levels;
const BlockEdits = bodies.block_edits.BlockEdits;
const DamageType = bodies.damage_types.DamageType;
const DamageTypes = bodies.damage_types.DamageTypes;

pub const BlockBehaviours = struct {
    pub const id = "minecraft:block_behaviours";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        levels: *Levels,
        damage_types: *DamageTypes,
        block_edits: *BlockEdits,
    };

    deps: Dependencies,
    cactus: DamageType,
    sweet_berry_bush: DamageType,
    hot_floor: DamageType,
    powder_snow: u16,
    lava_cauldron: u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*BlockBehaviours {
        const self = try create(allocator, deps);
        for (self.entries()) |entry| try deps.levels.registerBehaviour(entry.names, entry.behaviour);
        return self;
    }

    /// What these blocks need to act, unregistered.
    pub fn create(allocator: std.mem.Allocator, deps: Dependencies) !*BlockBehaviours {
        const self = try allocator.create(BlockBehaviours);
        self.* = .{
            .deps = deps,
            .cactus = try deps.damage_types.register("minecraft:cactus"),
            .sweet_berry_bush = try deps.damage_types.register("minecraft:sweet_berry_bush"),
            .hot_floor = try deps.damage_types.register("minecraft:hot_floor"),
            .powder_snow = blockOf("minecraft:powder_snow"),
            .lava_cauldron = blockOf("minecraft:lava_cauldron"),
        };
        return self;
    }

    /// A block's names and what it does to bodies.
    pub const Entry = struct { names: []const []const u8, behaviour: block_effects.Behaviour };

    /// What each of these blocks does, for levels to register, or a fixture without them.
    pub fn entries(self: *BlockBehaviours) [12]Entry {
        return .{
            .{ .names = &.{"minecraft:cactus"}, .behaviour = .{ .context = self, .inside = cactusInside } },
            .{ .names = &.{"minecraft:sweet_berry_bush"}, .behaviour = .{ .context = self, .inside = berryInside } },
            .{ .names = &.{"minecraft:magma_block"}, .behaviour = .{ .context = self, .step_on = magmaStep, .steps_on = .living } },
            .{ .names = &.{"minecraft:slime_block"}, .behaviour = .{ .context = self, .step_on = slimeStep } },
            .{ .names = &.{"minecraft:turtle_egg"}, .behaviour = .{ .context = self, .step_on = turtleEggStep, .steps_on = .living } },
            .{ .names = &.{"minecraft:cobweb"}, .behaviour = .{ .context = self, .inside = cobwebInside } },
            .{ .names = &.{"minecraft:powder_snow"}, .behaviour = .{ .context = self, .meets = powderSnowMeets, .inside = powderSnowInside, .deferred = meltPowderSnow } },
            .{ .names = &.{"minecraft:honey_block"}, .behaviour = .{ .context = self, .inside = honeyInside } },
            .{ .names = &.{"minecraft:lily_pad"}, .behaviour = .{ .context = self, .inside = lilyPadInside } },
            .{ .names = &.{"minecraft:bubble_column"}, .behaviour = .{ .context = self, .inside = bubbleColumnInside } },
            .{ .names = &.{"minecraft:lava_cauldron"}, .behaviour = .{ .context = self, .meets = cauldronMeets, .inside = lavaCauldronInside } },
            .{ .names = &.{ "minecraft:water_cauldron", "minecraft:powder_snow_cauldron" }, .behaviour = .{ .context = self, .meets = cauldronMeets, .inside = layeredCauldronInside, .deferred = lowerCauldron } },
        };
    }

    fn of(context: *anyopaque) *BlockBehaviours {
        return @ptrCast(@alignCast(context));
    }

    /// CactusBlock.entityInside.
    fn cactusInside(context: *anyopaque, touch: *Touch) anyerror!void {
        _ = try touch.hurt(of(context).cactus, 1.0);
    }

    /// SweetBerryBushBlock.entityInside: it catches living bodies alone, and a grown one pricks a
    /// body that moved across since last tick.
    fn berryInside(context: *anyopaque, touch: *Touch) anyerror!void {
        if (!touch.living) return;
        touch.stuck(.{ @as(f32, 0.8), 0.75, @as(f32, 0.8) });
        if (!touch.level.blocks.get(touch.state).flags.aged) return;
        const subject = touch.subject;
        const dx = subject.old_position[0] - subject.position[0];
        const dz = subject.old_position[2] - subject.position[2];
        if (dx * dx + dz * dz > 0 and (@abs(dx) >= @as(f64, @as(f32, 0.003)) or @abs(dz) >= @as(f64, @as(f32, 0.003)))) {
            _ = try touch.hurt(of(context).sweet_berry_bush, 1.0);
        }
    }

    /// MagmaBlock.stepOn: living bodies that do not step carefully, which mobs never do.
    fn magmaStep(context: *anyopaque, touch: *Touch) anyerror!void {
        if (touch.living and !touch.stepping_carefully) _ = try touch.hurt(of(context).hot_floor, 1.0);
    }

    /// SlimeBlock.stepOn: slow on it unless falling or rising fast.
    fn slimeStep(_: *anyopaque, touch: *Touch) anyerror!void {
        const velocity = touch.subject.velocity;
        const vertical = @abs(velocity[1]);
        if (vertical >= 0.1) return;
        const factor = 0.4 + vertical * 0.2;
        velocity[0] *= factor;
        velocity[2] *= factor;
    }

    /// TurtleEggBlock.stepOn: one step of a living body in a hundred cracks an egg, where mobs
    /// may grief.
    fn turtleEggStep(context: *anyopaque, touch: *Touch) anyerror!void {
        if (!touch.living or touch.stepping_carefully or !touch.mob_griefing) return;
        if (touch.level_random.nextIntBounded(100) != 0) return;
        try of(context).deps.block_edits.crackTurtleEgg(touch.subject.world, touch.position, touch.state);
    }

    /// WebBlock.entityInside.
    fn cobwebInside(_: *anyopaque, touch: *Touch) anyerror!void {
        touch.stuck(block_effects.Stuck.cobweb.multiplier());
    }

    /// PowderSnowBlock.getEntityInsideCollisionShape: its collision shape for the body, the whole
    /// block where it has none, as for a body that has not fallen far.
    fn powderSnowMeets(_: *anyopaque, touch: *const Touch) anyerror!bool {
        const position = touch.position;
        const subject = touch.subject;
        const shape = body.collisionBoxes(touch.level, touch.state, position[0], position[1], position[2], .{ .bottom = subject.position[1], .fall_distance = subject.fall_distance.* });
        if (shape.count == 0) return true;
        const falling: Box = (body.Shape{ .boxes = shape, .x = position[0], .y = position[1], .z = position[2] }).get(0);
        return touch.collided(&.{falling});
    }

    /// PowderSnowBlock.entityInside: it holds what is not living, and a living body whose feet are
    /// in it, freezes and puts out, melting first under what burns.
    fn powderSnowInside(context: *anyopaque, touch: *Touch) anyerror!void {
        const subject = touch.subject;
        const feet: [3]i32 = .{ mth.floor(subject.position[0]), mth.floor(subject.position[1]), mth.floor(subject.position[2]) };
        const at_feet = try touch.level.state(feet[0], feet[1], feet[2]);
        if (!touch.living or game_data.registry.block_state_to_block[at_feet] == of(context).powder_snow) touch.stuck(block_effects.Stuck.powder_snow.multiplier());
        touch.before(.extinguish);
        touch.apply(.freeze);
        touch.apply(.extinguish);
    }

    /// PowderSnowBlock melts under a burning body before it is put out, where mobs may grief.
    fn meltPowderSnow(_: *anyopaque, touch: *Touch) anyerror!void {
        if (try touch.burning() and touch.mob_griefing) try touch.destroyBlock(touch.position);
    }

    /// HoneyBlock.entityInside: a body falling down the side of a honey block slides slowly.
    fn honeyInside(_: *anyopaque, touch: *Touch) anyerror!void {
        const subject = touch.subject;
        const position = touch.position;
        if (subject.on_ground) return;
        if (subject.position[1] > @as(f64, @floatFromInt(position[1])) + 0.9375 - 1.0e-7) return;
        const velocity = subject.velocity;
        const old_y = velocity[1] / @as(f64, @as(f32, 0.98)) + 0.08;
        if (old_y >= -0.08) return;
        const dx = @abs(@as(f64, @floatFromInt(position[0])) + 0.5 - subject.position[0]);
        const dz = @abs(@as(f64, @floatFromInt(position[2])) + 0.5 - subject.position[2]);
        const reach = 0.4375 + @as(f64, subject.width / 2.0);
        if (!(dx + 1.0e-7 > reach or dz + 1.0e-7 > reach)) return;
        const new_y = (-0.05 - 0.08) * @as(f64, @as(f32, 0.98));
        if (old_y < -0.13) {
            const scale = -0.05 / old_y;
            velocity.* = .{ velocity[0] * scale, new_y, velocity[2] * scale };
        } else {
            velocity[1] = new_y;
        }
        subject.fall_distance.* = 0;
        // HoneyBlock.doesEntityDoHoneyBlockSlideEffects: living bodies, among those that tick here.
        if (!touch.living) return;
        if (touch.level_random.nextIntBounded(5) == 0) touch.sound("minecraft:block.honey_block.slide", 1, 1);
        if (touch.level_random.nextIntBounded(5) == 0) touch.entityEvent(53);
    }

    /// WaterlilyBlock.entityInside: a boat breaks it, and its drops fall.
    fn lilyPadInside(_: *anyopaque, touch: *Touch) anyerror!void {
        if (touch.canBreak()) try touch.breakBlock(touch.position);
    }

    /// BubbleColumnBlock.entityInside, which acts only when precise: up or down at the column's
    /// top, slower inside it.
    fn bubbleColumnInside(_: *anyopaque, touch: *Touch) anyerror!void {
        if (!touch.precise) return;
        const position = touch.position;
        const level = touch.level;
        const above = try level.state(position[0], position[1] + 1, position[2]);
        const open = body.contextFreeBoxes(above, position[0], position[2]).count == 0 and game_data.physics.get(above).fluid == .none;
        const drag = level.blocks.get(touch.state).flags.drag;
        if (open) return touch.bubbleColumn(drag);
        const velocity = touch.subject.velocity;
        velocity[1] = if (drag) @max(-0.3, velocity[1] - 0.03) else @min(0.7, velocity[1] + 0.06);
        touch.subject.fall_distance.* = 0;
    }

    /// The inside of a cauldron: Shapes.or(AbstractCauldronBlock.SHAPE, the content column), its
    /// outline and what fills it.
    fn cauldronMeets(context: *anyopaque, touch: *const Touch) anyerror!bool {
        const state = touch.state;
        const position = touch.position;
        const filled: f64 = if (game_data.registry.block_state_to_block[state] == of(context).lava_cauldron)
            15.0
        else
            6.0 + @as(f64, @floatFromInt(touch.level.blocks.get(state).flags.level)) * 3.0;
        const origin: [3]f64 = .{ @floatFromInt(position[0]), @floatFromInt(position[1]), @floatFromInt(position[2]) };
        const outline = game_data.physics.outline(state, position[0], position[2]);
        var boxes: [16]Box = undefined;
        var count: usize = 0;
        for (0..outline.count) |index| {
            if (count == boxes.len) break;
            const value = outline.get(index);
            boxes[count] = .{ .min = .{ origin[0] + value[0], origin[1] + value[1], origin[2] + value[2] }, .max = .{ origin[0] + value[3], origin[1] + value[4], origin[2] + value[5] } };
            count += 1;
        }
        boxes[@min(count, boxes.len - 1)] = .{ .min = .{ origin[0] + 2.0 / 16.0, origin[1] + 4.0 / 16.0, origin[2] + 2.0 / 16.0 }, .max = .{ origin[0] + 14.0 / 16.0, origin[1] + filled / 16.0, origin[2] + 14.0 / 16.0 } };
        count = @min(count + 1, boxes.len);
        return touch.collided(boxes[0..count]);
    }

    /// LavaCauldronBlock.entityInside.
    fn lavaCauldronInside(_: *anyopaque, touch: *Touch) anyerror!void {
        touch.apply(.lava_ignite);
        touch.lavaHurtAfter(.lava_ignite);
    }

    /// LayeredCauldronBlock.entityInside: it puts out, a level lower first under what burns.
    fn layeredCauldronInside(_: *anyopaque, touch: *Touch) anyerror!void {
        touch.before(.extinguish);
        touch.apply(.extinguish);
    }

    /// LayeredCauldronBlock.handleEntityOnFireInside.
    fn lowerCauldron(context: *anyopaque, touch: *Touch) anyerror!void {
        if (try touch.burning()) try of(context).deps.block_edits.lowerCauldron(touch.subject.world, touch.position);
    }
};

fn blockOf(name: []const u8) u16 {
    return @intCast(game_data.registry.block_state_to_block[@intCast(game_data.registry.blockStateId(name).?)]);
}
