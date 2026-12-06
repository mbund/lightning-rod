//! Integer keys in order, each with a value, in pages of a pool: finding one, adding, taking out
//! and walking a range cost the depth of a tree of wide nodes, whatever was added before and in
//! whatever order. It stands wherever a hash table would, and gives ranges besides.
//!
//! Nodes hold up to `room` keys. Leaves are linked in order, so a range is a walk along them. The
//! leaf last used is tried first, as neighbours are mostly asked for together.

const std = @import("std");
const pages = @import("pages.zig");

const assert = std.debug.assert;

pub fn Sorted(comptime P: type, comptime Key: type, comptime Value: type) type {
    comptime assert(@typeInfo(Key).int.signedness == .unsigned);
    return struct {
        const Self = @This();
        const room = 64;
        const half = room / 2;
        /// A tree this deep holds more keys than a pool could: every node but the root has at
        /// least a quarter of its room.
        const depth_max = 12;
        const none = std.math.maxInt(u32);

        const Leaf = struct { keys: [room]Key, values: [room]Value, count: u32, next: u32, previous: u32 };
        /// Child `i` holds the keys from `keys[i]` up to `keys[i + 1]`. The first key is never
        /// compared: whatever is below the second goes to the first child.
        const Inner = struct { keys: [room]Key, children: [room]u32, count: u32, next_free: u32 };

        pub const Entry = struct { key: Key, value: Value };

        leaves: P.Array(Leaf),
        free_leaf: u32 = none,
        inners: P.Array(Inner),
        free_inner: u32 = none,
        root: u32,
        /// Inner levels above the leaves.
        depth: u32 = 0,
        len: usize = 0,
        last: u32,
        /// Nodes on free lists, which count as room.
        spare_leaves: usize = 0,

        pub fn init(allocator: std.mem.Allocator, pool: *P.Pool) !Self {
            var leaves: P.Array(Leaf) = try .init(allocator, pool);
            errdefer leaves.deinit(allocator);
            var inners: P.Array(Inner) = try .init(allocator, pool);
            errdefer inners.deinit(allocator);
            var self: Self = .{ .leaves = leaves, .inners = inners, .root = undefined, .last = undefined };
            self.root = try self.newLeaf();
            self.last = self.root;
            return self;
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.leaves.deinit(allocator);
            self.inners.deinit(allocator);
            self.* = undefined;
        }

        /// The bytes it takes beside the pages of its pool.
        pub fn tableBytes(self: *const Self) usize {
            return self.leaves.tableBytes() + self.inners.tableBytes();
        }

        /// Empty again, its pages given back but the first leaf's, as for a set drained whole.
        pub fn clear(self: *Self) void {
            self.leaves.clear();
            self.inners.clear();
            self.free_leaf = none;
            self.free_inner = none;
            self.spare_leaves = 0;
            self.depth = 0;
            self.len = 0;
            // The page a leaf takes is given back above and taken again at once, so this cannot fail.
            self.root = self.newLeaf() catch unreachable;
            self.last = self.root;
        }

        /// The first of the keys that is not below `key`, by a search without branches.
        fn lower(keys: []const Key, key: Key) usize {
            var base: usize = 0;
            var len = keys.len;
            while (len > 1) {
                const middle = len / 2;
                base += @intFromBool(keys[base + middle - 1] < key) * middle;
                len -= middle;
            }
            return base + @intFromBool(len == 1 and keys[base] < key);
        }

        /// The child of a node a key goes to.
        fn childOf(inner: *const Inner, key: Key) usize {
            assert(inner.count > 0);
            const at = lower(inner.keys[1..inner.count], key);
            return if (at + 1 < inner.count and inner.keys[at + 1] == key) at + 1 else at;
        }

        fn newLeaf(self: *Self) !u32 {
            const index: u32 = if (self.free_leaf != none) index: {
                const index = self.free_leaf;
                self.free_leaf = self.leaves.at(index).next;
                self.spare_leaves -= 1;
                break :index index;
            } else @intCast(try self.leaves.grow());
            const leaf = self.leaves.at(index);
            leaf.count = 0;
            leaf.next = none;
            leaf.previous = none;
            return index;
        }

        fn newInner(self: *Self) !u32 {
            const index: u32 = if (self.free_inner != none) index: {
                const index = self.free_inner;
                self.free_inner = self.inners.at(index).next_free;
                break :index index;
            } else @intCast(try self.inners.grow());
            self.inners.at(index).count = 0;
            return index;
        }

        const Step = struct { node: u32, child: usize };
        const Path = struct { steps: [depth_max]Step, leaf: u32 };

        fn path(self: *const Self, key: Key) Path {
            var result: Path = undefined;
            var node = self.root;
            for (0..self.depth) |level| {
                const inner = self.inners.at(node);
                const child = childOf(inner, key);
                result.steps[level] = .{ .node = node, .child = child };
                node = inner.children[child];
            }
            result.leaf = node;
            return result;
        }

        fn leafOf(self: *Self, key: Key) u32 {
            const leaf = self.leaves.at(self.last);
            // Between its ends it can be nowhere else.
            if (leaf.count > 0 and leaf.keys[0] <= key and key <= leaf.keys[leaf.count - 1]) return self.last;
            var node = self.root;
            for (0..self.depth) |_| {
                const inner = self.inners.at(node);
                node = inner.children[childOf(inner, key)];
            }
            self.last = node;
            return node;
        }

        pub fn get(self: *Self, key: Key) ?*Value {
            const leaf = self.leaves.at(self.leafOf(key));
            const at = lower(leaf.keys[0..leaf.count], key);
            return if (at < leaf.count and leaf.keys[at] == key) &leaf.values[at] else null;
        }

        /// False, and nothing changed, if the key is there.
        pub fn add(self: *Self, key: Key, value: Value) !bool {
            const found = try self.getOrAdd(key);
            if (found.existing) return false;
            found.value.* = value;
            return true;
        }

        /// The key's value, made if it was not there, when it is for the caller to write.
        pub fn getOrAdd(self: *Self, key: Key) !struct { value: *Value, existing: bool } {
            var index = self.leafOf(key);
            var leaf = self.leaves.at(index);
            var at = lower(leaf.keys[0..leaf.count], key);
            if (at < leaf.count and leaf.keys[at] == key) return .{ .value = &leaf.values[at], .existing = true };
            if (leaf.count == room) {
                const right = try self.split(key);
                // The half the key goes in.
                if (key >= self.leaves.at(right).keys[0]) index = right;
                leaf = self.leaves.at(index);
                at = lower(leaf.keys[0..leaf.count], key);
                self.last = index;
            }
            std.mem.copyBackwards(Key, leaf.keys[at + 1 .. leaf.count + 1], leaf.keys[at..leaf.count]);
            std.mem.copyBackwards(Value, leaf.values[at + 1 .. leaf.count + 1], leaf.values[at..leaf.count]);
            leaf.keys[at] = key;
            leaf.count += 1;
            self.len += 1;
            return .{ .value = &leaf.values[at], .existing = false };
        }

        /// The full leaf a key goes in, split in two: the new right half. Every node the split may
        /// need is taken before anything changes, so running out leaves the tree as it was.
        fn split(self: *Self, key: Key) !u32 {
            const way = self.path(key);
            var full: usize = 0;
            while (full < self.depth and self.inners.at(way.steps[self.depth - 1 - full].node).count == room) full += 1;
            const grows = full == self.depth;
            if (grows and self.depth == depth_max) return error.MemoryExhausted;
            const right = try self.newLeaf();
            errdefer self.freeLeaf(right);
            var taken: [depth_max + 1]u32 = undefined;
            var count: usize = 0;
            errdefer for (taken[0..count]) |inner| self.freeInner(inner);
            while (count < full + @intFromBool(grows)) : (count += 1) taken[count] = try self.newInner();

            const left = self.leaves.at(way.leaf);
            const fresh = self.leaves.at(right);
            @memcpy(fresh.keys[0..half], left.keys[half..]);
            @memcpy(fresh.values[0..half], left.values[half..]);
            fresh.count = half;
            left.count = half;
            fresh.next = left.next;
            fresh.previous = way.leaf;
            if (left.next != none) self.leaves.at(left.next).previous = right;
            left.next = right;

            var carried_key = fresh.keys[0];
            var carried = right;
            var level = self.depth;
            var used: usize = 0;
            while (level > 0) {
                level -= 1;
                const step = way.steps[level];
                const inner = self.inners.at(step.node);
                if (inner.count < room) {
                    insertChild(inner, step.child + 1, carried_key, carried);
                    return right;
                }
                const beside = taken[used];
                used += 1;
                const other = self.inners.at(beside);
                @memcpy(other.keys[0..half], inner.keys[half..]);
                @memcpy(other.children[0..half], inner.children[half..]);
                other.count = half;
                inner.count = half;
                if (step.child + 1 <= half) insertChild(inner, step.child + 1, carried_key, carried) else insertChild(other, step.child + 1 - half, carried_key, carried);
                carried_key = other.keys[0];
                carried = beside;
            }
            const top = taken[used];
            const inner = self.inners.at(top);
            inner.keys[0] = 0;
            inner.children[0] = self.root;
            inner.keys[1] = carried_key;
            inner.children[1] = carried;
            inner.count = 2;
            self.root = top;
            self.depth += 1;
            return right;
        }

        fn insertChild(inner: *Inner, at: usize, key: Key, child: u32) void {
            assert(at > 0 and at <= inner.count and inner.count < room);
            std.mem.copyBackwards(Key, inner.keys[at + 1 .. inner.count + 1], inner.keys[at..inner.count]);
            std.mem.copyBackwards(u32, inner.children[at + 1 .. inner.count + 1], inner.children[at..inner.count]);
            inner.keys[at] = key;
            inner.children[at] = child;
            inner.count += 1;
        }

        /// The value taken out, if the key was there.
        pub fn remove(self: *Self, key: Key) ?Value {
            const index = self.leafOf(key);
            const leaf = self.leaves.at(index);
            const at = lower(leaf.keys[0..leaf.count], key);
            if (at == leaf.count or leaf.keys[at] != key) return null;
            const value = leaf.values[at];
            std.mem.copyForwards(Key, leaf.keys[at .. leaf.count - 1], leaf.keys[at + 1 .. leaf.count]);
            std.mem.copyForwards(Value, leaf.values[at .. leaf.count - 1], leaf.values[at + 1 .. leaf.count]);
            leaf.count -= 1;
            self.len -= 1;
            if (leaf.count < room / 4) self.join(key);
            return value;
        }

        /// A node left with less than a quarter of its room joins a neighbour of the same parent when
        /// both fit in three quarters, or else takes from it until both hold more than a quarter. So
        /// every node but the root keeps a quarter of its room, and the nodes a tree holds follow
        /// from its keys. A parent a join leaves short is dealt with the same way in turn.
        fn join(self: *Self, key: Key) void {
            if (self.depth == 0) return;
            const way = self.path(key);
            const parent_step = way.steps[self.depth - 1];
            const parent = self.inners.at(parent_step.node);
            const left_child = pair(parent, parent_step.child) orelse return;
            const left_index = parent.children[left_child];
            const right_index = parent.children[left_child + 1];
            const left = self.leaves.at(left_index);
            const right = self.leaves.at(right_index);
            if (left.count + right.count > room * 3 / 4) {
                // Too many to join: the fuller gives the other half of the difference.
                if (left.count < right.count) {
                    const moved = (right.count - left.count) / 2;
                    @memcpy(left.keys[left.count..][0..moved], right.keys[0..moved]);
                    @memcpy(left.values[left.count..][0..moved], right.values[0..moved]);
                    left.count += moved;
                    std.mem.copyForwards(Key, right.keys[0 .. right.count - moved], right.keys[moved..right.count]);
                    std.mem.copyForwards(Value, right.values[0 .. right.count - moved], right.values[moved..right.count]);
                    right.count -= moved;
                } else {
                    const moved = (left.count - right.count) / 2;
                    std.mem.copyBackwards(Key, right.keys[moved .. right.count + moved], right.keys[0..right.count]);
                    std.mem.copyBackwards(Value, right.values[moved .. right.count + moved], right.values[0..right.count]);
                    @memcpy(right.keys[0..moved], left.keys[left.count - moved .. left.count]);
                    @memcpy(right.values[0..moved], left.values[left.count - moved .. left.count]);
                    left.count -= moved;
                    right.count += moved;
                }
                parent.keys[left_child + 1] = right.keys[0];
                return;
            }
            @memcpy(left.keys[left.count..][0..right.count], right.keys[0..right.count]);
            @memcpy(left.values[left.count..][0..right.count], right.values[0..right.count]);
            left.count += right.count;
            left.next = right.next;
            if (right.next != none) self.leaves.at(right.next).previous = left_index;
            if (self.last == right_index) self.last = left_index;
            self.freeLeaf(right_index);
            removeChild(parent, left_child + 1);

            var level = self.depth - 1;
            while (level > 0) {
                const node = self.inners.at(way.steps[level].node);
                if (node.count >= room / 4) break;
                level -= 1;
                const above = self.inners.at(way.steps[level].node);
                const child = pair(above, way.steps[level].child) orelse break;
                const kept = self.inners.at(above.children[child]);
                const second_index = above.children[child + 1];
                const second = self.inners.at(second_index);
                // The second's first key is never compared where it is, but is where it goes.
                second.keys[0] = above.keys[child + 1];
                if (kept.count + second.count > room * 3 / 4) {
                    if (kept.count < second.count) {
                        const moved = (second.count - kept.count) / 2;
                        @memcpy(kept.keys[kept.count..][0..moved], second.keys[0..moved]);
                        @memcpy(kept.children[kept.count..][0..moved], second.children[0..moved]);
                        kept.count += moved;
                        std.mem.copyForwards(Key, second.keys[0 .. second.count - moved], second.keys[moved..second.count]);
                        std.mem.copyForwards(u32, second.children[0 .. second.count - moved], second.children[moved..second.count]);
                        second.count -= moved;
                    } else {
                        const moved = (kept.count - second.count) / 2;
                        std.mem.copyBackwards(Key, second.keys[moved .. second.count + moved], second.keys[0..second.count]);
                        std.mem.copyBackwards(u32, second.children[moved .. second.count + moved], second.children[0..second.count]);
                        @memcpy(second.keys[0..moved], kept.keys[kept.count - moved .. kept.count]);
                        @memcpy(second.children[0..moved], kept.children[kept.count - moved .. kept.count]);
                        kept.count -= moved;
                        second.count += moved;
                    }
                    above.keys[child + 1] = second.keys[0];
                    break;
                }
                @memcpy(kept.keys[kept.count..][0..second.count], second.keys[0..second.count]);
                @memcpy(kept.children[kept.count..][0..second.count], second.children[0..second.count]);
                kept.count += second.count;
                self.freeInner(second_index);
                removeChild(above, child + 1);
            }
            while (self.depth > 0 and self.inners.at(self.root).count == 1) {
                const old = self.root;
                self.root = self.inners.at(old).children[0];
                self.freeInner(old);
                self.depth -= 1;
            }
        }

        /// The most pages a tree that never holds more than `entries` keys at once takes from its
        /// pool: every node but the root keeps a quarter of its room, and nodes let go are taken
        /// again before new ones.
        pub fn pagesFor(entries: usize) usize {
            const quarter = room / 4;
            // A quarter of a leaf each, and the root, and the one a split takes before it fills.
            const leaves = entries / quarter + 2;
            var inners: usize = 0;
            var below = leaves;
            for (0..depth_max) |_| {
                if (below <= 1) break;
                below = below / quarter + 2;
                inners += below;
            }
            const leaf_page = @TypeOf(@as(Self, undefined).leaves).per_page;
            const inner_page = @TypeOf(@as(Self, undefined).inners).per_page;
            return (leaves + leaf_page - 1) / leaf_page + (inners + inner_page - 1) / inner_page;
        }

        /// The left of two neighbouring children, one of them `child`.
        fn pair(inner: *const Inner, child: usize) ?usize {
            if (inner.count < 2) return null;
            return if (child + 1 < inner.count) child else child - 1;
        }

        fn removeChild(inner: *Inner, at: usize) void {
            assert(at > 0 and at < inner.count);
            std.mem.copyForwards(Key, inner.keys[at .. inner.count - 1], inner.keys[at + 1 .. inner.count]);
            std.mem.copyForwards(u32, inner.children[at .. inner.count - 1], inner.children[at + 1 .. inner.count]);
            inner.count -= 1;
        }

        fn freeLeaf(self: *Self, index: u32) void {
            self.leaves.at(index).next = self.free_leaf;
            self.free_leaf = index;
            self.spare_leaves += 1;
        }

        fn freeInner(self: *Self, index: u32) void {
            self.inners.at(index).next_free = self.free_inner;
            self.free_inner = index;
        }

        /// A walk of the keys from `low` up to but not `high`, in order. Adding or taking out a
        /// key ends it: what it gives after is not to be read.
        pub fn range(self: *Self, low: Key, high: Key) Range {
            const index = self.leafOf(low);
            const leaf = self.leaves.at(index);
            return .{ .tree = self, .leaf = index, .at = lower(leaf.keys[0..leaf.count], low), .high = high };
        }

        pub const Range = struct {
            tree: *Self,
            leaf: u32,
            at: usize,
            high: Key,

            pub fn next(self: *Range) ?struct { key: Key, value: *Value } {
                while (true) {
                    const leaf = self.tree.leaves.at(self.leaf);
                    if (self.at < leaf.count) {
                        const key = leaf.keys[self.at];
                        if (key >= self.high) return null;
                        self.at += 1;
                        return .{ .key = key, .value = &leaf.values[self.at - 1] };
                    }
                    if (leaf.next == none) return null;
                    self.leaf = leaf.next;
                    self.at = 0;
                }
            }
        };

        /// As many of the entries from `low` up to but not `high` as fit, in order.
        pub fn gather(self: *Self, low: Key, high: Key, output: []Entry) usize {
            var walk = self.range(low, high);
            var count: usize = 0;
            while (count < output.len) : (count += 1) {
                const found = walk.next() orelse break;
                output[count] = .{ .key = found.key, .value = found.value.* };
            }
            return count;
        }

        /// The first key not below `low`, and its value. The largest key of all is never given, as a
        /// range never holds its end.
        pub fn first(self: *Self, low: Key) ?Entry {
            var walk = self.range(low, std.math.maxInt(Key));
            const found = walk.next() orelse return null;
            return .{ .key = found.key, .value = found.value.* };
        }

        /// Every invariant, for tests.
        pub fn check(self: *Self) !void {
            var count: usize = 0;
            var leaf_index = self.root;
            for (0..self.depth) |_| leaf_index = self.inners.at(leaf_index).children[0];
            var previous: ?Key = null;
            var before: u32 = none;
            while (leaf_index != none) {
                const leaf = self.leaves.at(leaf_index);
                if (leaf.previous != before or leaf.count > room) return error.Broken;
                if (self.depth > 0 and leaf.count < room / 4) return error.Broken;
                for (leaf.keys[0..leaf.count]) |key| {
                    if (previous) |smaller| if (smaller >= key) return error.Broken;
                    previous = key;
                    if (self.path(key).leaf != leaf_index) return error.Broken;
                }
                count += leaf.count;
                before = leaf_index;
                leaf_index = leaf.next;
            }
            if (count != self.len) return error.Broken;
            try self.checkInner(self.root, self.depth);
        }

        fn checkInner(self: *Self, node: u32, height: u32) !void {
            if (height == 0) return;
            const inner = self.inners.at(node);
            if (inner.count > room or inner.count < 2 or (node != self.root and inner.count < room / 4)) return error.Broken;
            for (inner.children[0..inner.count]) |child| try self.checkInner(child, height - 1);
        }
    };
}

const testing = std.testing;

fn order(context: u64, item: u64) std.math.Order {
    return std.math.order(context, item);
}

fn fuzz(allocator: std.mem.Allocator, seed: u64, spread: u64, most: usize, steps: usize) !void {
    const P = pages.Pages(8 * 1024);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var pool = try P.Pool.init(arena.allocator(), 4 * 1024 * 1024);
    var sorted = try Sorted(P, u64, u32).init(arena.allocator(), &pool);
    var model: std.ArrayList(u64) = .empty;
    defer model.deinit(allocator);
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (0..steps) |step| {
        // It grows for a while and shrinks for a while, so every node fills, splits, joins and
        // empties.
        const growing = (step / (steps / 6)) % 2 == 0;
        const key = random.uintLessThan(u64, spread);
        if (random.uintLessThan(u8, 10) < @as(u8, if (growing) 8 else 2) and model.items.len < most) {
            const at = std.sort.lowerBound(u64, model.items, key, order);
            const there = at < model.items.len and model.items[at] == key;
            try testing.expectEqual(!there, try sorted.add(key, @truncate(key *% 31)));
            if (!there) try model.insert(allocator, at, key);
        } else {
            const gone = if (model.items.len == 0 or random.boolean()) key else model.items[random.uintLessThan(usize, model.items.len)];
            const at = std.sort.lowerBound(u64, model.items, gone, order);
            const there = at < model.items.len and model.items[at] == gone;
            try testing.expectEqual(if (there) @as(?u32, @truncate(gone *% 31)) else null, sorted.remove(gone));
            if (there) _ = model.orderedRemove(at);
        }
        try testing.expectEqual(model.items.len, sorted.len);
        if (step % 997 != 0) continue;
        try sorted.check();
        const low = random.uintLessThan(u64, spread);
        const high = low +| random.uintLessThan(u64, spread);
        var walk = sorted.range(low, high);
        var at = std.sort.lowerBound(u64, model.items, low, order);
        while (walk.next()) |found| : (at += 1) {
            try testing.expect(at < model.items.len);
            try testing.expectEqual(model.items[at], found.key);
            try testing.expectEqual(@as(u32, @truncate(found.key *% 31)), found.value.*);
        }
        try testing.expect(at == model.items.len or model.items[at] >= high);
        for (model.items) |held| try testing.expect(sorted.get(held) != null);
    }
    for (model.items) |key| try testing.expect(sorted.remove(key) != null);
    try sorted.check();
    try testing.expectEqual(@as(usize, 0), sorted.len);
    try testing.expectEqual(@as(u32, 0), sorted.depth);
}

test "a sorted set is a plain sorted list, whatever is added and taken out" {
    for (0..4) |seed| {
        try fuzz(testing.allocator, seed, 3000, 2500, 12_000);
        try fuzz(testing.allocator, seed + 100, std.math.maxInt(u64), 6000, 18_000);
    }
}

test "running out of memory leaves a sorted set as it was" {
    const P = pages.Pages(8 * 1024);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // One page of leaves more than its first, and one of inner nodes: it fills, says so at some
    // split, and holds everything it said it took.
    var pool = try P.Pool.init(arena.allocator(), 6 * P.page_bytes);
    var sorted = try Sorted(P, u64, u32).init(arena.allocator(), &pool);
    var prng: std.Random.DefaultPrng = .init(1);
    var held: std.ArrayList(u64) = .empty;
    defer held.deinit(testing.allocator);
    while (true) {
        const key = prng.random().int(u64);
        const added = sorted.add(key, 0) catch |err| {
            try testing.expectEqual(error.MemoryExhausted, err);
            break;
        };
        if (added) try held.append(testing.allocator, key);
    }
    try sorted.check();
    try testing.expectEqual(held.items.len, sorted.len);
    for (held.items) |key| try testing.expect(sorted.get(key) != null);
    // What was taken out is room again.
    for (held.items) |key| try testing.expect(sorted.remove(key) != null);
    for (held.items) |key| try testing.expect(try sorted.add(key, 1));
    try sorted.check();
}

test "a cleared sorted set gives its pages back and fills again as a new one" {
    const P = pages.Pages(8 * 1024);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var pool = try P.Pool.init(arena.allocator(), 64 * P.page_bytes);
    var sorted = try Sorted(P, u64, u32).init(arena.allocator(), &pool);
    const empty = pool.freeCount();
    var prng: std.Random.DefaultPrng = .init(3);
    for (0..3) |_| {
        // Deep enough for inner nodes, then nothing.
        for (0..5000) |at| _ = try sorted.add(prng.random().int(u64), @intCast(at));
        try testing.expect(sorted.depth > 0 and pool.freeCount() < empty);
        sorted.clear();
        try testing.expectEqual(@as(usize, 0), sorted.len);
        try testing.expectEqual(empty, pool.freeCount());
        try testing.expectEqual(null, sorted.first(0));
        try sorted.check();
    }
}

test "a tree never holding more than some keys fits the pages derived for them, however they churn" {
    const P = pages.Pages(8 * 1024);
    const Tree = Sorted(P, u64, u32);
    for ([_]usize{ 1, 15, 64, 1000, 20_000 }) |most| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var pool = try P.Pool.init(arena.allocator(), Tree.pagesFor(most) * P.page_bytes);
        var tree = try Tree.init(arena.allocator(), &pool);
        var prng: std.Random.DefaultPrng = .init(most);
        const random = prng.random();
        for (0..6) |round| {
            // Filled in order, or at random, to the most.
            var next: u64 = 0;
            while (tree.len < most) : (next += 1) _ = try tree.add(if (round % 2 == 0) next * 3 else random.int(u64), 0);
            try tree.check();
            // Emptied so that what is left is spread thin: every other key, then runs of them.
            var walk = tree.range(0, std.math.maxInt(u64));
            var keys: std.ArrayList(u64) = .empty;
            defer keys.deinit(testing.allocator);
            while (walk.next()) |entry| try keys.append(testing.allocator, entry.key);
            for (keys.items, 0..) |key, at| if (at % 2 == round % 2) {
                _ = tree.remove(key);
            };
            try tree.check();
            for (keys.items, 0..) |key, at| if (at % 64 < 60) {
                _ = tree.remove(key);
            };
            try tree.check();
            // And churned at random about where it is.
            for (0..4 * most) |_| {
                if (tree.len < most and random.boolean()) {
                    _ = try tree.add(random.int(u64), 0);
                } else if (tree.first(random.int(u64))) |entry| _ = tree.remove(entry.key);
            }
            try tree.check();
        }
    }
}
