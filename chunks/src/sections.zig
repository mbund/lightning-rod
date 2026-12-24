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
const Holder = Pages.Holder;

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

    /// The marks of every state it holds. One holding a state there is none of went bad.
    pub fn markedBy(self: *const Packed, marks: []const u8) error{Corrupt}!u8 {
        var marked: u8 = 0;
        for (self.states()) |state| {
            if (state >= marks.len) return error.Corrupt;
            marked |= marks[state];
        }
        return marked;
    }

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

/// A section packed into pages the tick is to take over: its state, or its entry among those of its
/// width in them.
pub const Filed = struct {
    ref: Ref,
    palette: u16,
    /// What it may hold, as the sections mark it.
    marked: u8,
};

/// Sections packed away from the tick, by width, for it to take over whole.
pub const Filled = struct {
    four: Pages.Filled(Four),
    eight: Pages.Filled(Eight),
    sixteen: Pages.Filled(Sixteen),

    /// For pages of a stock of at most `room`.
    pub fn init(allocator: std.mem.Allocator, room: usize) !Filled {
        return .{ .four = try .init(allocator, room), .eight = try .init(allocator, room), .sixteen = try .init(allocator, room) };
    }

    /// Pages these take more of the stock.
    pub fn needs(self: *const Filled, sections: []const Packed) usize {
        var counts: [4]usize = @splat(0);
        for (sections) |section| counts[@backingInt(@as(Width, section.blocks))] += 1;
        return self.four.needs(counts[@backingInt(Width.four)]) + self.eight.needs(counts[@backingInt(Width.eight)]) + self.sixteen.needs(counts[@backingInt(Width.sixteen)]);
    }

    /// One more, which the stock has the pages for.
    pub fn add(self: *Filled, stock: *Pages.Stock, section: Packed, marked: u8) Filed {
        const ref: Ref = switch (section.blocks) {
            .uniform => |state| .of(state),
            .four => |entry| .{ .at = @intCast(self.four.add(stock, entry)), .width = .four },
            .eight => |entry| .{ .at = @intCast(self.eight.add(stock, entry)), .width = .eight },
            .sixteen => |entry| .{ .at = @intCast(self.sixteen.add(stock, entry)), .width = .sixteen },
        };
        return .{ .ref = ref, .palette = section.palette, .marked = marked };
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
    /// By state, bits whoever reads wants to know a section may hold. By section, those it may: those
    /// of every state in it since it came in, so a bit stays while its column does.
    marks: []const u8,
    /// Rows a section came into at some time. What is kept by section is written a row at a time as
    /// its first comes in and read of these alone, so a column costs its own sections, whatever its
    /// row, and room for every row costs nothing until columns come.
    known: std.DynamicBitSetUnmanaged,
    marked: []u8,
    /// By section, the stamp of its last change: what was read of it then reads the same now while it
    /// is the same.
    stamps: []u64,
    sections_max: usize,
    refs: []Ref,
    four: Pages.Held(Four),
    eight: Pages.Held(Eight),
    sixteen: Pages.Held(Sixteen),
    /// Rises with every change, so a view kept past one is told from one that may be read.
    stamp: u64 = 1,

    /// For columns of at most `sections_max` sections, each with a row below `rows`.
    pub fn init(allocator: std.mem.Allocator, pool: *Pages.Pool, marks: []const u8, rows: usize, sections_max: usize) !Sections {
        if (marks.len == 0 or marks.len > std.math.maxInt(u16) + 1 or rows == 0 or sections_max == 0) return error.InvalidConfiguration;
        const total = try std.math.mul(usize, rows, sections_max);
        if (total > std.math.maxInt(u32)) return error.InvalidConfiguration;
        return .{
            .marks = marks,
            .known = try .initEmpty(allocator, rows),
            .marked = try Reserved(u8).places(allocator, total),
            .stamps = try Reserved(u64).places(allocator, total),
            .sections_max = sections_max,
            .refs = try Reserved(Ref).places(allocator, total),
            .four = try .init(allocator, pool),
            .eight = try .init(allocator, pool),
            .sixteen = try .init(allocator, pool),
        };
    }

    pub fn isLoaded(self: *const Sections, row: u32, section: usize) bool {
        return self.known.isSet(row) and self.refs[self.refOf(row, section)] != Ref.unloaded;
    }

    /// A loaded section's blocks.
    pub fn view(self: *const Sections, row: u32, section: usize) View {
        assert(self.known.isSet(row));
        const ref = self.refs[self.refOf(row, section)];
        assert(ref != Ref.unloaded);
        return .{ .owner = self, .stamp = self.stamp, .blocks = switch (ref.width) {
            .uniform => .{ .uniform = @intCast(ref.at) },
            .four => .{ .four = self.four.at(ref.at) },
            .eight => .{ .eight = self.eight.at(ref.at) },
            .sixteen => .{ .sixteen = self.sixteen.at(ref.at) },
        } };
    }

    /// The bits a section may hold.
    pub fn marksOf(self: *const Sections, row: u32, section: usize) u8 {
        return if (self.known.isSet(row)) self.marked[self.refOf(row, section)] else 0;
    }

    pub fn stampOf(self: *const Sections, row: u32, section: usize) u64 {
        return if (self.known.isSet(row)) self.stamps[self.refOf(row, section)] else 0;
    }

    /// Brings a section in, its entry copied. One holding a state there is none of went bad, and is
    /// refused whole.
    pub fn load(self: *Sections, row: u32, section: usize, given: Packed) !void {
        const at = self.place(row, section);
        const marked = try given.markedBy(self.marks);
        const holder = holderOf(at, given.palette);
        const ref: Ref = switch (given.blocks) {
            .uniform => |state| .of(state),
            .four => |entry| ref: {
                const index = try self.four.add(holder);
                self.four.at(index).* = entry.*;
                break :ref .{ .at = @intCast(index), .width = .four };
            },
            .eight => |entry| ref: {
                const index = try self.eight.add(holder);
                self.eight.at(index).* = entry.*;
                break :ref .{ .at = @intCast(index), .width = .eight };
            },
            .sixteen => |entry| ref: {
                const index = try self.sixteen.add(holder);
                self.sixteen.at(index).* = entry.*;
                break :ref .{ .at = @intCast(index), .width = .sixteen };
            },
        };
        self.came(at, ref, marked);
    }

    /// Where a section comes in, those of its row known from now on, unloaded until they come.
    fn place(self: *Sections, row: u32, section: usize) usize {
        if (!self.known.isSet(row)) {
            self.known.set(row);
            self.clear(row);
        }
        const at = self.refOf(row, section);
        assert(self.refs[at] == Ref.unloaded);
        return at;
    }

    /// None of a row's sections is loaded, marked or stamped.
    fn clear(self: *Sections, row: u32) void {
        const first = self.refOf(row, 0);
        @memset(self.refs[first..][0..self.sections_max], .unloaded);
        @memset(self.marked[first..][0..self.sections_max], 0);
        @memset(self.stamps[first..][0..self.sections_max], 0);
    }

    fn came(self: *Sections, at: usize, ref: Ref, marked: u8) void {
        self.stamp += 1;
        self.stamps[at] = self.stamp;
        self.refs[at] = ref;
        self.marked[at] = marked;
    }

    /// Where the entries of sections taken over lie.
    pub const Adopted = struct {
        four: Pages.Adopted,
        eight: Pages.Adopted,
        sixteen: Pages.Adopted,

        fn of(self: *const Adopted, ref: Ref) Ref {
            const at: usize = switch (ref.width) {
                .uniform => return ref,
                .four => self.four.of(ref.at),
                .eight => self.eight.of(ref.at),
                .sixteen => self.sixteen.of(ref.at),
            };
            return .{ .at = @intCast(at), .width = ref.width };
        }
    };

    /// Takes over the pages sections were packed into. Each of those sections then comes in with
    /// `bring`, or once all that do have, goes with `refuse`, before anything else here changes.
    pub fn adopt(self: *Sections, filled: *Filled) !Adopted {
        return .{ .four = try self.four.adopt(&filled.four), .eight = try self.eight.adopt(&filled.eight), .sixteen = try self.sixteen.adopt(&filled.sixteen) };
    }

    /// Brings a section taken over in where it lies.
    pub fn bring(self: *Sections, row: u32, section: usize, filed: Filed, adopted: *const Adopted) void {
        const at = self.place(row, section);
        const ref = adopted.of(filed.ref);
        const holder = holderOf(at, filed.palette);
        switch (ref.width) {
            .uniform => {},
            .four => self.four.hold(ref.at, holder),
            .eight => self.eight.hold(ref.at, holder),
            .sixteen => self.sixteen.hold(ref.at, holder),
        }
        self.came(at, ref, filed.marked);
    }

    /// Lets a section taken over go that nobody wants any more.
    pub fn refuse(self: *Sections, filed: Filed, adopted: *const Adopted) void {
        self.drop(adopted.of(filed.ref));
    }

    /// A column's sections go.
    pub fn unload(self: *Sections, row: u32) void {
        self.stamp += 1;
        if (!self.known.isSet(row)) return;
        for (self.refs[self.refOf(row, 0)..][0..self.sections_max]) |ref| self.drop(ref);
        self.clear(row);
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
        self.stamps[at] = self.stamp;
        self.marked[at] |= self.marks[state];
        return old;
    }

    fn write(self: *Sections, at: usize, index: u12, state: u16) !void {
        while (true) {
            const ref = self.refs[at];
            assert(ref != Ref.unloaded);
            switch (ref.width) {
                .uniform => {
                    const entry_at = try self.four.add(holderOf(at, 2));
                    const entry = self.four.at(entry_at);
                    entry.* = .{ .palette = @splat(0), .words = @splat(0) };
                    entry.palette[0] = @intCast(ref.at);
                    entry.palette[1] = state;
                    self.refs[at] = .{ .at = @intCast(entry_at), .width = .four };
                    setFour(entry, index, 1);
                    return;
                },
                .four => {
                    const entry = self.four.at(ref.at);
                    if (slotOf(&entry.palette, &self.four.holders.at(ref.at).used, state)) |slot| return setFour(entry, index, @intCast(slot));
                    const wide_at = try self.eight.add(holderOf(at, 16));
                    const wide = self.eight.at(wide_at);
                    wide.palette = @splat(0);
                    wide.palette[0..16].* = entry.palette;
                    for (&wide.bytes, 0..) |*byte, cell| byte.* = @as(u4, @truncate(entry.words[cell >> 4] >> @intCast((cell & 15) * 4)));
                    self.drop(ref);
                    self.refs[at] = .{ .at = @intCast(wide_at), .width = .eight };
                },
                .eight => {
                    const entry = self.eight.at(ref.at);
                    if (slotOf(&entry.palette, &self.eight.holders.at(ref.at).used, state)) |slot| {
                        entry.bytes[index] = @intCast(slot);
                        return;
                    }
                    const wide_at = try self.sixteen.add(holderOf(at, 0));
                    const wide = self.sixteen.at(wide_at);
                    for (&wide.states, entry.bytes) |*into, byte| into.* = entry.palette[byte];
                    self.drop(ref);
                    self.refs[at] = .{ .at = @intCast(wide_at), .width = .sixteen };
                },
                .sixteen => {
                    self.sixteen.at(ref.at).states[index] = state;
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

    fn holderOf(at: usize, palette: u16) Holder {
        return .{ .ref = @intCast(at), .used = palette };
    }

    /// An entry goes, the last of its width moving into its place.
    fn drop(self: *Sections, ref: Ref) void {
        const moved = switch (ref.width) {
            .uniform => null,
            .four => self.four.drop(ref.at),
            .eight => self.eight.drop(ref.at),
            .sixteen => self.sixteen.drop(ref.at),
        } orelse return;
        assert(self.refs[moved.ref].width == ref.width);
        self.refs[moved.ref] = .{ .at = @intCast(moved.to), .width = ref.width };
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

test "a column costs its own sections, whatever its row, the first of them to come too" {
    const allocator = testing.allocator;
    const rows = 4096;
    const per_row = 24;
    const memory = try allocator.alloc(u8, 4 * 1024 * 1024);
    defer allocator.free(memory);
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    var pool = try Pages.Pool.init(fixed.allocator(), 4 * Pages.page_bytes);
    const marks = testMarks();
    const untouched = 0x5a;
    @memset(memory[fixed.end_index..], untouched);
    var sections = try Sections.init(fixed.allocator(), &pool, &marks, rows, per_row);
    const before = std.mem.countScalar(u8, memory, untouched);
    for (0..per_row) |section| try sections.load(rows - 1, section, .{ .blocks = .{ .uniform = 4 } });
    // A ref, a stamp and marks for each of its sections, and its bit among the rows known.
    const written = before - std.mem.countScalar(u8, memory, untouched);
    try testing.expect(written > 0 and written <= per_row * (@sizeOf(Ref) + @sizeOf(u64) + @sizeOf(u8)) + @sizeOf(usize));
    // Rows before it have none, read or let go.
    try testing.expect(!sections.isLoaded(0, 0) and sections.marksOf(0, 0) == 0 and sections.stampOf(0, 0) == 0);
    sections.unload(0);
    try testing.expect(sections.isLoaded(rows - 1, per_row - 1));
}
