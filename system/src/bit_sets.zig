const std = @import("std");
const assert = std.debug.assert;
const width = @bitSizeOf(usize);
const Shift = std.math.Log2Int(usize);
const vector_words = std.simd.suggestVectorLength(usize) orelse 1;
const vector_minimum_words = 32;

// Hashed a block at a time, so blocks of nothing cost nothing.
pub const hash_block_words = 32;

pub fn hashBlock(start: usize, words: []const usize) u64 {
    var first: usize = 0;
    var end = words.len;
    while (first < end and words[first] == 0) first += 1;
    while (end > first and words[end - 1] == 0) end -= 1;
    if (first == end) return 0;
    return std.hash.Wyhash.hash(start + first, std.mem.sliceAsBytes(words[first..end]));
}

fn hashDense(words: []const usize) u64 {
    var value: u64 = 0;
    var start: usize = 0;
    while (start < words.len) {
        const count = @min(hash_block_words, words.len - start);
        value ^= hashBlock(start, words[start..][0..count]);
        start += count;
    }
    return value;
}

pub const Selection = union(enum) {
    all,
    players: Set,

    pub fn contains(self: Selection, index: usize) bool {
        return switch (self) {
            .all => true,
            .players => |set| set.contains(index),
        };
    }
};

pub const Set = struct {
    words: []const usize,
    capacity: usize,

    pub fn wordAt(self: Set, index: usize) usize {
        return self.words[index];
    }

    pub fn hash(self: Set) u64 {
        return hashDense(self.words);
    }

    pub const HashContext = struct {
        pub fn hash(_: @This(), set: Set) u64 {
            return set.hash();
        }
        pub fn eql(_: @This(), a: Set, b: Set) bool {
            return a.eql(b);
        }
    };

    pub fn contains(self: Set, index: usize) bool {
        assert(index < self.capacity);
        return self.wordAt(index / width) & (@as(usize, 1) << @as(Shift, @intCast(index % width))) != 0;
    }

    pub fn any(self: Set) bool {
        for (self.words) |word| if (word != 0) return true;
        return false;
    }

    pub fn count(self: Set) usize {
        var total: usize = 0;
        for (self.words) |word| total += @popCount(word);
        return total;
    }

    pub fn eql(self: Set, other: Set) bool {
        assert(self.capacity == other.capacity);
        return std.mem.eql(usize, self.words, other.words);
    }

    pub fn intersects(self: Set, other: Set) bool {
        assert(self.capacity == other.capacity);
        assert(self.words.len == other.words.len);
        var at: usize = 0;
        if (comptime vector_words > 1) {
            if (self.words.len >= vector_minimum_words) {
                if (self.words[0] & other.words[0] != 0) return true;
                at = 1;
                while (self.words.len - at >= vector_words) : (at += vector_words) {
                    const left: @Vector(vector_words, usize) = self.words[at..][0..vector_words].*;
                    const right: @Vector(vector_words, usize) = other.words[at..][0..vector_words].*;
                    if (@reduce(.Or, left & right != @as(@Vector(vector_words, usize), @splat(0)))) return true;
                }
            }
        }
        for (self.words[at..], other.words[at..]) |left, right| if (left & right != 0) return true;
        return false;
    }

    pub fn includes(self: Set, other: Set) bool {
        assert(self.capacity == other.capacity);
        assert(self.words.len == other.words.len);
        var at: usize = 0;
        if (comptime vector_words > 1) {
            if (self.words.len >= vector_minimum_words) {
                while (self.words.len - at >= vector_words) : (at += vector_words) {
                    const left: @Vector(vector_words, usize) = self.words[at..][0..vector_words].*;
                    const right: @Vector(vector_words, usize) = other.words[at..][0..vector_words].*;
                    if (@reduce(.Or, (left & right) != right)) return false;
                }
            }
        }
        for (self.words[at..], other.words[at..]) |left, right| if (left & right != right) return false;
        return true;
    }

    pub fn iterator(self: Set) Iterator {
        return .{ .set = self };
    }

    pub fn firstFrom(self: Set, start: usize) ?usize {
        if (start >= self.capacity) return null;
        var word = start / width;
        var pending = self.wordAt(word) & (@as(usize, std.math.maxInt(usize)) << @as(Shift, @intCast(start % width)));
        while (pending == 0) {
            word += 1;
            if (word == self.capacity / width + @intFromBool(self.capacity % width != 0)) return null;
            pending = self.wordAt(word);
        }
        const index = word * width + @ctz(pending);
        assert(index < self.capacity);
        return index;
    }

    pub const Iterator = struct {
        set: Set,
        word: usize = 0,
        pending: usize = 0,

        pub fn next(self: *Iterator) ?usize {
            while (self.pending == 0) {
                if (self.word == self.set.capacity / width + @intFromBool(self.set.capacity % width != 0)) return null;
                self.pending = self.set.wordAt(self.word);
                self.word += 1;
            }
            const index = (self.word - 1) * width + @ctz(self.pending);
            self.pending &= self.pending - 1;
            assert(index < self.set.capacity);
            return index;
        }
    };
};

/// A borrowed row. Copies refer to the same storage.
pub const Row = struct {
    words: []usize = &.{},
    capacity: usize = 0,

    pub fn view(self: Row) Set {
        return .{ .words = self.words, .capacity = self.capacity };
    }

    pub fn clear(self: Row) void {
        if (self.words.len == 0) return;
        self.words[0] = 0;
        if (self.words.len > 1) @memset(self.words[1..], 0);
    }

    pub fn fill(self: Row) void {
        @memset(self.words, std.math.maxInt(usize));
        if (self.capacity % width != 0) self.words[self.words.len - 1] >>= @as(Shift, @intCast(width - self.capacity % width));
    }

    pub fn insert(self: Row, index: usize) void {
        assert(index < self.capacity);
        self.words[index / width] |= @as(usize, 1) << @as(Shift, @intCast(index % width));
        assert(self.view().contains(index));
    }

    pub fn remove(self: Row, index: usize) void {
        assert(index < self.capacity);
        self.words[index / width] &= ~(@as(usize, 1) << @as(Shift, @intCast(index % width)));
        assert(!self.view().contains(index));
    }

    pub fn toggle(self: Row, index: usize) void {
        assert(index < self.capacity);
        self.words[index / width] ^= @as(usize, 1) << @as(Shift, @intCast(index % width));
    }

    pub fn uniteWord(self: Row, word: usize, value: usize) void {
        self.words[word] |= value;
        if (word + 1 == self.words.len and self.capacity % width != 0) assert(self.words[word] >> @as(Shift, @intCast(self.capacity % width)) == 0);
    }

    pub fn copy(self: Row, source: Set) void {
        assert(self.capacity == source.capacity);
        assert(self.words.len == source.words.len);
        if (self.words.ptr == source.words.ptr or self.words.len == 0) return;
        self.words[0] = source.words[0];
        if (self.words.len > 1) @memcpy(self.words[1..], source.words[1..]);
    }

    pub fn unite(self: Row, a: Set, b: Set) void {
        assert(self.capacity == a.capacity and self.capacity == b.capacity);
        for (self.words, a.words, b.words) |*out, left, right| out.* = left | right;
    }

    pub fn intersect(self: Row, a: Set, b: Set) void {
        assert(self.capacity == a.capacity and self.capacity == b.capacity);
        for (self.words, a.words, b.words) |*out, left, right| out.* = left & right;
    }

    pub fn subtract(self: Row, a: Set, b: Set) void {
        assert(self.capacity == a.capacity and self.capacity == b.capacity);
        for (self.words, a.words, b.words) |*out, left, right| out.* = left & ~right;
    }

    pub fn difference(self: Row, a: Set, b: Set) void {
        assert(self.capacity == a.capacity and self.capacity == b.capacity);
        for (self.words, a.words, b.words) |*out, left, right| out.* = left ^ right;
    }
};

pub const Matrix = struct {
    words: []usize,
    rows: []Row,
    capacity: usize,

    pub fn init(allocator: std.mem.Allocator, rows: usize, capacity: usize) !Matrix {
        const stride = capacity / width + @intFromBool(capacity % width != 0);
        const length = std.math.mul(usize, rows, stride) catch return error.OutOfMemory;
        const words = try allocator.alloc(usize, length);
        errdefer allocator.free(words);
        @memset(words, 0);
        const views = try allocator.alloc(Row, rows);
        for (views, 0..) |*view, index| view.* = .{ .words = words[index * stride ..][0..stride], .capacity = capacity };
        return .{ .words = words, .rows = views, .capacity = capacity };
    }

    pub fn deinit(self: *Matrix, allocator: std.mem.Allocator) void {
        allocator.free(self.rows);
        allocator.free(self.words);
        self.* = undefined;
    }

    pub fn memoryBytes(self: Matrix) usize {
        return self.words.len * @sizeOf(usize) + self.rows.len * @sizeOf(Row);
    }

    pub fn row(self: Matrix, index: usize) Row {
        assert(index < self.rows.len);
        return self.rows[index];
    }
};

test "sets cross machine words and the former player and connection limits" {
    var sets = try Matrix.init(std.testing.allocator, 3, 65_537);
    defer sets.deinit(std.testing.allocator);
    const a = sets.row(0);
    const b = sets.row(1);
    const result = sets.row(2);
    for ([_]usize{ 0, width - 1, width, 255, 256, 65_535, 65_536 }) |index| a.insert(index);
    b.insert(256);
    b.insert(65_536);
    result.subtract(a.view(), b.view());
    var iterator = result.view().iterator();
    for ([_]usize{ 0, width - 1, width, 255, 65_535 }) |expected| try std.testing.expectEqual(expected, iterator.next().?);
    try std.testing.expectEqual(null, iterator.next());
    result.fill();
    try std.testing.expectEqual(@as(usize, 65_537), result.view().count());
    result.intersect(result.view(), a.view());
    try std.testing.expect(result.view().eql(a.view()));
    a.clear();
    try std.testing.expect(!a.view().any());
    try std.testing.expectEqual(@as(usize, 7), result.view().count());
}

test "dense predicates preserve scalar boundaries vector boundaries and partial words" {
    for ([_]usize{ 0, 1, 7, 8, 31, 32, 33, 63, 64, 65, 1025 }) |words| {
        const capacity = if (words == 0) 0 else words * width - 3;
        var matrix = try Matrix.init(std.testing.allocator, 2, capacity);
        defer matrix.deinit(std.testing.allocator);
        const a = matrix.row(0);
        const b = matrix.row(1);
        try std.testing.expect(a.view().includes(b.view()));
        try std.testing.expect(!a.view().intersects(b.view()));
        if (capacity == 0) continue;
        for ([_]usize{ 0, capacity / 2, capacity - 1 }) |index| {
            a.clear();
            b.clear();
            a.insert(index);
            b.insert(index);
            try std.testing.expect(a.view().includes(b.view()));
            try std.testing.expect(a.view().intersects(b.view()));
            b.remove(index);
            b.insert((index + 1) % capacity);
            try std.testing.expect(!a.view().includes(b.view()));
            try std.testing.expect(!a.view().intersects(b.view()));
            try std.testing.expect(!b.view().intersects(a.view()));
            b.insert(index);
            try std.testing.expect(a.view().intersects(b.view()));
            try std.testing.expect(b.view().includes(a.view()));
            try std.testing.expect(!a.view().includes(b.view()));
        }
        a.fill();
        b.fill();
        try std.testing.expect(a.view().includes(b.view()));
        try std.testing.expect(a.view().intersects(b.view()));
        a.remove(capacity - 1);
        try std.testing.expect(!a.view().includes(b.view()));
        try std.testing.expect(b.view().includes(a.view()));
    }
}
