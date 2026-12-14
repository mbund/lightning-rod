const std = @import("std");
const chunks = @import("chunks");
const game_data = @import("game_data");
const vanilla = @import("vanilla");

pub const Terrain = struct {
    pub const id = "minecraft:world_source";
    pub const Configuration = struct { kind: Kind };
    pub const Kind = enum { hub, island };
    pub const Dependencies = struct {
        registry_identity: *vanilla.RegistryIdentity,
        chunks: *chunks.Chunks,
        worlds: *vanilla.VanillaWorlds,
    };

    deps: Dependencies,
    kind: Kind,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies, config: Configuration) !*Terrain {
        const self = try allocator.create(Terrain);
        self.* = .{ .deps = deps, .kind = config.kind };
        deps.chunks.setSource(chunks.Source.init(self, read));
        return self;
    }

    fn read(self: *Terrain, io: std.Io, batch: chunks.Source.Batch) void {
        for (batch.requests) |*request| request.result = self.readOne(io, request.section, request.output);
    }

    fn readOne(self: *Terrain, _: std.Io, section: chunks.Section, output: []u8) !usize {
        if (section.world != self.deps.worlds.overworld) return voidSection(output);
        return generate(self.kind, section, output);
    }
};

fn block(kind: Terrain.Kind, x: i32, y: i32, z: i32) u16 {
    if (kind == .hub) return if (y == 64 and x >= -4 and x <= 4 and z >= -4 and z <= 4) game_data.registry.block_stone_default_state else 0;

    if (x >= -3 and x < 3 and z >= -3 and z < 3 and (x >= 0 or z >= 0)) {
        if (y == 64) return game_data.registry.block_grass_block_default_state;
        if (y == 62 or y == 63) return game_data.registry.block_dirt_default_state;
    }
    if (x == 1 and y == 65 and z == -2) return game_data.registry.block_chest_default_state;
    if (x == -2 and z == 1 and y >= 65 and y <= 69) return game_data.registry.block_oak_log_default_state;

    const dx = @abs(x + 2);
    const dz = @abs(z - 1);
    if ((y == 68 or y == 69) and dx <= 2 and dz <= 2 and (dx != 2 or dz != 2)) return game_data.registry.block_oak_leaves_default_state;
    if (y == 70 and dx <= 1 and dz <= 1) return game_data.registry.block_oak_leaves_default_state;
    if (y == 71 and dx + dz <= 1) return game_data.registry.block_oak_leaves_default_state;
    return 0;
}

/// Islands float in the void, so every section has the biome of a vanilla void world.
fn voidSection(output: []u8) usize {
    std.debug.assert(output.len >= chunks.encoding.maximum_decoded_bytes);
    output[0] = 3;
    const biome: u16 = @intCast(game_data.registry.biomeId("minecraft:the_void").?);
    for (0..64) |index| std.mem.writeInt(u16, output[1 + index * 2 ..][0..2], biome, .little);
    return chunks.encoding.biome_header_bytes + chunks.uniform(0, output[chunks.encoding.biome_header_bytes..]);
}

fn generate(kind: Terrain.Kind, section: chunks.Section, output: []u8) usize {
    const empty = voidSection(output);
    if (section.x < -1 or section.x > 0 or section.z < -1 or section.z > 0 or section.y < 3 or section.y > 4 or
        (kind == .hub and section.y != 4)) return empty;
    const blocks = output[chunks.encoding.biome_header_bytes..];
    blocks[0] = 1;
    var occupied = false;
    for (0..4096) |index| {
        const x = section.x * 16 + @as(i32, @intCast(index % 16));
        const y = section.y * 16 + @as(i32, @intCast(index / 256));
        const z = section.z * 16 + @as(i32, @intCast(index / 16 % 16));
        const state = block(kind, x, y, z);
        occupied = occupied or state != 0;
        std.mem.writeInt(u16, blocks[1 + index * 2 ..][0..2], state, .little);
    }
    return if (occupied) chunks.encoding.maximum_decoded_bytes else voidSection(output);
}
