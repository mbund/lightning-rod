//! The blocks of loaded columns, in memory, read where they lie. A section of one state is only a
//! number. Any other is an entry in one of three tables in pages, of 4, 8 or 16 bits a block, and
//! moves to a wider one when its palette is full. It stays there while its column is loaded: what
//! narrowed it again would be a scan, and the next load packs it anyway.
//!
//! It belongs to the tick. A view is borrowed until the next set, and says so when it is not kept.

const std = @import("std");
const system = @import("storage").system;
const Reserved = system.Reserved;

const assert = std.debug.assert;

pub const Pages = system.Pages(64 * 1024);
pub const cells = 4096;

const Four = extern struct { palette: [16]u16, words: [cells / 16]u64 };
const Eight = extern struct { palette: [256]u16, bytes: [cells]u8 };
const Sixteen = extern struct { states: [cells]u16 };

const Width = enum(u2) { uniform, four, eight, sixteen };
/// Where a section's blocks are: a state, or an entry of a table.
const Ref = packed struct(u32) {
    at: u30,
    width: Width,

    const unloaded: Ref = .{ .at = std.math.maxInt(u30), .width = .uniform };

    fn of(state: u16) Ref {
        return .{ .at = state, .width = .uniform };
    }
};

/// A section's blocks at whichever width they are kept.
pub const Cells = union(Width) {
    uniform: u16,
    four: *const Four,
    eight: *const Eight,
    sixteen: *const Sixteen,

    pub fn get(self: Cells, index: u12) u16 {
        return switch (self) {
            .uniform => |state| state,
            .four => |four| four.palette[@as(u4, @truncate(four.words[index >> 4] >> (@as(u6, @as(u4, @truncate(index))) * 4)))],
            .eight => |eight| eight.palette[eight.bytes[index]],
            .sixteen => |sixteen| sixteen.states[index],
        };
    }

    /// The sixteen blocks along x at a row: `y << 4 | z`.
    pub fn row(self: Cells, index: u8) [16]u16 {
        var states: [16]u16 = undefined;
        const first = @as(usize, index) << 4;
        switch (self) {
            .uniform => |state| states = @splat(state),
            .four => |four| {
                const word = four.words[index];
                for (&states, 0..) |*state, x| state.* = four.palette[@as(u4, @truncate(word >> @intCast(x * 4)))];
            },
            .eight => |eight| for (&states, eight.bytes[first..][0..16]) |*state, byte| {
                state.* = eight.palette[byte];
            },
            .sixteen => |sixteen| states = sixteen.states[first..][0..16].*,
        }
        return states;
    }
};

/// A section ready to be brought in, packed as narrowly as its blocks allow, wherever that was done.
pub const Packed = struct {
    blocks: Cells,
    /// How much of its palette is used.
    palette: u16 = 0,

    /// Room to pack a section in.
    pub const Space = extern union { four: Four, eight: Eight, sixteen: Sixteen };

    /// Every state it holds, some more than once.
    fn states(self: *const Packed) []const u16 {
        return switch (self.blocks) {
            .uniform => |*state| state[0..1],
            .four => |entry| entry.palette[0..self.palette],
            .eight => |entry| entry.palette[0..self.palette],
            .sixteen => |entry| &entry.states,
        };
    }
};

/// Where each state is in the palette being made, as of a section: what a packer keeps between them.
pub const Packer = struct {
    /// The section a state was last seen in, and its place in that one's palette.
    seen: [std.math.maxInt(u16) + 1]u32 = @splat(0),
    place: [std.math.maxInt(u16) + 1]u8 = undefined,
    section: u32 = 0,
    /// The states the section being packed holds, in the order met.
    palette: [256]u16 = undefined,

    pub fn pack(self: *Packer, states: *const [cells]u16, space: *Packed.Space) Packed {
        if (self.section == std.math.maxInt(u32)) {
            @memset(&self.seen, 0);
            self.section = 0;
        }
        self.section += 1;
        // The states it holds, in the order met, as far as one byte tells them apart.
        const palette = &self.palette;
        var count: u16 = 0;
        const narrow = for (states) |state| {
            if (self.seen[state] == self.section) continue;
            if (count == palette.len) break false;
            self.seen[state] = self.section;
            self.place[state] = @intCast(count);
            palette[count] = state;
            count += 1;
        } else true;
        if (!narrow) {
            space.sixteen.states = states.*;
            return .{ .blocks = .{ .sixteen = &space.sixteen } };
        }
        if (count == 1) return .{ .blocks = .{ .uniform = palette[0] } };
        if (count <= 16) {
            space.four.palette = @splat(0);
            @memcpy(space.four.palette[0..count], palette[0..count]);
            for (&space.four.words, 0..) |*word, group| {
                var packed_row: u64 = 0;
                for (states[group * 16 ..][0..16], 0..) |state, x| packed_row |= @as(u64, self.place[state]) << @intCast(x * 4);
                word.* = packed_row;
            }
            return .{ .blocks = .{ .four = &space.four }, .palette = count };
        }
        space.eight.palette = @splat(0);
        @memcpy(space.eight.palette[0..count], palette[0..count]);
        for (&space.eight.bytes, states) |*byte, state| byte.* = self.place[state];
        return .{ .blocks = .{ .eight = &space.eight }, .palette = count };
    }
};

/// A section's blocks where they lie, until the next set.
pub const View = struct {
    owner: *const Sections,
    stamp: u64,
    blocks: Cells,

    pub fn get(self: View, index: u12) u16 {
        self.check();
        return self.blocks.get(index);
    }

    /// The sixteen blocks along x at a row: `y << 4 | z`.
    pub fn row(self: View, index: u8) [16]u16 {
        self.check();
        return self.blocks.row(index);
    }

    /// Every block, for what takes a section whole.
    pub fn copy(self: View, output: *[cells]u16) void {
        self.check();
        for (0..cells / 16) |index| output[index * 16 ..][0..16].* = self.blocks.row(@intCast(index));
    }

    /// The one state the section is made of, if it is known to be.
    pub fn uniform(self: View) ?u16 {
        self.check();
        return if (self.blocks == .uniform) self.blocks.uniform else null;
    }

    fn check(self: View) void {
        // A set since moved or changed what this points at.
        assert(self.stamp == self.owner.stamp);
    }
};

pub const Sections = struct {
    /// An entry's section, by its place among the refs, and how much of its palette is used.
    const Owner = struct { ref: u32, palette: u16 };

    fn Table(comptime Entry: type) type {
        return struct {
            entries: Pages.Array(Entry),
            owners: Pages.Array(Owner),
        };
    }

    /// By state, bits whoever reads wants to know a section may hold. By section, those it may: those
    /// of every state in it since it came in, so a bit stays while its column does.
    marks: []const u8,
    /// By section, known up to the end of the last row a section came into: past it none is loaded,
    /// marked or stamped, so room for every row costs nothing until columns come.
    marked: Reserved(u8),
    /// By section, the stamp of its last change: what was read of it then reads the same now while it
    /// is the same.
    stamps: Reserved(u64),
    sections_max: usize,
    refs: Reserved(Ref),
    four: Table(Four),
    eight: Table(Eight),
    sixteen: Table(Sixteen),
    /// Rises with every change, so a view kept past one is told from one that may be read.
    stamp: u64 = 1,

    /// For columns of at most `sections_max` sections, each with a row below `rows`.
    pub fn init(allocator: std.mem.Allocator, pool: *Pages.Pool, marks: []const u8, rows: usize, sections_max: usize) !Sections {
        if (marks.len == 0 or marks.len > std.math.maxInt(u16) + 1 or rows == 0 or sections_max == 0) return error.InvalidConfiguration;
        const total = try std.math.mul(usize, rows, sections_max);
        if (total > std.math.maxInt(u32)) return error.InvalidConfiguration;
        return .{
            .marks = marks,
            .marked = try .init(allocator, total),
            .stamps = try .init(allocator, total),
            .sections_max = sections_max,
            .refs = try .init(allocator, total),
            .four = .{ .entries = try .init(allocator, pool), .owners = try .init(allocator, pool) },
            .eight = .{ .entries = try .init(allocator, pool), .owners = try .init(allocator, pool) },
            .sixteen = .{ .entries = try .init(allocator, pool), .owners = try .init(allocator, pool) },
        };
    }

    pub fn isLoaded(self: *const Sections, row: u32, section: usize) bool {
        const at = self.refOf(row, section);
        return at < self.refs.high and self.refs.at(at).* != Ref.unloaded;
    }

    /// A loaded section's blocks.
    pub fn view(self: *const Sections, row: u32, section: usize) View {
        const ref = self.refs.at(self.refOf(row, section)).*;
        assert(ref != Ref.unloaded);
        return .{ .owner = self, .stamp = self.stamp, .blocks = switch (ref.width) {
            .uniform => .{ .uniform = @intCast(ref.at) },
            .four => .{ .four = self.four.entries.at(ref.at) },
            .eight => .{ .eight = self.eight.entries.at(ref.at) },
            .sixteen => .{ .sixteen = self.sixteen.entries.at(ref.at) },
        } };
    }

    /// The bits a section may hold.
    pub fn marksOf(self: *const Sections, row: u32, section: usize) u8 {
        const at = self.refOf(row, section);
        return if (at < self.marked.high) self.marked.at(at).* else 0;
    }

    pub fn stampOf(self: *const Sections, row: u32, section: usize) u64 {
        const at = self.refOf(row, section);
        return if (at < self.stamps.high) self.stamps.at(at).* else 0;
    }

    /// Brings a section in. One holding a state there is none of went bad, and is refused whole.
    pub fn load(self: *Sections, row: u32, section: usize, given: Packed) !void {
        const at: u32 = @intCast(self.refOf(row, section));
        // The row's sections are known from now on, unloaded until they come.
        const row_end = self.refOf(row, 0) + self.sections_max;
        self.refs.fillTo(row_end, .unloaded) catch unreachable;
        self.marked.fillTo(row_end, 0) catch unreachable;
        self.stamps.fillTo(row_end, 0) catch unreachable;
        assert(self.refs.at(at).* == Ref.unloaded);
        var marked: u8 = 0;
        for (given.states()) |state| {
            if (state >= self.marks.len) return error.Corrupt;
            marked |= self.marks[state];
        }
        const ref: Ref = switch (given.blocks) {
            .uniform => |state| .of(state),
            .four => |entry| ref: {
                const index = try add(Four, &self.four, at, given.palette);
                self.four.entries.at(index).* = entry.*;
                break :ref .{ .at = @intCast(index), .width = .four };
            },
            .eight => |entry| ref: {
                const index = try add(Eight, &self.eight, at, given.palette);
                self.eight.entries.at(index).* = entry.*;
                break :ref .{ .at = @intCast(index), .width = .eight };
            },
            .sixteen => |entry| ref: {
                const index = try add(Sixteen, &self.sixteen, at, 0);
                self.sixteen.entries.at(index).* = entry.*;
                break :ref .{ .at = @intCast(index), .width = .sixteen };
            },
        };
        self.stamp += 1;
        self.stamps.at(at).* = self.stamp;
        self.refs.at(at).* = ref;
        self.marked.at(at).* = marked;
    }

    /// A column's sections go.
    pub fn unload(self: *Sections, row: u32) void {
        self.stamp += 1;
        // Past the last row a section came into, none is loaded.
        if (self.refOf(row, 0) >= self.refs.high) return;
        for (0..self.sections_max) |section| {
            const at = self.refOf(row, section);
            self.drop(self.refs.at(at).*);
            self.refs.at(at).* = .unloaded;
            self.marked.at(at).* = 0;
            self.stamps.at(at).* = 0;
        }
    }

    /// Sets a block of a loaded section, and gives what it was. Memory used up changes nothing, nor
    /// does a state there is none of.
    pub fn set(self: *Sections, row: u32, section: usize, index: u12, state: u16) !u16 {
        if (state >= self.marks.len) return error.Corrupt;
        const at = self.refOf(row, section);
        const old = self.view(row, section).blocks.get(index);
        if (old == state) return old;
        try self.write(at, index, state);
        self.stamp += 1;
        self.stamps.at(at).* = self.stamp;
        self.marked.at(at).* |= self.marks[state];
        return old;
    }

    fn write(self: *Sections, at: usize, index: u12, state: u16) !void {
        while (true) {
            const ref = self.refs.at(at).*;
            assert(ref != Ref.unloaded);
            switch (ref.width) {
                .uniform => {
                    const entry_at = try add(Four, &self.four, @intCast(at), 2);
                    const entry = self.four.entries.at(entry_at);
                    entry.* = .{ .palette = @splat(0), .words = @splat(0) };
                    entry.palette[0] = @intCast(ref.at);
                    entry.palette[1] = state;
                    self.refs.at(at).* = .{ .at = @intCast(entry_at), .width = .four };
                    setFour(entry, index, 1);
                    return;
                },
                .four => {
                    const entry = self.four.entries.at(ref.at);
                    if (slotOf(&entry.palette, &self.four.owners.at(ref.at).palette, state)) |slot| return setFour(entry, index, @intCast(slot));
                    const wide_at = try add(Eight, &self.eight, @intCast(at), 16);
                    const wide = self.eight.entries.at(wide_at);
                    wide.palette = @splat(0);
                    wide.palette[0..16].* = entry.palette;
                    for (&wide.bytes, 0..) |*byte, cell| byte.* = @as(u4, @truncate(entry.words[cell >> 4] >> @intCast((cell & 15) * 4)));
                    self.drop(ref);
                    self.refs.at(at).* = .{ .at = @intCast(wide_at), .width = .eight };
                },
                .eight => {
                    const entry = self.eight.entries.at(ref.at);
                    if (slotOf(&entry.palette, &self.eight.owners.at(ref.at).palette, state)) |slot| {
                        entry.bytes[index] = @intCast(slot);
                        return;
                    }
                    const wide_at = try add(Sixteen, &self.sixteen, @intCast(at), 0);
                    const wide = self.sixteen.entries.at(wide_at);
                    for (&wide.states, entry.bytes) |*into, byte| into.* = entry.palette[byte];
                    self.drop(ref);
                    self.refs.at(at).* = .{ .at = @intCast(wide_at), .width = .sixteen };
                },
                .sixteen => {
                    self.sixteen.entries.at(ref.at).states[index] = state;
                    return;
                },
            }
        }
    }

    fn setFour(entry: *Four, index: u12, slot: u4) void {
        const shift: u6 = @as(u6, @as(u4, @truncate(index))) * 4;
        const word = &entry.words[index >> 4];
        word.* = word.* & ~(@as(u64, 15) << shift) | @as(u64, slot) << shift;
    }

    /// A state's place in a palette, taking a new one if there is room.
    fn slotOf(palette: []u16, used: *u16, state: u16) ?usize {
        if (std.mem.indexOfScalar(u16, palette[0..used.*], state)) |slot| return slot;
        if (used.* == palette.len) return null;
        palette[used.*] = state;
        used.* += 1;
        return used.* - 1;
    }

    fn add(comptime Entry: type, table: *Table(Entry), ref: u32, palette: u16) !usize {
        const index = try table.entries.grow();
        errdefer table.entries.pop();
        _ = try table.owners.append(.{ .ref = ref, .palette = palette });
        return index;
    }

    /// An entry goes, the last of its table moving into its place.
    fn drop(self: *Sections, ref: Ref) void {
        switch (ref.width) {
            .uniform => {},
            .four => self.dropFrom(Four, &self.four, ref),
            .eight => self.dropFrom(Eight, &self.eight, ref),
            .sixteen => self.dropFrom(Sixteen, &self.sixteen, ref),
        }
    }

    fn dropFrom(self: *Sections, comptime Entry: type, table: *Table(Entry), ref: Ref) void {
        const last = table.entries.len - 1;
        if (ref.at != last) {
            table.entries.at(ref.at).* = table.entries.at(last).*;
            const moved = table.owners.at(last).*;
            table.owners.at(ref.at).* = moved;
            assert(self.refs.at(moved.ref).* == Ref{ .at = @intCast(last), .width = ref.width });
            self.refs.at(moved.ref).* = ref;
        }
        table.entries.pop();
        table.owners.pop();
    }

    fn refOf(self: *const Sections, row: u32, section: usize) usize {
        assert(section < self.sections_max);
        return @as(usize, row) * self.sections_max + section;
    }
};

const testing = std.testing;

fn testMarks() [1024]u8 {
    var marks: [1024]u8 = @splat(0);
    for (&marks, 0..) |*of, state| of.* = @as(u8, 1) << @intCast(state % 8);
    return marks;
}

test "memory used up fails the set and changes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const marks = testMarks();
    // Room for one page of entries and one of their owners.
    var pool = try Pages.Pool.init(arena.allocator(), 2 * Pages.page_bytes);
    var sections = try Sections.init(arena.allocator(), &pool, &marks, 1, 64);
    for (0..64) |section| try sections.load(0, section, .{ .blocks = .{ .uniform = 4 } });
    const per_page = Pages.page_bytes / @sizeOf(Four);
    for (0..per_page) |section| _ = try sections.set(0, section, 7, 9);
    try testing.expectError(error.MemoryExhausted, sections.set(0, per_page, 7, 9));
    const full = sections.view(0, per_page);
    try testing.expectEqual(@as(?u16, 4), full.uniform());
    try testing.expectEqual(marks[4], sections.marksOf(0, per_page));
    // The palette of one runs out, and there is no page for a wider entry.
    for (0..14) |at| _ = try sections.set(0, 0, @intCast(at), @intCast(100 + at));
    try testing.expectError(error.MemoryExhausted, sections.set(0, 0, 20, 500));
    try testing.expectEqual(@as(u16, 4), sections.view(0, 0).get(20));
    try testing.expectEqual(@as(u16, 9), sections.view(0, 1).get(7));
    // What is there already can still be set.
    _ = try sections.set(0, 0, 20, 101);
    try testing.expectEqual(@as(u16, 101), sections.view(0, 0).get(20));
}
