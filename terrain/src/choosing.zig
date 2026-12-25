//! Which columns each player is sent next, chosen by the tick in passes over everybody: one job a
//! pass, over flat arrays in the order they lie. What a player's client holds of each column is kept
//! here too. Nothing here reads a block or writes a byte: who sends takes what `list` chose.
//!
//! A column is wanted, then asked for in a slot, held until its frame lands there, ready, and sent.
//! A player who turns away lets go of it at any step.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const area = @import("domains").area;
const chunk_horizon = @import("occlusion").chunk_horizon;
const Answer = @import("preparing.zig").Answer;
const Changed = @import("repair.zig").Changed;

const assert = std.debug.assert;
const Position = chunk_horizon.Position;
const Reserved = lightning_rod.system.Reserved;
const View = area.Area(enum { held });
const Column = area.Column;
const none = area.none;

/// Two ticks of the most columns a client takes in one.
pub const flight_min = 2 * 64;
/// Ticks from asking for a column until it is sent: asked at a tick's end, read during the next and
/// sent at the start of the one after, with one to spare.
const landing_ticks = 3;
/// Slots a player may have: those in flight. Those it turned away from are free in a tick or two, as
/// no more is asked for than is read by then.
const slots_a_player = flight_min;

pub const Rate = enum { client, unlimited };

/// Where a player's columns are, and what of them its eyes are beside.
pub const Place = struct {
    world: u32,
    center: Position,
    /// Columns sent around the center.
    radius: i32,
    /// Sections of the world, from the lowest.
    count: u5,
    /// The section its eyes are in, its height counted from the lowest.
    eye: [3]i32,
    /// The block its eyes are in, which says whether an answer is of where it looks from.
    point: [3]i32,
    /// Whether what it can't see is kept from it.
    hides: bool,

    pub fn all(self: Place) u32 {
        return @truncate((@as(u64, 1) << self.count) - 1);
    }

    /// The sections of a column the player always holds: the 27 around the one its eyes are in. They
    /// reach past what a client breaks on its own prediction, and past what it can fall into.
    pub fn near(self: Place, at: Position) u32 {
        if (@abs(@as(i64, at.x) - self.eye[0]) > 1 or @abs(@as(i64, at.z) - self.eye[2]) > 1) return 0;
        const lowest = @max(self.eye[1] - 1, 0);
        const highest = @min(self.eye[1] + 1, @as(i32, self.count) - 1);
        if (lowest > highest) return 0;
        return @as(u32, @truncate((@as(u64, 2) << @intCast(highest)) - 1)) & ~((@as(u32, 1) << @intCast(lowest)) - 1);
    }
};

/// A column on its way to those who wait for it.
pub const Slot = struct {
    column: Column,
    /// Its row, none once nobody reaches the column.
    row: u32,
    landed: bool,
    /// The tick it was asked in: who waited longest goes first.
    asked: u64,
    /// What changed since it was asked for.
    changed: Changed,
    /// Asked for with the light of its blocks, as none of them is in memory.
    lit: bool = false,
    /// The tick it was last found behind in, so whoever repairs takes each once.
    seen: u64 = 0,
};

pub const Choice = struct { player: u32, cell: u32, row: u32, slot: u32, rank: u32, at: Position };
pub const Unload = struct { player: u32, at: Position };

/// What a client is sent of a column, by section.
pub const Shown = struct { visible: u32, disclosed: u32, biomes: u32, truthful: u32, painted: u32 };

/// Vanilla's PlayerChunkSender: a client is sent its columns in batches it acknowledges, one a tick,
/// of as many columns as it says it takes.
pub const Sender = struct {
    acknowledged: u32 = 0,
    desired: f32 = 9,
    quota: f32 = 0,
    waiting: u8 = 0,
    allowed: u8 = 1,
    grant: u32 = 0,

    /// What the client acknowledged since, then this tick's turn.
    pub fn pace(self: *Sender, received: u32, desired: f32, rate: Rate) void {
        const batches = received -% self.acknowledged;
        if (batches != 0) {
            self.acknowledged = received;
            self.waiting -= @intCast(@min(self.waiting, batches));
            self.desired = desired;
            if (self.waiting == 0) self.quota = 1;
            self.allowed = 10;
        }
        self.grant = 0;
        if (self.waiting >= self.allowed) return;
        if (rate == .unlimited) {
            self.grant = std.math.maxInt(u32);
            return;
        }
        self.quota = @min(@max(1, self.desired), self.quota + self.desired);
        if (self.quota >= 1) self.grant = @intFromFloat(@floor(self.quota));
    }

    /// Its client has as many batches to answer as it may.
    fn stalled(self: Sender) bool {
        return self.waiting >= self.allowed;
    }

    /// Columns its client takes in the ticks from asking for one until it can be sent.
    fn ahead(self: Sender) u32 {
        return @intFromFloat(@min(flight_min, landing_ticks * @ceil(@min(flight_min, @max(1, self.desired)))));
    }

    /// The tick's batch went out.
    pub fn sent(self: *Sender, count: u32) void {
        assert(count > 0 and count <= self.grant and self.waiting < self.allowed);
        self.waiting += 1;
        self.quota -= @floatFromInt(count);
        self.grant = 0;
    }
};

pub const Choosing = struct {
    pub const Configuration = struct { players: usize, radius: i32, tile_side: u8, rate: Rate };

    config: Configuration,
    grid: chunk_horizon.Index,
    order: chunk_horizon.Order,
    view: View,
    player_words: usize,

    // By player.
    /// Where they are, and where their columns are chosen around, which follows.
    targets: []?Place,
    places: []?Place,
    /// They came anew since their columns last followed: their client holds nothing.
    anew: []bool,
    /// They were sent a column since they came.
    begun: []bool,
    senders: []Sender,
    answers: []Answer,
    in_flight: []u32,
    delivered: []u32,
    asking: std.DynamicBitSetUnmanaged,
    due: std.DynamicBitSetUnmanaged,

    // By player and column. Wanted and ready are by rank from the center, the others by cell.
    wanted: []u64,
    ready: []u64,
    held: []u64,
    sent: []u64,
    rows: []u32,
    /// The sections last seen from the player's eyes.
    visible: []u32,
    /// Of a column sent, the sections hidden from the player, those its client was sent, and of them
    /// those that changed without it being told.
    occluded: []u32,
    disclosed: []u32,
    stale: []u32,
    biomes: []u32,
    /// Sections the client holds as they truly are, not with hidden blocks replaced.
    truthful: []u32,
    /// Sections the debug view painted over.
    painted: []u32,

    // By row, and by slot.
    row_slots: []u32,
    holders: []u64,
    slots: []Slot,
    waiters: []u64,
    slots_used: u32 = 0,
    slots_free: []u32,
    slots_free_count: usize = 0,
    /// Slots asked for and not answered that nobody waits for any more.
    given_up: usize = 0,
    /// Whether anyone waits for a slot still, as whoever fills it reads it.
    needed: []std.atomic.Value(bool),

    // What the last passes made, until the next.
    moved: []u32,
    previous: []?Place,
    moved_count: usize = 0,
    unloads: []Unload,
    unload_count: usize = 0,
    asks: []u32,
    ask_count: usize = 0,
    /// Landed slots nobody waits for any more: what they hold is let go of.
    released: []u32,
    released_count: usize = 0,
    choices: []Choice,
    choice_count: usize = 0,
    scratch: []u64,

    /// Who follows, asks and is sent first in the next tick.
    turns: struct { follow: usize = 0, want: usize = 0, list: usize = 0 } = .{},
    /// Cells whose client may hold something else than before, and the words of them.
    changed: []u64,
    touched: lightning_rod.system.IndexSet,
    tick: u64 = 0,

    pub fn slotCount(players: usize) usize {
        return players * slots_a_player;
    }

    /// Columns leaving and coming in a tick, everybody's together: some for each player, as flying at
    /// 20 blocks a second takes under 3, and one whole view.
    fn movesMax(self: *const Choosing) usize {
        return self.config.players * 4 + self.grid.columns;
    }

    pub fn init(allocator: std.mem.Allocator, config: Configuration, answers: []Answer, needed: []std.atomic.Value(bool)) !Choosing {
        const players = config.players;
        const slots = slotCount(players);
        assert(answers.len == players and needed.len == slots);
        const grid: chunk_horizon.Index = .init(2 * config.radius + 1);
        const cells = players * grid.columns;
        const words = players * grid.words;
        const player_words = (players + 63) / 64;
        var view: View = try .init(allocator, .{ .sources = players, .maximum_radius = config.radius, .forced = 0 });
        const row_max = view.capacity();
        const self: Choosing = .{
            .config = config,
            .grid = grid,
            .order = try .init(allocator, config.radius, config.tile_side),
            .view = view,
            .player_words = player_words,
            .targets = try filled(?Place, allocator, players, null),
            .places = try filled(?Place, allocator, players, null),
            .anew = try filled(bool, allocator, players, false),
            .begun = try filled(bool, allocator, players, false),
            .senders = try filled(Sender, allocator, players, .{}),
            .answers = answers,
            .in_flight = try filled(u32, allocator, players, 0),
            .delivered = try filled(u32, allocator, players, 0),
            .asking = try .initEmpty(allocator, players),
            .due = try .initEmpty(allocator, players),
            .wanted = try filled(u64, allocator, words, 0),
            .ready = try filled(u64, allocator, words, 0),
            .held = try filled(u64, allocator, words, 0),
            .sent = try filled(u64, allocator, words, 0),
            .rows = try Reserved(u32).places(allocator, cells),
            .visible = try Reserved(u32).places(allocator, cells),
            .occluded = try filled(u32, allocator, cells, none),
            .disclosed = try Reserved(u32).places(allocator, cells),
            .stale = try Reserved(u32).places(allocator, cells),
            .biomes = try Reserved(u32).places(allocator, cells),
            .truthful = try Reserved(u32).places(allocator, cells),
            .painted = try Reserved(u32).places(allocator, cells),
            .row_slots = try Reserved(u32).places(allocator, row_max),
            .holders = try Reserved(u64).places(allocator, row_max * player_words),
            .slots = try Reserved(Slot).places(allocator, slots),
            .waiters = try Reserved(u64).places(allocator, slots * player_words),
            .slots_free = try Reserved(u32).places(allocator, slots),
            .needed = needed,
            .moved = try allocator.alloc(u32, players),
            .previous = try allocator.alloc(?Place, players),
            // The last to follow may go past the bound by its whole view.
            .unloads = try Reserved(Unload).places(allocator, players * 4 + 2 * grid.columns),
            .asks = try Reserved(u32).places(allocator, slots),
            .released = try Reserved(u32).places(allocator, slots),
            .choices = try Reserved(Choice).places(allocator, slots),
            .scratch = try allocator.alloc(u64, grid.words),
            .changed = try filled(u64, allocator, words, 0),
            .touched = try .init(allocator, words),
        };
        return self;
    }

    fn filled(comptime T: type, allocator: std.mem.Allocator, count: usize, value: T) ![]T {
        const result = try allocator.alloc(T, count);
        @memset(result, value);
        return result;
    }

    inline fn bitsOf(self: *const Choosing, bits: []u64, player: usize) []u64 {
        return bits[player * self.grid.words ..][0..self.grid.words];
    }

    inline fn has(bits: []const u64, at: usize) bool {
        return bits[at / 64] >> @intCast(at % 64) & 1 != 0;
    }

    inline fn set(bits: []u64, at: usize) void {
        bits[at / 64] |= @as(u64, 1) << @intCast(at % 64);
    }

    inline fn unset(bits: []u64, at: usize) void {
        bits[at / 64] &= ~(@as(u64, 1) << @intCast(at % 64));
    }

    inline fn holdersOf(self: *const Choosing, row: u32) []u64 {
        return self.holders[@as(usize, row) * self.player_words ..][0..self.player_words];
    }

    pub inline fn waitersOf(self: *const Choosing, slot: u32) []u64 {
        return self.waiters[@as(usize, slot) * self.player_words ..][0..self.player_words];
    }

    fn any(bits: []const u64) bool {
        var some: u64 = 0;
        for (bits) |word| some |= word;
        return some != 0;
    }

    /// Where a player's column lies in the arrays by player and column.
    pub fn index(self: *const Choosing, player: usize, at: Position) usize {
        return player * self.grid.columns + self.grid.at(at);
    }

    fn touch(self: *Choosing, player: usize, cell: usize) void {
        const word = player * self.grid.words + cell / 64;
        self.changed[word] |= @as(u64, 1) << @intCast(cell % 64);
        self.touched.insert(word);
    }

    pub fn within(self: *const Choosing, player: usize, at: Position) bool {
        const place = self.places[player] orelse return false;
        return chunk_horizon.contains(place.radius, place.center, at);
    }

    pub fn hasSent(self: *const Choosing, player: usize, at: Position) bool {
        return self.within(player, at) and has(self.bitsOf(self.sent, player), self.grid.at(at));
    }

    /// The column of a player's cell, as its columns lie now.
    pub fn positionOf(self: *const Choosing, center: Position, cell: usize) Position {
        const side = self.grid.width;
        const x: i32 = center.x - self.config.radius;
        const z: i32 = center.z - self.config.radius;
        return .{
            .x = x + @as(i32, @intCast((cell % side + side - self.grid.wrap(x)) % side)),
            .z = z + @as(i32, @intCast((cell / side + side - self.grid.wrap(z)) % side)),
        };
    }

    // Following: what leaves, then what comes.

    /// Where a player is this tick, none of one gone. Anew if its client holds nothing: another
    /// client, world or life.
    pub fn placed(self: *Choosing, player: usize, place: ?Place, anew: bool, received: u32) void {
        if (place) |to| assert(to.radius >= 0 and to.radius <= self.config.radius and to.count > 0);
        self.targets[player] = place;
        self.anew[player] = self.anew[player] or anew;
        if (!anew) return;
        self.begun[player] = false;
        self.senders[player] = .{ .acknowledged = received };
    }

    /// Everybody's columns follow them, in turn, as many as one tick takes. What was sent of the
    /// columns that leave is in `unloads`, to be told before anything else.
    pub fn follow(self: *Choosing) void {
        self.tick += 1;
        self.moved_count = 0;
        self.unload_count = 0;
        // One forgotten here would never be given again.
        assert(self.released_count == 0);
        var changed: usize = 0;
        const first = self.turns.follow;
        for (0..self.targets.len) |offset| {
            const player = (first + offset) % self.targets.len;
            const target = self.targets[player];
            // Whoever is gone or came anew holds nothing now, however many follow before it.
            if (self.anew[player] or target == null) {
                self.anew[player] = false;
                if (self.places[player] != null) {
                    self.letGoAll(player);
                    self.places[player] = null;
                    self.view.move(player, null);
                }
            }
            const to = target orelse continue;
            const previous = self.places[player];
            if (previous) |place| {
                assert(place.world == to.world);
                if (std.meta.eql(place, to)) continue;
                if (std.meta.eql(place.center, to.center) and place.radius == to.radius) {
                    self.looked(player, place, to);
                    continue;
                }
            }
            // Those left over follow in a tick to come: their border is a whole view away.
            if (changed >= self.movesMax()) continue;
            self.turns.follow = player + 1;
            self.moved[self.moved_count] = @intCast(player);
            self.previous[self.moved_count] = previous;
            self.moved_count += 1;
            if (previous) |place| {
                var leaving: chunk_horizon.Difference = .resized(place.center, place.radius, to.center, to.radius);
                while (leaving.next()) |at| {
                    changed += 2;
                    const cell = self.grid.at(at);
                    if (has(self.bitsOf(self.sent, player), cell)) {
                        self.unloads[self.unload_count] = .{ .player = @intCast(player), .at = at };
                        self.unload_count += 1;
                    }
                    self.letGo(player, cell);
                }
            } else changed += self.grid.columns;
            self.view.move(player, .{ .world = to.world, .x = to.center.x, .z = to.center.z, .radius = to.radius });
        }
        self.view.update();
        for (self.view.stopped(.held)) |gone| {
            // Of a slot still on its way, as one landed goes with the last who waited for it.
            const slot = self.row_slots[gone.row];
            self.row_slots[gone.row] = none;
            if (slot != none) self.slots[slot].row = none;
        }
        for (self.view.started(.held)) |came| {
            self.row_slots[came.row] = none;
            @memset(self.holdersOf(came.row), 0);
        }
        for (self.moved[0..self.moved_count], self.previous[0..self.moved_count]) |player, previous| self.arrive(player, previous);
    }

    /// A player let go of a column, whatever it had of it.
    fn letGo(self: *Choosing, player: usize, cell: usize) void {
        const row = self.rows[player * self.grid.columns + cell];
        const held = self.bitsOf(self.held, player);
        if (has(held, cell)) {
            unset(held, cell);
            self.in_flight[player] -= 1;
            self.leaveSlot(self.row_slots[row], player);
        }
        const sent = self.bitsOf(self.sent, player);
        if (!has(sent, cell)) return;
        unset(sent, cell);
        unset(self.holdersOf(row), player);
        self.delivered[player] -= 1;
        self.occluded[player * self.grid.columns + cell] = none;
        self.touch(player, cell);
    }

    fn letGoAll(self: *Choosing, player: usize) void {
        for (0..self.grid.words) |word| {
            var bits = self.bitsOf(self.held, player)[word] | self.bitsOf(self.sent, player)[word];
            while (bits != 0) : (bits &= bits - 1) self.letGo(player, word * 64 + @ctz(bits));
        }
        assert(self.in_flight[player] == 0 and self.delivered[player] == 0);
        @memset(self.bitsOf(self.wanted, player), 0);
        @memset(self.bitsOf(self.ready, player), 0);
        self.asking.unset(player);
        self.due.unset(player);
    }

    fn leaveSlot(self: *Choosing, slot: u32, player: usize) void {
        const waiting = self.waitersOf(slot);
        assert(has(waiting, player));
        unset(waiting, player);
        if (any(waiting)) return;
        // Whoever fills it may skip it from now on. It is given again once it is answered.
        self.needed[slot].store(false, .release);
        if (self.slots[slot].landed) self.release(slot) else self.given_up += 1;
    }

    fn release(self: *Choosing, slot: u32) void {
        const entry = &self.slots[slot];
        if (entry.row != none) self.row_slots[entry.row] = none;
        entry.row = none;
        self.released[self.released_count] = slot;
        self.released_count += 1;
    }

    /// The slots released are free for others, once what they held was let go of.
    pub fn recycle(self: *Choosing) void {
        for (self.released[0..self.released_count]) |slot| {
            self.slots_free[self.slots_free_count] = slot;
            self.slots_free_count += 1;
        }
        self.released_count = 0;
    }

    fn arrive(self: *Choosing, player: usize, previous: ?Place) void {
        const to = self.targets[player].?;
        self.places[player] = to;
        if (previous) |from| {
            self.rerank(self.bitsOf(self.wanted, player), from, to);
            self.rerank(self.bitsOf(self.ready, player), from, to);
            var coming: chunk_horizon.Difference = .resized(to.center, to.radius, from.center, from.radius);
            while (coming.next()) |at| self.come(player, to, at);
            self.looked(player, from, to);
        } else {
            var z = -to.radius;
            while (z <= to.radius) : (z += 1) {
                const span = chunk_horizon.row(to.radius, z).?;
                var x = span.minimum;
                while (x <= span.maximum) : (x += 1) self.come(player, to, .{ .x = to.center.x + @as(i32, @intCast(x)), .z = to.center.z + z });
            }
        }
        self.asking.set(player);
    }

    fn come(self: *Choosing, player: usize, place: Place, at: Position) void {
        const cell = self.index(player, at);
        const row = self.view.find(.{ .world = place.world, .x = at.x, .z = at.z });
        self.rows[cell] = row;
        const answer = &self.answers[player];
        self.visible[cell] = if (answer.at(at)) |seen| answer.masks[seen] else 0;
        // Past where worlds end there are no columns.
        if (row != none) set(self.bitsOf(self.wanted, player), self.order.positionRank(place.center, at));
    }

    fn rerank(self: *Choosing, bits_by_rank: []u64, from: Place, to: Place) void {
        @memset(self.scratch, 0);
        for (bits_by_rank, 0..) |word, at| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const position = self.order.at(from.center, at * 64 + @ctz(bits));
                if (chunk_horizon.contains(to.radius, to.center, position)) set(self.scratch, self.order.positionRank(to.center, position));
            }
        }
        @memcpy(bits_by_rank, self.scratch);
    }

    /// A player's eyes moved, or it is shown everything or no more.
    fn looked(self: *Choosing, player: usize, from: Place, to: Place) void {
        self.places[player] = to;
        if (from.hides != to.hides) return self.settleAll(player);
        if (std.meta.eql(from.eye, to.eye)) return;
        for ([_]Place{ from, to }) |place| for (0..9) |offset| {
            const beside = chunk_horizon.spiral(offset);
            const at: Position = .{ .x = place.eye[0] + beside.x, .z = place.eye[2] + beside.z };
            if (self.within(player, at)) self.settle(player, self.grid.at(at));
        };
    }

    // What players see.

    /// Has what a client holds of a column follow what its player sees: what it no longer sees is
    /// hidden, what it sees again and the client has is shown, and what the client lacks is wanted.
    fn settle(self: *Choosing, player: usize, cell: usize) void {
        if (!has(self.bitsOf(self.sent, player), cell)) return;
        const place = self.places[player].?;
        const at = self.positionOf(place.center, cell);
        const column = player * self.grid.columns + cell;
        const seen = self.seenIn(player, at);
        const known = self.disclosed[column] & ~(self.stale[column] | self.painted[column]);
        const occluded = (self.occluded[column] | (place.all() & ~seen)) & ~(seen & known);
        if (occluded != self.occluded[column]) {
            self.occluded[column] = occluded;
            self.touch(player, cell);
        }
        if (seen & (~known | ~self.biomes[column]) != 0) self.want(player, at);
    }

    /// The sections of a column a player sees, by the last answer that decided it.
    pub fn seenIn(self: *const Choosing, player: usize, at: Position) u32 {
        const place = self.places[player].?;
        if (!place.hides) return place.all();
        return (self.visible[self.index(player, at)] & place.all()) | place.near(at);
    }

    pub fn settleAll(self: *Choosing, player: usize) void {
        for (0..self.grid.words) |word| {
            var bits = self.bitsOf(self.sent, player)[word];
            while (bits != 0) : (bits &= bits - 1) self.settle(player, word * 64 + @ctz(bits));
        }
    }

    /// A column is to be sent, or sent again. One on its way goes with what is seen as it is sent.
    pub fn want(self: *Choosing, player: usize, at: Position) void {
        assert(self.within(player, at));
        if (has(self.bitsOf(self.held, player), self.grid.at(at))) return;
        set(self.bitsOf(self.wanted, player), self.order.positionRank(self.places[player].?.center, at));
        self.asking.set(player);
    }

    /// A player's answer is new. Eight columns are compared at once: most are as they were.
    pub fn answered(self: *Choosing, player: usize) void {
        const place = self.places[player] orelse return;
        const answer = &self.answers[player];
        if (answer.radius < 0 or answer.source.section.world != place.world) return;
        const width = 8;
        const V = @Vector(width, u32);
        const reach = self.config.radius;
        const left = @max(answer.center.x - answer.radius, place.center.x - reach);
        const right = @min(answer.center.x + answer.radius, place.center.x + reach);
        const side: usize = @intCast(2 * answer.radius + 1);
        var z = @max(answer.center.z - answer.radius, place.center.z - reach);
        while (z <= @min(answer.center.z + answer.radius, place.center.z + reach)) : (z += 1) {
            const line = @as(usize, @intCast(z - answer.center.z + answer.radius)) * side;
            var x = left;
            while (x <= right) {
                // As far as both lie in a row: a player's cells begin again at the grid's edge.
                const cell = self.grid.at(.{ .x = x, .z = z });
                const from = line + @as(usize, @intCast(x - answer.center.x + answer.radius));
                const count = @min(@as(usize, @intCast(right - x + 1)), self.grid.width - cell % self.grid.width);
                const seen = answer.masks[from..][0..count];
                const kept = self.visible[player * self.grid.columns + cell ..][0..count];
                var at: usize = 0;
                while (at < count) : (at += width) {
                    if (at + width <= count and @reduce(.And, @as(V, seen[at..][0..width].*) == @as(V, kept[at..][0..width].*))) continue;
                    for (at..@min(at + width, count)) |each| {
                        if (seen[each] == kept[each] or !(answer.whole or answer.decided.isSet(from + each))) continue;
                        kept[each] = seen[each];
                        self.settle(player, cell + each);
                    }
                }
                x += @intCast(count);
            }
        }
    }

    /// Whether what a player sees of a column is decided for where its eyes are.
    fn decided(self: *const Choosing, player: usize, place: Place, at: Position) bool {
        if (!place.hides) return true;
        const answer = &self.answers[player];
        return answer.holds(place.world, place.point) and answer.at(at) != null;
    }

    // Asking and landing.

    /// Asks for what is wanted, the nearest first, as far ahead as a client takes until an answer
    /// lands, and `most` in all, shared among those who lack some. More wanted than that costs nothing
    /// until some of it was sent. With no room for more frames, none is asked for whoever stopped
    /// answering.
    pub fn ask(self: *Choosing, room: bool, most: usize) void {
        // One sent all that is ready has a share of what may be on its way.
        const share: u32 = @intCast(@max(flight_min, self.slots.len / 2 / @max(1, self.asking.count())));
        var lacking: usize = 0;
        var asking = self.asking.iterator(.{});
        while (asking.next()) |player| lacking += @intFromBool(self.lacks(player, room, share));
        const last = @min(self.asks.len, self.ask_count + most);
        const first = self.turns.want;
        // Asks and slots are given in turn from whoever found none.
        for (0..self.places.len) |offset| {
            const player = (first + offset) % self.places.len;
            if (!self.asking.isSet(player) or !self.lacks(player, room, share)) continue;
            const until = self.ask_count + (last - self.ask_count + lacking - 1) / lacking;
            lacking -= 1;
            const center = self.places[player].?.center;
            const flight = self.flightOf(player, share);
            for (self.bitsOf(self.wanted, player), 0..) |*word, at| {
                while (word.* != 0) : (word.* &= word.* - 1) {
                    if (self.in_flight[player] >= flight or (self.ask_count == until and until != last)) break;
                    const rank = at * 64 + @ctz(word.*);
                    // With every slot on its way, or as many asked for as may be, they go on next tick.
                    if (self.ask_count == last or !self.take(player, self.order.at(center, rank), rank)) {
                        self.turns.want = player;
                        return;
                    }
                }
                if (word.* != 0) break;
            } else self.asking.unset(player);
        }
        self.turns.want = 0;
    }

    /// The most columns that may be on their way to a player.
    fn flightOf(self: *const Choosing, player: usize, share: u32) u32 {
        return if (self.config.rate == .unlimited) share else self.senders[player].ahead();
    }

    /// Whether more may be asked for for a player.
    fn lacks(self: *const Choosing, player: usize, room: bool, share: u32) bool {
        return self.in_flight[player] < self.flightOf(player, share) and (room or !self.senders[player].stalled());
    }

    /// Has a player wait for a column, asked for if nobody else did. False without a slot.
    fn take(self: *Choosing, player: usize, at: Position, rank: usize) bool {
        const cell = self.grid.at(at);
        const row = self.rows[player * self.grid.columns + cell];
        var slot = self.row_slots[row];
        if (slot == none) {
            if (self.slots_free_count > 0) {
                self.slots_free_count -= 1;
                slot = self.slots_free[self.slots_free_count];
            } else {
                if (self.slots_used == self.slots.len) return false;
                slot = self.slots_used;
                self.slots_used += 1;
            }
            self.slots[slot] = .{ .column = self.view.columnOf(row), .row = row, .landed = false, .asked = self.tick, .changed = .{} };
            @memset(self.waitersOf(slot), 0);
            self.row_slots[row] = slot;
            self.asks[self.ask_count] = slot;
            self.ask_count += 1;
        } else if (!any(self.waitersOf(slot))) self.given_up -= 1;
        self.needed[slot].store(true, .release);
        set(self.waitersOf(slot), player);
        set(self.bitsOf(self.held, player), cell);
        self.in_flight[player] += 1;
        if (self.slots[slot].landed) {
            set(self.bitsOf(self.ready, player), rank);
            self.due.set(player);
        }
        return true;
    }

    /// A slot was answered. With a frame its column is ready for whoever waits for it. With none it
    /// is asked for again if anyone does: they came as it was given up.
    pub fn land(self: *Choosing, slot: u32, frame: bool) void {
        const entry = &self.slots[slot];
        assert(!entry.landed);
        const waiting = self.waitersOf(slot);
        if (!any(waiting)) {
            self.given_up -= 1;
            return self.release(slot);
        }
        if (!frame) return self.askAgain(slot, entry.lit);
        entry.landed = true;
        for (waiting, 0..) |word, at| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const player = at * 64 + @ctz(bits);
                set(self.bitsOf(self.ready, player), self.order.positionRank(self.places[player].?.center, .{ .x = entry.column.x, .z = entry.column.z }));
                self.due.set(player);
            }
        }
    }

    /// A slot's column is read anew for those who wait: its frame was none, or can't be sent. Who
    /// waited longest still did.
    pub fn askAgain(self: *Choosing, slot: u32, lit: bool) void {
        const entry = &self.slots[slot];
        if (entry.landed) for (self.waitersOf(slot), 0..) |word, at| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const player = at * 64 + @ctz(bits);
                unset(self.bitsOf(self.ready, player), self.order.positionRank(self.places[player].?.center, .{ .x = entry.column.x, .z = entry.column.z }));
            }
        };
        entry.landed = false;
        entry.changed = .{};
        entry.lit = lit;
        self.asks[self.ask_count] = slot;
        self.ask_count += 1;
    }

    /// Memory for frames ran out: those that only clients who stopped answering wait for are let go
    /// of, to be asked for again.
    pub fn letGoStalled(self: *Choosing) void {
        for (self.slots[0..self.slots_used], 0..) |entry, at| {
            if (entry.row == none or !entry.landed) continue;
            const slot: u32 = @intCast(at);
            const waiting = self.waitersOf(slot);
            const stalled = for (waiting, 0..) |word, index_| {
                var bits = word;
                while (bits != 0) : (bits &= bits - 1) {
                    if (!self.senders[index_ * 64 + @ctz(bits)].stalled()) break;
                }
                if (bits != 0) break false;
            } else true;
            if (!stalled) continue;
            const position: Position = .{ .x = entry.column.x, .z = entry.column.z };
            for (waiting, 0..) |word, index_| {
                var bits = word;
                while (bits != 0) : (bits &= bits - 1) {
                    const player = index_ * 64 + @ctz(bits);
                    unset(self.bitsOf(self.held, player), self.grid.at(position));
                    unset(self.bitsOf(self.ready, player), self.order.positionRank(self.places[player].?.center, position));
                    self.in_flight[player] -= 1;
                    self.leaveSlot(slot, player);
                    self.want(player, position);
                }
            }
        }
    }

    // Sending.

    /// What is here for each who may be sent some, the nearest first, up to what its client takes, and
    /// `most` in all: whoever that leaves out goes first in the next tick.
    pub fn list(self: *Choosing, most: usize) []Choice {
        assert(most <= self.choices.len);
        self.choice_count = 0;
        const first = self.turns.list;
        for (0..self.places.len) |offset| {
            const player = (first + offset) % self.places.len;
            if (!self.due.isSet(player)) continue;
            const place = self.places[player].?;
            var left = self.senders[player].grant;
            // Clients wait on their loading screen for the column they stand in, and one sent none yet
            // has no biome to fill hidden sections with: the first is the one it stands in. Whoever
            // left all it was sent behind takes what is there, however fast it goes on.
            const begun = self.begun[player];
            if (!begun) left = @min(left, 1);
            var some = false;
            scan: for (self.bitsOf(self.ready, player), 0..) |word, at| {
                var bits = word;
                while (bits != 0) : (bits &= bits - 1) {
                    some = true;
                    if (left == 0) break :scan;
                    const rank = at * 64 + @ctz(bits);
                    if (!begun and rank != 0) break :scan;
                    const position = self.order.at(place.center, rank);
                    // Vanilla sends a column once: none goes before what is seen of it is known.
                    if (!self.decided(player, place, position)) continue;
                    if (self.choice_count == most) {
                        self.turns.list = player;
                        return self.choices[0..most];
                    }
                    left -= 1;
                    const cell = self.grid.at(position);
                    const row = self.rows[player * self.grid.columns + cell];
                    self.choices[self.choice_count] = .{ .player = @intCast(player), .cell = @intCast(cell), .row = row, .slot = self.row_slots[row], .rank = @intCast(rank), .at = position };
                    self.choice_count += 1;
                }
            }
            if (!some) self.due.unset(player);
        }
        self.turns.list = (first + 1) % self.places.len;
        return self.choices[0..self.choice_count];
    }

    /// A chosen column went out: what its client holds of it from now on.
    pub fn wentOut(self: *Choosing, choice: Choice, shown: Shown) void {
        const player = choice.player;
        const all = self.places[player].?.all();
        const column = player * self.grid.columns + choice.cell;
        self.begun[player] = true;
        unset(self.bitsOf(self.held, player), choice.cell);
        unset(self.bitsOf(self.ready, player), choice.rank);
        self.in_flight[player] -= 1;
        self.asking.setValue(player, any(self.bitsOf(self.wanted, player)));
        self.leaveSlot(choice.slot, player);
        const sent = self.bitsOf(self.sent, player);
        if (!has(sent, choice.cell)) {
            set(sent, choice.cell);
            set(self.holdersOf(choice.row), player);
            self.delivered[player] += 1;
        }
        self.occluded[column] = (~shown.visible | shown.painted) & all;
        self.disclosed[column] = shown.disclosed & all;
        self.stale[column] = 0;
        self.biomes[column] = shown.biomes;
        self.truthful[column] = shown.truthful;
        self.painted[column] = shown.painted;
        self.touch(player, choice.cell);
    }

    // What the tick changes.

    /// Sections of a column changed: a frame of it on its way is behind.
    pub fn changedIn(self: *Choosing, column: Column, changed: Changed) void {
        const row = self.view.find(column);
        if (row == none or self.row_slots[row] == none) return;
        const known = &self.slots[self.row_slots[row]].changed;
        known.blocks |= changed.blocks;
        for (&known.light, changed.light) |*held, more| held.* |= more;
    }

    /// Whoever holds a column, by player, none if nobody can.
    pub fn holdersAt(self: *const Choosing, column: Column) ?[]const u64 {
        const row = self.view.find(column);
        return if (row == none) null else self.holdersOf(row);
    }

    /// Sections of a column changed and a player's client was not told: it is sent them again once
    /// they are seen.
    pub fn outdate(self: *Choosing, player: usize, at: Position, sections: u32) void {
        assert(self.hasSent(player, at));
        self.stale[self.index(player, at)] |= sections;
        self.settle(player, self.grid.at(at));
    }

    /// Nothing is left to send a player: its client holds what it sees. For checks.
    pub fn settled(self: *const Choosing, player: usize) bool {
        const place = self.places[player] orelse return self.targets[player] == null;
        if (!std.meta.eql(self.targets[player], self.places[player])) return false;
        if (place.hides and !(self.answers[player].whole and self.answers[player].holds(place.world, place.point))) return false;
        return self.in_flight[player] == 0 and !any(self.bitsOf(self.wanted, player));
    }

    /// Who waits, for which columns, and what each of them waits on. For checks that fail.
    pub fn explain(self: *const Choosing, writer: *std.Io.Writer) !void {
        for (self.places, 0..) |here, player| if (!self.settled(player)) {
            const place = here orelse {
                try writer.print("player {d} is to be placed\n", .{player});
                continue;
            };
            const sender = self.senders[player];
            const answer = &self.answers[player];
            try writer.print("player {d} at {d},{d} of world {d}: {d} sent, {d} on their way, may be sent {d}, {d} batches acknowledged, view {s}\n", .{ player, place.center.x, place.center.z, place.world, self.delivered[player], self.in_flight[player], sender.grant, sender.acknowledged, if (!place.hides) "not needed" else if (!answer.holds(place.world, place.point)) "not of where it is" else if (!answer.whole) "in part" else "whole" });
            for (self.slots[0..self.slots_used], 0..) |entry, slot| {
                if (entry.row == none or !has(self.waitersOf(@intCast(slot)), player)) continue;
                const at: Position = .{ .x = entry.column.x, .z = entry.column.z };
                try writer.print("  column {d},{d} asked for {d} ticks ago, {s}{s}\n", .{ at.x, at.z, self.tick - entry.asked, if (!entry.landed) "its frame not landed" else if (!self.decided(player, place, at)) "its frame here, what is seen of it not known" else if (!entry.changed.current()) "its frame here and behind" else if (sender.grant == 0) "its frame here, the client may be sent none" else "its frame here and ready", if (entry.lit) ", asked for with light" else "" });
            }
            for (self.bitsOf(self.wanted, player), 0..) |word, at| {
                var bits = word;
                while (bits != 0) : (bits &= bits - 1) {
                    const position = self.order.at(place.center, at * 64 + @ctz(bits));
                    try writer.print("  column {d},{d} wanted and not asked for\n", .{ position.x, position.z });
                }
            }
        };
    }
};

test "a sender takes a batch a tick as vanilla's does, and stops at ten unanswered" {
    var sender: Sender = .{};
    sender.pace(0, 9, .client);
    try std.testing.expectEqual(9, sender.grant);
    sender.sent(9);
    // One batch may go unanswered until the client first answers.
    sender.pace(0, 9, .client);
    try std.testing.expectEqual(0, sender.grant);
    sender.pace(1, 25, .client);
    try std.testing.expectEqual(25, sender.grant);
    for (0..10) |_| {
        sender.pace(1, 25, .client);
        sender.sent(1);
    }
    sender.pace(1, 25, .client);
    try std.testing.expectEqual(0, sender.grant);
    sender.pace(2, 0.25, .client);
    try std.testing.expectEqual(1, sender.grant);
    sender.sent(1);
    sender.pace(2, 0.25, .client);
    try std.testing.expectEqual(0, sender.grant);
}

test "the first column a client is sent is the one it stands in, and who outran all it had takes what is there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const needed = try allocator.alloc(std.atomic.Value(bool), Choosing.slotCount(1));
    @memset(needed, .init(false));
    var answers = [_]Answer{.{ .masks = &.{}, .frontier = &.{}, .decided = .{} }};
    var choosing: Choosing = try .init(allocator, .{ .players = 1, .radius = 2, .tile_side = 4, .rate = .unlimited }, &answers, needed);
    for ([_]bool{ true, false }, [_]i32{ 0, 100 }) |anew, x| {
        choosing.placed(0, .{ .world = 0, .center = .{ .x = x, .z = 0 }, .radius = 2, .count = 8, .eye = .{ x, 5, 0 }, .point = .{ x * 16, 80, 0 }, .hides = false }, anew, 0);
        choosing.follow();
        choosing.recycle();
        choosing.ask(true, choosing.slots.len);
        const asked = choosing.asks[0..choosing.ask_count];
        choosing.ask_count = 0;
        try std.testing.expect(asked.len > 2);
        // All but the nearest are there.
        for (asked[1..]) |slot| choosing.land(slot, true);
        const sender = &choosing.senders[0];
        sender.pace(sender.acknowledged +% sender.waiting, 64, .unlimited);
        try std.testing.expectEqual(if (anew) 0 else asked.len - 1, choosing.list(choosing.choices.len).len);
        choosing.land(asked[0], true);
        const list = choosing.list(choosing.choices.len);
        try std.testing.expectEqual(if (anew) 1 else asked.len, list.len);
        try std.testing.expectEqual(Position{ .x = x, .z = 0 }, list[0].at);
        for (list) |choice| choosing.wentOut(choice, .{ .visible = 0xff, .disclosed = 0xff, .biomes = 0xff, .truthful = 0, .painted = 0 });
        sender.sent(@intCast(list.len));
        choosing.recycle();
    }
}

test "players who move, turn and come anew end with every column they see, and nothing else" {
    const players = 5;
    const radius = 4;
    const count = 8;
    const all = (1 << count) - 1;
    for (0..8) |seed| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        const side = 2 * radius + 1;
        const answers = try allocator.alloc(Answer, players);
        for (answers) |*answer| answer.* = .{ .masks = try allocator.alloc(u32, side * side), .frontier = &.{}, .decided = try .initEmpty(allocator, side * side) };
        const needed = try allocator.alloc(std.atomic.Value(bool), Choosing.slotCount(players));
        @memset(needed, .init(false));
        var choosing: Choosing = try .init(allocator, .{ .players = players, .radius = radius, .tile_side = 4, .rate = if (seed % 2 == 0) .client else .unlimited }, answers, needed);
        // What each client was told it holds, by column, with the sections it was sent.
        var clients: [players]std.AutoHashMapUnmanaged(Position, u32) = @splat(.empty);
        var asked: std.ArrayList(u32) = .empty;
        var places: [players]?Place = @splat(null);
        for (0..260) |round| {
            const quiet = round >= 200;
            for (&places, 0..) |*place, player| {
                var anew = false;
                if (!quiet and random.uintLessThan(u8, 4) == 0) {
                    const far = random.uintLessThan(u8, 6) == 0;
                    if (place.* == null or far) {
                        anew = place.* == null or random.boolean();
                        const world = if (anew) random.uintLessThan(u32, 2) else place.*.?.world;
                        place.* = .{ .world = world, .center = .{ .x = random.intRangeAtMost(i32, -9, 9), .z = random.intRangeAtMost(i32, -9, 9) }, .radius = random.intRangeAtMost(i32, 1, radius), .count = count, .eye = undefined, .point = undefined, .hides = random.uintLessThan(u8, 4) != 0 };
                    } else {
                        place.*.?.center.x += random.intRangeAtMost(i32, -1, 1);
                        place.*.?.center.z += random.intRangeAtMost(i32, -1, 1);
                    }
                    const eye: [3]i32 = .{ place.*.?.center.x, random.uintLessThan(u8, count), place.*.?.center.z };
                    place.*.?.eye = eye;
                    place.*.?.point = .{ eye[0] * 16, eye[1] * 16, eye[2] * 16 };
                    if (random.uintLessThan(u8, 20) == 0) place.* = null;
                }
                if (anew) clients[player].clearRetainingCapacity();
                if (place.* == null) clients[player].clearRetainingCapacity();
                choosing.placed(player, place.*, anew, 0);
            }
            choosing.follow();
            for (choosing.unloads[0..choosing.unload_count]) |unload| try std.testing.expect(clients[unload.player].remove(unload.at));
            for (&places, answers, 0..) |*place, *answer, player| {
                const at = place.* orelse continue;
                if (round > 200 or !quiet and random.uintLessThan(u8, 3) != 0) continue;
                answer.center = at.center;
                answer.radius = at.radius;
                answer.whole = true;
                answer.source = .{ .section = .{ .world = at.world, .x = at.eye[0], .y = at.eye[1], .z = at.eye[2] }, .component = 0, .point = at.point, .camera_bounds = undefined };
                for (answer.masks) |*mask| mask.* = random.int(u32) & all;
                choosing.answered(player);
            }
            for (choosing.released[0..choosing.released_count]) |slot| try std.testing.expect(!needed[slot].load(.monotonic));
            choosing.recycle();
            // Now and then there is no room for frames.
            const room = quiet or random.uintLessThan(u8, 8) != 0;
            if (!room) choosing.letGoStalled();
            choosing.recycle();
            // Now and then few may be asked for.
            choosing.ask(room, if (quiet or random.boolean()) choosing.slots.len else random.uintLessThan(usize, 8));
            try asked.appendSlice(allocator, choosing.asks[0..choosing.ask_count]);
            choosing.ask_count = 0;
            var kept: usize = 0;
            for (asked.items) |slot| {
                if (!quiet and random.boolean()) {
                    asked.items[kept] = slot;
                    kept += 1;
                } else choosing.land(slot, needed[slot].load(.monotonic));
            }
            asked.shrinkRetainingCapacity(kept);
            try asked.appendSlice(allocator, choosing.asks[0..choosing.ask_count]);
            choosing.ask_count = 0;
            // Some section changed that nobody was told of.
            if (!quiet) for (&clients, 0..) |*client, player| {
                var held = client.iterator();
                const one = held.next() orelse continue;
                if (choosing.hasSent(player, one.key_ptr.*)) choosing.outdate(player, one.key_ptr.*, @as(u32, 1) << random.uintLessThan(u5, count));
            };
            // Some clients answer nothing for a while.
            for (choosing.senders) |*sender| sender.pace(if (quiet or random.uintLessThan(u8, 6) == 0) sender.acknowledged +% sender.waiting else sender.acknowledged, 64, choosing.config.rate);
            var sizes: [players]u32 = @splat(0);
            for (choosing.list(if (quiet) choosing.choices.len else random.uintLessThan(usize, 40))) |choice| {
                // Of where its columns are, as a player may follow a tick after it moved.
                if (!choosing.begun[choice.player]) try std.testing.expectEqual(choosing.places[choice.player].?.center, choice.at);
                const seen = choosing.seenIn(choice.player, choice.at);
                try clients[choice.player].put(allocator, choice.at, seen);
                choosing.wentOut(choice, .{ .visible = seen, .disclosed = seen, .biomes = seen, .truthful = 0, .painted = 0 });
                sizes[choice.player] += 1;
            }
            for (sizes, choosing.senders) |size, *sender| if (size != 0) sender.sent(size);
            choosing.recycle();
            // What is kept says what the clients were told, and no slot is lost.
            for (clients, 0..) |client, player| {
                try std.testing.expectEqual(client.count(), choosing.delivered[player]);
                var held = client.iterator();
                while (held.next()) |entry| {
                    try std.testing.expect(choosing.hasSent(player, entry.key_ptr.*));
                    const occluded = choosing.occluded[choosing.index(player, entry.key_ptr.*)];
                    // Nothing is shown that the client was not sent.
                    try std.testing.expectEqual(0, ~occluded & all & ~entry.value_ptr.*);
                }
            }
            var waited: usize = 0;
            for (choosing.waiters[0 .. choosing.slots_used * choosing.player_words]) |word| waited += @popCount(word);
            var in_flight: usize = 0;
            for (choosing.in_flight) |each| in_flight += each;
            try std.testing.expectEqual(in_flight, waited);
        }
        for (places, clients, 0..) |place, client, player| {
            try std.testing.expect(choosing.settled(player));
            const at = place orelse {
                try std.testing.expectEqual(0, client.count());
                continue;
            };
            try std.testing.expectEqual(chunk_horizon.count(at.radius), client.count());
            var held = client.iterator();
            while (held.next()) |entry| {
                const column = choosing.index(player, entry.key_ptr.*);
                try std.testing.expectEqual(all & ~choosing.seenIn(player, entry.key_ptr.*), choosing.occluded[column]);
            }
        }
        try std.testing.expectEqual(choosing.slots_used, choosing.slots_free_count);
        try std.testing.expectEqual(0, choosing.given_up);
    }
}
