//! Vanilla's Entity: what every entity has beyond its body, the second group of every row in its
//! kind's table, so a kind keeps none of it itself.

const JavaRandom = @import("vanilla_content").java_random.JavaRandom;

pub const Entity = struct {
    /// Where the tick began, Entity.xo, yo and zo.
    old_position: [3]f64,
    /// Entity.random, the entity's own RandomSource.
    random: JavaRandom,
    /// Entity.onGroundNoBlocks: on the ground with nothing but an entity under it.
    on_ground_no_blocks: bool = false,
    /// Entity.mainSupportingBlockPos: the block it stands on, as its last move found it.
    supporting: ?[3]i32 = null,
    horizontal_collision: bool = false,
    vertical_collision: bool = false,
    fall_distance: f64 = 0,
    /// Entity.stuckSpeedMultiplier, which the next move takes and clears.
    stuck: [3]f64 = .{ 0, 0, 0 },
    /// Entity.remainingFireTicks: burning while above zero.
    fire_ticks: i32 = 0,
    /// Entity.ticksFrozen, which powder snow raises.
    ticks_frozen: i32 = 0,
    in_powder_snow: bool = false,
    was_in_powder_snow: bool = false,
    /// Entity.wasTouchingWater, as its last fluid update left it.
    touching_water: bool = false,
    first_tick: bool = true,
};
