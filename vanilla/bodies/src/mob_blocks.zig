//! What mobs read about each block state: the path type it has alone, as
//! WalkNodeEvaluator.getPathTypeFromState gives it, and the tags, classes, identities and
//! properties that movement, collisions and block effects test. Tags come from the block
//! registry, so a datapack that changes them applies, and are read again when it publishes.
//! Classes and methods tags cannot tell come from the snapshot.

const std = @import("std");
const game_data = @import("game_data");
const Blocks = @import("vanilla_content").blocks.Blocks;
const state_names = @import("vanilla_content").state_names;
const fixed_states = @import("fixed_states.zig");
const shape_classes = @import("shape_classes.zig");
const block_effects = @import("block_effects.zig");

const registry = game_data.registry;
const assert = std.debug.assert;

pub const PathType = fixed_states.PathType;
pub const Kind = fixed_states.Kind;
pub const Facing = fixed_states.Facing;
pub const Flags = fixed_states.Flags;
pub const State = fixed_states.State;
pub const no_behaviour = fixed_states.no_behaviour;

/// What the build derived from game data for each state (`fixed_states.derive`).
const built_states = @embedFile("body_states");

/// A shape reaching past its block (BlockState.hasLargeCollisionShape, or a moving piston), which
/// collision scans look one block further for.
pub const mark_large: u8 = 1;
/// A fluid, which bodies float in and are pushed by.
pub const mark_fluid: u8 = 2;
/// A block that acts on a mob inside it (BlockBehaviour.entityInside).
pub const mark_inside: u8 = 4;
/// Scaffolding or powder snow, whose collision shapes depend on the entity's bottom and fall.
pub const mark_contextual: u8 = 8;
/// A state that may have a collision shape, `MobBlocks.mayCollide`: what clips against colliders stop at.
pub const mark_shaped: u8 = 16;

pub const MobBlocks = struct {
    states: []State,
    block_definitions: *Blocks,
    /// Blocks by name, for tags, whose members name blocks by their place in another registry.
    /// By block, the tags read through a property, filled while tags are read.
    /// The collision class of a whole block, as stone has.
    full_cube: u16 = 0,
    /// By state, what sections are marked for holding (see `mark_large` and the others), so a
    /// mob's window knows what its blocks cannot do.
    marks: []u8,
    /// By state, a bit each: whether it may have a collision shape for some entity. All but air and
    /// the states whose shape is empty whoever asks, which scaffolding and powder snow are not.
    shaped: []u64,
    trapdoors: []bool,
    campfires: []bool,
    /// What blocks do to bodies, as their plugins registered it, one for each block at most.
    behaviours: [no_behaviour]block_effects.Behaviour = undefined,
    behaviour_count: u8 = 0,

    pub fn init(allocator: std.mem.Allocator, block_definitions: *Blocks) !*MobBlocks {
        const self = try allocator.create(MobBlocks);
        self.* = .{
            .states = try allocator.alloc(State, registry.block_state_names.len),
            .block_definitions = block_definitions,
            .trapdoors = try allocator.alloc(bool, registry.blocks.len),
            .marks = try allocator.alloc(u8, registry.block_state_names.len),
            .shaped = try allocator.alloc(u64, (registry.block_state_names.len + 63) / 64),
            .campfires = try allocator.alloc(bool, registry.blocks.len),
        };
        assert(built_states.len == self.states.len * @sizeOf(u64));
        for (self.states, 0..) |*entry, state| entry.* = fixed_states.unpack(std.mem.readInt(u64, built_states[state * @sizeOf(u64) ..][0..@sizeOf(u64)], .little));
        self.full_cube = self.states[@intCast(registry.blockStateId("minecraft:stone").?)].collision;
        for (self.marks, self.states, 0..) |*mark, entry, state| {
            mark.* = 0;
            if (entry.flags.large_shape) mark.* |= mark_large;
            if (game_data.physics.get(@intCast(state)).fluid != .none) mark.* |= mark_fluid;
            if (entry.kind == .scaffolding or entry.kind == .powder_snow) mark.* |= mark_contextual;
        }
        @memset(self.shaped, 0);
        for (self.states, 0..) |entry, state| {
            if (entry.collision == shape_classes.empty and entry.kind != .scaffolding and entry.kind != .powder_snow) continue;
            self.shaped[state / 64] |= @as(u64, 1) << @intCast(state % 64);
            self.marks[state] |= mark_shaped;
        }
        try self.readTags();
        try block_definitions.registry.onChange(self, readTags);
        return self;
    }

    /// What a block does to the bodies that meet it, for each of its states. Its marks change with
    /// it, so it comes before any section is marked. One behaviour may serve several blocks.
    pub fn registerBehaviour(self: *MobBlocks, names: []const []const u8, behaviour: block_effects.Behaviour) !void {
        if (self.behaviour_count == no_behaviour) return error.TooManyBlockBehaviours;
        const index = self.behaviour_count;
        for (names) |name| {
            const block = state_names.block(name) orelse return error.UnknownBlock;
            const info = registry.blocks[block];
            for (@as(usize, @intCast(info.min_state))..@as(usize, @intCast(info.max_state)) + 1) |state| {
                if (self.states[state].behaviour != no_behaviour) return error.DuplicateBlockBehaviour;
            }
        }
        self.behaviours[index] = behaviour;
        self.behaviour_count += 1;
        for (names) |name| {
            const block = state_names.block(name).?;
            const info = registry.blocks[block];
            for (@as(usize, @intCast(info.min_state))..@as(usize, @intCast(info.max_state)) + 1) |state| {
                const entry = &self.states[state];
                entry.behaviour = index;
                if (behaviour.inside != null) self.marks[state] |= mark_inside;
            }
        }
    }

    pub fn get(self: *const MobBlocks, state: u16) State {
        return self.states[state];
    }

    /// Whether a state may have a collision shape for some entity, as `shaped` holds.
    pub fn mayCollide(self: *const MobBlocks, state: u16) bool {
        return self.shaped[state / 64] >> @intCast(state % 64) & 1 != 0;
    }

    /// The states of the blocks a block tag holds, as a reader of its own keeps them: one each
    /// in `states`, which is as long as there are states, and none for a tag missing.
    pub fn statesOfTag(self: *const MobBlocks, name: []const u8, states: []bool) void {
        std.debug.assert(states.len == self.states.len);
        @memset(states, false);
        const block_registry = self.block_definitions.client.get("minecraft:block") orelse return;
        const tags = &block_registry.tags;
        const found = tags.find(name) orelse return;
        for (tags.members(found)) |member| {
            if (member >= block_registry.entries.len) continue;
            const block = state_names.block(block_registry.entries[member].name) orelse continue;
            const info = registry.blocks[block];
            @memset(states[@intCast(info.min_state) .. @as(usize, @intCast(info.max_state)) + 1], true);
        }
    }

    /// Tags come with the block definitions, which a datapack may change. A tag a datapack
    /// leaves out has no members, as in vanilla.
    fn readTags(self: *MobBlocks) !void {
        for (self.states) |*entry| {
            entry.flags.climbable = false;
            entry.flags.fence = false;
            entry.flags.wall = false;
            entry.flags.door = false;
            entry.flags.cauldron = false;
            entry.flags.fall_damage_resetting = false;
            entry.flags.fire = false;
            entry.flags.lit_campfire = false;
            entry.flags.bed = false;
            entry.flags.animals_spawnable_on = false;
        }
        const trapdoors = self.trapdoors;
        const campfires = self.campfires;
        @memset(trapdoors, false);
        @memset(campfires, false);
        if (self.block_definitions.client.get("minecraft:block")) |block_registry| {
            const tags = &block_registry.tags;
            const Tag = enum { climbable, fences, walls, doors, cauldrons, fall_damage_resetting, fire, campfires, beds, animals_spawnable_on, trapdoors };
            inline for (@typeInfo(Tag).@"enum".field_names) |field| {
                const tag = @field(Tag, field);
                if (tags.find("minecraft:" ++ field)) |found| for (tags.members(found)) |member| {
                    if (member >= block_registry.entries.len) continue;
                    const block = state_names.block(block_registry.entries[member].name) orelse continue;
                    switch (tag) {
                        .trapdoors => trapdoors[block] = true,
                        .campfires => campfires[block] = true,
                        else => {
                            const info = registry.blocks[block];
                            var state = info.min_state;
                            while (state <= info.max_state) : (state += 1) {
                                const flags = &self.states[@intCast(state)].flags;
                                switch (tag) {
                                    .climbable => flags.climbable = true,
                                    .fences => flags.fence = true,
                                    .walls => flags.wall = true,
                                    .doors => flags.door = true,
                                    .cauldrons => flags.cauldron = true,
                                    .fall_damage_resetting => flags.fall_damage_resetting = true,
                                    .fire => flags.fire = true,
                                    .beds => flags.bed = true,
                                    .animals_spawnable_on => flags.animals_spawnable_on = true,
                                    .trapdoors, .campfires => unreachable,
                                }
                            }
                        },
                    }
                };
            }
        }
        for (self.states, 0..) |*entry, index| {
            const state: u16 = @intCast(index);
            const block = registry.block_state_to_block[state];
            const name = registry.blockStateName(state).?;
            entry.flags.lit_campfire = campfires[block] and std.mem.eql(u8, fixed_states.property(name, "lit") orelse "", "true");
            entry.path = pathType(entry.*, state, trapdoors[block]);
        }
    }

    /// WalkNodeEvaluator.getPathTypeFromState, which names its blocks itself whatever they do.
    fn pathType(entry: State, state: u16, trapdoor_tag: bool) PathType {
        const mob = game_data.physics.mobState(state);
        const fluid = game_data.physics.get(state).fluid;
        if (entry.flags.air) return .open;
        if (trapdoor_tag or entry.kind == .lily_pad or entry.kind == .big_dripleaf) return .trapdoor;
        if (entry.kind == .powder_snow) return .powder_snow;
        if (entry.kind == .cactus or entry.kind == .sweet_berry_bush) return .damage_other;
        if (entry.kind == .honey_block) return .sticky_honey;
        if (entry.kind == .cocoa) return .cocoa;
        if (entry.kind == .wither_rose or entry.kind == .pointed_dripstone) return .damage_cautious;
        if (fluid == .lava) return .lava;
        // NodeEvaluator.isBurningBlock.
        if (entry.flags.fire or entry.kind == .lava or entry.kind == .magma_block or entry.flags.lit_campfire or entry.kind == .lava_cauldron) return .damage_fire;
        if (mob.door) return if (mob.door_open) .door_open else if (mob.door_by_hand) .door_wood_closed else .door_iron_closed;
        if (mob.rail) return .rail;
        if (mob.leaves) return .leaves;
        if (entry.flags.fence or entry.flags.wall or (mob.fence_gate and !mob.fence_gate_open)) return .fence;
        if (!mob.pathfindable_land) return .blocked;
        return if (fluid == .water) .water else .open;
    }
};

test "the states the build wrote are what game data gives" {
    const derived = try fixed_states.derive(std.testing.allocator);
    defer std.testing.allocator.free(derived);
    try std.testing.expectEqualSlices(u8, derived, built_states);
}
