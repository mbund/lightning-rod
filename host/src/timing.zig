const std = @import("std");

pub const tick_ns = 50 * std.time.ns_per_ms;
pub const shutdown_ns = 5 * std.time.ns_per_s;

pub const Startup = struct {
    wall_ns: i96,
    cpu_ns: i96,
    report: ?std.Io.File = null,

    pub const Report = struct {
        entered_ns: i96,
        ready_ns: i96,
        cpu_ns: u64,

        pub fn read(reader: *std.Io.Reader) !Report {
            if (!std.mem.eql(u8, try reader.takeArray(8), "LRSTART1")) return error.InvalidStartupReport;
            const entered = try reader.takeInt(i96, .little);
            const ready = try reader.takeInt(i96, .little);
            const cpu = try reader.takeInt(u64, .little);
            if (entered < 0 or ready < entered) return error.InvalidStartupReport;
            return .{ .entered_ns = entered, .ready_ns = ready, .cpu_ns = cpu };
        }
    };

    pub fn capture(io: std.Io) Startup {
        return .{ .wall_ns = std.Io.Clock.now(.awake, io).nanoseconds, .cpu_ns = std.Io.Clock.now(.cpu_thread, io).nanoseconds };
    }

    pub fn publish(self: Startup, io: std.Io, ready: Startup) !void {
        const file = self.report orelse return;
        var buffer: [64]u8 = undefined;
        var output = file.writer(io, &buffer);
        try output.interface.writeAll("LRSTART1");
        try output.interface.writeInt(i96, self.wall_ns, .little);
        try output.interface.writeInt(i96, ready.wall_ns, .little);
        try output.interface.writeInt(u64, @intCast(ready.cpu_ns - self.cpu_ns), .little);
        try output.interface.flush();
    }
};

/// The pause the next tick keeps from the end of one that overran. Terrain is published
/// only between ticks, so ticks back to back would leave it no moment to, and an
/// overloaded server would stop sending terrain altogether.
pub const overrun_gap_ns = tick_ns / 10;

/// When ticks start, as vanilla's MinecraftServer.runServer keeps them. Each tick is due a tick
/// after the one before it was due, so the ticks an overrun cost are made back by ticks that
/// follow with only the overrun gap between them. A server more than a second and 20 ticks behind
/// gives up the ticks it is behind instead, at most once every 10 seconds and 100 ticks, and says
/// so as vanilla's "Can't keep up!" does.
pub const Schedule = struct {
    /// When the next tick is due: vanilla's nextTickTimeNanos.
    due: i96,
    /// The due time the backlog was last given up at: vanilla's lastOverloadWarningNanos, which
    /// starts at zero, so the first is given up whenever it comes.
    skipped_at: ?i96 = null,

    /// How far behind a server gives up its backlog: vanilla's OVERLOADED_THRESHOLD_NANOS and
    /// OVERLOADED_TICKS_THRESHOLD.
    pub const overloaded_ns = std.time.ns_per_s + 20 * tick_ns;
    /// How long after giving up a backlog the next may be: vanilla's
    /// OVERLOADED_WARNING_INTERVAL_NANOS and OVERLOADED_TICKS_WARNING_INTERVAL.
    pub const skip_interval_ns = 10 * std.time.ns_per_s + 100 * tick_ns;

    pub const Next = struct {
        /// When the next tick starts.
        start: i96,
        /// The ticks given up to catch up, none unless the server was too far behind.
        skipped: u64,
    };

    pub fn init(now: i96) Schedule {
        return .{ .due = now };
    }

    /// The tick that was due ended at `ended`: when the next starts.
    pub fn next(self: *Schedule, ended: i96) Next {
        self.due += tick_ns;
        const start = @max(self.due, ended + overrun_gap_ns);
        const behind = start - self.due;
        if (behind <= overloaded_ns) return .{ .start = start, .skipped = 0 };
        if (self.skipped_at) |at| if (self.due - at < skip_interval_ns) return .{ .start = start, .skipped = 0 };
        const ticks = @divFloor(behind, tick_ns);
        self.due += ticks * tick_ns;
        self.skipped_at = self.due;
        std.log.warn("event=cant_keep_up behind_ms={d} skipped_ticks={d}", .{ @divFloor(behind, std.time.ns_per_ms), ticks });
        return .{ .start = start, .skipped = @intCast(ticks) };
    }

    /// The next tick starts now and is due now, as vanilla's are while it sprints.
    pub fn restart(self: *Schedule, now: i96) void {
        self.due = now;
        self.skipped_at = now;
    }
};

/// A host's ticks on a virtual clock: each runs for its duration from when the schedule starts it.
const Run = struct {
    schedule: Schedule = .init(0),
    start: i96 = 0,
    ticks: i96 = 0,
    skips: u64 = 0,

    fn tick(self: *Run, duration: i96) !Schedule.Next {
        const next = self.schedule.next(self.start + duration);
        self.start = next.start;
        self.ticks += 1;
        self.skips += @intFromBool(next.skipped > 0);
        try std.testing.expect(self.ticks < 100_000);
        return next;
    }

    /// When the latest tick started had none overrun.
    fn onTime(self: *const Run) i96 {
        return self.ticks * tick_ns;
    }
};

const quiet = std.time.ns_per_ms;

test "ticks an overrun cost are made back" {
    var run: Run = .{};
    // A burst of ten ticks of 150 ms, a second behind: each next starts after the gap.
    for (0..10) |_| {
        const ended = run.start + 150 * std.time.ns_per_ms;
        try std.testing.expectEqual(ended + overrun_gap_ns, (try run.tick(150 * std.time.ns_per_ms)).start);
    }
    // Quiet ticks follow with only the gap between them until they are on time again.
    while (run.start > run.onTime()) {
        const ended = run.start + quiet;
        const next = try run.tick(quiet);
        try std.testing.expectEqual(@max(ended + overrun_gap_ns, run.onTime()), next.start);
    }
    try std.testing.expect(run.ticks < 40);
    // From then on every tick starts when it would have with no burst at all.
    while (run.ticks < 200) {
        _ = try run.tick(quiet);
        try std.testing.expectEqual(run.onTime(), run.start);
    }
    try std.testing.expectEqual(0, run.skips);
}

test "a server too far behind gives up its backlog, once every 10 s and 100 ticks" {
    // The skips it logs are expected.
    std.testing.log_level = .err;
    var run: Run = .{};
    // Just within the threshold, the ticks are made back.
    _ = try run.tick(Schedule.overloaded_ns + tick_ns - overrun_gap_ns);
    while (run.start > run.onTime()) _ = try run.tick(quiet);
    try std.testing.expectEqual(0, run.skips);
    // Past it, what it is behind is given up in whole ticks, and the next ticks keep a tick apart.
    const long = 3 * std.time.ns_per_s;
    const ended = run.start + long;
    const due = run.schedule.due + tick_ns;
    const next = try run.tick(long);
    try std.testing.expectEqual(ended + overrun_gap_ns, next.start);
    try std.testing.expectEqual(@divFloor(next.start - due, tick_ns), next.skipped);
    try std.testing.expectEqual(due + next.skipped * tick_ns, run.schedule.due);
    try std.testing.expectEqual(1, run.skips);
    const skipped_at = run.schedule.due;
    const skipped_tick = run.ticks;
    for (0..20) |_| {
        const was_due = run.schedule.due;
        try std.testing.expectEqual(was_due + tick_ns, (try run.tick(quiet)).start);
    }
    // Another before 10 s and 100 ticks have passed is made back, however far behind: every
    // tick since the skip is due a tick after the one before.
    _ = try run.tick(long);
    while (run.start > run.schedule.due) _ = try run.tick(quiet);
    try std.testing.expectEqual(1, run.skips);
    try std.testing.expectEqual(skipped_at + (run.ticks - skipped_tick) * tick_ns, run.schedule.due);
    // Once they have passed, the next is given up again.
    while (run.schedule.due + tick_ns - skipped_at < Schedule.skip_interval_ns) _ = try run.tick(quiet);
    try std.testing.expectEqual(1, run.skips);
    _ = try run.tick(long);
    try std.testing.expectEqual(2, run.skips);
    try std.testing.expect(run.schedule.skipped_at.? - skipped_at >= Schedule.skip_interval_ns);
}

test "a sprint or a reload starts the schedule again from then" {
    var run: Run = .{};
    _ = try run.tick(std.time.ns_per_s);
    run.schedule.restart(run.start);
    try std.testing.expectEqual(run.start + tick_ns, (try run.tick(quiet)).start);
    // The backlog before it is gone, and the next long tick is made back, as after a skip.
    _ = try run.tick(3 * std.time.ns_per_s);
    try std.testing.expectEqual(0, run.skips);
}

pub fn shutdownDeadline(io: std.Io) std.Io.Clock.Timestamp {
    return .{ .clock = .awake, .raw = .{ .nanoseconds = std.Io.Clock.now(.awake, io).nanoseconds + shutdown_ns } };
}

pub fn closeSimulation(simulation: anytype, io: std.Io) !void {
    try simulation.close(shutdownDeadline(io));
}
