const std = @import("std");
const IndexSet = @import("lightning_rod").system.IndexSet;

const assert = std.debug.assert;

pub const Index = Grid(8);

pub fn Grid(comptime cell_width: i32) type {
    if (cell_width <= 0) @compileError("Spatial cell width must be positive");
    return struct {
        const Self = @This();
        const width = cell_width;
        pub const Position = struct { world: u32, x: i32, z: i32 };
        const Cell = Position;
        const absent = std.math.maxInt(usize);
        const Node = struct {
            position: ?Position = null,
            previous: ?usize = null,
            next: ?usize = null,
        };

        // Different spatial cells can share a hash bucket. Queries match the exact cell before yielding.
        heads: []usize = &.{},
        nodes: []Node = &.{},
        active: IndexSet = .{ .indices = &.{}, .positions = &.{} },
        revision: u64 = 0,

        pub fn init(allocator: std.mem.Allocator, capacity: usize) !Self {
            if (capacity == 0) return .{};
            const nodes = try allocator.alloc(Node, capacity);
            errdefer allocator.free(nodes);
            @memset(nodes, .{});
            var active = try IndexSet.init(allocator, capacity);
            errdefer active.deinit(allocator);
            const buckets = try std.math.ceilPowerOfTwo(usize, try std.math.mul(usize, capacity, 2));
            const heads = try allocator.alloc(usize, buckets);
            @memset(heads, absent);
            return .{ .nodes = nodes, .active = active, .heads = heads };
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            allocator.free(self.heads);
            if (self.nodes.len != 0) self.active.deinit(allocator);
            allocator.free(self.nodes);
            self.* = undefined;
        }

        pub fn contains(self: *const Self, index: usize) bool {
            assert(index < self.nodes.len);
            return self.nodes[index].position != null;
        }

        fn cell(position: Position) Cell {
            return .{ .world = position.world, .x = @divFloor(position.x, width), .z = @divFloor(position.z, width) };
        }

        fn bucket(self: *const Self, key: Cell) usize {
            assert(self.heads.len > 0 and std.math.isPowerOfTwo(self.heads.len));
            var hash = std.hash.Wyhash.init(0);
            std.hash.autoHash(&hash, key);
            return @intCast(hash.final() & (self.heads.len - 1));
        }

        /// Membership changes update links without moving other nodes.
        pub fn update(self: *Self, index: usize, position: ?Position) void {
            assert(index < self.nodes.len);
            const node = &self.nodes[index];
            if (std.meta.eql(node.position, position)) return;
            self.revision += 1;
            if (node.position) |old| {
                if (position) |next| if (std.meta.eql(cell(old), cell(next))) {
                    node.position = next;
                    return;
                };
                if (node.previous) |previous| {
                    assert(self.nodes[previous].next == index);
                    self.nodes[previous].next = node.next;
                } else {
                    const head = &self.heads[self.bucket(cell(old))];
                    assert(head.* == index);
                    head.* = node.next orelse absent;
                }
                if (node.next) |next| {
                    assert(self.nodes[next].previous == index);
                    self.nodes[next].previous = node.previous;
                }
                self.active.remove(index);
            }
            node.* = .{ .position = position };
            if (position) |next| {
                const head = &self.heads[self.bucket(cell(next))];
                if (head.* != absent) {
                    node.next = head.*;
                    assert(self.nodes[node.next.?].previous == null);
                    self.nodes[node.next.?].previous = index;
                }
                head.* = index;
                self.active.insert(index);
            }
            assert(self.active.contains(index) == (position != null));
        }

        /// Iterators borrow membership until the next update that changes a position.
        pub const Query = struct {
            owner: *const Self,
            revision: u64,
            world: u32,
            minimum: [2]i64,
            maximum: [2]i64,
            low: Cell,
            high: Cell,
            at: Cell,
            selected: Cell = undefined,
            current: ?usize = null,
            exhausted: bool = false,
            scan: bool,
            indices: []const usize = &.{},
            cursor: usize = 0,
            visited: usize = 0,
            buckets: usize = 0,

            pub fn next(self: *Query) ?usize {
                assert(self.owner.revision == self.revision);
                while (true) {
                    const index = if (self.scan) scan: {
                        if (self.cursor == self.indices.len) return null;
                        const index = self.indices[self.cursor];
                        self.cursor += 1;
                        break :scan index;
                    } else bucket: {
                        while (self.current == null) {
                            if (self.exhausted) return null;
                            const head = self.owner.heads[self.owner.bucket(self.at)];
                            self.current = if (head == absent) null else head;
                            self.selected = self.at;
                            self.buckets += 1;
                            if (self.at.z < self.high.z) {
                                self.at.z += 1;
                            } else if (self.at.x < self.high.x) {
                                self.at.x += 1;
                                self.at.z = self.low.z;
                            } else self.exhausted = true;
                        }
                        const index = self.current.?;
                        self.current = self.owner.nodes[index].next;
                        break :bucket index;
                    };
                    self.visited += 1;
                    const position = self.owner.nodes[index].position.?;
                    if (!self.scan and !std.meta.eql(cell(position), self.selected)) continue;
                    if (position.world == self.world and position.x >= self.minimum[0] and position.x <= self.maximum[0] and position.z >= self.minimum[1] and position.z <= self.maximum[1]) return index;
                }
            }
        };

        pub fn query(self: *const Self, center: Position, radius: i32) Query {
            assert(radius >= 0);
            const minimum: [2]i64 = .{ @as(i64, center.x) - radius, @as(i64, center.z) - radius };
            const maximum: [2]i64 = .{ @as(i64, center.x) + radius, @as(i64, center.z) + radius };
            const low = cell(.{ .world = center.world, .x = @intCast(@max(std.math.minInt(i32), minimum[0])), .z = @intCast(@max(std.math.minInt(i32), minimum[1])) });
            const high = cell(.{ .world = center.world, .x = @intCast(@min(std.math.maxInt(i32), maximum[0])), .z = @intCast(@min(std.math.maxInt(i32), maximum[1])) });
            const cells: u64 = @as(u64, @intCast(@as(i64, high.x) - low.x + 1)) * @as(u64, @intCast(@as(i64, high.z) - low.z + 1));
            const scan = cells >= self.active.count;
            return .{ .owner = self, .revision = self.revision, .world = center.world, .minimum = minimum, .maximum = maximum, .low = low, .high = high, .at = low, .scan = scan, .indices = if (scan) self.active.values() else &.{} };
        }

        pub const Window = struct {
            owner: *const Self,
            revision: u64,
            world: u32,
            minimum: [2]i64,
            maximum: [2]i64,
            indices: []const usize,

            pub fn query(self: Window, center: Position, radius: i32) ?Query {
                assert(radius >= 0);
                if (self.owner.revision != self.revision or self.world != center.world) return null;
                const minimum: [2]i64 = .{ @as(i64, center.x) - radius, @as(i64, center.z) - radius };
                const maximum: [2]i64 = .{ @as(i64, center.x) + radius, @as(i64, center.z) + radius };
                for (0..2) |axis| if (minimum[axis] < self.minimum[axis] or maximum[axis] > self.maximum[axis]) return null;
                return .{ .owner = self.owner, .revision = self.revision, .world = center.world, .minimum = minimum, .maximum = maximum, .scan = true, .indices = self.indices, .low = undefined, .high = undefined, .at = undefined };
            }
        };

        /// Members borrow output until it is reused. A position update invalidates the window.
        pub fn window(self: *const Self, center: Position, radius: i32, output: []usize) Window {
            assert(output.len >= self.active.count);
            var selected = self.query(center, radius);
            var count: usize = 0;
            while (selected.next()) |index| {
                assert(count < output.len);
                output[count] = index;
                count += 1;
            }
            return .{ .owner = self, .revision = self.revision, .world = center.world, .minimum = selected.minimum, .maximum = selected.maximum, .indices = output[0..count] };
        }
    };
}

/// Slots by their centers: those of one center together, the centers in the order they first came,
/// each center's slots in the order they came.
pub const Groups = struct {
    const Member = struct { center: Index.Position, slot: usize, rank: u32, first: u32 = 0 };
    members_held: []Member,
    indices: []usize,
    members: usize = 0,
    distinct: usize = 0,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !Groups {
        const members = try allocator.alloc(Member, capacity);
        errdefer allocator.free(members);
        return .{ .members_held = members, .indices = try allocator.alloc(usize, capacity) };
    }

    pub fn deinit(self: *Groups, allocator: std.mem.Allocator) void {
        allocator.free(self.members_held);
        allocator.free(self.indices);
        self.* = undefined;
    }

    pub fn clear(self: *Groups) void {
        self.members = 0;
        self.distinct = 0;
    }

    /// Add each slot once. Equal centers become adjacent in ordered().
    pub fn add(self: *Groups, index: usize, center: Index.Position) void {
        assert(index < self.indices.len and self.members < self.indices.len);
        self.members_held[self.members] = .{ .center = center, .slot = index, .rank = @intCast(self.members) };
        self.members += 1;
    }

    /// The centers, as `ordered` last found them.
    pub fn count(self: *const Groups) usize {
        return self.distinct;
    }

    /// The order borrows this group until its next mutation.
    pub fn ordered(self: *Groups) []const usize {
        const held = self.members_held[0..self.members];
        // Each center's slots together in the order they came, then the centers by their first.
        std.sort.pdq(Member, held, {}, struct {
            fn before(_: void, a: Member, b: Member) bool {
                if (a.center.world != b.center.world) return a.center.world < b.center.world;
                if (a.center.x != b.center.x) return a.center.x < b.center.x;
                if (a.center.z != b.center.z) return a.center.z < b.center.z;
                return a.rank < b.rank;
            }
        }.before);
        self.distinct = 0;
        for (held, 0..) |*member, at| {
            if (at == 0 or !std.meta.eql(held[at - 1].center, member.center)) self.distinct += 1;
            member.first = if (at != 0 and std.meta.eql(held[at - 1].center, member.center)) held[at - 1].first else member.rank;
        }
        std.sort.pdq(Member, held, {}, struct {
            fn before(_: void, a: Member, b: Member) bool {
                if (a.first != b.first) return a.first < b.first;
                return a.rank < b.rank;
            }
        }.before);
        for (held, self.indices[0..held.len]) |member, *index| index.* = member.slot;
        return self.indices[0..held.len];
    }
};

test "queries clip safely at coordinate limits and support an empty index" {
    var index = try Index.init(std.testing.allocator, 2);
    defer index.deinit(std.testing.allocator);
    const left: Index.Position = .{ .world = 0, .x = std.math.minInt(i32), .z = std.math.maxInt(i32) };
    const right: Index.Position = .{ .world = 0, .x = std.math.maxInt(i32), .z = std.math.minInt(i32) };
    index.update(0, left);
    index.update(1, right);
    var query = index.query(left, std.math.maxInt(i32));
    try std.testing.expectEqual(@as(usize, 0), query.next().?);
    try std.testing.expectEqual(null, query.next());
    var empty = try Index.init(std.testing.allocator, 0);
    defer empty.deinit(std.testing.allocator);
    query = empty.query(right, 0);
    try std.testing.expectEqual(null, query.next());
}
