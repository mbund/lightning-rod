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
const sign_text = @import("sign_text.zig");
const nbt = @import("nbt");
const sessions = @import("sessions");
const commands = @import("commands");
const inventories = @import("inventories");
const wire_1_21_5 = @import("wire_1_21_5");
const wire_26_3 = @import("wire_26_3");
const Input = @import("players").input.Input;
const HeldItems = @import("vanilla_inventory").held_items.HeldItems;
const Items = @import("vanilla_items").items.Items;
const EquipmentAttributes = @import("vanilla_items").equipment_attributes.EquipmentAttributes;
const BlockChanges = @import("terrain").block_changes.BlockChanges;
const Blocks = @import("vanilla_content").blocks.Blocks;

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
        return @fromBackingInt(@intCast(@backingInt(self) ^ 1));
    }

    pub fn horizontal(self: Direction) bool {
        return @backingInt(self) >= 2;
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
        return @fromBackingInt(@intCast(self.turn));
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
                self.wall[w][@backingInt(direction)][water] = wall;
                self.wall_hanging[w][@backingInt(direction)][water] = hanging;
                states[count] = .{ .state = wall, .info = .{ .wood = @intCast(w), .kind = .wall, .turn = @backingInt(direction), .attached = false, .waterlogged = water != 0 } };
                states[count + 1] = .{ .state = hanging, .info = .{ .wood = @intCast(w), .kind = .wall_hanging, .turn = @backingInt(direction), .attached = false, .waterlogged = water != 0 } };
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
    std.sort.insertion(f64, xs[0..edges], {}, std.sort.asc(f64));
    std.sort.insertion(f64, zs[0..edges], {}, std.sort.asc(f64));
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

/// What signs send clients of themselves, at most: registered before terrain sizes what it reads,
/// which is earlier than the sign plugin itself can come, as it sends through block changes.
pub const SignEntities = struct {
    pub const id = "minecraft:sign_entities";
    pub const Configuration = struct {};
    pub const Dependencies = struct { blocks: *Blocks };

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*SignEntities {
        const self = try allocator.create(SignEntities);
        self.* = .{};
        for ([_][]const u8{ "minecraft:sign", "minecraft:hanging_sign" }) |name| try deps.blocks.registerEntityData(name, sign_text.data_max);
        return self;
    }
};

pub const Signs = struct {
    pub const id = "minecraft:signs";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        actions: *BlockActions,
        world_blocks: *WorldBlocks,
        players: *Players,
        player_states: *PlayerStates,
        loot: *BlockLoot,
        input: *Input,
        blocks: *BlockChanges,
        held_items: *HeldItems,
        items: *Items,
        attributes: *EquipmentAttributes,
        commands: *commands.Commands,
    };

    /// SignBlockEntity.playerWhoMayEdit, kept by player: a vanilla client edits one sign at a
    /// time, and sends its text when the editor closes.
    const Editor = struct { generation: u32, world: u32, position: chunks.Position };

    /// What a sign item, honeycomb, ink or dye does to a sign: SignApplicator.
    const Applicator = union(enum) { dye: sign_text.Color, glow, ink, wax };

    deps: Dependencies,
    layout: Layout,
    effects: Effects,
    air: u16,
    water: u16,
    /// Level.threadSafeRandom, which seeds the sounds signs make.
    sound_seeds: std.Random.DefaultPrng,
    editors: []?Editor,
    /// How many editors are open, so that no tick looks at them while none are.
    open: usize = 0,
    /// The dyes in DyeColor order, then glow ink, ink and honeycomb.
    applicators: [16 + 3]u32,
    hanging_items: [woods.len]u32,
    /// Scratch for one sign at a time: what it holds, its lines as typed, and what it is sent as.
    frames: []nbt.Frame,
    stored: []u8,
    lines: *[4][sign_text.line_max]u8,
    encoded: *[sign_text.data_max]u8,
    stripped: *[sign_text.typed_max * 3]u8,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Signs {
        const self = try allocator.create(Signs);
        self.* = .{
            .deps = deps,
            .layout = try .init(allocator),
            .effects = try .init(allocator, deps.players),
            .air = @intCast(game_data.registry.blockStateId("minecraft:air").?),
            .water = @intCast(game_data.registry.blockStateId("minecraft:water[level=0]").?),
            .sound_seeds = .init(0x7369676e),
            .editors = try allocator.alloc(?Editor, deps.players.records.len),
            .applicators = undefined,
            .hanging_items = undefined,
            .frames = try allocator.alloc(nbt.Frame, sign_text.frames_max),
            .stored = try allocator.alloc(u8, sign_text.data_max),
            .lines = try allocator.create([4][sign_text.line_max]u8),
            .encoded = try allocator.create([sign_text.data_max]u8),
            .stripped = try allocator.create([sign_text.typed_max * 3]u8),
        };
        @memset(self.editors, null);
        var name: [64]u8 = undefined;
        for (self.applicators[0..16], 0..) |*item, colour| {
            const dye = try std.fmt.bufPrint(&name, "minecraft:{s}_dye", .{@tagName(@as(sign_text.Color, @fromBackingInt(@intCast(colour))))});
            item.* = @intCast(game_data.registry.itemId(dye) orelse return error.UnknownItem);
        }
        for (self.applicators[16..], [_][]const u8{ "minecraft:glow_ink_sac", "minecraft:ink_sac", "minecraft:honeycomb" }) |*item, applicator|
            item.* = @intCast(game_data.registry.itemId(applicator) orelse return error.UnknownItem);
        for (&self.hanging_items, woods) |*item, wood|
            item.* = @intCast(game_data.registry.itemId(try std.fmt.bufPrint(&name, "minecraft:{s}_hanging_sign", .{wood})) orelse return error.UnknownItem);
        var runs: [8][2]u16 = undefined;
        for (self.layout.runs(&runs)) |run| {
            try deps.actions.register(BlockActions.Handler.init(self, run[0], run[1], apply));
            for (run[0]..run[1] + 1) |state| {
                // Wall hanging signs never lose their hold.
                if (self.layout.info(@intCast(state)).?.kind == .wall_hanging) continue;
                try deps.world_blocks.on(.shape, &.{@intCast(state)}, .init(Signs, self, shape));
            }
        }
        try deps.input.on(.sign_update, self, .{ onUpdate, onUpdateSlot });
        return self;
    }

    fn apply(self: *Signs, request: BlockActions.Request) !BlockActions.Result {
        return switch (request.action) {
            .place => self.place(request),
            .use => self.use(request),
            .remove => .pass,
        };
    }

    /// SignBlockEntity.tick: an editor goes when its player is gone from the sign's world, or
    /// too far to reach it, Player.canInteractWithBlock with four blocks more.
    pub fn tick(self: *Signs) !void {
        if (self.open == 0) return;
        for (self.editors, 0..) |slot, index| {
            const editor = slot orelse continue;
            const player = &self.deps.players.records[index];
            if (!present(player, editor) or !try self.reaches(player, editor.position, 4)) self.close(index);
        }
    }

    fn close(self: *Signs, index: usize) void {
        assert(self.editors[index] != null);
        self.editors[index] = null;
        self.open -= 1;
    }

    fn present(player: *const Players.Player, editor: Editor) bool {
        const handle = player.handle orelse return false;
        return handle.generation == editor.generation and player.inPlay() and player.world == editor.world;
    }

    /// Player.canInteractWithBlock: the block's box nearer the eyes than the reach and `more`.
    fn reaches(self: *Signs, player: *const Players.Player, position: chunks.Position, more: f64) !bool {
        const creative = self.deps.player_states.of(player).gamemode == .creative;
        // Player.blockInteractionRange, with creative's half block more.
        const reach = try self.deps.attributes.value(player.handle.?.index, "minecraft:block_interaction_range") + @as(f64, if (creative) 0.5 else 0) + more;
        const eye: [3]f64 = .{ player.position.x, player.position.y + @as(f64, @as(f32, if (player.flags.sneaking) 1.27 else 1.62)), player.position.z };
        const low: [3]f64 = .{ @floatFromInt(position.x), @floatFromInt(position.y), @floatFromInt(position.z) };
        var distance: f64 = 0;
        for (eye, low) |at, start| {
            const outside = @max(start - at, at - (start + 1), 0);
            distance += outside * outside;
        }
        return distance < reach * reach;
    }

    /// Whether another player may edit the sign: otherPlayerIsEditingSign.
    fn otherEditing(self: *Signs, player: *const Players.Player, position: chunks.Position) bool {
        for (self.editors, 0..) |slot, index| {
            const editor = slot orelse continue;
            if (index == player.handle.?.index) continue;
            if (editor.world == player.world and std.meta.eql(editor.position, position)) return true;
        }
        return false;
    }

    /// SignBlock.openTextEdit: the player may edit the sign, which no other may then, and is sent
    /// the block before the editor opens on it.
    fn openEditor(self: *Signs, player: *const Players.Player, position: chunks.Position, front: bool) !void {
        const handle = player.handle.?;
        for (self.editors, 0..) |slot, index| if (slot) |editor| {
            if (editor.world == player.world and std.meta.eql(editor.position, position)) self.close(index);
        };
        if (self.editors[handle.index] == null) self.open += 1;
        self.editors[handle.index] = .{ .generation = handle.generation, .world = player.world, .position = position };
        try self.deps.blocks.sendNow(&.{.{ .player = player, .position = position }});
        self.deps.players.deps.packets.sendPacket(.{ writeOpenEditor, writeOpenEditorSlot }, player.protocol, handle, .{ position, front }, 16) catch |err| switch (err) {
            error.Closed => return,
            else => return err,
        };
    }

    fn writeOpenEditor(packet: wire_1_21_5.play.toClient.packet_open_sign_editor.Writer, position: chunks.Position, front: bool) ![]u8 {
        return (try (try packet.pos(.{ .x = position.x, .y = @intCast(position.y), .z = position.z })).isFrontText(front)).finish();
    }

    /// From 26.3 the side is a SignTextSlot: back 0, front 1.
    fn writeOpenEditorSlot(packet: wire_26_3.play.toClient.packet_open_sign_editor.Writer, position: chunks.Position, front: bool) ![]u8 {
        return (try (try packet.pos(.{ .x = position.x, .y = @intCast(position.y), .z = position.z })).slot(@intFromBool(front))).finish();
    }

    /// The sign at a position as it was last sent clients, blank where it was never written.
    /// Its lines borrow the plugin's scratch until the next read.
    fn readSign(self: *Signs, world: u32, position: chunks.Position) !sign_text.Sign {
        var values: [1]?[]const u8 = undefined;
        var complete: [1]bool = undefined;
        var output: chunks.Chunks.DataRead = .{ .bytes = self.stored, .values = &values, .complete = &complete };
        try self.deps.world_blocks.data(world, &.{position}, &output);
        assert(complete[0]);
        return sign_text.Sign.decode(values[0] orelse return .{}, self.frames);
    }

    fn writeSign(self: *Signs, world: u32, position: chunks.Position, sign: *const sign_text.Sign) !void {
        const bytes = try sign.encode(self.encoded);
        try self.deps.world_blocks.setData(world, &.{.{ .position = position, .bytes = bytes }});
    }

    /// SignBlockEntity.isFacingFrontText: the player on the side the sign faces, by the centre of
    /// its hitbox.
    fn facesFront(value: Info, position: chunks.Position, player: *const Players.Player) bool {
        const centre: [2]f64 = if (value.kind == .wall) centre: {
            const step_of = value.facing().step();
            break :centre .{ 0.5 - 0.4375 * @as(f64, @floatFromInt(step_of[0])), 0.5 - 0.4375 * @as(f64, @floatFromInt(step_of[2])) };
        } else .{ 0.5, 0.5 };
        const dx = player.position.x - (@as(f64, @floatFromInt(position.x)) + centre[0]);
        const dz = player.position.z - (@as(f64, @floatFromInt(position.z)) + centre[1]);
        const angle = @as(f32, @floatCast(mth.atan2(dz, dx) * 57.2957763671875)) - 90;
        return @abs(mth.degreesDifference(yawOf(value), angle)) <= 90;
    }

    /// SignBlock.getYRotationDegrees.
    fn yawOf(value: Info) f32 {
        return switch (value.kind) {
            .standing, .ceiling => rotation: {
                const degrees = @as(f32, @floatFromInt(value.turn)) * 22.5;
                break :rotation if (degrees >= 180) degrees - 360 else degrees;
            },
            .wall, .wall_hanging => @as(f32, @floatFromInt(value.facing().horizontalIndex())) * 90,
        };
    }

    fn applicatorOf(self: *Signs, held: ?inventories.Stack) !?Applicator {
        const stack = held orelse return null;
        const kind = try self.deps.items.kind(stack);
        for (self.applicators, 0..) |item, index| if (item == kind) return switch (index) {
            0...15 => .{ .dye = @fromBackingInt(@intCast(index)) },
            16 => .glow,
            17 => .ink,
            18 => .wax,
            else => unreachable,
        };
        return null;
    }

    fn holdsHangingSign(self: *Signs, held: ?inventories.Stack) !bool {
        const stack = held orelse return false;
        const kind = try self.deps.items.kind(stack);
        return std.mem.indexOfScalar(u32, &self.hanging_items, kind) != null;
    }

    /// SignBlock.useItemOn, then useWithoutItem for the main hand, which ServerPlayerGameMode
    /// tries when the item gives way.
    fn use(self: *Signs, request: BlockActions.Request) !BlockActions.Result {
        const hit = request.hit orelse return .pass;
        const player = request.player;
        const gamemode = self.deps.player_states.of(player).gamemode;
        // A spectator opens what has a menu, and a sign has none.
        if (gamemode == .spectator) return .pass;
        const may_build = gamemode == .survival or gamemode == .creative;
        const world = player.world;
        const position = request.position;
        const value = self.layout.info(request.state).?;
        var sign = try self.readSign(world, position);
        const front = facesFront(value, position, player);
        // CeilingHangingSignBlock and WallHangingSignBlock: a hanging sign held under one, or to
        // its side, hangs from it, unless the sign runs commands.
        if (value.kind.hanging() and try self.holdsHangingSign(request.held)) {
            const face: Direction = @fromBackingInt(@intCast(@as(u3, @intCast(hit.face))));
            const chains = if (value.kind == .ceiling) face == .down else face.axis() != value.facing().axis();
            if (chains and !(sign.waxed and sign.side(front).runsCommands())) return .pass;
        }
        if (try self.applicatorOf(request.held)) |applied| if (may_build and !sign.waxed and !self.otherEditing(player, position)) {
            if (try self.applyTo(&sign, front, applied, world, position)) {
                _ = try self.runCommands(&sign, front, player);
                try self.deps.held_items.consume(player, if (hit.hand == 0) .main else .off);
                return .applied;
            }
        };
        if (hit.hand != 0) return .pass;
        const ran = try self.runCommands(&sign, front, player);
        if (sign.waxed) {
            const sound = if (value.kind.hanging()) "minecraft:block.hanging_sign.waxed_interact_fail" else "minecraft:block.sign.waxed_interact_fail";
            self.effects.blockSound(world, position, sound, .blocks, 1, 1, @bitCast(self.sound_seeds.next()), null);
            return .applied;
        }
        if (ran) return .applied;
        if (!self.otherEditing(player, position) and may_build and sign.side(front).editable()) {
            try self.openEditor(player, position, front);
            return .applied;
        }
        return .pass;
    }

    /// SignApplicator.canApplyToSign and tryApplyToSign: whether the sign changed, as it is then
    /// stored and heard.
    fn applyTo(self: *Signs, sign: *sign_text.Sign, front: bool, applied: Applicator, world: u32, position: chunks.Position) !bool {
        const side = sign.side(front);
        // Honeycomb waxes a blank sign, and the others want something written.
        if (applied != .wax and !side.hasMessage()) return false;
        const sound: ?[]const u8 = switch (applied) {
            .dye => |colour| dye: {
                if (side.color == colour) return false;
                side.color = colour;
                break :dye "minecraft:item.dye.use";
            },
            .glow => glow: {
                if (side.glowing) return false;
                side.glowing = true;
                break :glow "minecraft:item.glow_ink_sac.use";
            },
            .ink => ink: {
                if (!side.glowing) return false;
                side.glowing = false;
                break :ink "minecraft:item.ink_sac.use";
            },
            .wax => wax: {
                if (sign.waxed) return false;
                sign.waxed = true;
                break :wax null;
            },
        };
        try self.writeSign(world, position, sign);
        if (sound) |name| {
            self.effects.blockSound(world, position, name, .blocks, 1, 1, @bitCast(self.sound_seeds.next()), null);
        } else {
            self.effects.worldEvent(world, position, 3003, 0);
        }
        return true;
    }

    /// SignBlockEntity.executeClickCommandsIfPresent: each line's command, as the player sent it,
    /// with what it answers heard by no one. Whether any ran.
    fn runCommands(self: *Signs, sign: *const sign_text.Sign, front: bool, player: *const Players.Player) !bool {
        const side = if (front) &sign.front else &sign.back;
        var ran = false;
        for (side.lines) |line| {
            const command = try line.clickCommand(self.frames) orelse continue;
            // Commands.performPrefixedCommand.
            const input = if (std.mem.startsWith(u8, command, "/")) command[1..] else command;
            try self.deps.commands.execute(.{ .sender = player.uuid, .output = commands.Reply.init(self, discard) }, input);
            ran = true;
        }
        return ran;
    }

    fn discard(_: *Signs, _: []const u8) void {}

    /// ServerGamePacketListenerImpl.handleSignUpdate and SignBlockEntity.updateSignText: the
    /// player the sign waits on writes each line as a literal in the style the line had, its
    /// formatting codes stripped.
    fn onUpdate(self: *Signs, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_sign_update.Reader) !void {
        const location, const a = body.pos() catch return error.InvalidPacket;
        const front, const b = a.isFrontText() catch return error.InvalidPacket;
        const first, const c = b.lines() catch return error.InvalidPacket;
        const second, const d = c.lines2() catch return error.InvalidPacket;
        const third, const e = d.lines3() catch return error.InvalidPacket;
        const fourth, const done = e.lines4() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        try self.update(handle, .{ .x = location.x, .y = location.y, .z = location.z }, front, .{ first, second, third, fourth });
    }

    /// From 26.3 the side comes last, a SignTextSlot, whose ids past the two read as the back.
    fn onUpdateSlot(self: *Signs, handle: sessions.Handle, body: wire_26_3.play.toServer.packet_sign_update.Reader) !void {
        const location, const a = body.pos() catch return error.InvalidPacket;
        const first, const b = a.lines() catch return error.InvalidPacket;
        const second, const c = b.lines2() catch return error.InvalidPacket;
        const third, const d = c.lines3() catch return error.InvalidPacket;
        const fourth, const e = d.lines4() catch return error.InvalidPacket;
        const slot, const done = e.slot() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        try self.update(handle, .{ .x = location.x, .y = location.y, .z = location.z }, slot == 1, .{ first, second, third, fourth });
    }

    fn update(self: *Signs, handle: sessions.Handle, position: chunks.Position, front: bool, typed: [4][]const u8) !void {
        // FriendlyByteBuf.readUtf(384).
        for (typed) |line| if (!sign_text.typed(line)) return error.InvalidPacket;
        const player = &self.deps.players.records[handle.index];
        if (!player.inPlay()) return;
        // Only the sign the player may edit, which the tick keeps within reach, and so loaded:
        // Level.hasChunkAt holds.
        const editor = self.editors[handle.index] orelse return;
        if (editor.world != player.world or !std.meta.eql(editor.position, position)) return;
        if (self.layout.info((try self.deps.world_blocks.read(1, player.world, .{position}))[0]) == null) return;
        var sign = try self.readSign(player.world, position);
        if (sign.waxed) return;
        const side = sign.side(front);
        for (&side.lines, typed, self.lines) |*line, text, *output| {
            line.* = try sign_text.literal(line.*, sign_text.stripFormatting(text, self.stripped), output, self.frames);
        }
        self.close(handle.index);
        try self.writeSign(player.world, position, &sign);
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
        const face: Direction = @fromBackingInt(@intCast(@as(u3, @intCast(hit.face))));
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
        // SignItem.updateCustomBlockEntityTag: the one who placed it writes its front.
        try self.openEditor(request.player, position, true);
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
            candidate.turn = @backingInt(direction.opposite());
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
        if (@backingInt(reaction.direction) != @backingInt(holding)) return;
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
