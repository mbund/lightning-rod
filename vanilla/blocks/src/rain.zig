//! Level.isRainingAt, which mobs that burn in the sun and fire that the rain puts out both ask:
//! wet weather, the full sky above, nothing over the place that blocks motion or holds fluid, and
//! a biome where it rains rather than snows.

const std = @import("std");
const game_data = @import("game_data");
const Lighting = @import("terrain").lighting.Lighting;
const LightSample = @import("terrain").lighting.Sample;
const ClientRegistries = @import("vanilla_content").client_registries.ClientRegistries;
const custom_data = @import("vanilla_content").custom_data;
const Weather = @import("vanilla_world").weather.Weather;
const body = @import("vanilla_bodies").body;
const climate = @import("climate.zig");

pub const Rain = struct {
    pub const id = "minecraft:rain";
    pub const Configuration = struct {
        /// Level.getSeaLevel: the world source's, the flat generator's by default, which height
        /// lowers the temperature above.
        sea_level: i32 = -63,
    };
    pub const Dependencies = struct { weather: *Weather, lighting: *Lighting, client: *ClientRegistries };

    config: Configuration,
    deps: Dependencies,
    climate: climate.Climate,
    climates: [game_data.registry.biome_names.len]climate.Biome = @splat(.{}),

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Rain {
        const self = try allocator.create(Rain);
        self.* = .{ .config = config, .deps = deps, .climate = .init() };
        try self.readClimates();
        try deps.client.registry.onChange(self, readClimates);
        return self;
    }

    /// Each biome's climate, as the biome registry says: whether it rains there at all, how warm,
    /// and whether a frozen ocean's noise cools it. The registry comes with the definitions, which
    /// a datapack may change.
    fn readClimates(self: *Rain) !void {
        @memset(&self.climates, .{});
        const biomes = self.deps.client.client.get("minecraft:worldgen/biome") orelse return;
        for (biomes.entries) |entry| {
            const biome = game_data.registry.biomeId(entry.name) orelse continue;
            const compound = try custom_data.Compound.init(entry.nbt);
            var made: climate.Biome = .{};
            if (try compound.get("has_precipitation")) |field| if (field.tag == 1 and field.payload.len == 1) {
                made.has_precipitation = field.payload[0] != 0;
            };
            if (try compound.get("temperature")) |field| if (field.tag == 5 and field.payload.len == 4) {
                made.temperature = @bitCast(std.mem.readInt(u32, field.payload[0..4], .big));
            };
            var name: [16]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&name);
            if (compound.getString("temperature_modifier", fixed.allocator()) catch null) |modifier| made.frozen = std.mem.eql(u8, modifier, "frozen");
            self.climates[@intCast(biome)] = made;
        }
    }

    /// Level.isRaining.
    pub fn raining(self: *const Rain) bool {
        return self.deps.weather.rain_level > 0.2;
    }

    /// BlockAndTintGetter.canSeeSky: the full sky light. Light not in memory is no sky.
    pub fn canSeeSky(self: *Rain, world: u32, position: [3]i32) !bool {
        var sample: [1]?LightSample = undefined;
        try self.deps.lighting.sampleMany(world, &.{.{ .x = position[0], .y = position[1], .z = position[2] }}, &sample);
        const light = sample[0] orelse return false;
        return light.sky >= 15;
    }

    /// Level.isRainingAt, reading blocks through the level the caller reads them through.
    pub fn at(self: *Rain, level: *const body.Level, position: [3]i32) !bool {
        if (!self.raining()) return false;
        if (!try self.canSeeSky(level.world, position)) return false;
        // Below the motion blocking heightmap: something above blocks motion or holds fluid.
        var y = position[1];
        while (y < level.minimum_y + level.height) : (y += 1) {
            const above = try level.fluid(position[0], y, position[2]);
            if (above.blocks_motion or above.fluid != .none) return false;
        }
        const biome = (try level.biome(position)) orelse return false;
        return self.climate.precipitation(self.climates[biome], position, self.config.sea_level) == .rain;
    }
};
