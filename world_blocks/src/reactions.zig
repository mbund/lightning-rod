//! What blocks do as blocks change: they are told that they were placed or removed, that a
//! neighbour changed, and of the shape a neighbour took. Updates go on a stack in vanilla's order
//! (CollectingNeighborUpdater): one set off by another runs before that one goes on, and those set
//! off together run in the order they were.

const std = @import("std");
const chunks = @import("chunks");
const Reserved = @import("lightning_rod").system.Reserved;

const assert = std.debug.assert;

/// Vanilla's flags of setBlock, by their bits.
pub const Flags = packed struct(u16) {
    neighbours: bool = true,
    clients: bool = true,
    invisible: bool = false,
    immediate: bool = false,
    /// Neighbours are not told of its shape.
    known_shape: bool = false,
    suppress_drops: bool = false,
    moved: bool = false,
    skip_wire_shape: bool = false,
    skip_block_entity: bool = false,
    /// It is not told that it was placed.
    skip_placed: bool = false,
    _: u6 = 0,

    /// Nothing is told of it.
    pub const quiet: Flags = .{ .neighbours = false, .known_shape = true, .skip_placed = true };
};

pub const Direction = enum(u8) {
    down,
    up,
    north,
    south,
    west,
    east,
    none,

    pub fn opposite(self: Direction) Direction {
        return switch (self) {
            .down => .up,
            .up => .down,
            .north => .south,
            .south => .north,
            .west => .east,
            .east => .west,
            .none => .none,
        };
    }

    pub fn from(self: Direction, position: chunks.Position) chunks.Position {
        return switch (self) {
            .down => .{ .x = position.x, .y = position.y - 1, .z = position.z },
            .up => .{ .x = position.x, .y = position.y + 1, .z = position.z },
            .north => .{ .x = position.x, .y = position.y, .z = position.z - 1 },
            .south => .{ .x = position.x, .y = position.y, .z = position.z + 1 },
            .west => .{ .x = position.x - 1, .y = position.y, .z = position.z },
            .east => .{ .x = position.x + 1, .y = position.y, .z = position.z },
            .none => position,
        };
    }
};

/// NeighborUpdater.UPDATE_ORDER and BlockBehaviour.UPDATE_SHAPE_ORDER.
pub const neighbour_order = [_]Direction{ .west, .east, .down, .up, .north, .south };
pub const shape_order = [_]Direction{ .west, .east, .north, .south, .down, .up };

pub const Kind = enum(u3) {
    /// It was placed. `other` is the state that was there.
    placed,
    /// Another block took its place, which is `other`. Asked of what was there.
    removed,
    /// A neighbour changed, of the block `other`.
    neighbour,
    /// The neighbour towards `direction` is now of the state `other`.
    shape,
    /// Another block took its place, which is `other`, so its block entity goes: LevelChunk
    /// removeBlockEntity, and before it BlockEntity.preRemoveSideEffects unless the set skips
    /// block entities. Asked of what was there, before `removed`.
    block_entity_removed,
};

/// What a block is told.
pub const Reaction = struct {
    world: u32,
    position: chunks.Position,
    state: u16,
    other: u16,
    direction: Direction = .none,
    flags: Flags = .{},
    /// How often shapes may still follow from this.
    limit: u16 = 0,
};

pub const Handler = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, Reaction) anyerror!void,

    pub fn init(comptime Context: type, context: *Context, comptime run: fn (*Context, Reaction) anyerror!void) Handler {
        const Adapter = struct {
            fn call(raw: *anyopaque, reaction: Reaction) anyerror!void {
                return run(@ptrCast(@alignCast(raw)), reaction);
            }
        };
        return .{ .context = context, .run = Adapter.call };
    }
};

/// Who is told what, by state. A state's handlers of a kind are told in the order they registered.
pub const Handlers = struct {
    /// Handlers a state may have of a kind, and different lists of them there may be.
    const per_state = 4;
    const List = struct { handlers: [per_state]Handler = undefined, count: u8 = 0 };

    /// By kind and state, the list, which is empty at 0.
    lists_of: [std.enums.values(Kind).len][]u8,
    lists: std.ArrayList(List),

    pub fn init(allocator: std.mem.Allocator, states: usize) !Handlers {
        var self: Handlers = .{ .lists_of = undefined, .lists = try .initCapacity(allocator, 256) };
        for (&self.lists_of) |*lists| {
            lists.* = try allocator.alloc(u8, states);
            @memset(lists.*, 0);
        }
        self.lists.appendAssumeCapacity(.{});
        return self;
    }

    pub fn add(self: *Handlers, kind: Kind, state: u16, handler: Handler) !void {
        const of = &self.lists_of[@backingInt(kind)][state];
        var list = self.lists.items[of.*];
        if (list.count == per_state) return error.HandlerCapacity;
        list.handlers[list.count] = handler;
        list.count += 1;
        of.* = for (self.lists.items, 0..) |*known, at| {
            if (known.count == list.count and same(known.handlers[0..list.count], list.handlers[0..list.count])) break @intCast(at);
        } else added: {
            if (self.lists.items.len == self.lists.capacity) return error.HandlerCapacity;
            self.lists.appendAssumeCapacity(list);
            break :added @intCast(self.lists.items.len - 1);
        };
    }

    fn same(a: []const Handler, b: []const Handler) bool {
        for (a, b) |one, other| if (one.context != other.context or one.run != other.run) return false;
        return true;
    }

    /// Whether any is told, a byte read.
    pub fn any(self: *const Handlers, kind: Kind, state: u16) bool {
        const lists = self.lists_of[@backingInt(kind)];
        return state < lists.len and lists[state] != 0;
    }

    pub fn tell(self: *const Handlers, kind: Kind, reaction: Reaction) !void {
        if (!self.any(kind, reaction.state)) return;
        const list = &self.lists.items[self.lists_of[@backingInt(kind)][reaction.state]];
        for (list.handlers[0..list.count]) |handler| try handler.run(handler.context, reaction);
    }
};

/// Updates waiting, the first on top. What is added while one runs waits in a layer of its own, and
/// goes on top in its order once that one stops to let it.
pub const Updates = struct {
    pub const Update = extern struct {
        x: i32,
        y: i32,
        z: i32,
        world: u32,
        /// Neighbours: the block that changed. A shape: the state that took it.
        other: u16,
        flags: u16 = 0,
        limit: u16 = 0,
        kind: enum(u8) { neighbours, neighbour, shape },
        /// Neighbours: how many it told. A shape: where what took it is.
        at: u8 = 0,
        /// Neighbours: one not told.
        skip: Direction = .none,
    };

    /// The stack from the front, the layer from the back.
    entries: []Update,
    stack: usize = 0,
    layer: usize = 0,
    /// Added since the first, which is what vanilla bounds.
    count: usize = 0,
    /// Those past the bound, which are not run, as in vanilla.
    skipped: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, most: usize) !Updates {
        comptime assert(@sizeOf(Update) <= 32);
        // A stack and a layer, each written before it is read, so the bound costs nothing until used.
        return .{ .entries = try Reserved(Update).places(allocator, most) };
    }

    /// Whether it is the first, so that whoever adds it runs what comes of it.
    pub fn add(self: *Updates, update: Update) bool {
        const first = self.count == 0;
        self.count += 1;
        if (self.count > self.entries.len) {
            self.skipped += 1;
            return first;
        }
        assert(self.stack + self.layer < self.entries.len);
        if (first) {
            self.entries[0] = update;
            self.stack = 1;
        } else {
            self.layer += 1;
            self.entries[self.entries.len - self.layer] = update;
        }
        return first;
    }

    /// What is run next, until there is none. What ran before it is done if it added nothing.
    pub fn top(self: *Updates) ?*Update {
        while (self.layer > 0) {
            // The last added is nearest the stack and goes on first, so the first ends on top.
            const last = self.entries[self.entries.len - self.layer];
            self.layer -= 1;
            self.entries[self.stack] = last;
            self.stack += 1;
        }
        return if (self.stack > 0) &self.entries[self.stack - 1] else null;
    }

    pub fn pop(self: *Updates) void {
        self.stack -= 1;
    }

    pub fn clear(self: *Updates) void {
        self.stack = 0;
        self.layer = 0;
        self.count = 0;
    }
};
