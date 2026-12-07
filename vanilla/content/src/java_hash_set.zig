//! The order a java.util.HashSet lists keys added one at a time, each new, by their hashCode:
//! Java 25's HashMap.putVal, resize, and its tree bins (treeifyBin, TreeNode.treeify, putTreeVal,
//! balanceInsertion, the rotations, moveRootToFront, split, untreeify), followed for where they
//! put each key and nothing else. Vanilla lists sets this way where it then draws on their order,
//! as ServerExplosion shuffles the blocks it reached.
const std = @import("std");
const assert = std.debug.assert;

pub const HashSetOrder = struct {
    nodes: []Node,
    /// Each bucket's first node.
    table: []u32,
    capacity: u32 = initial_capacity,
    threshold: u32 = initial_capacity / 4 * 3,
    count: u32 = 0,

    const none = std.math.maxInt(u32);
    /// HashMap.DEFAULT_INITIAL_CAPACITY, TREEIFY_THRESHOLD, UNTREEIFY_THRESHOLD, MIN_TREEIFY_CAPACITY.
    const initial_capacity = 16;
    const treeify_threshold = 8;
    const untreeify_threshold = 6;
    const min_treeify_capacity = 64;

    /// A HashMap.Node, or a TreeNode where `tree`.
    const Node = struct {
        hash: i32,
        next: u32 = none,
        prev: u32 = none,
        parent: u32 = none,
        left: u32 = none,
        right: u32 = none,
        red: bool = false,
        tree: bool = false,
    };

    /// Room for `keys` keys: the table grows past 0.75 full, and while under 64 buckets also when
    /// a bin reaches 8, so never past both.
    pub fn init(allocator: std.mem.Allocator, keys: u32) !HashSetOrder {
        var capacity: u32 = min_treeify_capacity;
        while (keys > capacity / 4 * 3) capacity *= 2;
        const nodes = try allocator.alloc(Node, keys);
        errdefer allocator.free(nodes);
        return .{ .nodes = nodes, .table = try allocator.alloc(u32, capacity) };
    }

    pub fn deinit(self: *HashSetOrder, allocator: std.mem.Allocator) void {
        allocator.free(self.nodes);
        allocator.free(self.table);
    }

    /// A new HashSet.
    pub fn reset(self: *HashSetOrder) void {
        self.capacity = initial_capacity;
        self.threshold = initial_capacity / 4 * 3;
        self.count = 0;
        @memset(self.table[0..initial_capacity], none);
    }

    /// HashSet.add of a key not in the set, by its hashCode. Keys are told apart by their hash
    /// alone, so no two may share one.
    pub fn add(self: *HashSetOrder, hash_code: i32) void {
        assert(self.count < self.nodes.len);
        const hash = spread(hash_code);
        const node = self.count;
        self.count += 1;
        self.nodes[node] = .{ .hash = hash };
        const index = self.bucket(hash);
        const first = self.table[index];
        if (first == none) {
            self.table[index] = node;
        } else if (self.nodes[first].tree) {
            self.putTreeVal(first, node);
        } else {
            var p = first;
            var bin_count: u32 = 0;
            while (true) : (bin_count += 1) {
                assert(self.nodes[p].hash != hash);
                const e = self.nodes[p].next;
                if (e == none) {
                    self.nodes[p].next = node;
                    if (bin_count >= treeify_threshold - 1) self.treeifyBin(hash);
                    break;
                }
                p = e;
            }
        }
        if (self.count > self.threshold) self.resize();
    }

    /// The keys in the order the set lists them, as the order they were added in.
    pub fn order(self: *const HashSetOrder, out: []u32) []u32 {
        assert(out.len >= self.count);
        var listed: usize = 0;
        for (self.table[0..self.capacity]) |first| {
            var node = first;
            while (node != none) : (node = self.nodes[node].next) {
                out[listed] = node;
                listed += 1;
            }
        }
        assert(listed == self.count);
        return out[0..listed];
    }

    /// HashMap.hash.
    fn spread(hash_code: i32) i32 {
        const bits: u32 = @bitCast(hash_code);
        return @bitCast(bits ^ (bits >> 16));
    }

    fn bucket(self: *const HashSetOrder, hash: i32) u32 {
        return @as(u32, @bitCast(hash)) & (self.capacity - 1);
    }

    /// HashMap.resize, in place: bucket j splits into j and j + the old capacity, which no old
    /// bucket still to be split is.
    fn resize(self: *HashSetOrder) void {
        const old = self.capacity;
        assert(old * 2 <= self.table.len);
        self.capacity = old * 2;
        self.threshold *= 2;
        for (0..old) |j| {
            const e = self.table[j];
            self.table[j] = none;
            self.table[j + old] = none;
            if (e == none) continue;
            if (self.nodes[e].next == none) {
                self.table[self.bucket(self.nodes[e].hash)] = e;
            } else if (self.nodes[e].tree) {
                self.split(e, @intCast(j), old);
            } else {
                var heads: [2]u32 = .{ none, none };
                var tails: [2]u32 = .{ none, none };
                var node = e;
                while (node != none) {
                    const next = self.nodes[node].next;
                    const side: usize = @intFromBool(@as(u32, @bitCast(self.nodes[node].hash)) & old != 0);
                    if (tails[side] == none) heads[side] = node else self.nodes[tails[side]].next = node;
                    tails[side] = node;
                    node = next;
                }
                for (tails) |tail| if (tail != none) {
                    self.nodes[tail].next = none;
                };
                self.table[j] = heads[0];
                self.table[j + old] = heads[1];
            }
        }
    }

    /// HashMap.treeifyBin.
    fn treeifyBin(self: *HashSetOrder, hash: i32) void {
        if (self.capacity < min_treeify_capacity) return self.resize();
        const index = self.bucket(hash);
        var tail: u32 = none;
        var e = self.table[index];
        while (e != none) : (e = self.nodes[e].next) {
            self.nodes[e].tree = true;
            self.nodes[e].prev = tail;
            tail = e;
        }
        self.treeify(self.table[index]);
    }

    /// TreeNode.treeify, from the bin's first node.
    fn treeify(self: *HashSetOrder, head: u32) void {
        var root: u32 = none;
        var x = head;
        while (x != none) : (x = self.nodes[x].next) {
            self.nodes[x].left = none;
            self.nodes[x].right = none;
            if (root == none) {
                self.nodes[x].parent = none;
                self.nodes[x].red = false;
                root = x;
            } else {
                _ = self.attach(root, x);
                root = self.balanceInsertion(root, x);
            }
        }
        self.moveRootToFront(root);
    }

    /// The descent of treeify and putTreeVal: `x` hung as a leaf under the node its hash leads
    /// to, which is returned.
    fn attach(self: *HashSetOrder, root: u32, x: u32) u32 {
        const hash = self.nodes[x].hash;
        var p = root;
        while (true) {
            const ph = self.nodes[p].hash;
            // Equal hashes would go to compareTo or tieBreakOrder, by identity hash codes.
            assert(ph != hash);
            const child = if (ph > hash) &self.nodes[p].left else &self.nodes[p].right;
            if (child.* == none) {
                child.* = x;
                self.nodes[x].parent = p;
                return p;
            }
            p = child.*;
        }
    }

    /// TreeNode.putTreeVal: the new node follows the one it hangs under.
    fn putTreeVal(self: *HashSetOrder, first: u32, x: u32) void {
        var root = first;
        while (self.nodes[root].parent != none) root = self.nodes[root].parent;
        self.nodes[x].tree = true;
        const xp = self.attach(root, x);
        const xpn = self.nodes[xp].next;
        self.nodes[x].next = xpn;
        self.nodes[xp].next = x;
        self.nodes[x].prev = xp;
        if (xpn != none) self.nodes[xpn].prev = x;
        self.moveRootToFront(self.balanceInsertion(root, x));
    }

    /// TreeNode.moveRootToFront.
    fn moveRootToFront(self: *HashSetOrder, root: u32) void {
        assert(root != none);
        const index = self.bucket(self.nodes[root].hash);
        const first = self.table[index];
        if (root == first) return;
        self.table[index] = root;
        const rp = self.nodes[root].prev;
        const rn = self.nodes[root].next;
        if (rn != none) self.nodes[rn].prev = rp;
        if (rp != none) self.nodes[rp].next = rn;
        if (first != none) self.nodes[first].prev = root;
        self.nodes[root].next = first;
        self.nodes[root].prev = none;
    }

    /// TreeNode.split.
    fn split(self: *HashSetOrder, b: u32, index: u32, bit: u32) void {
        var heads: [2]u32 = .{ none, none };
        var tails: [2]u32 = .{ none, none };
        var counts: [2]u32 = .{ 0, 0 };
        var e = b;
        while (e != none) {
            const next = self.nodes[e].next;
            self.nodes[e].next = none;
            const side: usize = @intFromBool(@as(u32, @bitCast(self.nodes[e].hash)) & bit != 0);
            self.nodes[e].prev = tails[side];
            if (tails[side] == none) heads[side] = e else self.nodes[tails[side]].next = e;
            tails[side] = e;
            counts[side] += 1;
            e = next;
        }
        for (0..2) |side| {
            const head = heads[side];
            if (head == none) continue;
            self.table[index + @as(u32, @intCast(side)) * bit] = head;
            if (counts[side] <= untreeify_threshold) {
                // TreeNode.untreeify: plain nodes in the same order.
                var node = head;
                while (node != none) : (node = self.nodes[node].next) self.nodes[node].tree = false;
            } else if (heads[1 - side] != none) {
                self.treeify(head);
            }
        }
    }

    /// TreeNode.balanceInsertion: the root after `inserted` is balanced in.
    fn balanceInsertion(self: *HashSetOrder, root_in: u32, inserted: u32) u32 {
        const n = self.nodes;
        var root = root_in;
        var x = inserted;
        n[x].red = true;
        while (true) {
            var xp = n[x].parent;
            if (xp == none) {
                n[x].red = false;
                return x;
            }
            if (!n[xp].red) return root;
            var xpp = n[xp].parent;
            if (xpp == none) return root;
            const xppl = n[xpp].left;
            if (xp == xppl) {
                const xppr = n[xpp].right;
                if (xppr != none and n[xppr].red) {
                    n[xppr].red = false;
                    n[xp].red = false;
                    n[xpp].red = true;
                    x = xpp;
                } else {
                    if (x == n[xp].right) {
                        x = xp;
                        root = self.rotateLeft(root, x);
                        xp = n[x].parent;
                        xpp = if (xp == none) none else n[xp].parent;
                    }
                    if (xp != none) {
                        n[xp].red = false;
                        if (xpp != none) {
                            n[xpp].red = true;
                            root = self.rotateRight(root, xpp);
                        }
                    }
                }
            } else {
                if (xppl != none and n[xppl].red) {
                    n[xppl].red = false;
                    n[xp].red = false;
                    n[xpp].red = true;
                    x = xpp;
                } else {
                    if (x == n[xp].left) {
                        x = xp;
                        root = self.rotateRight(root, x);
                        xp = n[x].parent;
                        xpp = if (xp == none) none else n[xp].parent;
                    }
                    if (xp != none) {
                        n[xp].red = false;
                        if (xpp != none) {
                            n[xpp].red = true;
                            root = self.rotateLeft(root, xpp);
                        }
                    }
                }
            }
        }
    }

    /// TreeNode.rotateLeft.
    fn rotateLeft(self: *HashSetOrder, root_in: u32, p: u32) u32 {
        const n = self.nodes;
        var root = root_in;
        if (p == none) return root;
        const r = n[p].right;
        if (r == none) return root;
        const rl = n[r].left;
        n[p].right = rl;
        if (rl != none) n[rl].parent = p;
        const pp = n[p].parent;
        n[r].parent = pp;
        if (pp == none) {
            root = r;
            n[r].red = false;
        } else if (n[pp].left == p) n[pp].left = r else n[pp].right = r;
        n[r].left = p;
        n[p].parent = r;
        return root;
    }

    /// TreeNode.rotateRight.
    fn rotateRight(self: *HashSetOrder, root_in: u32, p: u32) u32 {
        const n = self.nodes;
        var root = root_in;
        if (p == none) return root;
        const l = n[p].left;
        if (l == none) return root;
        const lr = n[l].right;
        n[p].left = lr;
        if (lr != none) n[lr].parent = p;
        const pp = n[p].parent;
        n[l].parent = pp;
        if (pp == none) {
            root = l;
            n[l].red = false;
        } else if (n[pp].right == p) n[pp].right = l else n[pp].left = l;
        n[l].right = p;
        n[p].parent = l;
        return root;
    }
};

test "HashSetOrder lists as Java 25's HashSet does" {
    const JavaRandom = @import("java_random.zig").JavaRandom;
    // From a HashSet of keys with these hashCodes, each case's order digested by FNV-1a over the
    // insertion indices as four little-endian bytes. They take every path: bins of a single
    // bucket that resize early and then treeify, splits that keep, rebuild and untreeify trees,
    // negative hashes and hashes past 16 bits.
    const Case = struct { seed: i64, tries: u32, range: i32, stride: i32, jitter: i32, count: u32, digest: u64 };
    const cases = [_]Case{
        .{ .seed = 1, .tries = 300, .range = 600, .stride = 64, .jitter = 1, .count = 238, .digest = 0x6b674c4a80a3acc4 },
        .{ .seed = 2, .tries = 500, .range = 5000, .stride = 1, .jitter = 1, .count = 477, .digest = 0xb0e44220703602ee },
        .{ .seed = 3, .tries = 200, .range = 50, .stride = 4096, .jitter = 3, .count = 114, .digest = 0x14289c119a94a434 },
        .{ .seed = 4, .tries = 40, .range = 20, .stride = 16, .jitter = 2, .count = 24, .digest = 0x85d67b54ccbde005 },
        .{ .seed = 5, .tries = 2000, .range = 400, .stride = 128, .jitter = 5, .count = 1259, .digest = 0x1ad483034ed41966 },
    };
    const allocator = std.testing.allocator;
    var set: HashSetOrder = try .init(allocator, 2000);
    defer set.deinit(allocator);
    const hashes = try allocator.alloc(i32, 2000);
    defer allocator.free(hashes);
    const out = try allocator.alloc(u32, 2000);
    defer allocator.free(out);
    for (cases) |case| {
        var random: JavaRandom = .init(case.seed);
        set.reset();
        var count: usize = 0;
        for (0..case.tries) |_| {
            const hash = (random.nextIntBounded(case.range) - @divTrunc(case.range, 2)) * case.stride + random.nextIntBounded(case.jitter);
            if (std.mem.indexOfScalar(i32, hashes[0..count], hash) != null) continue;
            hashes[count] = hash;
            count += 1;
            set.add(hash);
        }
        try std.testing.expectEqual(case.count, count);
        var digest = std.hash.Fnv1a_64.init();
        for (set.order(out)) |index| digest.update(&std.mem.toBytes(std.mem.nativeToLittle(u32, index)));
        try std.testing.expectEqual(case.digest, digest.final());
    }
}
