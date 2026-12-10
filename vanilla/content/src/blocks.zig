const ids = @import("content_ids.zig");
const std = @import("std");
const game_data = @import("game_data");
const lightning_rod = @import("lightning_rod");
const lighting = @import("lighting");
const BlockProperties = @import("block_properties").BlockProperties;
const registry = @import("registry.zig");
const Tag = @import("content_tags.zig").Definition;
const Registries = @import("content_registries.zig").Registries;
const state_names = @import("state_names.zig");

pub const State = struct { name: []const u8, physics: ?game_data.physics_data.State = null, visually_transparent: ?bool = null };
pub const Blocks = struct {
    pub const id = "minecraft:blocks";
    pub const Definitions = struct { visibility: []const []const bool = &.{}, states: []const State = &.{}, physics: []const []const game_data.physics_data.State = &.{}, tags: []const Tag = &.{}, lighting: []const lighting.Registry = &.{} };
    pub const Data = struct { transparent: []const bool, properties: []const game_data.physics_data.State, light: lighting.Registry, client: Registries };
    pub const Configuration = registry.Registry(Blocks).Configuration;
    /// The engine reads light and block entity types through this, and hears when the
    /// definitions change.
    pub const Provides = .{*BlockProperties};
    registry: registry.Registry(Blocks),
    published: BlockProperties,
    transparent: []const bool,
    properties: []const game_data.physics_data.State,
    light: lighting.Registry,
    client: Registries,
    /// By block, what puts it out where its plugin registered it (`registerDouse`).
    douses: []?Douse,

    /// What puts a lit block out: the sound it makes as water fills it, CampfireBlock and
    /// CandleBlock.placeLiquid, and whether a shovel puts it out, ShovelItem.useOn.
    pub const Douse = struct { sound: []const u8, shovel: bool = false };

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration) !*Blocks {
        const self = try allocator.create(Blocks);
        try registry.Registry(Blocks).init(self, allocator, configuration);
        self.douses = try allocator.alloc(?Douse, game_data.registry.blocks.len);
        @memset(self.douses, null);
        // The block entity each state carries is the game's. Kinds that send clients data of
        // theirs register how much (`registerEntityData`).
        const entities = try allocator.alloc(?u8, self.light.states.len);
        for (entities, 0..) |*entity, state| entity.* = game_data.physics.blockEntityType(@intCast(state));
        const types = try allocator.alloc(BlockProperties.EntityType, game_data.physics.block_entity_types.len);
        for (types, game_data.physics.block_entity_types) |*entity_type, name| entity_type.* = .{ .name = name };
        self.published = .init(self.light, entities, types);
        try self.registry.onChange(self, publish);
        return self;
    }
    /// The most a block entity type sends clients of itself, as the kind that writes it bounds it.
    /// Kinds register before terrain sizes what it reads.
    pub fn registerEntityData(self: *Blocks, name: []const u8, data_max: u32) !void {
        try self.published.registerData(name, data_max);
    }

    /// Startup only: what puts blocks out, by name.
    pub fn registerDouse(self: *Blocks, names: []const []const u8, douse: Douse) !void {
        for (names) |name| {
            const block = state_names.block(name) orelse return error.UnknownBlock;
            if (self.douses[block] != null) return error.DuplicateDouse;
            self.douses[block] = douse;
        }
    }

    /// What puts a state's block out, none where nothing registered it.
    pub fn douseOf(self: *const Blocks, state: u16) ?Douse {
        return self.douses[game_data.registry.block_state_to_block[state]];
    }

    pub fn provide(self: *Blocks, comptime T: type) T {
        if (T == *BlockProperties) return &self.published;
        @compileError("Blocks provides no " ++ @typeName(T));
    }
    fn publish(self: *Blocks) !void {
        self.published.changeLight(self.light);
    }
    pub fn addDefinitions(self: *Blocks, definitions: Definitions) !void {
        try self.registry.add(definitions);
    }
    pub fn compile(_: *Blocks, allocator: std.mem.Allocator, scratch: std.mem.Allocator, definitions: Definitions) !Data {
        const client = try Registries.prepareSubset(allocator, scratch, &.{"minecraft:block"}, &.{}, definitions.tags);
        const properties = try allocator.alloc(game_data.physics_data.State, game_data.registry.block_state_names.len);
        const transparent = try allocator.alloc(bool, properties.len);
        @memset(transparent, false);
        for (definitions.visibility) |snapshot| {
            if (snapshot.len != transparent.len) return error.InvalidBlockVisibility;
            @memcpy(transparent, snapshot);
        }
        @memset(properties, .{ .friction = 1, .speed = 1, .water_block = false, .fluid = .none, .amount = 0, .blocks_motion = false, .falling = false, .ice = false, .sturdy = 0 });
        for (definitions.physics) |snapshot| {
            if (snapshot.len != properties.len) return error.InvalidBlockPhysics;
            @memcpy(properties, snapshot);
        }
        const names: ids.Names = if (definitions.states.len > 0) try ids.index(scratch, game_data.registry.block_state_names) else .empty;
        for (definitions.states) |entry| {
            const state: usize = @intCast(names.get(entry.name) orelse return error.UnknownBlockState);
            if (entry.physics) |physics| properties[state] = physics;
            if (entry.visually_transparent) |value| transparent[state] = value;
        }
        for (properties) |physics| {
            if (!std.math.isFinite(physics.friction) or !std.math.isFinite(physics.speed) or physics.friction < 0 or physics.speed < 0 or physics.amount > 9) return error.InvalidBlockPhysics;
        }
        var light: lighting.Registry = undefined;
        if (definitions.lighting.len > 0) light = definitions.lighting[definitions.lighting.len - 1] else {
            const states = try allocator.alloc(lighting.Properties, properties.len);
            @memset(states, .{ .opacity = 0, .emission = 0, .faces = @splat(0) });
            light = .{ .states = states, .faces = 1, .occlusion = &.{0} };
        }
        if (light.states.len != properties.len) return error.InvalidLightingRegistry;
        lighting.Engine.validate(light) catch return error.InvalidLightingRegistry;
        return .{ .transparent = transparent, .properties = properties, .light = light, .client = client };
    }
    pub fn get(self: *const Blocks, state: u16) game_data.physics_data.State {
        std.debug.assert(state < self.properties.len);
        return self.properties[state];
    }
    pub fn close(self: *Blocks, _: *lightning_rod.Closing) void {
        self.registry.close();
    }
};
