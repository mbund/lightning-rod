//! Sleeping, for every kind at once. After its tick, an entity whose next ticks would change
//! nothing of it until some tick, or ever, unless something around it changes, rests: its kind
//! says until when and what around it could change it. The rest is kept here, and when it
//! began: its turns in the tick order are passed over, the wheel meets it when it is due, and
//! what wakes it early, a block edit or a body near it as the kinds' shared wakes find them, or
//! anything its kind knows of, takes it back. Every way a sleep ends, woken, come due, its column
//! stopping or it going, is told its kind here, by the one answer every sleeping kind gives. What
//! a sleeper's ticks did is its kind's to work out from when its sleep began, and only its
//! kind's: when it wakes, or whenever its state is read.

const std = @import("std");
const space_module = @import("space.zig");
const places_module = @import("places.zig");
const order_module = @import("order.zig");

const assert = std.debug.assert;
const Kinds = space_module.Kinds;
const Feet = space_module.Feet;
const Places = places_module.Places;
const Placed = space_module.Space.Placed;

/// What around a sleeper could change it, so wakes it.
pub const Wakes = packed struct(u8) {
    /// A block edited within a block of its box.
    blocks: bool = false,
    /// A solid body moving to within a block of its box, as one it would be pushed out of.
    bodies: bool = false,
    /// An explosion whose box meets its box: it must be where it is to be found and pushed.
    explosions: bool = false,
    /// A pushable body moving to near its box: what it pushes, or takes aboard.
    pushers: bool = false,
    /// A player coming to within `player_reach` of its feet, or to where it may be followed
    /// there: what follows players.
    players: bool = false,
    _: u3 = 0,

    pub fn any(self: Wakes, other: Wakes) bool {
        return @as(u8, @bitCast(self)) & @as(u8, @bitCast(other)) != 0;
    }
};

/// How near a player wakes what listens for players: ExperienceOrb.tick's eight blocks, the
/// farthest any kind looks for one to follow.
pub const player_reach = 8.0;

/// Why a sleep ended.
pub const End = enum {
    /// Before its time, by what it listens for, or by its kind.
    woken,
    /// Its time came: met at its turn, or found by what wakes it before its turn came.
    due,
    /// Its column stopped ticking: passed over at its turns, it is met at none until it ticks
    /// again.
    paused,
    /// It left its place: gone, or out of memory.
    removed,
};

/// What a kind that sleeps answers.
pub const Sleeper = struct {
    context: *anyopaque,
    /// The tick its pass is on, or the last one done between passes.
    now: *const fn (context: *anyopaque) u64,
    /// Sleepers of its kinds whose sleeps ended, each once, and why: awake, or out of the tick
    /// order, their rests gone, and when their sleeps began still to be read. It brings each up
    /// to the last tick it has had, or lets it go, and forgets what it kept for its sleep. One
    /// removed is told of with its row still there, and its kind only lets go: that never fails.
    ended: *const fn (context: *anyopaque, slots: []const u32, why: End) anyerror!void,
    /// Where the feet of one of its sleepers along a path are now, which its box holds, without
    /// waking it: what tracking and debugging see. Kinds that sleep along paths give it.
    present: ?*const fn (context: *anyopaque, slot: u32) anyerror![3]f64 = null,
};

/// Whether a kind's entities sleep.
pub const Sleeping = union(enum) {
    /// None ever does: a player, or a kind whose every tick changes it.
    never,
    sleeper: Sleeper,
};

/// What `eachDormant` visits: a sleeper listening for what was asked, with its box wherever it
/// may be until it wakes. Whether to go on.
pub const Visitor = space_module.Space.DormantVisitor;

pub const Sleep = struct {
    places: *Places,
    /// Each kind's sleeper, and its owners, each once, with all of its kinds.
    sleeper_of: [Kinds.max_kinds]?Sleeper = @splat(null),
    owners: [space_module.max_wheels]Owner = undefined,
    owner_count: usize = 0,
    /// Every kind with a sleeper.
    kinds: Kinds = .{},
    /// What wakes the sleeper in each slot.
    wakes: []Wakes,
    /// When the sleep of each slot began, or as far as its kind brought its state since: none
    /// while awake, but while its kind is told its sleep ended.
    since: []u64,
    /// Room for every slot due at once, or woken at once, and why each woke.
    due: []u32,
    woken: []u32,
    ends: []End,
    waking: bool = false,
    /// While a kind hears of sleeps that ended: none ends meanwhile, as the room it hears from is
    /// in use.
    telling: bool = false,

    const Owner = struct { sleeper: Sleeper, kinds: Kinds };
    const none = std.math.maxInt(u64);

    pub fn init(allocator: std.mem.Allocator, places: *Places, capacity: usize) !Sleep {
        const wakes = try allocator.alloc(Wakes, capacity);
        @memset(wakes, .{});
        const since = try allocator.alloc(u64, capacity);
        @memset(since, none);
        return .{
            .places = places,
            .wakes = wakes,
            .since = since,
            .due = try allocator.alloc(u32, capacity),
            .woken = try allocator.alloc(u32, capacity),
            .ends = try allocator.alloc(End, capacity),
        };
    }

    /// Some kinds sleep, answering through `sleeper`: an owner's kinds share it, and its wheel.
    pub fn register(self: *Sleep, kinds: Kinds, sleeper: Sleeper) !void {
        try self.places.space.sleepsOwn(kinds);
        const owner = for (self.owners[0..self.owner_count]) |*owner| {
            if (owner.sleeper.context == sleeper.context) break owner;
        } else owner: {
            if (self.owner_count == self.owners.len) return error.TooManySleepingOwners;
            self.owners[self.owner_count] = .{ .sleeper = sleeper, .kinds = .{} };
            self.owner_count += 1;
            break :owner &self.owners[self.owner_count - 1];
        };
        owner.kinds.bits.setUnion(kinds.bits);
        self.kinds.bits.setUnion(kinds.bits);
        var kinds_of = kinds.bits.iterator(.{});
        while (kinds_of.next()) |kind| self.sleeper_of[kind] = sleeper;
    }

    fn sleeperOf(self: *const Sleep, slot: u32) Sleeper {
        return self.sleeper_of[self.places.space.directory.entry(slot).kind].?;
    }

    /// The entity in a slot sleeps from the end of the turn it just had, or sleeps on as one met
    /// when due, its sleep begun when it was: its turns are passed over until `until`, the largest
    /// tick for good, unless what `wakes` names wakes it first. It keeps its place, and its row
    /// where it stands: passing over an asleep row costs under an instruction a tick (measured
    /// 2026-12-11).
    pub fn rest(self: *Sleep, slot: u32, until: u64, wakes: Wakes) !void {
        const sleeper = self.sleeperOf(slot);
        const now = sleeper.now(sleeper.context);
        const begins = !self.asleep(slot);
        try self.places.space.rest(slot, now, until);
        if (begins) self.since[slot] = now;
        self.wakes[slot] = wakes;
        self.places.order.sleepSlot(slot);
    }

    /// The entity in a slot sleeps along a path its kind can replay, from the end of the turn
    /// it just had until `until`: its feet stay within `feet`, and the box they sweep is its place
    /// meanwhile, which it leaves. A box its sleep left this turn is boxed again where it can be.
    /// False where that box reaches too far, or into a column that does not tick, where its feet
    /// would stand still, and nothing changed.
    pub fn path(self: *Sleep, slot: u32, world: u32, feet: Feet, half_width: f32, height: f32, until: u64, wakes: Wakes) !bool {
        const sleeper = self.sleeperOf(slot);
        assert(sleeper.present != null);
        if (!self.places.ticksAcross(world, feet)) return false;
        const now = sleeper.now(sleeper.context);
        if (!try self.places.space.box(slot, world, feet, half_width, height, now, until)) return false;
        self.since[slot] = now;
        self.wakes[slot] = wakes;
        self.places.order.sleepSlot(slot);
        return true;
    }

    /// Whether the entity in a slot sleeps: resting, or along a path its sleep has not left.
    pub fn asleep(self: *const Sleep, slot: u32) bool {
        if (self.places.space.restOf(slot) != null) return true;
        const boxed = self.places.space.boxOf(slot) orelse return false;
        return !boxed.taken;
    }

    /// When the sleep of the entity in a slot began, or as far as its kind brought its state
    /// since: while it sleeps, and while its kind is told its sleep ended. Null for one awake.
    pub fn sinceOf(self: *const Sleep, slot: u32) ?u64 {
        const since = self.since[slot];
        return if (since == none) null else since;
    }

    /// A sleeper's kind brought its state up to the end of tick `through`, which it replays from
    /// from now on.
    pub fn caughtUp(self: *Sleep, slot: u32, through: u64) void {
        assert(self.since[slot] != none and through >= self.since[slot]);
        self.since[slot] = through;
    }

    /// Where the entity in a slot is now, asleep or not, without waking it: where it is placed,
    /// or where its kind has it along its path. Null for one with no place.
    pub fn present(self: *const Sleep, slot: u32) !?Placed {
        const boxed = self.places.space.boxOf(slot) orelse return self.places.space.atSlot(slot);
        const sleeper = self.sleeperOf(slot);
        const position = try sleeper.present.?(sleeper.context, slot);
        assert(boxed.feet.contains(position));
        const shape: space_module.Shape = .{ .kind = boxed.kind, .half_width = boxed.half_width, .height = boxed.height };
        const id = self.places.space.directory.entry(slot).id;
        return .{ .entry = .{ .id = id, .slot = slot, .section = space_module.coordinate(position[1]), .entered = 0, .position = position, .shape = shape }, .world = boxed.world };
    }

    /// The tick a resting sleeper is next met at its turn, the largest for none.
    pub fn restingUntil(self: *const Sleep, slot: u32) ?u64 {
        return (self.places.space.restOf(slot) orelse return null).until;
    }

    /// Has a resting sleeper met at its turn at a tick, if that is sooner than it would be: this
    /// tick's turn when it is now, which the pass has yet to reach. Met, it is still asleep, for
    /// its kind to have it sleep on or wake.
    pub fn wakeAt(self: *Sleep, slot: u32, tick: u64) !void {
        const resting = self.places.space.restOf(slot) orelse return;
        if (resting.until <= tick) return;
        const sleeper = self.sleeperOf(slot);
        const now = sleeper.now(sleeper.context);
        assert(tick >= now);
        if (tick == now) return self.places.order.wakeSlot(slot);
        try self.places.space.rest(slot, now, tick);
    }

    /// Wakes sleepers now, the awake among them passed over: each ticks from its next turn,
    /// this tick's if the pass has yet to reach it, and its kind hears of it, as woken or, its
    /// time come, as due. One along a path leaves its box with no place: its kind places it where
    /// its path has it. A box a sleep left this turn goes with it.
    pub fn wake(self: *Sleep, slots: []const u32) !void {
        assert(!self.waking);
        self.waking = true;
        defer self.waking = false;
        const space = &self.places.space;
        var count: usize = 0;
        for (slots) |slot| {
            if (!self.asleep(slot)) {
                // Its sleep ended this turn already, and its kind heard of it.
                _ = space.unbox(slot);
                continue;
            }
            // Back in the order first, which may fail: until it is, it still rests.
            try self.places.order.wakeSlot(slot);
            const resting = space.restOf(slot);
            const due = if (resting) |held| held.due else space.boxOf(slot).?.due;
            _ = space.unrest(slot);
            _ = space.unbox(slot);
            self.woken[count] = slot;
            self.ends[count] = if (due) .due else .woken;
            count += 1;
        }
        // Each told in runs of one reason, in the order woken.
        var start: usize = 0;
        while (start < count) {
            var end = start + 1;
            while (end < count and self.ends[end] == self.ends[start]) end += 1;
            try self.tell(self.woken[start..end], self.ends[start]);
            start = end;
        }
    }

    /// Sleepers along paths met at their turns, due, wake, their kinds hearing as much: each box
    /// stays where it is listed, taken, until its kind boxes it again or places its entity, both
    /// this turn.
    pub fn wakeDue(self: *Sleep, slots: []const u32) !void {
        assert(!self.waking);
        self.waking = true;
        defer self.waking = false;
        for (slots) |slot| self.places.space.takeBox(slot);
        try self.tell(slots, .due);
    }

    /// The entity in a slot stopped ticking, its column with it: a sleep it had ends, as its
    /// turns are passed over and no wheel meets it at any.
    pub fn pause(self: *Sleep, slot: u32) !void {
        if (!self.asleep(slot)) return;
        _ = self.places.space.unrest(slot);
        _ = self.places.space.unbox(slot);
        try self.tell(&.{slot}, .paused);
    }

    /// The entity in a slot leaves its place, gone or out of memory: a sleep it had ends.
    pub fn remove(self: *Sleep, slot: u32) void {
        const asleep_now = self.asleep(slot);
        _ = self.places.space.unrest(slot);
        _ = self.places.space.unbox(slot);
        if (!asleep_now) return;
        // Its kind only lets go of what it kept for its sleep.
        self.tell(&.{slot}, .removed) catch unreachable;
    }

    /// Each owner hears of its own among those whose sleeps ended, in the order given, and then
    /// when each began is forgotten, but for one its kind had sleep again. The room due ones are
    /// gathered in is free meanwhile.
    fn tell(self: *Sleep, ended: []const u32, why: End) !void {
        if (ended.len == 0) return;
        assert(!self.telling);
        self.telling = true;
        defer self.telling = false;
        defer for (ended) |slot| if (!self.asleep(slot)) {
            self.since[slot] = none;
        };
        for (self.owners[0..self.owner_count]) |owner| {
            var own: usize = 0;
            for (ended) |slot| {
                if (!owner.kinds.has(self.places.space.directory.entry(slot).kind)) continue;
                self.due[own] = slot;
                own += 1;
            }
            if (own != 0) try owner.sleeper.ended(owner.sleeper.context, self.due[0..own], why);
        }
    }

    /// Before the pass: every owner's sleepers due on its tick are met at their turns, still
    /// asleep, for their kinds to have them sleep on or wake.
    pub fn takeDue(self: *Sleep) !void {
        for (self.owners[0..self.owner_count]) |owner| {
            var found: usize = 0;
            try self.places.space.takeDue(owner.sleeper.now(owner.sleeper.context), owner.kinds, self.due, &found);
            for (self.due[0..found]) |slot| try self.places.order.wakeSlot(slot);
        }
    }

    /// After a run of the pass: each due sleeper it met slept on, or was woken and its box
    /// boxed again or let go. One left due would be met at no turn while its kind takes it to
    /// sleep still, or to be awake.
    pub fn checkRun(self: *const Sleep, run: []const order_module.Entry) void {
        if (self.places.space.due_count == 0) return;
        for (run) |entry| {
            if (!self.places.space.dueOf(entry.slot)) continue;
            const sleeper = self.sleeperOf(entry.slot);
            std.debug.panic("sleep: kind {d} left a due sleeper in slot {d} unsettled at tick {d}", .{ entry.kind, entry.slot, sleeper.now(sleeper.context) });
        }
    }

    /// How many of some kinds sleep.
    pub fn countOf(self: *const Sleep, kinds: Kinds) usize {
        return self.places.space.restCountOf(kinds) + self.places.space.boxCountOf(kinds);
    }

    /// The sleepers of some kinds about a box, with their boxes: those resting placed in it, and
    /// those along paths whose boxes meet it. Whether every one was visited.
    pub fn each(self: *const Sleep, world: u32, query: Feet, kinds: Kinds, visitor: Visitor) bool {
        const sleeping = self.kinds.only(kinds);
        if (self.countOf(sleeping) == 0) return true;
        return self.places.space.eachDormant(world, query, sleeping, visitor);
    }

    /// The sleepers about a box that listen for any of `wakes`, with their boxes. Whether every
    /// one was visited.
    pub fn eachListening(self: *const Sleep, world: u32, query: Feet, wakes: Wakes, kinds: Kinds, visitor: Visitor) bool {
        const Filter = struct {
            sleep: *const Sleep,
            wakes: Wakes,
            inner: Visitor,
            fn visit(context: *anyopaque, slot: u32, reach: Feet) bool {
                const filter: *const @This() = @ptrCast(@alignCast(context));
                if (!filter.sleep.wakes[slot].any(filter.wakes)) return true;
                return filter.inner.visit(filter.inner.context, slot, reach);
            }
        };
        var filter: Filter = .{ .sleep = self, .wakes = wakes, .inner = visitor };
        return self.each(world, query, kinds, .{ .context = &filter, .visit = Filter.visit });
    }

    /// Wakes the sleepers of some kinds about a box that listen for any of `wakes`, those `near`
    /// says it reaches. `near` none takes every one.
    pub fn wakeListening(self: *Sleep, world: u32, query: Feet, wakes: Wakes, kinds: Kinds, near: ?Near) !void {
        if (self.countOf(self.kinds.only(kinds)) == 0) return;
        const Gather = struct {
            sleep: *Sleep,
            near: ?Near,
            count: usize = 0,
            fn visit(context: *anyopaque, slot: u32, reach: Feet) bool {
                const gather: *@This() = @ptrCast(@alignCast(context));
                if (gather.near) |test_near| if (!test_near.reaches(test_near.context, reach)) return true;
                gather.sleep.due[gather.count] = slot;
                gather.count += 1;
                return true;
            }
        };
        var gather: Gather = .{ .sleep = self, .near = near };
        _ = self.eachListening(world, query, wakes, kinds, .{ .context = &gather, .visit = Gather.visit });
        // Woken from the room due ones are gathered in, which nothing else holds between passes.
        @memcpy(self.woken[0..gather.count], self.due[0..gather.count]);
        try self.wake(self.woken[0..gather.count]);
    }

    /// Wakes the sleepers of some kinds along paths whose boxes meet a box grown sideways by
    /// `reach`, whatever they listen for: what must find them where they are, or a column they
    /// may pass through stopping. Each woken leaves its box, so each walk finds those the last
    /// had no room for.
    pub fn wakeBoxes(self: *Sleep, world: u32, query: Feet, reach: f64, kinds: Kinds) !void {
        const Gather = struct {
            slots: [64]u32 = undefined,
            count: usize = 0,
            fn visit(context: *anyopaque, slot: u32, _: Feet) bool {
                const found: *@This() = @ptrCast(@alignCast(context));
                if (found.count == found.slots.len) return false;
                found.slots[found.count] = slot;
                found.count += 1;
                return true;
            }
        };
        var found: Gather = .{};
        while (self.places.space.boxCountOf(kinds) != 0) {
            found.count = 0;
            const complete = self.places.space.eachBox(world, query, reach, kinds, .{ .context = &found, .visit = Gather.visit }, true);
            if (found.count != 0) try self.wake(found.slots[0..found.count]);
            if (complete) return;
        }
    }

    /// Whether a change reaches a sleeper's box.
    pub const Near = struct {
        context: *anyopaque,
        reaches: *const fn (context: *anyopaque, reach: Feet) bool,
    };
};
