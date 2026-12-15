//! One kind's entities, a row each: the columns of a row side by side in blocks of the entities'
//! pool, each block one page holding as many rows as fit, every field a column of its own.
//!
//! The blocks hold the rows in the tick order, by sequence, and so do the rows in each: going down
//! the order goes down the columns. An entity paused or out of the order keeps its row
//! where it stands, passed over, and one that was never in it stands at a place no member holds,
//! drawn as the order draws its own.
//!
//! Where an entity stands in the order is its directory entry's: its sequence, and whether it is
//! awake. The table follows. Beside it each row has a still bit, which its kind sets after a full
//! tick proved the entity at a fixed point or on a closed form, and whatever could change what
//! that tick read clears (see `Entities.stir`). Nothing moves while a tick runs: an entity coming into memory is
//! appended last, one going is marked dead, one placed again under another sequence is noted, and
//! met at its new place from the list of those moving. `maintain`, once at the end of the tick,
//! applies all of it: each block with something to change is written out once, those moving
//! merged in at their sequences, and the directory told where every moved row went. A record's
//! address holds until then.
//!
//! `Core` is the table without its row type, which the tick order walks; `Table(Row)` gives typed
//! columns over it.

const std = @import("std");
const pool_module = @import("pool.zig");
const directory_module = @import("directory.zig");

const assert = std.debug.assert;
const Pool = pool_module.Pool;
const Array = pool_module.Array;
const Directory = directory_module.Directory;
const Id = directory_module.Id;
const page_bytes = pool_module.page_bytes;
const none = directory_module.none;
const entities_module = @import("entities.zig");
const order_module = @import("order.zig");
const Body = entities_module.Body;
const Kinds = @import("space.zig").Kinds;

pub const Page = *align(page_bytes) [page_bytes]u8;

/// Where a block's columns lie in its page.
pub const Layout = struct {
    rows: u32,
    words: u32,
    alive: usize,
    awake: usize,
    moving: usize,
    still: usize,
    slot: usize,
    sequence: usize,
    columns: []const ColumnAt,
    /// Whether every row starts with its body, which the entities reach any kind's rows by.
    body: bool,

    pub const ColumnAt = struct { offset: usize, size: usize };

    /// The layout for rows of `Row`: the most rows whose columns fit a page.
    pub fn of(comptime Row: type) Layout {
        @setEvalBranchQuota(100_000);
        var count: u32 = 4096;
        while (count > 1 and bytesFor(Row, count) > page_bytes) count = @max(1, @min(count - 1, count * page_bytes / bytesFor(Row, count)));
        if (bytesFor(Row, count) > page_bytes) @compileError("a row of " ++ @typeName(Row) ++ " does not fit a page");
        const words: u32 = (count + 63) / 64;
        const alive = 8;
        const awake = alive + words * 8;
        const moving = awake + words * 8;
        const still = moving + words * 8;
        const slot = still + words * 8;
        const sequence = std.mem.alignForward(usize, slot + count * 4, 8);
        const fields = @typeInfo(Row).@"struct".field_types;
        var columns: [fields.len]ColumnAt = undefined;
        var at: usize = sequence + count * 8;
        for (fields, 0..) |T, index| {
            at = std.mem.alignForward(usize, at, @alignOf(T));
            columns[index] = .{ .offset = at, .size = @sizeOf(T) };
            at += count * @sizeOf(T);
        }
        const final = columns;
        return .{ .rows = count, .words = words, .alive = alive, .awake = awake, .moving = moving, .still = still, .slot = slot, .sequence = sequence, .columns = &final, .body = fields.len > 0 and fields[0] == Body and std.mem.eql(u8, @typeInfo(Row).@"struct".field_names[0], "body") };
    }

    fn bytesFor(comptime Row: type, count: usize) usize {
        const words = (count + 63) / 64;
        var at = 8 + 4 * words * 8;
        at += count * 4;
        at = std.mem.alignForward(usize, at, 8) + count * 8;
        for (@typeInfo(Row).@"struct".field_types) |T| at = std.mem.alignForward(usize, at, @alignOf(T)) + count * @sizeOf(T);
        return at;
    }
};

/// An entity placed again under another sequence, met there by the pass and moved there at the
/// next `maintain`; the id tells it from a later entity in the slot.
pub const Move = struct { sequence: u64, id: Id, slot: u32 };

/// Where a row lies.
pub const Spot = struct { block: Page, row: u32 };

/// A kind told of an entity, by slot, whose rows may say less than it now is.
pub const Owing = struct {
    context: *anyopaque,
    function: *const fn (*anyopaque, u32) void,

    pub fn init(comptime Context: type, context: *Context, comptime function: fn (*Context, u32) void) Owing {
        const Adapter = struct {
            fn owe(raw: *anyopaque, slot: u32) void {
                function(@ptrCast(@alignCast(raw)), slot);
            }
        };
        return .{ .context = context, .function = Adapter.owe };
    }
};

pub const Core = struct {
    pool: *Pool,
    directory: *Directory,
    /// Who hears of an entity whose rows may say less than it now is: stirred, or starting or
    /// stopping its turns. None for a kind whose rows stand for no still ticks.
    owing: ?Owing = null,
    layout: *const Layout,
    /// The blocks in sequence order, and the sequence of each one's first row.
    blocks: Array(u32),
    firsts: Array(u64),
    /// Those placed again since the last `maintain`, for the pass to meet at their new places. One
    /// placed again twice, or resumed while moving, is listed again: the pass meets a place once.
    moves: Array(Move),
    move_count: usize = 0,
    /// Where `maintain` holds the rows moving on their way to their new places.
    staged: Array(u32),
    /// Whether anything waits for `maintain`.
    changed: bool = false,
    /// Rows standing.
    standing_rows: usize = 0,
    /// Where the tick order's pass is in this table.
    cursor: Cursor = .{},

    /// The pass's place among the blocks, and the next awake row there, if found yet; and how far
    /// it is through those moving, of which those from `moves_sorted` on are not yet in sequence
    /// order.
    pub const Cursor = struct {
        block_at: usize = 0,
        row: u32 = 0,
        head: ?Head = null,
        moves_at: usize = 0,
        moves_sorted: usize = 0,
    };

    pub const Head = struct { sequence: u64, slot: u32, id: Id };

    pub fn init(allocator: std.mem.Allocator, pool: *Pool, directory: *Directory, layout: *const Layout) !Core {
        return .{
            .pool = pool,
            .directory = directory,
            .layout = layout,
            .blocks = try .init(allocator, pool),
            .firsts = try .init(allocator, pool),
            .moves = try .init(allocator, pool),
            .staged = try .init(allocator, pool),
        };
    }

    pub fn page(self: *const Core, number: u32) Page {
        return self.pool.bytes(number);
    }

    pub fn counter(block: Page) *u32 {
        return @ptrCast(@alignCast(block[0..4]));
    }

    pub fn slots(self: *const Core, block: Page) [*]u32 {
        return @ptrCast(@alignCast(block[self.layout.slot..]));
    }

    pub fn sequences(self: *const Core, block: Page) [*]u64 {
        return @ptrCast(@alignCast(block[self.layout.sequence..]));
    }

    /// The body of the row at `row`: every row's first group.
    pub fn bodyAt(self: *const Core, block: Page, row: u32) *Body {
        assert(self.layout.body);
        const bodies: [*]Body = @ptrCast(@alignCast(block[self.layout.columns[0].offset..]));
        return &bodies[row];
    }

    pub fn word(_: *const Core, block: Page, offset: usize, at: usize) *u64 {
        const words: [*]u64 = @ptrCast(@alignCast(block[offset..]));
        return &words[at];
    }

    pub fn bit(self: *const Core, block: Page, offset: usize, row: u32) bool {
        return self.word(block, offset, row / 64).* & (@as(u64, 1) << @intCast(row % 64)) != 0;
    }

    pub fn setBit(self: *const Core, block: Page, offset: usize, row: u32, value: bool) void {
        const mask = @as(u64, 1) << @intCast(row % 64);
        const at = self.word(block, offset, row / 64);
        if (value) at.* |= mask else at.* &= ~mask;
    }

    /// The awake rows standing in a word of a block.
    pub fn awakeWord(self: *const Core, block: Page, at: usize) u64 {
        return self.word(block, self.layout.awake, at).* & self.word(block, self.layout.alive, at).*;
    }

    fn fresh(self: *Core) !u32 {
        const number = self.pool.take() catch return error.MemoryExhausted;
        const block = self.page(number);
        counter(block).* = 0;
        for (0..self.layout.words) |at| {
            self.word(block, self.layout.alive, at).* = 0;
            self.word(block, self.layout.awake, at).* = 0;
            self.word(block, self.layout.moving, at).* = 0;
            self.word(block, self.layout.still, at).* = 0;
        }
        return number;
    }

    /// Where an entity's row lies, good until the next `maintain`.
    pub fn spot(self: *const Core, slot: u32) Spot {
        const entry = self.directory.entry(slot);
        assert(entry.block != none);
        return .{ .block = self.page(entry.block), .row = entry.row };
    }

    fn copyRow(self: *const Core, from: Page, from_row: u32, to: Page, to_row: u32) void {
        for (self.layout.columns) |column| {
            const source = from[column.offset + from_row * column.size ..][0..column.size];
            @memcpy(to[column.offset + to_row * column.size ..][0..column.size], source);
        }
    }

    /// A row for an entity coming into memory, last. One whose place in the order comes before the
    /// last row's is met there from those moving, and moves there at `maintain`; one out of the
    /// order stands at a place no member holds. Its columns are the caller's to fill.
    pub fn addRow(self: *Core, slot: u32) !Spot {
        const entry = self.directory.entry(slot);
        assert(entry.block == none);
        const in_place = entry.sequence == 0 or entry.sequence > self.lastSequence();
        if (!in_place) try self.moves.ensure(self.move_count + 1);
        const sequence = if (entry.sequence != 0 and in_place) entry.sequence else self.directory.drawSequence();
        var number: u32 = if (self.blocks.len > 0) self.blocks.at(self.blocks.len - 1).* else none;
        if (number != none and counter(self.page(number)).* == self.layout.rows) number = none;
        if (number == none) {
            number = try self.fresh();
            errdefer self.pool.give(number);
            try self.blocks.ensure(self.blocks.len + 1);
            try self.firsts.ensure(self.firsts.len + 1);
            self.blocks.at(self.blocks.len - 1).* = number;
            self.firsts.at(self.firsts.len - 1).* = sequence;
        }
        self.standing_rows += 1;
        const at = self.place(number, slot, sequence, entry.awake, false);
        if (!in_place) {
            self.setBit(at.block, self.layout.moving, at.row, true);
            self.pushMove(slot, entry.id, entry.sequence);
        }
        return at;
    }

    /// The sequence of the last row, standing or not: every place after it is free.
    fn lastSequence(self: *const Core) u64 {
        if (self.blocks.len == 0) return 0;
        const block = self.page(self.blocks.at(self.blocks.len - 1).*);
        return self.sequences(block)[counter(block).* - 1];
    }

    fn place(self: *Core, number: u32, slot: u32, sequence: u64, awake: bool, still: bool) Spot {
        const block = self.page(number);
        const row = counter(block).*;
        counter(block).* = row + 1;
        self.slots(block)[row] = slot;
        self.sequences(block)[row] = sequence;
        self.setBit(block, self.layout.alive, row, true);
        self.setBit(block, self.layout.awake, row, awake);
        self.setBit(block, self.layout.moving, row, false);
        self.setBit(block, self.layout.still, row, still);
        const entry = self.directory.entry(slot);
        entry.block = number;
        entry.row = @intCast(row);
        return .{ .block = block, .row = row };
    }

    /// Room made for it first.
    fn pushMove(self: *Core, slot: u32, id: Id, sequence: u64) void {
        self.moves.at(self.move_count).* = .{ .sequence = sequence, .id = id, .slot = slot };
        self.move_count += 1;
        self.changed = true;
    }

    /// The entity leaves: its row stays until `maintain`, passed over.
    pub fn remove(self: *Core, slot: u32) void {
        const entry = self.directory.entry(slot);
        assert(entry.block != none);
        const block = self.page(entry.block);
        self.setBit(block, self.layout.alive, entry.row, false);
        self.setBit(block, self.layout.awake, entry.row, false);
        self.setBit(block, self.layout.moving, entry.row, false);
        self.setBit(block, self.layout.still, entry.row, false);
        self.standing_rows -= 1;
        entry.block = none;
        self.changed = true;
    }

    /// The order says whether the entity is walked: its bit. One passed over or out of the order
    /// is still no longer: what it read may change while it waits.
    pub fn showAwake(self: *Core, slot: u32) void {
        const entry = self.directory.entry(slot);
        if (entry.block == none) return;
        self.setBit(self.page(entry.block), self.layout.awake, entry.row, entry.awake);
        self.setBit(self.page(entry.block), self.layout.still, entry.row, false);
    }

    /// Its kind hears its rows may say less than the entity in a slot now is. One without a row
    /// yet is coming into memory, and its kind sees to it.
    pub fn owe(self: *const Core, slot: u32) void {
        const owing = self.owing orelse return;
        if (self.directory.entry(slot).block == none) return;
        owing.function(owing.context, slot);
    }

    /// Whether the row was marked still by its kind.
    pub fn isStill(self: *const Core, block: Page, row: u32) bool {
        return self.bit(block, self.layout.still, row);
    }

    /// Its kind marks the row still, or not.
    pub fn setStill(self: *const Core, block: Page, row: u32, value: bool) void {
        self.setBit(block, self.layout.still, row, value);
    }

    /// Whether the row takes its turn: standing, awake and not moving to another place.
    pub fn takesTurn(self: *const Core, block: Page, row: u32) bool {
        const w = row / 64;
        const mask = @as(u64, 1) << @intCast(row % 64);
        return self.awakeWord(block, w) & ~self.word(block, self.layout.moving, w).* & mask != 0;
    }

    /// The entity is in the order again, or awake again, at its entry's sequence: a row placed
    /// again under another is met there by the pass from those moving, and moves there at the
    /// next `maintain`. True if it moves.
    pub fn comeBack(self: *Core, slot: u32) !bool {
        const entry = self.directory.entry(slot);
        if (entry.block == none) return false;
        const block = self.page(entry.block);
        self.setBit(block, self.layout.awake, entry.row, entry.awake);
        self.setBit(block, self.layout.still, entry.row, false);
        self.owe(slot);
        if (self.sequences(block)[entry.row] == entry.sequence) return false;
        try self.moves.ensure(self.move_count + 1);
        self.setBit(block, self.layout.moving, entry.row, true);
        self.pushMove(slot, entry.id, entry.sequence);
        return true;
    }

    /// Once a tick, when nothing holds a row: the dead go, and those placed again come among the
    /// rest at their sequences. Each block with something to change is written out once; the rest
    /// are not touched.
    pub fn maintain(self: *Core) !void {
        self.cursor = .{};
        if (!self.changed) return;
        self.changed = false;
        // Those placed again and still in the order: staged, their rows dead, and listed once each.
        var inserts: usize = 0;
        for (0..self.blocks.len) |at| {
            const block = self.page(self.blocks.at(at).*);
            const count = counter(block).*;
            for (0..self.layout.words) |w| {
                var moving = self.word(block, self.layout.moving, w).* & self.word(block, self.layout.alive, w).*;
                while (moving != 0) : (moving &= moving - 1) {
                    const row: u32 = @intCast(w * 64 + @ctz(moving));
                    if (row >= count) break;
                    self.setBit(block, self.layout.moving, row, false);
                    const slot = self.slots(block)[row];
                    const entry = self.directory.entry(slot);
                    // Out of the order again, it stays where it stands.
                    if (entry.sequence == 0 or entry.sequence == self.sequences(block)[row]) continue;
                    const to = try self.stage(slot, entry.sequence);
                    self.copyRow(block, row, to.block, to.row);
                    self.setBit(block, self.layout.alive, row, false);
                    // Every row moving was listed once at least.
                    assert(inserts < self.move_count);
                    self.moves.at(inserts).* = .{ .sequence = entry.sequence, .id = entry.id, .slot = slot };
                    inserts += 1;
                }
            }
        }
        self.move_count = inserts;
        self.sortMovesFrom(0);
        self.move_count = 0;
        try self.rebuild(.{ .values = &self.moves, .start = 0, .end = inserts });
        // Every row staged was taken in.
        for (0..self.staged.len) |at| {
            assert(!self.hasStanding(self.page(self.staged.at(at).*)));
            self.pool.give(self.staged.at(at).*);
        }
        self.staged.clear();
    }

    /// A row moving held apart while the blocks are written, with its new sequence.
    fn stage(self: *Core, slot: u32, sequence: u64) !Spot {
        var number: u32 = if (self.staged.len > 0) self.staged.at(self.staged.len - 1).* else none;
        if (number != none and counter(self.page(number)).* == self.layout.rows) number = none;
        if (number == none) {
            number = try self.fresh();
            errdefer self.pool.give(number);
            _ = try self.staged.append(number);
        }
        return self.place(number, slot, sequence, self.directory.entry(slot).awake, false);
    }

    fn hasStanding(self: *const Core, block: Page) bool {
        for (0..self.layout.words) |w| if (self.word(block, self.layout.alive, w).* != 0) return true;
        return false;
    }

    pub fn moveBefore(_: void, a: Move, b: Move) bool {
        return a.sequence < b.sequence;
    }

    /// Some of those moving, by sequence, where they lie in the pool.
    const Inserts = struct {
        values: *const Array(Move),
        start: usize,
        end: usize,

        fn len(self: Inserts) usize {
            return self.end - self.start;
        }

        fn at(self: Inserts, index: usize) Move {
            return self.values.at(self.start + index).*;
        }

        fn part(self: Inserts, from: usize, to: usize) Inserts {
            return .{ .values = self.values, .start = self.start + from, .end = self.start + to };
        }
    };

    /// The blocks again: each with dead rows or some moving into its range written once to fresh
    /// blocks in its place, those with nothing to change left alone.
    fn rebuild(self: *Core, inserts: Inserts) !void {
        var at: usize = 0;
        var next_insert: usize = 0;
        while (at < self.blocks.len) {
            const block = self.page(self.blocks.at(at).*);
            // Those whose place is in this block: before the next block's first row.
            const ending = self.insertsBefore(inserts, next_insert, at + 1);
            const mine = inserts.part(next_insert, ending);
            next_insert = ending;
            if (!self.hasDead(block) and mine.len() == 0) {
                at += 1;
                continue;
            }
            at = try self.rewrite(at, mine);
            // A thin block written takes in the next if both fit in one and none of those moving
            // belong between the next's rows.
            if (at < self.blocks.len) {
                const thin = self.page(self.blocks.at(at - 1).*);
                const next = self.page(self.blocks.at(at).*);
                const theirs = self.insertsBefore(inserts, next_insert, at + 1) - next_insert;
                if (theirs == 0 and counter(thin).* < self.layout.rows / 2 and counter(thin).* + self.standing(next) <= self.layout.rows) {
                    self.mergeInto(self.blocks.at(at - 1).*, next);
                    at += 1;
                }
            }
        }
        // Those moving past every block.
        for (next_insert..inserts.len()) |index| try self.moveIn(inserts.at(index).slot);
        // Blocks left empty go back, and every block's first sequence is set again.
        var kept: usize = 0;
        for (0..self.blocks.len) |index| {
            const number = self.blocks.at(index).*;
            if (counter(self.page(number)).* == 0) {
                self.pool.give(number);
                continue;
            }
            self.blocks.at(kept).* = number;
            self.firsts.at(kept).* = self.sequences(self.page(number))[0];
            kept += 1;
        }
        while (self.blocks.len > kept) {
            self.blocks.pop();
            self.firsts.pop();
        }
    }

    /// Where those moving from `from` on stop belonging before block `at`: those placed
    /// before its first row, all of them past the last block.
    fn insertsBefore(self: *const Core, inserts: Inserts, from: usize, at: usize) usize {
        const end: u64 = if (at < self.blocks.len) self.firsts.at(at).* else std.math.maxInt(u64);
        var ending = from;
        while (ending < inserts.len() and inserts.at(ending).sequence < end) ending += 1;
        return ending;
    }

    fn hasDead(self: *const Core, block: Page) bool {
        const count = counter(block).*;
        for (0..self.layout.words) |w| {
            const used: u64 = if ((w + 1) * 64 <= count) std.math.maxInt(u64) else if (w * 64 >= count) 0 else (@as(u64, 1) << @intCast(count - w * 64)) - 1;
            if (self.word(block, self.layout.alive, w).* & used != used) return true;
        }
        return false;
    }

    fn standing(self: *const Core, block: Page) u32 {
        var total: u32 = 0;
        for (0..self.layout.words) |w| total += @popCount(self.word(block, self.layout.alive, w).*);
        return total;
    }

    /// A block's standing rows appended to another, which is left after it; the block emptied.
    fn mergeInto(self: *Core, target: u32, from: Page) void {
        for (0..counter(from).*) |r| {
            const row: u32 = @intCast(r);
            if (!self.bit(from, self.layout.alive, row)) continue;
            const to = self.place(target, self.slots(from)[row], self.sequences(from)[row], self.bit(from, self.layout.awake, row), self.bit(from, self.layout.still, row));
            self.copyRow(from, row, to.block, to.row);
        }
        counter(from).* = 0;
        for (0..self.layout.words) |w| self.word(from, self.layout.alive, w).* = 0;
    }

    /// One block's standing rows merged with those moving placed in it, by sequence,
    /// written to fresh blocks taking its place; the block given back. The position after the
    /// last written.
    fn rewrite(self: *Core, at: usize, inserts: Inserts) !usize {
        const old_number = self.blocks.at(at).*;
        const old = self.page(old_number);
        const count = counter(old).*;
        var position = at;
        var target: u32 = try self.fresh();
        self.blocks.at(position).* = target;
        var row: u32 = 0;
        var from_insert: usize = 0;
        while (true) {
            // Dead rows are passed over.
            while (row < count and !self.bit(old, self.layout.alive, row)) row += 1;
            const have_row = row < count;
            const have_insert = from_insert < inserts.len();
            if (!have_row and !have_insert) break;
            if (counter(self.page(target)).* == self.layout.rows) {
                target = try self.fresh();
                position += 1;
                try self.insertBlock(position, target);
            }
            if (have_insert and (!have_row or inserts.at(from_insert).sequence < self.sequences(old)[row])) {
                const move = inserts.at(from_insert);
                from_insert += 1;
                self.takeIn(target, move.slot);
            } else {
                const to = self.place(target, self.slots(old)[row], self.sequences(old)[row], self.bit(old, self.layout.awake, row), self.bit(old, self.layout.still, row));
                self.copyRow(old, row, to.block, to.row);
                row += 1;
            }
        }
        self.pool.give(old_number);
        return position + 1;
    }

    /// A row moving, written from where it was staged into a block.
    fn takeIn(self: *Core, target: u32, slot: u32) void {
        const entry = self.directory.entry(slot);
        const source = self.page(entry.block);
        const source_row: u32 = entry.row;
        const sequence = self.sequences(source)[source_row];
        self.setBit(source, self.layout.alive, source_row, false);
        const to = self.place(target, slot, sequence, entry.awake, false);
        self.copyRow(source, source_row, to.block, to.row);
    }

    /// A block put among the blocks at a position, those from it on moved along.
    fn insertBlock(self: *Core, position: usize, number: u32) !void {
        try self.blocks.ensure(self.blocks.len + 1);
        try self.firsts.ensure(self.firsts.len + 1);
        var index = self.blocks.len - 1;
        while (index > position) : (index -= 1) {
            self.blocks.at(index).* = self.blocks.at(index - 1).*;
            self.firsts.at(index).* = self.firsts.at(index - 1).*;
        }
        self.blocks.at(position).* = number;
    }

    /// One moving whose place is after every row.
    fn moveIn(self: *Core, slot: u32) !void {
        var number: u32 = if (self.blocks.len > 0) self.blocks.at(self.blocks.len - 1).* else none;
        if (number != none and counter(self.page(number)).* == self.layout.rows) number = none;
        if (number == none) {
            number = try self.fresh();
            errdefer self.pool.give(number);
            try self.blocks.ensure(self.blocks.len + 1);
            try self.firsts.ensure(self.firsts.len + 1);
            self.blocks.at(self.blocks.len - 1).* = number;
        }
        self.takeIn(number, slot);
    }

    fn sortMovesFrom(self: *Core, from: usize) void {
        if (self.moves.run(from, self.move_count)) |pending| return std.sort.pdq(Move, pending, {}, moveBefore);
        const Sort = struct {
            values: *Array(Move),
            pub fn lessThan(sort: @This(), a: usize, b: usize) bool {
                return sort.values.at(a).sequence < sort.values.at(b).sequence;
            }
            pub fn swap(sort: @This(), a: usize, b: usize) void {
                std.mem.swap(Move, sort.values.at(a), sort.values.at(b));
            }
        };
        std.sort.pdqContext(from, self.move_count, Sort{ .values = &self.moves });
    }

    /// The pass begins at the first row and the first of those moving.
    pub fn beginPass(self: *Core) void {
        self.cursor = .{};
    }

    /// The next awake row standing at or after the cursor.
    pub fn head(self: *Core) ?Head {
        if (self.cursor.head) |found| return found;
        while (self.cursor.block_at < self.blocks.len) {
            const block = self.page(self.blocks.at(self.cursor.block_at).*);
            const count = counter(block).*;
            while (self.cursor.row < count) {
                const w = self.cursor.row / 64;
                const shift: u6 = @intCast(self.cursor.row % 64);
                const bits = self.awakeWord(block, w) >> shift;
                if (bits == 0) {
                    self.cursor.row = (w + 1) * 64;
                    continue;
                }
                const row = self.cursor.row + @ctz(bits);
                if (row >= count) break;
                self.cursor.row = row;
                const slot = self.slots(block)[row];
                self.cursor.head = .{ .sequence = self.sequences(block)[row], .slot = slot, .id = self.directory.entry(slot).id };
                return self.cursor.head;
            }
            self.cursor.block_at += 1;
            self.cursor.row = 0;
        }
        return null;
    }

    /// The pass took the head: on to the row after it.
    pub fn takeHead(self: *Core) void {
        self.cursor.head = null;
        self.cursor.row += 1;
    }

    /// The next of those moving, by sequence, not yet met by the pass.
    pub fn movingHead(self: *Core) ?Move {
        if (self.cursor.moves_sorted < self.move_count) {
            self.sortMovesFrom(self.cursor.moves_at);
            self.cursor.moves_sorted = self.move_count;
        }
        if (self.cursor.moves_at >= self.move_count) return null;
        return self.moves.at(self.cursor.moves_at).*;
    }

    pub fn takeMovingHead(self: *Core) void {
        self.cursor.moves_at += 1;
    }

    /// An entity at its place resumed during the pass: if the cursor looked past it, it goes back
    /// to it.
    pub fn rewind(self: *Core, slot: u32) void {
        const entry = self.directory.entry(slot);
        if (entry.block == none) return;
        const sequence = self.sequences(self.page(entry.block))[entry.row];
        if (self.cursor.head) |found| if (found.sequence <= sequence) return;
        // The block holding it: the last whose first row comes no later.
        var low: usize = 0;
        var high: usize = self.blocks.len;
        while (high - low > 1) {
            const middle = (low + high) / 2;
            if (self.firsts.at(middle).* <= sequence) low = middle else high = middle;
        }
        assert(self.blocks.at(low).* == entry.block);
        if (self.cursor.head == null and (low > self.cursor.block_at or (low == self.cursor.block_at and entry.row >= self.cursor.row))) return;
        self.cursor.block_at = low;
        self.cursor.row = entry.row;
        self.cursor.head = null;
    }

    /// Every standing entity's slot into `output`.
    pub fn slotsInto(self: *const Core, output: []u32) []u32 {
        var found: usize = 0;
        for (0..self.blocks.len) |at| {
            const block = self.page(self.blocks.at(at).*);
            for (0..counter(block).*) |r| {
                const row: u32 = @intCast(r);
                if (!self.bit(block, self.layout.alive, row)) continue;
                output[found] = self.slots(block)[row];
                found += 1;
            }
        }
        return output[0..found];
    }

    /// Every standing entity's id, sorted, into `output`.
    pub fn idsInto(self: *const Core, output: []u64) []u64 {
        var found: usize = 0;
        for (0..self.blocks.len) |at| {
            const block = self.page(self.blocks.at(at).*);
            for (0..counter(block).*) |r| {
                const row: u32 = @intCast(r);
                if (!self.bit(block, self.layout.alive, row)) continue;
                output[found] = self.directory.entry(self.slots(block)[row]).id;
                found += 1;
            }
        }
        std.sort.pdq(u64, output[0..found], {}, std.sort.asc(u64));
        return output[0..found];
    }

    /// Everything goes: the rows' entries told so, and the entries left for the caller to let go.
    pub fn clear(self: *Core) void {
        assert(self.staged.len == 0);
        for (0..self.blocks.len) |at| {
            const block = self.page(self.blocks.at(at).*);
            for (0..counter(block).*) |r| {
                const row: u32 = @intCast(r);
                if (self.bit(block, self.layout.alive, row)) self.directory.entry(self.slots(block)[row]).block = none;
            }
            self.pool.give(self.blocks.at(at).*);
        }
        self.blocks.clear();
        self.firsts.clear();
        self.move_count = 0;
        self.changed = false;
        self.standing_rows = 0;
        self.cursor = .{};
    }

    pub fn standingCount(self: *const Core) usize {
        return self.standing_rows;
    }
};

/// A kind's table with typed columns.
pub fn Table(comptime Row: type) type {
    return struct {
        const Self = @This();
        const names = @typeInfo(Row).@"struct".field_names;
        const types = @typeInfo(Row).@"struct".field_types;
        pub const layout: Layout = Layout.of(Row);
        pub const rows = layout.rows;
        pub const word_count = layout.words;

        core: Core,
        /// The kinds whose rows it holds.
        kinds: Kinds,

        pub fn init(allocator: std.mem.Allocator, pool: *Pool, directory: *Directory, kinds: Kinds) !Self {
            return .{ .core = try .init(allocator, pool, directory, &layout), .kinds = kinds };
        }

        /// The slot of one of its entities with a row, by id.
        pub fn slotOf(self: *const Self, entity: Id) ?u32 {
            const slot = self.core.directory.slotOf(entity) orelse return null;
            const entry = self.core.directory.entry(slot);
            return if (!self.kinds.has(entry.kind) or entry.block == none) null else slot;
        }

        pub fn contains(self: *const Self, entity: Id) bool {
            return self.slotOf(entity) != null;
        }

        /// One group of the row in a slot, which must be one of its kinds': good until the tick's end.
        pub fn group(self: *const Self, slot: u32, comptime name: []const u8) *@FieldType(Row, name) {
            return self.ref(slot).field(name);
        }

        /// An entity comes into memory with its row: placed where its body is, in the tick order
        /// last if its column ticks. Its slot.
        pub fn enter(self: *Self, owner: *entities_module.Entities, entity: Id, shape: entities_module.Shape, value: Row) !u32 {
            assert(self.kinds.has(shape.kind));
            const slot = try owner.enter(entity, shape.kind);
            errdefer owner.leave(slot);
            try owner.places.insert(entity, value.body.world, value.body.position, shape);
            errdefer owner.places.remove(entity);
            try self.add(slot, value);
            return slot;
        }

        /// The entity in a slot goes from memory: out of its place and the tick order, its row with it.
        pub fn leave(self: *Self, owner: *entities_module.Entities, slot: u32) void {
            owner.places.remove(self.core.directory.entry(slot).id);
            self.remove(slot);
            owner.leave(slot);
        }

        /// Every one of its entities goes from memory.
        pub fn leaveAll(self: *Self, owner: *entities_module.Entities) void {
            var at: usize = 0;
            while (at < self.core.directory.high()) : (at += 1) {
                const slot: u32 = @intCast(at);
                const entry = self.core.directory.entry(slot);
                if (entry.id == 0 or !self.kinds.has(entry.kind) or entry.block == none) continue;
                owner.places.remove(entry.id);
                entry.block = none;
                owner.leave(slot);
            }
            self.clear();
        }

        /// Walked by the tick order and maintained at the end of each tick, for each of its kinds.
        /// Called once the table is where it stays.
        pub fn register(self: *Self, owner: *entities_module.Entities) !void {
            var each = self.kinds.bits.iterator(.{});
            while (each.next()) |kind| try owner.addTable(@intCast(kind), &self.core);
        }

        /// Where one entity's row lies, good until the next `maintain`.
        pub const Ref = struct {
            block: Page,
            row: u32,

            pub fn field(self: Ref, comptime name: []const u8) *@FieldType(Row, name) {
                return &columnOf(self.block, name)[self.row];
            }

            pub fn get(self: Ref) Row {
                var value: Row = undefined;
                inline for (names, 0..) |name, index| @field(value, name) = column(self.block, index)[self.row];
                return value;
            }

            pub fn set(self: Ref, value: Row) void {
                inline for (names, 0..) |name, index| column(self.block, index)[self.row] = @field(value, name);
            }
        };

        pub fn column(block: Page, comptime index: usize) *[rows]types[index] {
            return @ptrCast(@alignCast(block[layout.columns[index].offset..][0 .. rows * @sizeOf(types[index])]));
        }

        pub fn columnOf(block: Page, comptime name: []const u8) *[rows]@FieldType(Row, name) {
            return column(block, comptime std.meta.fieldIndex(Row, name).?);
        }

        /// Rows side by side in one block, from `first`: each column a plain slice.
        pub const Slice = struct {
            block: Page,
            first: u32,
            len: u32,

            pub fn items(self: Slice, comptime field: std.meta.FieldEnum(Row)) []@FieldType(Row, @tagName(field)) {
                return columnOf(self.block, @tagName(field))[self.first..][0..self.len];
            }

            pub fn slots(self: Slice) []const u32 {
                const all: [*]const u32 = @ptrCast(@alignCast(self.block[layout.slot..]));
                return all[self.first..][0..self.len];
            }

            /// Whether the entity at an index still stands: one that went this tick keeps its row,
            /// dead, until the tables are maintained.
            pub fn standing(self: Slice, index: usize) bool {
                return self.bitAt(layout.alive, index);
            }

            /// Whether the entity at an index is still: its kind marked it so after a full tick,
            /// and nothing since cleared it.
            pub fn still(self: Slice, index: usize) bool {
                return self.bitAt(layout.still, index);
            }

            /// Its kind marks the entity at an index still, or not.
            pub fn setStill(self: Slice, index: usize, value: bool) void {
                const row = self.first + index;
                const words: [*]u64 = @ptrCast(@alignCast(self.block[layout.still..]));
                const mask = @as(u64, 1) << @intCast(row % 64);
                if (value) words[row / 64] |= mask else words[row / 64] &= ~mask;
            }

            fn bitAt(self: Slice, offset: usize, index: usize) bool {
                const row = self.first + index;
                const words: [*]const u64 = @ptrCast(@alignCast(self.block[offset..]));
                return words[row / 64] & (@as(u64, 1) << @intCast(row % 64)) != 0;
            }
        };

        pub fn slice(block: Page, first: u32, len: usize) Slice {
            assert(first + len <= rows);
            return .{ .block = block, .first = first, .len = @intCast(len) };
        }

        /// The rows of a stretch of the tick order.
        pub fn stretched(stretch: order_module.Stretch) Slice {
            return slice(stretch.block.?, stretch.first, stretch.slots.len);
        }

        /// Whether the entity in a slot, which must have a row of its kinds, is still.
        pub fn isStill(self: *const Self, slot: u32) bool {
            const at = self.core.spot(slot);
            return self.core.isStill(at.block, at.row);
        }

        /// The row in a slot, which must be one of its kinds': good until the next `maintain`.
        pub fn ref(self: *const Self, slot: u32) Ref {
            // Checked where checks cost nothing, as a release build reads the directory for it on every call.
            if (@import("builtin").mode == .debug) assert(self.kinds.has(self.core.directory.entry(slot).kind));
            const at = self.core.spot(slot);
            return .{ .block = at.block, .row = at.row };
        }

        /// An entity's row, last, as `Core.addRow` places it.
        pub fn add(self: *Self, slot: u32, value: Row) !void {
            const at = try self.core.addRow(slot);
            (Ref{ .block = at.block, .row = at.row }).set(value);
        }

        pub fn remove(self: *Self, slot: u32) void {
            self.core.remove(slot);
        }

        pub fn maintain(self: *Self) !void {
            try self.core.maintain();
        }

        pub fn idsInto(self: *const Self, output: []u64) []u64 {
            return self.core.idsInto(output);
        }

        pub fn slotsInto(self: *const Self, output: []u32) []u32 {
            return self.core.slotsInto(output);
        }

        pub fn clear(self: *Self) void {
            self.core.clear();
        }

        pub fn standingCount(self: *const Self) usize {
            return self.core.standingCount();
        }
    };
}
