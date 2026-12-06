const std = @import("std");
const chunks = @import("chunks");
const base = @import("world_blocks_test.zig");
const reactions = @import("reactions.zig");
const WorldBlocks = @import("world_blocks.zig").WorldBlocks;
const Edit = @import("world_blocks.zig").Edit;

const testing = std.testing;
const Position = chunks.Position;
const Direction = reactions.Direction;
const Flags = reactions.Flags;
const kinds = std.enums.values(Kind).len;
const Reaction = reactions.Reaction;
const Kind = reactions.Kind;

/// The states of the test, two a block. Those below `told` have handlers, the last few none.
const held = 10;
const told = 8;

const Call = struct { handler: u8, kind: Kind, reaction: Reaction };

/// What a handler does, by how many were told before it alone, so both worlds do the same.
const Action = union(enum) {
    none,
    set: struct { offset: [3]i32, state: u16, second: ?u16, flags: Flags, limit: u16 },
    neighbours: struct { skip: Direction },
    neighbour,
    shape: struct { state: u16, limit: u16 },

    fn of(seed: u64, calls: usize) Action {
        var prng: std.Random.DefaultPrng = .init(seed *% 7919 +% calls);
        const random = prng.random();
        if (calls > 600) return .none;
        return switch (random.uintLessThan(u8, 12)) {
            0...6 => .none,
            7, 8 => .{ .set = .{
                .offset = .{ random.intRangeAtMost(i32, -1, 1), random.intRangeAtMost(i32, -1, 1), random.intRangeAtMost(i32, -1, 1) },
                .state = random.uintLessThan(u16, held),
                .second = if (random.boolean()) random.uintLessThan(u16, held) else null,
                .flags = .{ .neighbours = random.uintLessThan(u8, 4) != 0, .known_shape = random.uintLessThan(u8, 4) == 0, .skip_placed = random.uintLessThan(u8, 4) == 0, .moved = random.uintLessThan(u8, 6) == 0, .suppress_drops = random.boolean() },
                .limit = random.uintLessThan(u16, 3),
            } },
            9 => .{ .neighbours = .{ .skip = @fromBackingInt(random.uintLessThan(u8, 7)) } },
            10 => .neighbour,
            else => .{ .shape = .{ .state = random.uintLessThan(u16, held), .limit = random.uintLessThan(u16, 4) } },
        };
    }
};

/// Level.setBlock, LevelChunk.setBlockState and CollectingNeighborUpdater, line by line.
const Level = struct {
    const Update = union(enum) {
        shape: struct { direction: Direction, state: u16, position: Position, flags: Flags, limit: u16 },
        simple: struct { position: Position, block: u16 },
        multi: struct { source: Position, block: u16, skip: ?Direction, index: usize },
    };

    allocator: std.mem.Allocator,
    states: std.AutoHashMapUnmanaged(Position, u16) = .empty,
    stack: std.ArrayList(*Update) = .empty,
    added_this_layer: std.ArrayList(*Update) = .empty,
    count: usize = 0,
    max: usize,
    seed: u64,
    calls: std.ArrayList(Call) = .empty,
    too_many: bool = false,

    fn get(self: *Level, position: Position) u16 {
        return self.states.get(position) orelse base.Source.stateAt(chunks.sectionAt(0, position), chunks.localIndex(position));
    }

    fn valid(position: Position) bool {
        return position.y >= -16 and position.y < 32;
    }

    fn setBlock(self: *Level, position: Position, state: u16, flags: Flags, limit: u16) anyerror!void {
        if (!valid(position)) return;
        const old = try self.setBlockState(position, state, flags, limit) orelse return;
        if (self.get(position) != state) return;
        if (flags.neighbours) try self.updateNeighborsAt(position, old / 2, null);
        if (!flags.known_shape and limit > 0) {
            var i = flags;
            i.neighbours = false;
            i.suppress_drops = false;
            for ([_]Direction{ .west, .east, .north, .south, .down, .up }) |direction| {
                try self.addAndRun(.{ .shape = .{ .direction = direction.opposite(), .state = state, .position = direction.from(position), .flags = i, .limit = limit - 1 } });
            }
        }
    }

    fn setBlockState(self: *Level, position: Position, state: u16, flags: Flags, limit: u16) anyerror!?u16 {
        const old = self.get(position);
        if (old == state) return null;
        try self.states.put(self.allocator, position, state);
        if (old / 2 != state / 2) try self.handle(.block_entity_removed, .{ .world = 0, .position = position, .state = old, .other = state, .flags = flags, .limit = limit });
        if (old / 2 != state / 2 and (flags.neighbours or flags.moved)) try self.handle(.removed, .{ .world = 0, .position = position, .state = old, .other = state, .flags = flags, .limit = limit });
        if (self.get(position) / 2 != state / 2) return null;
        if (!flags.skip_placed) try self.handle(.placed, .{ .world = 0, .position = position, .state = state, .other = old, .flags = flags, .limit = limit });
        return old;
    }

    fn updateNeighborsAt(self: *Level, position: Position, block: u16, skip: ?Direction) anyerror!void {
        try self.addAndRun(.{ .multi = .{ .source = position, .block = block, .skip = skip, .index = if (skip == .west) 1 else 0 } });
    }

    fn addAndRun(self: *Level, update: Update) anyerror!void {
        const running = self.count > 0;
        const full = self.count >= self.max;
        self.count += 1;
        if (!full) {
            const made = try self.allocator.create(Update);
            made.* = update;
            if (running) try self.added_this_layer.append(self.allocator, made) else try self.stack.append(self.allocator, made);
        } else self.too_many = true;
        if (!running) try self.runUpdates();
    }

    fn runUpdates(self: *Level) anyerror!void {
        while (self.stack.items.len > 0 or self.added_this_layer.items.len > 0) {
            var i = self.added_this_layer.items.len;
            while (i > 0) : (i -= 1) try self.stack.append(self.allocator, self.added_this_layer.items[i - 1]);
            self.added_this_layer.clearRetainingCapacity();
            const update = self.stack.items[self.stack.items.len - 1];
            while (self.added_this_layer.items.len == 0) {
                if (!try self.runNext(update)) {
                    _ = self.stack.pop();
                    break;
                }
            }
        }
        self.count = 0;
    }

    fn runNext(self: *Level, update: *Update) anyerror!bool {
        switch (update.*) {
            .shape => |shape| {
                try self.executeUpdate(.shape, shape.position, shape.state, shape.direction, shape.flags, shape.limit);
                return false;
            },
            .simple => |simple| {
                try self.executeUpdate(.neighbour, simple.position, simple.block, .none, .{}, 0);
                return false;
            },
            .multi => |*multi| {
                const order = [_]Direction{ .west, .east, .down, .up, .north, .south };
                const direction = order[multi.index];
                multi.index += 1;
                try self.executeUpdate(.neighbour, direction.from(multi.source), multi.block, .none, .{}, 0);
                if (multi.index < 6 and order[multi.index] == multi.skip) multi.index += 1;
                return multi.index < 6;
            },
        }
    }

    fn executeUpdate(self: *Level, kind: Kind, position: Position, other: u16, direction: Direction, flags: Flags, limit: u16) anyerror!void {
        if (!valid(position)) return;
        try self.handle(kind, .{ .world = 0, .position = position, .state = self.get(position), .other = other, .direction = direction, .flags = flags, .limit = limit });
    }

    /// The handlers the test registers, in their order.
    fn handle(self: *Level, kind: Kind, reaction: Reaction) anyerror!void {
        if (reaction.state >= told) return;
        for (0..if (reaction.state % 2 == 0) @as(u8, 2) else 1) |number| try self.handler(@intCast(number), kind, reaction);
    }

    fn handler(self: *Level, number: u8, kind: Kind, reaction: Reaction) anyerror!void {
        const calls = self.calls.items.len;
        try self.calls.append(self.allocator, .{ .handler = number, .kind = kind, .reaction = reaction });
        const position = reaction.position;
        switch (Action.of(self.seed, calls)) {
            .none => {},
            .set => |given| {
                const at: Position = .{ .x = position.x + given.offset[0], .y = position.y + given.offset[1], .z = position.z + given.offset[2] };
                try self.setBlock(at, given.state, given.flags, given.limit);
                if (given.second) |second| try self.setBlock(Direction.up.from(at), second, given.flags, given.limit);
            },
            .neighbours => |given| try self.updateNeighborsAt(position, 77, if (given.skip == .none) null else given.skip),
            .neighbour => try self.addAndRun(.{ .simple = .{ .position = Direction.east.from(position), .block = 78 } }),
            .shape => |given| try self.addAndRun(.{ .shape = .{ .direction = .west, .state = given.state, .position = Direction.south.from(position), .flags = .{}, .limit = given.limit } }),
        }
    }
};

/// The same handlers, over the blocks in memory.
const Told = struct {
    allocator: std.mem.Allocator,
    blocks: *WorldBlocks,
    seed: u64 = 0,
    calls: std.ArrayList(Call) = .empty,
    registered: [2][kinds]Registered = undefined,

    const Registered = struct {
        owner: *Told,
        number: u8,
        kind: Kind,

        fn run(self: *Registered, reaction: Reaction) !void {
            const owner = self.owner;
            const calls = owner.calls.items.len;
            try owner.calls.append(owner.allocator, .{ .handler = self.number, .kind = self.kind, .reaction = reaction });
            const position = reaction.position;
            const blocks = owner.blocks;
            switch (Action.of(owner.seed, calls)) {
                .none => {},
                .set => |given| {
                    const at: Position = .{ .x = position.x + given.offset[0], .y = position.y + given.offset[1], .z = position.z + given.offset[2] };
                    const edits = [_]Edit{ .{ .position = at, .state = given.state }, .{ .position = Direction.up.from(at), .state = given.second orelse 0 } };
                    try blocks.setLimited(0, edits[0..if (given.second == null) 1 else 2], given.flags, given.limit);
                },
                .neighbours => |given| try blocks.updateNeighbours(0, position, 77, given.skip),
                .neighbour => try blocks.updateNeighbour(0, Direction.east.from(position), 78),
                .shape => |given| try blocks.updateShape(0, Direction.south.from(position), .west, given.state, .{}, given.limit),
            }
        }
    };

    fn register(self: *Told) !void {
        for (0..2) |number| for (0..kinds) |kind| {
            const registered = &self.registered[number][kind];
            registered.* = .{ .owner = self, .number = @intCast(number), .kind = @fromBackingInt(@intCast(kind)) };
            for (0..told) |state| {
                if (number == 1 and state % 2 != 0) continue;
                try self.blocks.on(registered.kind, &.{@intCast(state)}, .init(Registered, registered, Registered.run));
            }
        };
    }
};

test "blocks are told what Level and CollectingNeighborUpdater tell them, in their order" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    var fixture: base.Fixture = undefined;
    try fixture.init(try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/reactions", .{directory.sub_path}), 8 * 1024 * 1024);
    defer fixture.deinit();
    const allocator = fixture.arena.allocator();
    var blocks: Told = .{ .allocator = allocator, .blocks = fixture.blocks };
    try blocks.register();
    // Half of what is touched is in memory, as it reaches past where the blocks are.
    fixture.domains.simulation.move(0, .{ .world = 0, .x = 0, .z = 0, .radius = 0 });
    for (0..40) |_| {
        try fixture.step();
        try fixture.terrainTurn();
    }
    const edge: i32 = 16 * 3;
    try testing.expect(fixture.blocks.get(0, .{ .x = 0, .y = 0, .z = 0 }) != null);
    var level: Level = .{ .allocator = allocator, .max = fixture.blocks.updates.entries.len, .seed = 0 };
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var told_in_all: usize = 0;
    var longest: usize = 0;
    for (0..1500) |round| {
        // A bound small enough to be passed, in some.
        const bound: usize = if (round % 5 == 0) random.intRangeAtMost(usize, 1, 40) else 4096;
        level.max = bound;
        const entries = fixture.blocks.updates.entries;
        fixture.blocks.updates.entries = entries[0..bound];
        defer fixture.blocks.updates.entries = entries;
        level.seed = round;
        blocks.seed = round;
        level.calls.clearRetainingCapacity();
        blocks.calls.clearRetainingCapacity();
        const x: i32 = if (round % 2 == 0) 0 else edge;
        var edits: [3]Edit = undefined;
        for (&edits) |*edit| edit.* = .{
            .position = .{ .x = x + random.intRangeAtMost(i32, -2, 2), .y = random.intRangeAtMost(i32, -16, -14), .z = random.intRangeAtMost(i32, -2, 2) },
            .state = random.uintLessThan(u16, held),
        };
        const flags: Flags = switch (random.uintLessThan(u8, 8)) {
            0 => .quiet,
            1 => .{ .neighbours = false },
            2 => .{ .known_shape = true },
            else => .{},
        };
        try fixture.blocks.set(0, &edits, flags);
        for (edits) |edit| try level.setBlock(edit.position, edit.state, flags, 512);
        try testing.expectEqual(level.calls.items.len, blocks.calls.items.len);
        for (level.calls.items, blocks.calls.items) |expected, found| try testing.expectEqual(expected, found);
        try testing.expectEqual(@as(usize, 0), fixture.blocks.updates.count + fixture.blocks.depth);
        told_in_all += level.calls.items.len;
        longest = @max(longest, level.calls.items.len);
    }
    // The store hears of it as it is written, not before.
    const first = fixture.blocks.changes.at(fixture.blocks.changes.end - 1).*;
    try testing.expect(fixture.blocks.written.at < fixture.blocks.changes.end and first.old != first.new);
    try fixture.blocks.write();
    var walk = level.states.iterator();
    while (walk.next()) |entry| {
        const position = entry.key_ptr.*;
        try testing.expectEqual(entry.value_ptr.*, (try fixture.blocks.read(1, 0, .{position}))[0]);
        try testing.expectEqual(entry.value_ptr.*, try fixture.reader.getBlock(0, position));
    }
    try testing.expect(told_in_all > 100_000 and longest > 1000 and level.too_many);
}

test "edits past the world are nobody's, however far" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    var fixture: base.Fixture = undefined;
    try fixture.init(try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/edge", .{directory.sub_path}), 8 * 1024 * 1024);
    defer fixture.deinit();
    const ends = [_]i32{ std.math.minInt(i32), -(1 << 27) - 1, 1 << 27, std.math.maxInt(i32) };
    for (ends) |x| for (ends) |z| for ([_]i32{ std.math.minInt(i32), -2, 0, 2, std.math.maxInt(i32) }) |y| {
        try fixture.terrain.setBlocks(.{ .world = 0, .x = x, .y = y, .z = z }, &.{.{ .index = 4095, .state = 1 }});
    };
    try fixture.blocks.set(0, &.{ .{ .position = .{ .x = std.math.maxInt(i32), .y = 0, .z = std.math.minInt(i32) }, .state = 1 }, .{ .position = .{ .x = 0, .y = std.math.maxInt(i32), .z = 0 }, .state = 1 } }, .{});
    try testing.expectEqual(@as(u64, 0), fixture.blocks.changes.end);
    // The last block there is, and the one after.
    try fixture.blocks.set(0, &.{ .{ .position = .{ .x = 29_999_999, .y = 31, .z = -30_000_000 }, .state = 1 }, .{ .position = .{ .x = 30_000_000, .y = 31, .z = 0 }, .state = 1 } }, .{});
    try testing.expectEqual(@as(u64, 1), fixture.blocks.changes.end);
}

/// Sets the block above whenever it is placed, without end.
const Endless = struct {
    blocks: *WorldBlocks,

    fn placed(self: *Endless, reaction: Reaction) !void {
        try self.blocks.set(0, &.{.{ .position = reaction.position, .state = reaction.state ^ 2 }}, .{});
    }
};

test "a handler that sets without end fails instead of using up the stack" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    var fixture: base.Fixture = undefined;
    try fixture.init(try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/endless", .{directory.sub_path}), 8 * 1024 * 1024);
    defer fixture.deinit();
    var endless: Endless = .{ .blocks = fixture.blocks };
    try fixture.blocks.on(.placed, &.{ 4, 6 }, .init(Endless, &endless, Endless.placed));
    try testing.expectError(error.ReactionsTooDeep, fixture.blocks.set(0, &.{.{ .position = .{ .x = 0, .y = 0, .z = 0 }, .state = 4 }}, .{}));
    try testing.expectEqual(@as(usize, 0), fixture.blocks.depth + fixture.blocks.updates.count);
}

const Event = @import("block_events.zig").Event;

/// ServerLevel.runBlockEvents over an ObjectLinkedOpenHashSet, line by line, and the same handlers for
/// both: what one adds, and whether it did anything, go by the event and how many ran before it.
const EventLevel = struct {
    const Seen = struct { event: Event, told: bool };

    allocator: std.mem.Allocator,
    blocks: *WorldBlocks,
    set: std.ArrayList(Event) = .empty,
    expected: std.ArrayList(Seen) = .empty,
    found: std.ArrayList(Seen) = .empty,
    blocked: i32 = 0,
    seed: u64 = 0,

    fn ticksAt(self: *const EventLevel, event: Event) bool {
        return event.position.x != self.blocked;
    }

    fn does(self: *const EventLevel, event: Event, ran: usize) struct { did: bool, added: ?Event } {
        const hash = std.hash.Wyhash.hash(self.seed +% ran, std.mem.asBytes(&[4]i32{ event.position.x, event.position.y, event.a, event.b }));
        var added = event;
        added.position.x = @intCast(hash >> 8 & 3);
        added.b = @intCast(hash >> 16 & 3);
        // What is added again and again ends.
        return .{ .did = hash & 1 == 0, .added = if (hash & 6 == 0 and ran < 200) added else null };
    }

    fn add(self: *EventLevel, event: Event) !void {
        for (self.set.items) |waiting| if (std.meta.eql(waiting, event)) return;
        try self.set.append(self.allocator, event);
    }

    fn run(self: *EventLevel) !void {
        var reschedule: std.ArrayList(Event) = .empty;
        while (self.set.items.len > 0) {
            const event = self.set.orderedRemove(0);
            if (self.ticksAt(event)) {
                const state = (try self.blocks.read(1, 0, .{event.position}))[0];
                if (state / 2 != event.block) continue;
                const done = self.does(event, self.expected.items.len);
                try self.expected.append(self.allocator, .{ .event = event, .told = done.did });
                if (done.added) |added| try self.add(added);
            } else try reschedule.append(self.allocator, event);
        }
        for (reschedule.items) |event| try self.add(event);
    }

    fn ticking(self: *EventLevel, event: Event) !bool {
        return self.ticksAt(event);
    }

    fn handle(self: *EventLevel, event: Event) !bool {
        const done = self.does(event, self.found.items.len);
        try self.found.append(self.allocator, .{ .event = event, .told = false });
        if (done.added) |added| try self.blocks.addEvents(&.{added});
        return done.did;
    }

    fn tell(self: *EventLevel, event: Event) !bool {
        const last = &self.found.items[self.found.items.len - 1];
        try testing.expectEqual(last.event, event);
        last.told = true;
        return true;
    }
};

test "block events run as ServerLevel.runBlockEvents runs them" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    var path: [256]u8 = undefined;
    var fixture: base.Fixture = undefined;
    try fixture.init(try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/events", .{directory.sub_path}), 8 * 1024 * 1024);
    defer fixture.deinit();
    var level: EventLevel = .{ .allocator = fixture.arena.allocator(), .blocks = fixture.blocks };
    for (1..3) |block| try fixture.blocks.onEvent(@intCast(block), .init(EventLevel, &level, EventLevel.handle));
    try testing.expectError(error.DuplicateHandler, fixture.blocks.onEvent(1, .init(EventLevel, &level, EventLevel.handle)));
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    for (0..4) |x| try fixture.blocks.set(0, &.{.{ .position = .{ .x = @intCast(x), .y = 0, .z = 0 }, .state = @intCast(2 + x) }}, .quiet);
    var waited: usize = 0;
    var gone: usize = 0;
    for (0..600) |round| {
        level.seed = round * 31;
        level.blocked = random.intRangeAtMost(i32, -1, 3);
        for (0..random.uintLessThan(usize, 8)) |_| {
            const event: Event = .{ .world = 0, .position = .{ .x = random.intRangeAtMost(i32, 0, 3), .y = 0, .z = 0 }, .block = random.intRangeAtMost(u16, 1, 2), .a = random.uintLessThan(u8, 2), .b = random.uintLessThan(u8, 4) };
            gone += @intFromBool((@as(u16, @intCast(event.position.x)) + 2) / 2 != event.block);
            try fixture.blocks.addEvents(&.{event});
            try level.add(event);
        }
        level.expected.clearRetainingCapacity();
        level.found.clearRetainingCapacity();
        try level.run();
        try fixture.blocks.runEvents(.init(EventLevel, &level, EventLevel.ticking), .init(EventLevel, &level, EventLevel.tell));
        try testing.expectEqual(level.expected.items.len, level.found.items.len);
        for (level.expected.items, level.found.items) |expected, found| try testing.expectEqual(expected, found);
        try testing.expectEqual(level.set.items.len, fixture.blocks.events.count());
        waited += level.set.items.len;
    }
    try testing.expect(waited > 100 and gone > 300);
}
