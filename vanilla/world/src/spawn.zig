const std = @import("std");
const lightning_rod = @import("lightning_rod");
const chunks = @import("chunks");
const game_data = @import("game_data");
const minecraft = @import("minecraft_model");
const records = @import("records");
const storage = @import("storage");
const Worlds = @import("worlds").Worlds;
const Blocks = @import("vanilla_content").blocks.Blocks;
const Dimensions = @import("vanilla_content").dimensions.Dimensions;
const border = @import("vanilla_content").border;

pub const Spawn = struct {
    pub const id = "minecraft:spawn";
    pub const Configuration = struct {
        seed: u64 = 0,
        /// Generator climate-search origin and spawn height. Imports retain their saved anchor.
        origin: chunks.Position = .{ .x = 0, .y = 65, .z = 0 },
        radius: i32 = 10,
    };
    pub const Dependencies = struct {
        chunks: *chunks.Chunks,
        blocks: *Blocks,
        worlds: *Worlds,
        dimensions: *Dimensions,
        record_workspaces: *records.Workspaces,
        storage: storage.Space,
        digests: *lightning_rod.Digests,
    };
    pub const Definition = struct {
        position: chunks.Position,
        angle: f32 = 0,
        radius: i32 = 10,
    };
    pub const Result = struct { position: minecraft.Position, rotation: minecraft.Rotation };
    const encoded_size = 29;
    const Entry = struct {
        initialized: bool = false,
        definition: Definition = .{ .position = .{ .x = 0, .y = 64, .z = 0 } },
        /// None until its world is first asked about.
        random: ?Random = null,
        saved: [encoded_size]u8 = @splat(0),

        fn encode(self: *const Entry) [encoded_size]u8 {
            var bytes: [encoded_size]u8 = undefined;
            bytes[0] = 1;
            std.mem.writeInt(i32, bytes[1..5], self.definition.position.x, .little);
            std.mem.writeInt(i32, bytes[5..9], self.definition.position.y, .little);
            std.mem.writeInt(i32, bytes[9..13], self.definition.position.z, .little);
            std.mem.writeInt(u32, bytes[13..17], @bitCast(self.definition.angle), .little);
            std.mem.writeInt(i32, bytes[17..21], self.definition.radius, .little);
            std.mem.writeInt(u64, bytes[21..29], self.random.?.state, .little);
            return bytes;
        }

        /// Takes what `saved` holds.
        fn decode(self: *Entry) !void {
            const bytes = &self.saved;
            if (bytes[0] != 1) return error.CorruptSpawn;
            self.definition = .{
                .position = .{ .x = std.mem.readInt(i32, bytes[1..5], .little), .y = std.mem.readInt(i32, bytes[5..9], .little), .z = std.mem.readInt(i32, bytes[9..13], .little) },
                .angle = @bitCast(std.mem.readInt(u32, bytes[13..17], .little)),
                .radius = std.mem.readInt(i32, bytes[17..21], .little),
            };
            try validate(self.definition);
            self.random = .{ .state = std.mem.readInt(u64, bytes[21..29], .little) };
            if (self.random.?.state >> 48 != 0) return error.CorruptSpawn;
            self.initialized = true;
        }
    };
    deps: Dependencies,
    /// Reads block sections from the simulation budget, at most 32 at once.
    chunk_client: chunks.Chunks.Client,
    config: Configuration,
    entries: []Entry,

    pub fn allocate(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Spawn {
        try validate(.{ .position = configuration.origin, .radius = configuration.radius });
        const self = try allocator.create(Spawn);
        self.* = .{ .deps = deps, .chunk_client = try deps.chunks.simulation(32), .config = configuration, .entries = try allocator.alloc(Entry, deps.worlds.entries.len) };
        @memset(self.entries, .{});
        try deps.digests.register(.init(Spawn, self, id, digest));
        return self;
    }

    /// Reads every world's saved spawn. A world made later has none.
    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Spawn {
        const self = try allocate(allocator, configuration, deps);
        const table = records.Table.init(deps.storage, deps.record_workspaces.resources);
        const all = deps.worlds.all();
        var from: usize = 0;
        while (from < all.len) {
            const count = @min(records.Table.read_batch_size, all.len - from);
            var keys: [records.Table.read_batch_size][4]u8 = undefined;
            var requests: [records.Table.read_batch_size]records.Get = undefined;
            var lengths: [records.Table.read_batch_size]?usize = undefined;
            for (all[from..][0..count], self.entries[from..][0..count], keys[0..count], requests[0..count]) |world, *value, *key, *request| {
                std.mem.writeInt(u32, key, world.id, .little);
                request.* = .{ .key = key, .destination = &value.saved };
            }
            try table.getBatch(requests[0..count], lengths[0..count]);
            for (self.entries[from..][0..count], lengths[0..count]) |*value, length| if (length) |bytes| {
                if (bytes != encoded_size) return error.CorruptSpawn;
                try value.decode();
            };
            from += count;
        }
        return self;
    }

    /// The spawn of every world that has one, as it is saved.
    pub fn digest(self: *Spawn) !u64 {
        var hasher: std.hash.Wyhash = .init(0);
        for (self.entries, 0..) |*value, index| {
            if (!value.initialized) continue;
            hasher.update(std.mem.asBytes(&@as(u32, @intCast(index))));
            hasher.update(&value.encode());
        }
        return hasher.final();
    }

    fn entry(self: *Spawn, world: u32) error{UnknownWorld}!*Entry {
        const index = for (self.deps.worlds.all(), 0..) |value, index| {
            if (value.id == world) break index;
        } else return error.UnknownWorld;
        const value = &self.entries[index];
        if (value.random == null) value.random = .init(self.config.seed ^ world);
        return value;
    }

    pub fn set(self: *Spawn, world: u32, definition: Definition) !void {
        try validate(definition);
        const value = try self.entry(world);
        value.definition = definition;
        value.initialized = true;
    }

    pub fn get(self: *Spawn, world: u32) !Definition {
        const value = try self.entry(world);
        if (!value.initialized) {
            value.definition = try self.initial(world);
            value.initialized = true;
        }
        return value.definition;
    }

    pub fn checkpoint(self: *Spawn, space: storage.Space) !void {
        const worlds = self.deps.worlds.all();
        // Most ticks change no world's spawn: nothing is batched, which a safe build fills first.
        for (self.entries[0..worlds.len]) |*value| {
            if (value.initialized and !std.mem.eql(u8, &value.encode(), &value.saved)) break;
        } else return;
        var begin: usize = 0;
        while (begin < worlds.len) {
            const count = @min(192, worlds.len - begin);
            var keys: [192][4]u8 = undefined;
            var bytes: [192][encoded_size]u8 = undefined;
            var writes: [192]records.Write = undefined;
            var dirty: usize = 0;
            for (self.entries[begin..][0..count], worlds[begin..][0..count]) |*value, world| {
                if (!value.initialized) continue;
                const encoded = value.encode();
                if (std.mem.eql(u8, &encoded, &value.saved)) continue;
                bytes[dirty] = encoded;
                std.mem.writeInt(u32, &keys[dirty], world.id, .little);
                writes[dirty] = .{ .key = &keys[dirty], .value = &bytes[dirty] };
                dirty += 1;
            }
            try records.Table.init(space, self.deps.record_workspaces.resources).putBatch(writes[0..dirty]);
            for (self.entries[begin..][0..count]) |*value| if (value.initialized) {
                value.saved = value.encode();
            };
            begin += count;
        }
    }

    fn initial(self: *Spawn, world: u32) !Definition {
        const cx = @divFloor(self.config.origin.x, 16);
        const cz = @divFloor(self.config.origin.z, 16);
        var fallback = self.config.origin;
        fallback.x = cx * 16 + 8;
        fallback.z = cz * 16 + 8;
        const minimum = self.deps.worlds.get(world).?.dimension.minimum_section * 16;
        if (fallback.y < minimum) fallback.y = (try self.scanColumn(world, fallback.x, fallback.z)).surface + 1;
        var spiral: Spiral = .{};
        for (0..121) |_| {
            const offset = spiral.next();
            for (0..16) |x| for (0..16) |z| {
                if (try self.column(world, (cx + offset[0]) * 16 + @as(i32, @intCast(x)), (cz + offset[1]) * 16 + @as(i32, @intCast(z)))) |position|
                    return .{ .position = position, .radius = self.config.radius };
            };
        }
        return .{ .position = fallback, .radius = self.config.radius };
    }

    /// ServerPlayer.adjustSpawnLocation within the world border, the server default where
    /// `bounds` is null.
    pub fn select(self: *Spawn, world: u32, mode: minecraft.GameMode, bounds: ?border.Bounds) !Result {
        const limits = bounds orelse border.Bounds.around(0, 0, border.max_size);
        var anchor = try self.get(world);
        // Level.getSharedSpawnPos: a spawn outside the border moves to the top of its center.
        if (!limits.containsBlock(anchor.position.x, anchor.position.z)) {
            const x: i32 = @intFromFloat(@floor((limits.west + limits.east) / 2));
            const z: i32 = @intFromFloat(@floor((limits.north + limits.south) / 2));
            const sample = try self.scanColumn(world, x, z);
            anchor.position = .{ .x = x, .y = sample.motion + 1, .z = z };
        }
        const value = try self.entry(world);
        const dimension = (self.deps.worlds.get(world) orelse return error.UnknownWorld).dimension;
        var position = anchor.position;
        if (dimension.skylight and mode != .adventure) {
            var radius: i32 = @max(0, anchor.radius);
            const distance: i32 = std.math.lossyCast(i32, @floor(limits.distanceInside(@floatFromInt(position.x), @floatFromInt(position.z))));
            if (distance < radius) radius = distance;
            if (distance <= 1) radius = 1;
            const width = radius *% 2 +% 1;
            const area: i64 = @as(i64, width) * width;
            const count: i32 = @intCast(@min(area, std.math.maxInt(i32)));
            const start = value.random.?.bounded(count);
            var candidates: Candidates = .{ .radius = radius, .count = count, .start = start };
            while (candidates.next()) |offset| {
                const candidate = try self.column(world, anchor.position.x +% offset[0], anchor.position.z +% offset[1]) orelse continue;
                if (try self.clear(world, candidate, limits)) return result(candidate, anchor.angle);
            }
        }
        const minimum = dimension.minimum_section * 16;
        const maximum = (dimension.minimum_section + @as(i32, dimension.section_count)) * 16 - 1;
        while (!try self.clear(world, position, limits) and position.y < maximum) position.y += 1;
        while (try self.clear(world, .{ .x = position.x, .y = position.y - 1, .z = position.z }, limits) and position.y > minimum + 1) position.y -= 1;
        return result(position, anchor.angle);
    }

    const Column = struct { motion: i32, surface: i32, floor: i32, minimum: i32, start: i32, position: ?chunks.Position };

    pub fn column(self: *Spawn, world: u32, x: i32, z: i32) !?chunks.Position {
        const sample = try self.scanColumn(world, x, z);
        if (sample.start < sample.minimum or (sample.surface <= sample.motion and sample.surface > sample.floor)) return null;
        return sample.position;
    }

    fn scanColumn(self: *Spawn, world: u32, x: i32, z: i32) !Column {
        const dimension = (self.deps.worlds.get(world) orelse return error.UnknownWorld).dimension;
        const ceiling = if (self.deps.dimensions.get(dimension.name)) |value| value.ceiling else false;
        const minimum = dimension.minimum_section * 16;
        var motion = minimum - 1;
        var surface = minimum - 1;
        var floor = minimum - 1;
        var candidate: ?i32 = null;
        var blocked = false;
        var above: ?u16 = null;
        var window = chunks.ReadWindow(32).init(self.chunk_client);
        defer window.deinit();
        var top = dimension.minimum_section + @as(i32, dimension.section_count);
        while (top > dimension.minimum_section) {
            const count: usize = @min(32, self.chunk_client.budget(), @as(usize, @intCast(top - dimension.minimum_section)));
            var sections: [32]chunks.Section = undefined;
            var views: [32]chunks.View = undefined;
            for (sections[0..count], 0..) |*section, index| section.* = .{ .world = world, .x = @divFloor(x, 16), .z = @divFloor(z, 16), .y = top - 1 - @as(i32, @intCast(index)) };
            try window.readMany(sections[0..count], views[0..count]);
            for (views[0..count], sections[0..count]) |view, section| {
                for (0..16) |down| {
                    const y = section.y * 16 + 15 - @as(i32, @intCast(down));
                    const state = view.get(chunks.localIndex(.{ .x = x, .y = y, .z = z }));
                    const properties = self.deps.blocks.get(state);
                    if (surface < minimum and !properties.air) surface = y;
                    if (motion < minimum and (properties.blocks_motion or properties.fluid != .none)) {
                        motion = y;
                        if (!ceiling) if (above) |previous| {
                            if (self.deps.blocks.get(previous).collision_top_full) candidate = y + 2;
                        };
                    }
                    if (floor < minimum and properties.blocks_motion) floor = y;
                    const start = if (ceiling) self.config.origin.y else motion;
                    if (candidate == null and !blocked and start >= minimum and y <= start + 1) {
                        if (properties.fluid != .none) blocked = true else if (properties.collision_top_full) candidate = y + 1;
                    }
                    above = state;
                }
            }
            top -= @intCast(count);
            if (surface >= minimum and motion >= minimum and floor >= minimum and (candidate != null or blocked)) break;
        }
        return .{ .minimum = minimum, .motion = motion, .surface = surface, .floor = floor, .start = if (ceiling) self.config.origin.y else motion, .position = if (candidate) |y| .{ .x = x, .y = y, .z = z } else null };
    }

    fn clear(self: *Spawn, world: u32, position: chunks.Position, area: border.Bounds) !bool {
        const dimension = self.deps.worlds.get(world).?.dimension;
        const half_width: f64 = @as(f64, @as(f32, 0.6)) / 2;
        const height: f64 = @as(f32, 1.8);
        const center: [3]f64 = .{ @as(f64, @floatFromInt(position.x)) + 0.5, @floatFromInt(position.y), @as(f64, @floatFromInt(position.z)) + 0.5 };
        const low: [3]f64 = .{ center[0] - half_width, center[1], center[2] - half_width };
        const high: [3]f64 = .{ center[0] + half_width, center[1] + height, center[2] + half_width };
        // The fresh player is still at the origin, which decides whether the border collides.
        if (area.canCollide(0, 0, high[0] - low[0], high[2] - low[2])) {
            if (low[0] < @floor(area.west) or high[0] > @ceil(area.east) or low[2] < @floor(area.north) or high[2] > @ceil(area.south)) return false;
        }
        var window = chunks.ReadWindow(32).init(self.chunk_client);
        defer window.deinit();
        var positions: [36]chunks.Position = undefined;
        var sections: [36]chunks.Section = undefined;
        var views: [36]chunks.View = undefined;
        var count: usize = 0;
        for (0..3) |dx| for (0..3) |dz| for (0..4) |dy| {
            const at: chunks.Position = .{ .x = position.x + @as(i32, @intCast(dx)) - 1, .z = position.z + @as(i32, @intCast(dz)) - 1, .y = position.y + @as(i32, @intCast(dy)) - 1 };
            if (at.y < dimension.minimum_section * 16 or at.y >= (dimension.minimum_section + @as(i32, dimension.section_count)) * 16) continue;
            positions[count] = at;
            sections[count] = chunks.sectionAt(world, at);
            count += 1;
        };
        var states: [36]u16 = undefined;
        var begin: usize = 0;
        while (begin < count) {
            const end = @min(begin + @min(32, self.chunk_client.budget()), count);
            try window.readMany(sections[begin..end], views[begin..end]);
            for (positions[begin..end], views[begin..end], states[begin..end]) |at, view, *state| state.* = view.get(chunks.localIndex(at));
            begin = end;
        }
        for (positions[0..count], states[0..count], 0..) |at, state, index| {
            const shape = game_data.physics.spawnCollision(state, at.x, at.y, at.z);
            for (0..shape.count) |box_index| {
                const box = shape.get(box_index);
                const block_low: [3]f64 = .{ @as(f64, @floatFromInt(at.x)) + box[0], @as(f64, @floatFromInt(at.y)) + box[1], @as(f64, @floatFromInt(at.z)) + box[2] };
                const block_high: [3]f64 = .{ @as(f64, @floatFromInt(at.x)) + box[3], @as(f64, @floatFromInt(at.y)) + box[4], @as(f64, @floatFromInt(at.z)) + box[5] };
                if (overlaps(low, high, block_low, block_high)) return false;
            }
            const physics = self.deps.blocks.get(state);
            // Vanilla builds the collision context before moving the new player from Y=0.
            if (physics.liquid_block and physics.amount == 8 and !physics.falling and at.y < 0) {
                const above = if (index + 1 < count and positions[index + 1].y == at.y + 1 and positions[index + 1].x == at.x and positions[index + 1].z == at.z) self.deps.blocks.get(states[index + 1]).fluid else .none;
                if (above == physics.fluid) continue;
                const block_low: [3]f64 = .{ @floatFromInt(at.x), @floatFromInt(at.y), @floatFromInt(at.z) };
                const block_high: [3]f64 = .{ block_low[0] + 1, block_low[1] + 0.5, block_low[2] + 1 };
                if (overlaps(low, high, block_low, block_high)) return false;
            }
        }
        return true;
    }
};

fn validate(definition: Spawn.Definition) !void {
    if (!std.math.isFinite(definition.angle) or definition.radius < 0 or @abs(@as(i64, definition.position.x)) > 30_000_000 or @abs(@as(i64, definition.position.y)) > 30_000_000 or @abs(@as(i64, definition.position.z)) > 30_000_000) return error.InvalidSpawn;
}
fn result(position: chunks.Position, angle: f32) Spawn.Result {
    return .{ .position = .{ .x = @as(f64, @floatFromInt(position.x)) + 0.5, .y = @floatFromInt(position.y), .z = @as(f64, @floatFromInt(position.z)) + 0.5 }, .rotation = .{ .yaw = angle, .pitch = 0 } };
}
fn overlaps(a: [3]f64, b: [3]f64, c: [3]f64, d: [3]f64) bool {
    return a[0] < d[0] - 1e-7 and b[0] > c[0] + 1e-7 and a[1] < d[1] - 1e-7 and b[1] > c[1] + 1e-7 and a[2] < d[2] - 1e-7 and b[2] > c[2] + 1e-7;
}
pub const Random = struct {
    state: u64,
    pub fn init(seed: u64) Random {
        return .{ .state = (seed ^ 0x5deece66d) & ((@as(u64, 1) << 48) - 1) };
    }
    pub fn bounded(self: *Random, bound: i32) i32 {
        std.debug.assert(bound > 0);
        while (true) {
            self.state = (self.state *% 0x5deece66d +% 11) & ((@as(u64, 1) << 48) - 1);
            const bits: i32 = @intCast(self.state >> 17);
            if (bound & -bound == bound) return @intCast((@as(i64, bound) * bits) >> 31);
            const value = @rem(bits, bound);
            if (bits -% value +% (bound - 1) >= 0) return value;
        }
    }
};
pub const Candidates = struct {
    radius: i32,
    count: i32,
    start: i32,
    attempt: i32 = 0,
    pub fn next(self: *Candidates) ?[2]i32 {
        if (self.attempt == self.count) return null;
        const stride: i32 = if (self.count <= 16) self.count - 1 else 17;
        // Java wraps the signed intermediate before taking a signed remainder.
        const index = @rem(self.start +% stride *% self.attempt, self.count);
        self.attempt += 1;
        const width = self.radius *% 2 +% 1;
        return .{ @rem(index, width) -% self.radius, @divTrunc(index, width) -% self.radius };
    }
};
pub const Spiral = struct {
    x: i32 = 0,
    z: i32 = 0,
    dx: i32 = 0,
    dz: i32 = -1,
    pub fn next(self: *Spiral) [2]i32 {
        const point: [2]i32 = .{ self.x, self.z };
        if (self.x == self.z or (self.x < 0 and self.x == -self.z) or (self.x > 0 and self.x == 1 - self.z)) {
            const dx = self.dx;
            self.dx = -self.dz;
            self.dz = dx;
        }
        self.x += self.dx;
        self.z += self.dz;
        return point;
    }
};

test "spawn bounded random matches Java Random including rejection sampling" {
    var random: Random = .init(42);
    const bounds = [_]i32{ 1, 9, 289, 441, 1073741825, 2147483647, 441 };
    const expected = [_]i32{ 0, 3, 153, 80, 662969970, 2023087525, 50 };
    for (bounds, expected) |bound, value| try std.testing.expectEqual(value, random.bounded(bound));
}
