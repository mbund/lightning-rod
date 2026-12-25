//! The one loop a server runs. Every part of it is stepped in turn, and the loop sleeps only when
//! none had anything to do. A thread is such a loop with some of the parts, and with one thread one
//! loop has them all. The parts cannot tell.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const assert = std.debug.assert;
const line = std.atomic.cache_line;
const waits = @import("waits.zig");

/// Rung by whoever hands a part something. A ring is never lost: the first since the part's loop
/// last heard writes the loop's eventfd, which remembers it however late the loop begins to sleep,
/// and every ring after it, before the loop hears, comes before a whole round that looks again.
pub const Bell = struct {
    rung: std.atomic.Value(bool) align(line) = .init(false),
    /// The eventfd of the loop the part is on, none for a part stepped by hand. An io_uring whose
    /// completions the part takes has it registered too.
    fd: linux.fd_t = -1,

    /// Any thread, after what it hands over is published.
    pub fn set(self: *Bell, _: std.Io) void {
        if (self.rung.swap(true, .acq_rel)) return;
        if (self.fd != -1) wake(self.fd);
    }

    pub fn isSet(self: *const Bell) bool {
        return self.rung.load(.acquire);
    }

    /// The part's loop, before it steps the part: whether it was rung since. What was published
    /// before a ring heard here is seen by the step that follows.
    pub fn hear(self: *Bell) bool {
        // Seen clear, the next ring finds it clear and writes the eventfd.
        return self.rung.load(.acquire) and self.rung.swap(false, .acq_rel);
    }
};

/// What a step tells its loop.
pub const Next = struct {
    /// It did something, or left something it could do at once. Never false for work it knows of:
    /// one that only waits for another part is rung by it.
    worked: bool = false,
    /// When it wants a step though nobody rings, on the awake clock.
    due: i96 = never,
    /// Told to rest, nothing it began is left unfinished, and it takes no further step until it goes on.
    rested: bool = false,

    pub const never = std.math.maxInt(i96);
};

/// One bounded piece of a server's work at a time. It never waits.
pub const Part = struct {
    /// Its thread's name too, where it has one.
    name: [:0]const u8,
    context: *anyopaque,
    bell: *Bell,
    begin: *const fn (*anyopaque) anyerror!void,
    step: *const fn (*anyopaque, Turn) anyerror!Next,
    end: *const fn (*anyopaque) void,
    thread: ?std.Thread = null,
    begun: bool = false,
    state: std.atomic.Value(enum(u8) { going, resting, rested, failed }) align(line) = .init(.rested),
    failure: anyerror = undefined,
    /// The longest of its steps since whoever reports them last took it, in nanoseconds. Nothing cuts
    /// a step short, so a long one holds up every part on its loop.
    longest: std.atomic.Value(u64) = .init(0),
    /// How many it took. One that has nothing to do takes none on a loop of its own.
    steps: std.atomic.Value(u64) = .init(0),

    /// A step longer than a game tick is told of at once, with what it slept on: on one loop it made
    /// the tick late.
    const stalled_ns = 50 * std.time.ns_per_ms;

    pub const Turn = struct {
        /// Its bell was rung since its last step.
        rung: bool,
        /// It comes to rest: it begins nothing new, and says `rested` once done.
        resting: bool,
    };

    /// What a part does, all of it on the thread that steps it.
    pub fn Calls(comptime Context: type) type {
        return struct {
            /// Before its first step, and its first after a rest.
            begin: ?fn (*Context) anyerror!void = null,
            /// Does one piece of what is ready.
            step: fn (*Context, Turn) anyerror!Next,
            /// Once it rested or failed.
            end: ?fn (*Context) void = null,
        };
    }

    pub fn init(comptime Context: type, context: *Context, name: [:0]const u8, bell: *Bell, comptime calls: Calls(Context)) Part {
        const Erased = struct {
            fn begin(raw: *anyopaque) anyerror!void {
                if (calls.begin) |call| try call(@ptrCast(@alignCast(raw)));
            }
            fn step(raw: *anyopaque, turn: Turn) anyerror!Next {
                return calls.step(@ptrCast(@alignCast(raw)), turn);
            }
            fn end(raw: *anyopaque) void {
                if (calls.end) |call| call(@ptrCast(@alignCast(raw)));
            }
        };
        return .{ .name = name, .context = context, .bell = bell, .begin = Erased.begin, .step = Erased.step, .end = Erased.end };
    }

    fn done(self: *const Part) bool {
        return switch (self.state.load(.acquire)) {
            .going, .resting => false,
            .rested, .failed => true,
        };
    }

    fn take(self: *Part, turn: Turn) !Next {
        if (!self.begun) try self.begin(self.context);
        self.begun = true;
        return self.step(self.context, turn);
    }
};

/// A server's parts and the threads that step them: each has one of its own, or the calling thread
/// steps them all between whatever else it does.
pub const Loops = struct {
    // Unoptimized builds keep large frames: one per protocol state, and compressors twice over.
    const stack_size = 2 * 1024 * 1024;

    io: std.Io,
    /// In the order they hand work on, which is the order they rest in.
    parts: []Part,
    apart: bool = !builtin.single_threaded,
    /// The calling thread's, rung as a part comes to rest or fails.
    home: Bell = .{},

    /// Every part goes, from the start or on from where it came to rest.
    pub fn start(self: *Loops) !void {
        errdefer self.rest(null) catch {};
        self.home.fd = try eventfd();
        for (self.parts) |*part| {
            assert(part.state.load(.acquire) == .rested);
            part.bell.fd = if (self.apart) try eventfd() else self.home.fd;
        }
        for (self.parts) |*part| {
            part.state.store(.going, .release);
            if (comptime builtin.single_threaded) assert(!self.apart) else if (self.apart) {
                errdefer part.state.store(.rested, .release);
                part.thread = try std.Thread.spawn(.{ .stack_size = stack_size }, main, .{ self, part });
            }
        }
    }

    /// Every part goes on until `time`, those of the calling thread for a round at least: a server's
    /// tick calls it between its ticks. A tick that ended late, its time past, still gives
    /// every part its step, or a slow server would no longer read its players or save. A part's
    /// failure ends it early, with its error.
    pub fn until(self: *Loops, time: i96) !void {
        while (true) {
            _ = self.home.hear();
            try self.check();
            self.own(time);
            if (now() >= time) return self.check();
        }
    }

    /// The calling thread waits for something of a part, which rings `home` once it is there: it
    /// hears that, looks, and lets every part go on with `own` until it looks again. The error of a
    /// part that failed, which would never ring.
    pub fn look(self: *Loops) !void {
        _ = self.home.hear();
        try self.check();
    }

    /// The parts come to rest, each while those after it go on and take what it hands them, and
    /// their threads end. The error of one that failed, once all are done, or `error.Timeout` at the
    /// deadline, when they may be resting still.
    pub fn rest(self: *Loops, deadline: ?i96) !void {
        for (self.parts) |*part| try self.settle(part, deadline);
        for (self.parts) |*part| if (part.thread) |thread| {
            thread.join();
            part.thread = null;
        };
        // Any of them may ring any other until its thread ended.
        for (self.parts) |*part| {
            if (part.bell.fd != self.home.fd) _ = linux.close(part.bell.fd);
            part.bell.fd = -1;
        }
        if (self.home.fd != -1) _ = linux.close(self.home.fd);
        self.home.fd = -1;
        return self.check();
    }

    /// One part comes to rest, or has failed, while the others go on. Its thread ends with `rest`.
    pub fn settle(self: *Loops, part: *Part, deadline: ?i96) !void {
        if (part.state.cmpxchgStrong(.going, .resting, .acq_rel, .acquire) == null) {
            std.log.info("event=stop_stage stage={s}", .{part.name});
            part.bell.set(self.io);
        }
        while (true) {
            _ = self.home.hear();
            if (part.done()) return;
            if (deadline) |at| if (now() >= at) return error.Timeout;
            self.own(deadline orelse Next.never);
        }
    }

    /// The error of a part that failed.
    pub fn check(self: *const Loops) !void {
        for (self.parts) |*part| if (part.state.load(.acquire) == .failed) return part.failure;
    }

    fn main(self: *Loops, part: *Part) void {
        // Named from within: named from its spawner, it may be gone, and its id another's.
        _ = linux.prctl(@backingInt(linux.PR.SET_NAME), @intFromPtr(part.name.ptr), 0, 0, 0);
        while (!part.done()) self.round(part[0..1], part.bell.fd, Next.never);
    }

    /// A round of what the calling thread steps.
    pub fn own(self: *Loops, deadline: i96) void {
        self.round(if (self.apart) &.{} else self.parts, self.home.fd, deadline);
    }

    /// Every part once, then a sleep, no longer than the deadline, if none had anything to do.
    fn round(self: *Loops, parts: []Part, fd: linux.fd_t, deadline: i96) void {
        var worked = false;
        var due = deadline;
        var from = now();
        var waited = waits.mine().snapshot();
        _ = waits.takeReads();
        for (parts) |*part| {
            // Heard before its state is read: who changes that rings after.
            const rung = part.bell.hear();
            if (part.done()) continue;
            const next: ?Next = part.take(.{ .rung = rung, .resting = part.state.load(.acquire) == .resting }) catch |err| failed: {
                std.log.warn("event=part_failed part={s} reason={t}", .{ part.name, err });
                part.failure = err;
                break :failed null;
            };
            // One reading ends a step and begins the next.
            const ended = now();
            _ = part.longest.fetchMax(@intCast(ended - from), .monotonic);
            _ = part.steps.fetchAdd(1, .monotonic);
            const slept = waits.mine().snapshot();
            const reads = waits.takeReads();
            if (ended - from > Part.stalled_ns) std.log.warn("event=part_stalled part={s} step_ms={d} waited={f} reads={d} pages={d} longest_read_ms={d}", .{ part.name, @divTrunc(ended - from, std.time.ns_per_ms), slept.since(waited), reads.batches, reads.pages, reads.longest_ns / std.time.ns_per_ms });
            waited = slept;
            from = ended;
            worked = worked or next == null or next.?.worked or next.?.rested;
            due = @min(due, if (next) |told| told.due else Next.never);
            if (next != null and !next.?.rested) continue;
            if (part.begun) part.end(part.context);
            part.begun = false;
            part.state.store(if (next == null) .failed else .rested, .release);
            self.home.set(self.io);
        }
        if (!worked) sleep(fd, due);
    }
};

fn eventfd() !linux.fd_t {
    const fd = linux.eventfd(0, linux.EFD.CLOEXEC);
    return if (linux.errno(fd) == .SUCCESS) @intCast(fd) else error.EventFdFailed;
}

fn wake(fd: linux.fd_t) void {
    const value: u64 = 1;
    while (true) switch (linux.errno(linux.write(fd, std.mem.asBytes(&value).ptr, @sizeOf(u64)))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| std.debug.panic("a loop could not be woken: {t}", .{err}),
    };
}

/// Until the eventfd was written since it was last read, or until `due`.
fn sleep(fd: linux.fd_t, due: i96) void {
    if (due != Next.never) {
        const left = due - now();
        if (left <= 0) return;
        var timeout: linux.timespec = .{ .sec = @intCast(@divTrunc(left, std.time.ns_per_s)), .nsec = @intCast(@mod(left, std.time.ns_per_s)) };
        var descriptors = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.ppoll(&descriptors, 1, &timeout, null);
        switch (linux.errno(ready)) {
            .SUCCESS => if (ready == 0) return,
            .INTR => return,
            else => |err| std.debug.panic("a loop could not sleep: {t}", .{err}),
        }
    }
    var count: u64 = 0;
    switch (linux.errno(linux.read(fd, std.mem.asBytes(&count).ptr, @sizeOf(u64)))) {
        .SUCCESS, .INTR => {},
        else => |err| std.debug.panic("a loop could not sleep: {t}", .{err}),
    }
}

/// The awake clock, which a loop's sleep is measured by.
fn now() i96 {
    var at: linux.timespec = undefined;
    assert(linux.errno(linux.clock_gettime(.MONOTONIC, &at)) == .SUCCESS);
    return @as(i96, at.sec) * std.time.ns_per_s + at.nsec;
}

const testing = std.testing;

/// Holds a test's thread up now and then, for longer than another takes to wake, look and sleep
/// again, where two steps in the wrong order would lose a wake.
fn linger(random: std.Random) void {
    if (random.uintLessThan(u8, 4) == 0) for (0..random.uintLessThan(usize, 2000)) |_| std.atomic.spinLoopHint();
}

/// Passes slots back and forth with another of its kind, in batches it draws, sleeping whenever
/// it has none. With no due time, a wake lost leaves both asleep for good.
const Player = struct {
    bell: Bell = .{},
    handed: std.atomic.Value(usize) = .init(0),
    other: *Player = undefined,
    random: std.Random.DefaultPrng,
    held: usize = 0,
    passed: std.atomic.Value(u64) = .init(0),

    fn step(self: *Player, turn: Part.Turn) anyerror!Next {
        const random = self.random.random();
        self.held += self.handed.swap(0, .acquire);
        // Between its last look and its sleep is where a wake could be lost.
        defer linger(random);
        if (turn.resting) return .{ .rested = true };
        if (self.held == 0) return .{};
        const some = random.intRangeAtMost(usize, 1, self.held);
        self.held -= some;
        _ = self.other.handed.fetchAdd(some, .release);
        linger(random);
        self.other.bell.set(testing.io);
        _ = self.passed.fetchAdd(some, .monotonic);
        return .{ .worked = self.held > 0 };
    }
};

test "no wake is lost between two threads that sleep whenever they can" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const target = 2_000_000;
    var players: [2]Player = .{ .{ .random = .init(1), .handed = .init(32) }, .{ .random = .init(2), .handed = .init(32) } };
    var parts: [2]Part = undefined;
    for (&players, &parts, 0..) |*player, *part, index| {
        player.other = &players[1 - index];
        part.* = .init(Player, player, "player", &player.bell, .{ .step = Player.step });
    }
    var all: Loops = .{ .io = testing.io, .parts = &parts };
    try all.start();
    // Its ring lets go whatever stalled, so the test itself never hangs.
    defer all.rest(null) catch {};
    // A busy machine may hold a thread back for long, a lost wake holds both back for good.
    var before: u64 = 0;
    var still: usize = 0;
    while (true) {
        try testing.io.sleep(.fromMilliseconds(200), .awake);
        const passed = @min(players[0].passed.load(.monotonic), players[1].passed.load(.monotonic));
        if (passed >= target) return;
        still = if (passed == before) still + 1 else 0;
        try testing.expect(still < 25);
        before = passed;
    }
}

/// Counts what it is told and does as it is told.
const Scripted = struct {
    bell: Bell = .{},
    stepped: usize = 0,
    rests: usize = 0,
    begun: usize = 0,
    ended: usize = 0,
    works: bool = true,
    rests_for: usize = 3,
    takes_ms: u32 = 0,
    fails: ?anyerror = null,

    fn begin(self: *Scripted) anyerror!void {
        self.begun += 1;
    }

    fn step(self: *Scripted, turn: Part.Turn) anyerror!Next {
        try testing.expectEqual(self.ended + 1, self.begun);
        if (turn.resting) {
            self.rests += 1;
            return .{ .worked = self.works, .rested = self.rests % self.rests_for == 0 };
        }
        self.stepped += 1;
        if (self.takes_ms != 0) try testing.io.sleep(.fromMilliseconds(self.takes_ms), .awake);
        if (self.fails) |err| return err;
        return .{ .worked = self.works };
    }

    fn end(self: *Scripted) void {
        self.ended += 1;
    }

    fn part(self: *Scripted) Part {
        return .init(Scripted, self, "scripted", &self.bell, .{ .begin = begin, .step = step, .end = end });
    }
};

test "parts rest in order while those after go on, and go on after" {
    for ([_]bool{ false, true }) |threads| {
        if (threads and builtin.single_threaded) continue;
        var scripts: [2]Scripted = .{ .{}, .{} };
        var parts = [_]Part{ scripts[0].part(), scripts[1].part() };
        var all: Loops = .{ .io = testing.io, .parts = &parts, .apart = threads };
        // One never started has nothing to rest.
        try all.rest(null);
        for (1..3) |time| {
            try all.start();
            const before = scripts[1].stepped;
            for (0..5) |_| try all.until(now());
            try all.rest(null);
            // On one thread each `until` is a round, and the second goes on for the first's rest.
            if (!threads) try testing.expectEqual(before + 5 + 3, scripts[1].stepped);
            for (&scripts) |*script| {
                try testing.expectEqual(time * 3, script.rests);
                try testing.expectEqual(time, script.begun);
                try testing.expectEqual(time, script.ended);
            }
        }
        // What fails ends the wait with its error and is never stepped again, and the rest comes to
        // rest all the same.
        scripts[0].fails = error.Injected;
        try all.start();
        try testing.expectError(error.Injected, all.until(now() + 60 * std.time.ns_per_s));
        const stepped = scripts[0].stepped;
        try testing.expectError(error.Injected, all.until(now()));
        try testing.expectError(error.Injected, all.rest(null));
        try testing.expectEqual(stepped, scripts[0].stepped);
        try testing.expectEqual(9, scripts[1].rests);
        for (&scripts) |*script| try testing.expectEqual(3, script.ended);
    }
}

test "a time already past still gives every part of the thread a step" {
    var quiet: [3]Scripted = .{ .{ .works = false }, .{ .works = false, .takes_ms = 20 }, .{ .works = false } };
    var parts = [_]Part{ quiet[0].part(), quiet[1].part(), quiet[2].part() };
    var all: Loops = .{ .io = testing.io, .parts = &parts, .apart = false };
    try all.start();
    // As a server whose every tick ends late calls it: nobody rings, and none has anything due.
    for (1..5) |ticks| {
        try all.until(now() - std.time.ns_per_s);
        for (&quiet) |*one| try testing.expectEqual(ticks, one.stepped);
    }
    // The long steps are the second part's, and are taken once.
    try testing.expect(parts[1].longest.swap(0, .monotonic) >= 20 * std.time.ns_per_ms);
    try testing.expectEqual(0, parts[1].longest.load(.monotonic));
    for (&quiet) |*one| one.works = true;
    try all.rest(null);
}

test "a rest that takes too long ends at its deadline and may go on" {
    var slow: Scripted = .{ .works = false, .rests_for = std.math.maxInt(usize) };
    var parts = [_]Part{slow.part()};
    var all: Loops = .{ .io = testing.io, .parts = &parts, .apart = false };
    try all.start();
    try testing.expectError(error.Timeout, all.rest(now() + 5 * std.time.ns_per_ms));
    slow.rests_for = 1;
    slow.bell.set(testing.io);
    try all.rest(null);
}
