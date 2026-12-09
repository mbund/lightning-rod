//! What blocks do to players, through the block effects every kind of body shares: fire and lava
//! set them alight, water and rain put them out, cactus, berry bushes, campfires and magma hurt.
//! A player's moves come from its client, each taken as ServerGamePacketListenerImpl.handleMovePlayer
//! takes it, by Entity.move, which records it. LivingEntity.aiStep walks them on the player's turn,
//! after Entity.baseTick has burned it.

const std = @import("std");
const sessions = @import("sessions");
const minecraft = @import("minecraft_model");
const bodies = @import("vanilla_bodies");
const Players = @import("players").players.Players;
const player_ticks = @import("players").player_ticks;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const EquipmentAttributes = @import("vanilla_items").equipment_attributes.EquipmentAttributes;
const world_effects = @import("vanilla_world").world_effects;
const PlayerDamage = @import("player_damage.zig").PlayerDamage;
const FallDamage = @import("fall_damage.zig").FallDamage;

const block_effects = bodies.block_effects;
const body = bodies.body;
const JavaRandom = bodies.java_random.JavaRandom;
const Levels = bodies.levels.Levels;
const Rain = bodies.rain.Rain;
const BlockEdits = bodies.block_edits.BlockEdits;

pub const PlayerBlocks = struct {
    pub const id = "minecraft:player_blocks";
    pub const Configuration = struct {
        /// Entity.random for the sounds players make here, which vanilla seeds anew for each.
        seed: u64 = 0x706c6179,
    };
    pub const Dependencies = struct {
        players: *Players,
        player_states: *PlayerStates,
        player_ticks: *player_ticks.PlayerTicks,
        damage: *PlayerDamage,
        fall: *FallDamage,
        attributes: *EquipmentAttributes,
        levels: *Levels,
        rain: *Rain,
        block_edits: *BlockEdits,
    };

    /// A player's moves this tick, started over for a new connection, life, teleport or world.
    const Track = struct {
        generation: u32 = 0,
        life: u32 = 0,
        teleport_id: i32 = 0,
        world: u32 = 0,
        /// Entity.oldPosition: where it stood when its blocks last acted on it.
        old_position: [3]f64 = @splat(0),
        /// Entity.onGroundNoBlocks.
        on_ground_no_blocks: bool = false,
        count: usize = 0,
        movements: [block_effects.maximum_movements]block_effects.Movement = undefined,
    };

    deps: Dependencies,
    tracks: []Track,
    scratch: block_effects.Scratch = .{},
    random: JavaRandom,
    sounds: world_effects.Effects,
    sound_seeds: std.Random.DefaultPrng,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*PlayerBlocks {
        const self = try allocator.create(PlayerBlocks);
        const tracks = try allocator.alloc(Track, deps.players.records.len);
        @memset(tracks, .{});
        self.* = .{
            .deps = deps,
            .tracks = tracks,
            .random = .init(@bitCast(config.seed)),
            .sounds = try .init(allocator, deps.players),
            .sound_seeds = .init(config.seed ^ 0x736f756e64),
        };
        try deps.players.observeMovement(PlayerBlocks, self, moved);
        // After PlayerDamage's turn, which is Entity.baseTick's fire.
        try deps.player_ticks.on(.connection, .init(PlayerBlocks, self, turn));
        return self;
    }

    fn trackOf(self: *PlayerBlocks, slot: usize) *Track {
        const player = &self.deps.players.records[slot];
        const track = &self.tracks[slot];
        const generation = if (player.handle) |handle| handle.generation else 0;
        if (track.generation != generation or track.life != player.life or track.teleport_id != player.teleport_id or track.world != player.world)
            track.* = .{ .generation = generation, .life = player.life, .teleport_id = player.teleport_id, .world = player.world, .old_position = .{ player.position.x, player.position.y, player.position.z } };
        return track;
    }

    /// Entity.move's record of an accepted move, the oldest two merged past vanilla's hundred
    /// as Entity.addMovementThisTick merges them.
    fn moved(self: *PlayerBlocks, handle: sessions.Handle, _: minecraft.Movement, before: Players.Before) !void {
        const player = &self.deps.players.records[handle.index];
        const track = self.trackOf(handle.index);
        const from: [3]f64 = .{ before.position.x, before.position.y, before.position.z };
        const to: [3]f64 = .{ player.position.x, player.position.y, player.position.z };
        if (track.count == track.movements.len) {
            track.movements[1] = .{ .from = track.movements[0].from, .to = track.movements[1].to, .original = null };
            std.mem.copyForwards(block_effects.Movement, track.movements[0 .. track.count - 1], track.movements[1..track.count]);
            track.count -= 1;
        }
        track.movements[track.count] = .{ .from = from, .to = to, .original = .{ to[0] - from[0], to[1] - from[1], to[2] - from[2] } };
        track.count += 1;
    }

    fn turn(self: *PlayerBlocks, slots: []const usize) !void {
        for (slots) |slot| {
            const player = &self.deps.players.records[slot];
            if (player.handle == null or player.stage != .ready) continue;
            const track = self.trackOf(slot);
            defer {
                track.count = 0;
                track.old_position = .{ player.position.x, player.position.y, player.position.z };
            }
            // Entity.isAffectedByBlocks: a spectator's noPhysics passes through them.
            const state = self.deps.player_states.of(player);
            if (state.gamemode == .spectator or state.health <= 0) continue;
            try self.apply(slot, track);
        }
    }

    /// LivingEntity.aiStep's Entity.applyEffectsFromBlocks.
    fn apply(self: *PlayerBlocks, slot: usize, track: *Track) !void {
        const player = &self.deps.players.records[slot];
        const level = self.deps.levels.level(player.world);
        const context: Context = .{ .blocks = self, .slot = slot, .track = track, .level = &level };
        const host: Host = .{
            .context = &context,
            .level = &level,
            .scratch = &self.scratch,
            .random = &self.random,
            .level_random = &self.deps.levels.random,
            // What a player does there is not held back by the mobGriefing rule: turtle eggs and
            // powder snow ask for a player or the rule.
            .mob_griefing = true,
            .rain = self.deps.rain,
            .alive = Answers.alive,
            .fire_immune = Answers.fireImmune,
            .on_position = Answers.onPosition,
            .hurt = Answers.hurt,
            .play_sound = Answers.playSound,
            .destroy_block = Answers.destroyBlock,
            .lower_cauldron = Answers.lowerCauldron,
            .living = .{
                .crack_turtle_egg = Answers.crackTurtleEgg,
                .entity_event = Answers.entityEvent,
                .burning_time = Answers.burningTime,
                .stepping_carefully = player.flags.sneaking,
                .player = true,
            },
        };
        const position: [3]f64 = .{ player.position.x, player.position.y, player.position.z };
        // What blocks do to a player's motion its client works out: the server's is left alone.
        var velocity: [3]f64 = @splat(0);
        var stuck: [3]f64 = @splat(0);
        // Freezing is not kept for players yet.
        var ticks_frozen: i32 = 0;
        var in_powder_snow = false;
        const fell = self.deps.fall.distance(slot);
        var fall_distance = fell;
        const fire = self.deps.damage.fireTicks(slot);
        var fire_ticks = fire.*;
        _ = try block_effects.apply(*const Context, &host, .{
            .world = player.world,
            .position = position,
            .old_position = track.old_position,
            .on_ground = player.on_ground,
            .removed = false,
            .width = width,
            .height = if (player.flags.sneaking) 1.5 else 1.8,
            .velocity = &velocity,
            .fall_distance = &fall_distance,
            .stuck = &stuck,
            .fire_ticks = &fire_ticks,
            .ticks_frozen = &ticks_frozen,
            .in_powder_snow = &in_powder_snow,
        }, track.movements[0..track.count]);
        if (fall_distance == 0 and fell != 0) self.deps.fall.reset(slot);
        if (fire_ticks != fire.*) self.deps.damage.setFire(slot, fire_ticks);
    }

    const width = 0.6;

    const Context = struct { blocks: *PlayerBlocks, slot: usize, track: *Track, level: *const body.Level };
    const Host = block_effects.Host(*const Context);

    const Answers = struct {
        fn alive(context: *const Context) bool {
            const player = &context.blocks.deps.players.records[context.slot];
            return context.blocks.deps.player_states.of(player).health > 0;
        }

        fn fireImmune(_: *const Context) anyerror!bool {
            return false;
        }

        /// Entity.getOnPos, from the block under the player's feet as checkSupportingBlock finds it
        /// after its last move.
        fn onPosition(context: *const Context, depth: f32) anyerror![3]i32 {
            const player = &context.blocks.deps.players.records[context.slot];
            const track = context.track;
            const at: [3]f64 = .{ player.position.x, player.position.y, player.position.z };
            const last: [3]f64 = if (track.count == 0) @splat(0) else blk: {
                const movement = track.movements[track.count - 1];
                break :blk .{ movement.to[0] - movement.from[0], movement.to[1] - movement.from[1], movement.to[2] - movement.from[2] };
            };
            const box = body.playerBox(player);
            const found = try body.supportingAfterMove(context.level, box, .{ .bottom = at[1], .fall_distance = context.blocks.deps.fall.distance(context.slot) }, at, last, track.on_ground_no_blocks);
            track.on_ground_no_blocks = found == null;
            return body.onPos(context.level, found, at, depth);
        }

        fn hurt(context: *const Context, damage: block_effects.Damage, amount: f32) anyerror!bool {
            const kind: @import("damage_types.zig").DamageType = switch (damage) {
                .cactus => .cactus,
                .in_fire => .in_fire,
                .campfire => .campfire,
                .sweet_berry_bush => .sweet_berry_bush,
                .lava => .lava,
                .hot_floor => .hot_floor,
            };
            return context.blocks.deps.damage.hurt(context.slot, .{ .type = kind }, amount);
        }

        /// Entity.playSound: everyone near hears it, the player too.
        fn playSound(context: *const Context, sound: block_effects.Sound, volume: f32, pitch: f32) void {
            const blocks = context.blocks;
            const player = &blocks.deps.players.records[context.slot];
            const name = switch (sound) {
                .generic_burn => "minecraft:entity.generic.burn",
                .generic_extinguish_fire => "minecraft:entity.generic.extinguish_fire",
                .honey_block_slide => "minecraft:block.honey_block.slide",
            };
            blocks.sounds.sound(player.world, player.position, name, .players, volume, pitch, @bitCast(blocks.sound_seeds.next()), null);
        }

        fn destroyBlock(context: *const Context, position: [3]i32) anyerror!void {
            return context.blocks.deps.block_edits.destroyBlock(context.level.world, position);
        }

        fn lowerCauldron(context: *const Context, position: [3]i32) anyerror!void {
            return context.blocks.deps.block_edits.lowerCauldron(context.level.world, position);
        }

        fn crackTurtleEgg(context: *const Context, position: [3]i32, state: u16) anyerror!void {
            return context.blocks.deps.block_edits.crackTurtleEgg(context.level.world, position, state);
        }

        fn entityEvent(context: *const Context, event: u8) void {
            context.blocks.deps.damage.entityEvent(context.slot, event);
        }

        fn burningTime(context: *const Context) anyerror!f64 {
            return context.blocks.deps.attributes.value(context.slot, "minecraft:burning_time");
        }
    };
};
