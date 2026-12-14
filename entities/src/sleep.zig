//! Sleeping, for every kind at once. After its tick, an entity whose next ticks would change
//! nothing of it until some tick, or ever, unless something around it changes, rests: its kind
//! says until when and what around it could change it. The rest is kept here: its turns in the
//! tick order are passed over, the wheel meets it when it is due, and what wakes it early, a
//! block edit or a body near it as the kinds' shared wakes find them, or anything its kind knows
//! of, takes it back and tells its kind. What a sleeper's ticks did is its kind's to work out,
//! and only its kind's: when it wakes, or whenever its state is read.

const std = @import("std");
const space_module = @import("space.zig");
const places_module = @import("places.zig");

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

/// What a kind that sleeps answers.
pub const Sleeper = struct {
    context: *anyopaque,
    /// The tick its pass is on, or the last one done between passes.
    now: *const fn (context: *anyopaque) u64,
    /// Sleepers of its kinds woken before their time, each once, already awake in the tick
    /// order: it lets go of what it kept for their sleep.
    woken: *const fn (context: *anyopaque, slots: []const u32) anyerror!void,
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
    /// Room for every slot due at once, or woken at once.
    due: []u32,
    woken: []u32,
    waking: bool = false,

    const Owner = struct { sleeper: Sleeper, kinds: Kinds };

    pub fn init(allocator: std.mem.Allocator, places: *Places, capacity: usize) !Sleep {
        const wakes = try allocator.alloc(Wakes, capacity);
        @memset(wakes, .{});
        return .{ .places = places, .wakes = wakes, .due = try allocator.alloc(u32, capacity), .woken = try allocator.alloc(u32, capacity) };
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
    /// when due: its turns are passed over until `until`, the largest tick for good, unless what
    /// `wakes` names wakes it first. It keeps its place, and its row where it stands: passing over
    /// an asleep row costs under an instruction a tick (measured 2026-12-11).
    pub fn rest(self: *Sleep, slot: u32, until: u64, wakes: Wakes) !void {
        const sleeper = self.sleeperOf(slot);
        try self.places.space.rest(slot, sleeper.now(sleeper.context), until);
        self.wakes[slot] = wakes;
        self.places.order.sleepSlot(slot);
    }

    /// The entity in a slot sleeps along a path its kind can replay, from the end of the turn
    /// it just had until `until`: its feet stay within `feet`, and the box they sweep is its place
    /// meanwhile, which it leaves. False where that box reaches too far, and nothing changed.
    pub fn path(self: *Sleep, slot: u32, world: u32, feet: Feet, half_width: f32, height: f32, until: u64, wakes: Wakes) !bool {
        const sleeper = self.sleeperOf(slot);
        assert(sleeper.present != null);
        if (!try self.places.space.box(slot, world, feet, half_width, height, sleeper.now(sleeper.context), until)) return false;
        self.wakes[slot] = wakes;
        self.places.order.sleepSlot(slot);
        return true;
    }

    pub fn asleep(self: *const Sleep, slot: u32) bool {
        return self.places.space.restOf(slot) != null or self.places.space.boxOf(slot) != null;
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
    /// this tick's if the pass has yet to reach it, and its kind hears of it. One along a path
    /// leaves its box with no place: its kind places it where its path has it.
    pub fn wake(self: *Sleep, slots: []const u32) !void {
        assert(!self.waking);
        self.waking = true;
        defer self.waking = false;
        var count: usize = 0;
        for (slots) |slot| {
            if (!self.asleep(slot)) continue;
            // Back in the order first, which may fail: until it is, it still rests.
            try self.places.order.wakeSlot(slot);
            _ = self.places.space.unrest(slot);
            _ = self.places.space.unbox(slot);
            self.woken[count] = slot;
            count += 1;
        }
        try self.tell(self.woken[0..count]);
    }

    /// Each owner hears of its own among those woken, in the order woken. The room due ones are
    /// gathered in is free while waking.
    fn tell(self: *Sleep, woken: []const u32) !void {
        if (woken.len == 0) return;
        for (self.owners[0..self.owner_count]) |owner| {
            var own: usize = 0;
            for (woken) |slot| {
                if (!owner.kinds.has(self.places.space.directory.entry(slot).kind)) continue;
                self.due[own] = slot;
                own += 1;
            }
            if (own != 0) try owner.sleeper.woken(owner.sleeper.context, self.due[0..own]);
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
