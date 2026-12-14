//! Block state properties the engine reads: how light passes through each state and which
//! block entity it carries. Content provides them. Light may change while the server runs,
//! as when a datapack redefines blocks, and whoever depends on it listens.
const std = @import("std");
const assert = std.debug.assert;
const lighting = @import("lighting");

pub const BlockProperties = struct {
    /// How light passes each state.
    light: lighting.Registry,
    /// The block entity type each state carries, as an index into `entity_types`.
    entities: []const ?u8,
    entity_types: []EntityType,
    /// The most client data any type carries.
    data_max: u32,
    /// Whether what each type sends clients is fixed: terrain sized what it reads by it.
    sealed: bool = false,
    listeners: [listeners_max]Listener = undefined,
    listener_count: usize = 0,

    /// Engine systems that keep work derived from light.
    const listeners_max = 8;
    const Listener = struct { context: *anyopaque, changed: *const fn (*anyopaque) void };

    /// A block entity type: its name, as clients know it, and the most it ever sends them of itself
    /// (BlockEntity.getUpdateTag), none for one that sends nothing.
    pub const EntityType = struct { name: []const u8, data_max: u32 = 0 };

    pub fn init(light: lighting.Registry, entities: []const ?u8, entity_types: []EntityType) BlockProperties {
        assert(light.states.len == entities.len);
        assert(entity_types.len <= std.math.maxInt(u8));
        for (entities) |entity| if (entity) |index| assert(index < entity_types.len);
        var data_max: u32 = 0;
        for (entity_types) |entity_type| data_max = @max(data_max, entity_type.data_max);
        return .{ .light = light, .entities = entities, .entity_types = entity_types, .data_max = data_max };
    }

    /// The most a type sends clients of itself, as the kind that writes it bounds it. Kinds
    /// register before terrain sizes what it reads, which seals them.
    pub fn registerData(self: *BlockProperties, name: []const u8, data_max: u32) error{ UnknownBlockEntityType, DuplicateBlockEntityData, BlockEntityDataSealed, InvalidBlockEntityData }!void {
        if (self.sealed) return error.BlockEntityDataSealed;
        if (data_max == 0) return error.InvalidBlockEntityData;
        const entry = for (self.entity_types) |*entity_type| {
            if (std.mem.eql(u8, entity_type.name, name)) break entity_type;
        } else return error.UnknownBlockEntityType;
        if (entry.data_max != 0) return error.DuplicateBlockEntityData;
        entry.data_max = data_max;
        self.data_max = @max(self.data_max, data_max);
    }

    /// What each type sends clients is fixed from here on, as terrain sizes what it reads by it.
    pub fn seal(self: *BlockProperties) void {
        self.sealed = true;
    }

    pub fn stateCount(self: *const BlockProperties) usize {
        return self.entities.len;
    }

    /// The block entity type a state carries.
    pub fn entityType(self: *const BlockProperties, state: u16) ?EntityType {
        assert(state < self.entities.len);
        const index = self.entities[state] orelse return null;
        return self.entity_types[index];
    }

    /// The name of the block entity type a state carries.
    pub fn entityName(self: *const BlockProperties, state: u16) ?[]const u8 {
        return (self.entityType(state) orelse return null).name;
    }

    /// Whether a state carries a block entity that sends clients data of itself.
    pub fn carriesData(self: *const BlockProperties, state: u16) bool {
        return (self.entityType(state) orelse return false).data_max != 0;
    }

    /// Calls `changed` on `owner` after the light of states changes. Owners listen during
    /// startup and live as long as the properties.
    pub fn listen(self: *BlockProperties, comptime Owner: type, owner: *Owner, comptime changed: fn (*Owner) void) !void {
        if (self.listener_count == listeners_max) return error.TooManyBlockListeners;
        const Adapter = struct {
            fn call(context: *anyopaque) void {
                changed(@ptrCast(@alignCast(context)));
            }
        };
        self.listeners[self.listener_count] = .{ .context = owner, .changed = Adapter.call };
        self.listener_count += 1;
    }

    /// Content replaces the light of every state. Every listener hears of it, in the order
    /// they listened.
    pub fn changeLight(self: *BlockProperties, light: lighting.Registry) void {
        assert(light.states.len == self.entities.len);
        self.light = light;
        for (self.listeners[0..self.listener_count]) |listener| listener.changed(listener.context);
    }
};
