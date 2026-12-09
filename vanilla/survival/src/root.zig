//! Survival mechanics: experience orbs, damage types and the damage players take.
const std = @import("std");

pub const armor = @import("armor.zig");
pub const experience = @import("experience.zig");
pub const orb_hazards = @import("orb_hazards.zig");
pub const experience_replication = @import("experience_replication.zig");
pub const damage_types = @import("damage_types.zig");
pub const fall_damage = @import("fall_damage.zig");
pub const player_damage = @import("player_damage.zig");
pub const player_blocks = @import("player_blocks.zig");
pub const hunger = @import("hunger.zig");
pub const effects = @import("effects.zig");
pub const status_effects = @import("status_effects.zig");
pub const effect_commands = @import("effect_commands.zig");
pub const eating = @import("eating.zig");
pub const player_death = @import("player_death.zig");

test {
    std.testing.refAllDecls(@This());
}
