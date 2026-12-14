//! CombatRules, for anyone who wears armor: what armor and its toughness take off a hit, and what
//! protection enchantments take off what is left.

const std = @import("std");

/// CombatRules.getDamageAfterAbsorb's share the armor takes, before a weapon changes it: the armor
/// as LivingEntity.getArmorValue floors it.
pub fn effectiveness(amount: f32, armor: f32, toughness: f32) f32 {
    const absorbed = std.math.clamp(armor - amount / (2.0 + toughness / 4.0), armor * 0.2, 20.0);
    return absorbed / 25.0;
}

/// The rest of CombatRules.getDamageAfterAbsorb, with the share the armor takes.
pub fn afterAbsorb(amount: f32, share: f32) f32 {
    return amount * (1.0 - share);
}

/// CombatRules.getDamageAfterMagicAbsorb.
pub fn afterProtection(amount: f32, protection: f32) f32 {
    return amount * (1 - std.math.clamp(protection, 0, 20) / 25);
}

/// LivingEntity.getArmorValue: the armor attribute, floored.
pub fn armorValue(attribute: f64) f32 {
    return @floatFromInt(@as(i32, @intFromFloat(@floor(attribute))));
}
