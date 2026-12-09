//! SignBlock in its four kinds over twelve woods: standing and wall signs, which SignItem places,
//! and ceiling and wall hanging signs, which HangingSignItem places. StandingAndWallBlockItem picks
//! the kind by the directions the player looks nearest. Standing, wall and ceiling signs fall
//! with the block they hold to, and wall hanging signs never do.

const std = @import("std");
const game_data = @import("game_data");
const chunks = @import("chunks");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const reactions = @import("world_blocks").reactions;
const Players = @import("players").players.Players;
const PlayerStates = @import("vanilla_player").player_states.PlayerStates;
const Effects = @import("vanilla_world").world_effects.Effects;
const mth = @import("vanilla_bodies").mth;
const BlockActions = @import("block_actions.zig").BlockActions;
const BlockLoot = @import("block_loot.zig").BlockLoot;
const placement = @import("placement.zig");
const fluids = @import("fluids.zig");

const assert = std.debug.assert;

pub const woods = [_][]const u8{ "oak", "spruce", "birch", "acacia", "cherry", "jungle", "dark_oak", "pale_oak", "mangrove", "bamboo", "crimson", "warped" };
pub const Wood = std.math.IntFittingRange(0, woods.len - 1);

pub const Kind = enum(u2) {
    standing,
    wall,
    ceiling,
    wall_hanging,

    /// The block entity type, BlockEntityType.SIGN or HANGING_SIGN.
    pub fn hanging(self: Kind) bool {
        return self == .ceiling or self == .wall_hanging;
    }
};

/// Direction in Direction.values() order, by its 3D data value.
pub const Direction = enum(u3) {
    down,
    up,
    north,
    south,
    west,
    east,

    pub fn opposite(self: Direction) Direction {
        return @enumFromInt(@intFromEnum(self) ^ 1);
    }

    pub fn horizontal(self: Direction) bool {
        return @intFromEnum(self) >= 2;
    }

    pub fn axis(self: Direction) u2 {
        return switch (self) {
            .down, .up => 1,
            .north, .south => 2,
            .west, .east => 0,
        };
    }

    pub fn clockwise(self: Direction) Direction {
        return switch (self) {
            .north => .east,
            .east => .south,
            .south => .west,
            .west => .north,
            else => unreachable,
        };
    }

    pub fn counterClockwise(self: Direction) Direction {
        return self.clockwise().opposite();
    }

    pub fn step(self: Direction) [3]i32 {
        return switch (self) {
            .down => .{ 0, -1, 0 },
            .up => .{ 0, 1, 0 },
            .north => .{ 0, 0, -1 },
            .south => .{ 0, 0, 1 },
            .west => .{ -1, 0, 0 },
            .east => .{ 1, 0, 0 },
        };
    }

    /// Its bit among the full faces: west, east, north, south, down, up.
    pub fn sturdyBit(self: Direction) u8 {
        return @as(u8, 1) << switch (self) {
            .west => 0,
            .east => 1,
            .north => 2,
            .south => 3,
            .down => 4,
            .up => 5,
        };
    }

    /// Direction.get2DDataValue: south, west, north, east.
    pub fn horizontalIndex(self: Direction) u2 {
        return switch (self) {
            .south => 0,
            .west => 1,
            .north => 2,
            .east => 3,
            else => unreachable,
        };
    }

    pub fn fromHorizontalIndex(index: u2) Direction {
        return ([_]Direction{ .south, .west, .north, .east })[index];
    }

    /// Direction.fromYRot.
    pub fn fromYaw(yaw: f32) Direction {
        return fromHorizontalIndex(@truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(@floor(@as(f64, yaw) / 90.0 + 0.5)))))));
    }

    pub fn name(self: Direction) []const u8 {
        return @tagName(self);
    }
};

const horizontals = [_]Direction{ .north, .south, .west, .east };

/// What a sign's state says.
pub const Info = packed struct(u16) {
    wood: Wood,
    kind: Kind,
    /// Rotation for standing and ceiling signs, of sixteen, and Direction for the others.
    turn: u4,
    attached: bool,
    waterlogged: bool,
    padding: u4 = 0,

    pub fn facing(self: Info) Direction {
        assert(self.kind == .wall or self.kind == .wall_hanging);
        return @enumFromInt(self.turn);
    }
};

pub const Layout = struct {
    first: u16,
    /// Each state from the first sign's to the last's, null where it is no sign.
    infos: []?Info,
    standing: [woods.len][16][2]u16,
    wall: [woods.len][6][2]u16,
    ceiling: [woods.len][2][16][2]u16,
    wall_hanging: [woods.len][6][2]u16,

    pub fn init(allocator: std.mem.Allocator) !Layout {
        var self: Layout = undefined;
        var buffer: [96]u8 = undefined;
        var minimum: u16 = std.math.maxInt(u16);
        var maximum: u16 = 0;
        // Every state is looked up by its name, so the layout is the registry's.
        const State = struct { state: u16, info: Info };
        var states: [woods.len * (32 + 8 + 64 + 8)]State = undefined;
        var count: usize = 0;
        for (woods, 0..) |wood, w| {
            for (0..16) |rotation| for (0..2) |water| {
                const standing = try lookup(&buffer, "minecraft:{s}_sign[rotation={d},waterlogged={}]", .{ wood, rotation, water != 0 });
                self.standing[w][rotation][water] = standing;
                states[count] = .{ .state = standing, .info = .{ .wood = @intCast(w), .kind = .standing, .turn = @intCast(rotation), .attached = false, .waterlogged = water != 0 } };
                count += 1;
                for (0..2) |attached| {
                    const ceiling = try lookup(&buffer, "minecraft:{s}_hanging_sign[attached={},rotation={d},waterlogged={}]", .{ wood, attached != 0, rotation, water != 0 });
                    self.ceiling[w][attached][rotation][water] = ceiling;
                    states[count] = .{ .state = ceiling, .info = .{ .wood = @intCast(w), .kind = .ceiling, .turn = @intCast(rotation), .attached = attached != 0, .waterlogged = water != 0 } };
                    count += 1;
                }
            };
            for (horizontals) |direction| for (0..2) |water| {
                const wall = try lookup(&buffer, "minecraft:{s}_wall_sign[facing={s},waterlogged={}]", .{ wood, direction.name(), water != 0 });
                const hanging = try lookup(&buffer, "minecraft:{s}_wall_hanging_sign[facing={s},waterlogged={}]", .{ wood, direction.name(), water != 0 });
                self.wall[w][@intFromEnum(direction)][water] = wall;
                self.wall_hanging[w][@intFromEnum(direction)][water] = hanging;
                states[count] = .{ .state = wall, .info = .{ .wood = @intCast(w), .kind = .wall, .turn = @intFromEnum(direction), .attached = false, .waterlogged = water != 0 } };
                states[count + 1] = .{ .state = hanging, .info = .{ .wood = @intCast(w), .kind = .wall_hanging, .turn = @intFromEnum(direction), .attached = false, .waterlogged = water != 0 } };
                count += 2;
            };
        }
        assert(count == states.len);
        for (states) |entry| {
            minimum = @min(minimum, entry.state);
            maximum = @max(maximum, entry.state);
        }
        self.first = minimum;
        self.infos = try allocator.alloc(?Info, maximum - minimum + 1);
        @memset(self.infos, null);
        for (states) |entry| {
            if (self.infos[entry.state - minimum] != null) return error.UnexpectedSignStates;
            self.infos[entry.state - minimum] = entry.info;
        }
        return self;
    }

    fn lookup(buffer: []u8, comptime format: []const u8, arguments: anytype) !u16 {
        const name = try std.fmt.bufPrint(buffer, format, arguments);
        return @intCast(game_data.registry.blockStateId(name) orelse return error.MissingSignState);
    }

    pub fn info(self: *const Layout, state: u16) ?Info {
        if (state < self.first or state - self.first >= self.infos.len) return null;
        return self.infos[state - self.first];
    }

    pub fn stateOf(self: *const Layout, value: Info) u16 {
        const water = @intFromBool(value.waterlogged);
        return switch (value.kind) {
            .standing => self.standing[value.wood][value.turn][water],
            .wall => self.wall[value.wood][value.turn][water],
            .ceiling => self.ceiling[value.wood][@intFromBool(value.attached)][value.turn][water],
            .wall_hanging => self.wall_hanging[value.wood][value.turn][water],
        };
    }

    /// The runs of sign states, each a run of whole blocks with no other between: those handlers
    /// are registered over.
    pub fn runs(self: *const Layout, output: *[8][2]u16) []const [2]u16 {
        var count: usize = 0;
        var at: usize = 0;
        while (at < self.infos.len) {
            if (self.infos[at] == null) {
                at += 1;
                continue;
            }
            const start = at;
            while (at < self.infos.len and self.infos[at] != null) at += 1;
            output[count] = .{ self.first + @as(u16, @intCast(start)), self.first + @as(u16, @intCast(at - 1)) };
            count += 1;
        }
        return output[0..count];
    }
};

/// RotationSegment.convertToSegment of degrees: Math.round(degrees * 16 / 360) & 15.
pub fn segment(degrees: f32) u4 {
    return @truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(@floor(degrees * (16.0 / 360.0) + 0.5))))));
}

/// RotationSegment.convertToDirection: the four segments that face straight, the rest none.
fn segmentDirection(rotation: u4) ?Direction {
    return switch (rotation) {
        0 => .north,
        4 => .east,
        8 => .south,
        12 => .west,
        else => null,
    };
}

/// Direction.orderedByNearest: the six directions by how near the player looks along each.
pub fn orderedByNearest(yaw: f32, pitch: f32) [6]Direction {
    const x_rotation = pitch * (std.math.pi / 180.0);
    const y_rotation = -yaw * (std.math.pi / 180.0);
    const sin_x = mth.sin(x_rotation);
    const cos_x = mth.cos(x_rotation);
    const sin_y = mth.sin(y_rotation);
    const cos_y = mth.cos(y_rotation);
    const east = sin_y > 0;
    const up = sin_x < 0;
    const south = cos_y > 0;
    const along_x = if (east) sin_y else -sin_y;
    const along_y = if (up) -sin_x else sin_x;
    const along_z = if (south) cos_y else -cos_y;
    const horizontal_x = along_x * cos_x;
    const horizontal_z = along_z * cos_x;
    const dx: Direction = if (east) .east else .west;
    const dy: Direction = if (up) .up else .down;
    const dz: Direction = if (south) .south else .north;
    if (along_x > along_z) {
        if (along_y > horizontal_x) return nearest(dy, dx, dz);
        return if (horizontal_z > along_y) nearest(dx, dz, dy) else nearest(dx, dy, dz);
    }
    if (along_y > horizontal_z) return nearest(dy, dz, dx);
    return if (horizontal_x > along_y) nearest(dz, dx, dy) else nearest(dz, dy, dx);
}

fn nearest(a: Direction, b: Direction, c: Direction) [6]Direction {
    return .{ a, b, c, c.opposite(), b.opposite(), a.opposite() };
}

/// BlockPlaceContext.getNearestLookingDirections: the clicked face's opposite first, unless the
/// clicked block itself is replaced.
pub fn nearestLooking(yaw: f32, pitch: f32, face: Direction, replace_clicked: bool) [6]Direction {
    var directions = orderedByNearest(yaw, pitch);
    if (replace_clicked) return directions;
    const first = face.opposite();
    var at: usize = 0;
    while (directions[at] != first) at += 1;
    while (at > 0) : (at -= 1) directions[at] = directions[at - 1];
    directions[0] = first;
    return directions;
}

/// Block.isFaceFull of a collision shape's bottom: its boxes that reach the bottom cover it whole.
pub fn bottomFull(state: u16) bool {
    // CollisionContext.empty is never above anything.
    const boxes = game_data.physics.spawnCollision(state, 0, -2, 0);
    var xs: [34]f64 = undefined;
    var zs: [34]f64 = undefined;
    var touching: [16][6]f64 = undefined;
    var count: usize = 0;
    xs[0] = 0;
    xs[1] = 1;
    zs[0] = 0;
    zs[1] = 1;
    for (0..boxes.count) |index| {
        const box = boxes.get(index);
        // VoxelShape.getFaceShape slices at 1e-7 inside the face.
        if (box[1] > 1e-7 or box[4] <= 1e-7) continue;
        if (count == touching.len) return false;
        touching[count] = box;
        xs[2 + count * 2] = std.math.clamp(box[0], 0, 1);
        xs[3 + count * 2] = std.math.clamp(box[3], 0, 1);
        zs[2 + count * 2] = std.math.clamp(box[2], 0, 1);
        zs[3 + count * 2] = std.math.clamp(box[5], 0, 1);
        count += 1;
    }
    if (count == 0) return false;
    const edges = 2 + count * 2;
    std.mem.sort(f64, xs[0..edges], {}, std.sort.asc(f64));
    std.mem.sort(f64, zs[0..edges], {}, std.sort.asc(f64));
    // Each cell between neighbouring edges is covered by some box.
    for (0..edges - 1) |i| {
        if (xs[i + 1] - xs[i] < 1e-7) continue;
        const x = (xs[i] + xs[i + 1]) / 2;
        for (0..edges - 1) |j| {
            if (zs[j + 1] - zs[j] < 1e-7) continue;
            const z = (zs[j] + zs[j + 1]) / 2;
            const covered = for (touching[0..count]) |box| {
                if (box[0] <= x and x <= box[3] and box[2] <= z and z <= box[5]) break true;
            } else false;
            if (!covered) return false;
        }
    }
    return true;
}

pub const Signs = struct {
    pub const id = "minecraft:signs";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
        players: *Players,
        player_states: *PlayerStates,
        loot: *BlockLoot,
    };

    deps: Dependencies,
    layout: Layout,
    effects: Effects,
    air: u16,
    water: u16,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Signs {
        const self = try allocator.create(Signs);
        self.* = .{
            .deps = deps,
            .layout = try .init(allocator),
            .effects = try .init(allocator, deps.players),
            .air = @intCast(game_data.registry.blockStateId("minecraft:air").?),
            .water = @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?),
        };
        var runs: [8][2]u16 = undefined;
        for (self.layout.runs(&runs)) |run| {
            try deps.actions.register(BlockActions.Handler.init(self, run[0], run[1], apply));
            for (run[0]..run[1] + 1) |state| {
                // Wall hanging signs never lose their hold.
                if (self.layout.info(@intCast(state)).?.kind == .wall_hanging) continue;
                try deps.world_blocks.on(.shape, &.{@intCast(state)}, .init(Signs, self, shape));
            }
        }
        return self;
    }

    fn apply(self: *Signs, request: BlockActions.Request) !BlockActions.Result {
        return switch (request.action) {
            .place => self.place(request),
            .use, .remove => .pass,
        };
    }

    fn read(self: *Signs, world: u32, position: chunks.Position, direction: Direction) !u16 {
        const offset = direction.step();
        return (try self.deps.world_blocks.read(1, world, .{.{ .x = position.x + offset[0], .y = position.y + offset[1], .z = position.z + offset[2] }}))[0];
    }

    /// canSurvive of each kind: standing on a solid block, a wall sign on the solid block behind,
    /// a ceiling sign from a bottom that holds its center, and a wall hanging sign anywhere.
    fn survives(self: *Signs, world: u32, position: chunks.Position, value: Info) !bool {
        return switch (value.kind) {
            .standing => fluids.isSolid(try self.read(world, position, .down)),
            .wall => fluids.isSolid(try self.read(world, position, value.facing().opposite())),
            .ceiling => game_data.physics.get(try self.read(world, position, .up)).center_support_below,
            .wall_hanging => true,
        };
    }

    /// WallHangingSignBlock.canPlace: a full side or a wall hanging sign along the same axis, to
    /// either side.
    fn hangsFromWall(self: *Signs, world: u32, position: chunks.Position, value: Info) !bool {
        const facing = value.facing();
        for ([_]Direction{ facing.clockwise(), facing.counterClockwise() }) |side| {
            const neighbour = try self.read(world, position, side);
            if (self.layout.info(neighbour)) |other| if (other.kind == .wall_hanging) {
                if (other.facing().axis() == facing.axis()) return true;
                continue;
            };
            if (game_data.physics.get(neighbour).sturdy & side.opposite().sturdyBit() != 0) return true;
        }
        return false;
    }

    /// StandingAndWallBlockItem.getPlacementState, with HangingSignItem.canPlace: the wall kind
    /// for the horizontal directions, the other where it would hang or stand, by the directions
    /// the player looks nearest.
    fn place(self: *Signs, request: BlockActions.Request) !BlockActions.Result {
        const hit = request.hit.?;
        const item_info = self.layout.info(request.state).?;
        assert(item_info.kind == .standing or item_info.kind == .ceiling);
        const world = request.player.world;
        const position = request.position;
        const rotation = request.player.rotation;
        const face: Direction = @enumFromInt(@as(u3, @intCast(hit.face)));
        const replace_clicked = position.x == hit.position.x and position.y == hit.position.y and position.z == hit.position.z;
        const directions = nearestLooking(rotation.yaw, rotation.pitch, face, replace_clicked);
        const hanging = item_info.kind == .ceiling;
        const attachment: Direction = if (hanging) .up else .down;
        const base: Info = .{ .wood = item_info.wood, .kind = undefined, .turn = 0, .attached = false, .waterlogged = item_info.waterlogged };
        const wall = try self.wallForPlacement(world, position, base, hanging, directions, face);
        const chosen = for (directions) |direction| {
            if (direction == attachment.opposite()) continue;
            const candidate = (if (direction == attachment) try self.onAttachment(world, position, base, hanging, rotation.yaw, request.player.flags.sneaking) else wall) orelse continue;
            if (!try self.survives(world, position, candidate)) continue;
            if (candidate.kind == .wall_hanging and !try self.hangsFromWall(world, position, candidate)) continue;
            break candidate;
        } else return .denied;
        const state = self.layout.stateOf(chosen);
        if (placement.obstructed(self.deps.players, self.deps.player_states, world, position, state)) return .denied;
        try self.deps.world_blocks.set(world, &.{.{ .position = position, .state = state }}, .{});
        return .applied;
    }

    /// WallSignBlock and WallHangingSignBlock.getStateForPlacement: facing away from the first
    /// horizontal direction that holds it, a wall hanging sign never along the clicked face.
    fn wallForPlacement(self: *Signs, world: u32, position: chunks.Position, base: Info, hanging: bool, directions: [6]Direction, face: Direction) !?Info {
        for (directions) |direction| {
            if (!direction.horizontal()) continue;
            if (hanging and direction.axis() == face.axis()) continue;
            var candidate = base;
            candidate.kind = if (hanging) .wall_hanging else .wall;
            candidate.turn = @intFromEnum(direction.opposite());
            if (!try self.survives(world, position, candidate)) continue;
            if (hanging and !try self.hangsFromWall(world, position, candidate)) continue;
            return candidate;
        }
        return null;
    }

    /// StandingSignBlock and CeilingHangingSignBlock.getStateForPlacement.
    fn onAttachment(self: *Signs, world: u32, position: chunks.Position, base: Info, hanging: bool, yaw: f32, sneaking: bool) !Info {
        var value = base;
        if (!hanging) {
            value.kind = .standing;
            value.turn = segment(yaw + 180);
            return value;
        }
        value.kind = .ceiling;
        const above = try self.read(world, position, .up);
        const looking = Direction.fromYaw(yaw);
        // Hanging under a hanging sign that runs the same way chains to it.
        var attached = !bottomFull(above) or sneaking;
        if (!sneaking) if (self.layout.info(above)) |other| {
            if (other.kind == .wall_hanging and other.facing().axis() == looking.axis()) attached = false;
            if (other.kind == .ceiling) if (segmentDirection(other.turn)) |direction| {
                if (direction.axis() == looking.axis()) attached = false;
            };
        };
        value.attached = attached;
        value.turn = if (attached) segment(yaw + 180) else @as(u4, looking.opposite().horizontalIndex()) << 2;
        return value;
    }

    /// updateShape: a sign that loses its hold is destroyed, Block.updateOrDestroy's
    /// Level.destroyBlock: the break effect, the sign dropped, and what water it held left.
    fn shape(self: *Signs, reaction: reactions.Reaction) !void {
        const value = self.layout.info(reaction.state).?;
        const holding: Direction = switch (value.kind) {
            .standing => .down,
            .wall => value.facing().opposite(),
            .ceiling => .up,
            .wall_hanging => unreachable,
        };
        if (@intFromEnum(reaction.direction) != @intFromEnum(holding)) return;
        if (try self.survives(reaction.world, reaction.position, value)) return;
        self.effects.worldEvent(reaction.world, reaction.position, 2001, reaction.state);
        if (!reaction.flags.suppress_drops) try self.deps.loot.dropResources(&.{.{ .world = reaction.world, .position = reaction.position, .state = reaction.state, .entity = false }});
        const left = if (value.waterlogged) self.water else self.air;
        try self.deps.world_blocks.setLimited(reaction.world, &.{.{ .position = reaction.position, .state = left }}, .{}, reaction.limit);
    }
};

test "the directions a player looks nearest come in vanilla's order" {
    // Looking straight north and level: the table's sine of a half turn is a hair above 0, so east
    // comes next, then down, as a pitch of 0 is not up.
    try std.testing.expectEqualSlices(Direction, &.{ .north, .east, .down, .up, .west, .south }, &orderedByNearest(180, 0));
    // Looking down steeply, a little west of south.
    try std.testing.expectEqualSlices(Direction, &.{ .down, .south, .west, .east, .north, .up }, &orderedByNearest(10, 60));
    // The clicked face's opposite goes first unless the clicked block is replaced.
    try std.testing.expectEqualSlices(Direction, &.{ .east, .north, .down, .up, .west, .south }, &nearestLooking(180, 0, .west, false));
    try std.testing.expectEqualSlices(Direction, &.{ .north, .east, .down, .up, .west, .south }, &nearestLooking(180, 0, .west, true));
}

test "rotations round to sixteenths and directions follow the yaw" {
    try std.testing.expectEqual(@as(u4, 8), segment(180));
    try std.testing.expectEqual(@as(u4, 0), segment(360));
    try std.testing.expectEqual(@as(u4, 1), segment(11.25));
    try std.testing.expectEqual(@as(u4, 15), segment(-11.3));
    try std.testing.expectEqual(Direction.south, Direction.fromYaw(0));
    try std.testing.expectEqual(Direction.west, Direction.fromYaw(90));
    try std.testing.expectEqual(Direction.north, Direction.fromYaw(-180));
    try std.testing.expectEqual(Direction.east, Direction.fromYaw(-90));
}

test "a bottom is full where its collision covers it" {
    const id = struct {
        fn of(name: []const u8) u16 {
            return @intCast(game_data.registry.blockStateId(name).?);
        }
    }.of;
    try std.testing.expect(bottomFull(id("minecraft:stone")));
    try std.testing.expect(bottomFull(id("minecraft:oak_slab[type=bottom,waterlogged=false]")));
    try std.testing.expect(!bottomFull(id("minecraft:oak_slab[type=top,waterlogged=false]")));
    try std.testing.expect(!bottomFull(id("minecraft:oak_fence[east=false,north=false,south=false,waterlogged=false,west=false]")));
    try std.testing.expect(!bottomFull(id("minecraft:air")));
}
