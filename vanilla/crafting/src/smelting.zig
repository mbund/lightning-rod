const crafting = @import("crafting.zig");
const inventories = @import("inventories");

pub const Plan = struct {
    result: crafting.Draft,
    ticks: u32,
    experience: f32 = 0,
    consume: u16 = 1,
    input_replacement: union(enum) { normal, clear, stack: crafting.Draft } = .normal,
};
pub const Prepared = struct {
    plan: Plan,
    result: inventories.Stack,
    maximum: u16,
    index: u32,
};

pub const Selection = struct {
    input_kind: ?u32 = null,
    recipe: ?Prepared = null,
};
