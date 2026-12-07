const std = @import("std");

const budget_ns = 50 * std.time.ns_per_ms;

const Sample = struct {
    type: []const u8,
    name: []const u8,
    clock: []const u8,
    sequence: u64,
    recorded_ns: i96,
    value: u64,
};
const Header = struct { type: []const u8 };
const Footer = struct { type: []const u8, cutoff: bool, samples: u64 };
pub const Distribution = struct {
    count: u64 = 0,
    maximum_ns: u64 = 0,
    exceeded: u64 = 0,
    worst_tick: u64 = 0,

    pub fn add(self: *Distribution, duration_ns: u64, tick: u64, budget: u64) void {
        self.count += 1;
        if (duration_ns > self.maximum_ns) {
            self.maximum_ns = duration_ns;
            self.worst_tick = tick;
        }
        self.exceeded += @intFromBool(duration_ns > budget);
    }
};

/// One span on both clocks. The thread's own time is judged, as a busy machine cannot stretch
/// it, and wall time is reported beside it.
pub const Clocks = struct {
    cpu: Distribution = .{},
    wall: Distribution = .{},
};

/// The timers the server streams, each on its own clock.
const Timer = struct { name: []const u8, clock: []const u8, work: bool, cpu: bool };
const timers = [_]Timer{
    .{ .name = "server.tick.cpu", .clock = "thread_cpu", .work = false, .cpu = true },
    .{ .name = "server.tick", .clock = "wall", .work = false, .cpu = false },
    .{ .name = "server.work.cpu", .clock = "thread_cpu", .work = true, .cpu = true },
    .{ .name = "server.work", .clock = "wall", .work = true, .cpu = false },
};

// Work samples belong to the preceding gameplay tick. Each recorder file is a
// separate simulation lifetime, so identical tick IDs after reload stay separate.
const Tick = struct {
    id: ?u64 = null,
    cpu_ns: u64 = 0,
    wall_ns: u64 = 0,
    /// Whether the tick's own CPU time came, without which no budget can be judged.
    timed: bool = false,
    active: bool = false,
    started_ns: i96 = 0,

    fn finish(self: *Tick, ticks: *Clocks) !void {
        if (self.id) |id| if (self.active) {
            if (!self.timed) return error.InvalidPerformanceSample;
            ticks.cpu.add(self.cpu_ns, id, budget_ns);
            ticks.wall.add(self.wall_ns, id, budget_ns);
        };
        self.* = .{ .started_ns = self.started_ns };
    }

    fn add(self: *Tick, sample: Sample, ticks: *Clocks, work: *Clocks) !void {
        if (!std.mem.eql(u8, sample.type, "observation")) return error.InvalidPerformanceSample;
        const timer = for (timers) |timer| {
            if (std.mem.eql(u8, sample.name, timer.name) and std.mem.eql(u8, sample.clock, timer.clock)) break timer;
        } else return error.InvalidPerformanceSample;
        if (self.id == null or self.id.? != sample.sequence) {
            // A tick opens with its first sample, and work only follows one.
            if (timer.work) return error.InvalidPerformanceSample;
            if (self.id) |id| if (sample.sequence <= id) return error.InvalidPerformanceSample;
            try self.finish(ticks);
            self.* = .{ .id = sample.sequence, .active = sample.recorded_ns >= self.started_ns, .started_ns = self.started_ns };
        }
        const total = if (timer.cpu) &self.cpu_ns else &self.wall_ns;
        total.* = try std.math.add(u64, total.*, sample.value);
        self.timed = self.timed or (timer.cpu and !timer.work);
        if (timer.work and self.active) (if (timer.cpu) &work.cpu else &work.wall).add(sample.value, sample.sequence, budget_ns);
    }
};

pub const TailPolicy = enum { complete, intentional_crash };

const ReadResult = struct { truncated: bool, complete: bool };

fn readSamples(reader: *std.Io.Reader, allocator: std.mem.Allocator, policy: TailPolicy, started_ns: i96, ticks: *Clocks, work: *Clocks) !ReadResult {
    var tick: Tick = .{ .started_ns = started_ns };
    var truncated = false;
    var complete = false;
    var count: u64 = 0;
    while (true) {
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => {
                truncated = reader.buffered().len != 0;
                if (truncated and policy == .complete) return error.TruncatedPerformanceSample;
                break;
            },
            else => return err,
        };
        const header = try std.json.parseFromSlice(Header, allocator, line, .{ .ignore_unknown_fields = true });
        defer header.deinit();
        if (complete) return error.InvalidPerformanceSample;
        if (std.mem.eql(u8, header.value.type, "end")) {
            const footer = try std.json.parseFromSlice(Footer, allocator, line, .{});
            defer footer.deinit();
            const end = footer.value;
            if (end.samples != count) return error.InvalidPerformanceSample;
            if (!end.cutoff) {
                try tick.finish(ticks);
            } else if (policy != .intentional_crash) return error.InvalidPerformanceSample;
            complete = true;
            continue;
        }
        const parsed = try std.json.parseFromSlice(Sample, allocator, line, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try tick.add(parsed.value, ticks, work);
        count += 1;
    }
    // A crash can interrupt the final tick. Its captured time can prove a breach,
    // but cannot establish that the complete tick stayed within budget.
    if (tick.cpu_ns > budget_ns) try tick.finish(ticks);
    return .{ .truncated = truncated, .complete = complete and !truncated };
}

pub fn seal(init: std.process.Init, artifacts: []const u8) !void {
    var directory = try std.Io.Dir.cwd().openDir(init.io, artifacts, .{ .iterate = true });
    defer directory.close(init.io);
    try directory.writeFile(init.io, .{ .sub_path = "metrics.stop", .data = "stop\n" });
    const deadline = std.Io.Clock.now(.awake, init.io).nanoseconds + 5 * std.time.ns_per_s;
    while (true) {
        var iterator = directory.iterate();
        var found = false;
        var complete = true;
        while (try iterator.next(init.io)) |entry| {
            if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "server-") or !std.mem.endsWith(u8, entry.name, ".metrics.jsonl")) continue;
            found = true;
            var bytes: [512]u8 = undefined;
            const path = try std.fmt.bufPrint(&bytes, "{s}.complete", .{entry.name});
            directory.access(init.io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => complete = false,
                else => return err,
            };
        }
        if (found and complete) return;
        if (std.Io.Clock.now(.awake, init.io).nanoseconds >= deadline) return error.MetricsDrainTimeout;
        try std.Io.sleep(init.io, .fromMilliseconds(10), .awake);
    }
}

pub fn summarize(init: std.process.Init, artifacts: []const u8, policy: TailPolicy) !bool {
    var directory = try std.Io.Dir.cwd().openDir(init.io, artifacts, .{ .iterate = true });
    defer directory.close(init.io);
    var iterator = directory.iterate();
    var truncated_files: u64 = 0;
    var incomplete_files: u64 = 0;
    var ticks: Clocks = .{};
    var work: Clocks = .{};
    var marker: [64]u8 = undefined;
    const started = try directory.readFile(init.io, "clients.start", &marker);
    const started_ns = try std.fmt.parseInt(i96, std.mem.trim(u8, started, "\n"), 10);
    const buffer = try init.gpa.alloc(u8, 4096);
    defer init.gpa.free(buffer);
    while (try iterator.next(init.io)) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "server-") or !std.mem.endsWith(u8, entry.name, ".metrics.jsonl")) continue;
        const file = try directory.openFile(init.io, entry.name, .{});
        defer file.close(init.io);
        var reader = file.reader(init.io, buffer);
        const result = try readSamples(&reader.interface, init.gpa, policy, started_ns, &ticks, &work);
        truncated_files += @intFromBool(result.truncated);
        incomplete_files += @intFromBool(!result.complete);
    }
    const passed = ticks.cpu.count > 0 and ticks.cpu.exceeded == 0 and incomplete_files == 0;
    const output = try directory.createFile(init.io, "performance.metrics.json", .{});
    defer output.close(init.io);
    var writer = output.writer(init.io, buffer);
    try std.json.Stringify.value(.{ .passed = passed, .budget_clock = "thread_cpu", .ticks = ticks, .work = work, .truncated_files = truncated_files, .incomplete_files = incomplete_files }, .{ .whitespace = .indent_2 }, &writer.interface);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    if (ticks.cpu.count == 0) return error.ServerMetricsMissing;
    if (incomplete_files != 0) return error.ServerMetricsIncomplete;
    if (!passed) std.log.err("event=e2e_performance_failed ticks_over_budget={d} work_over_budget={d} maximum_tick_cpu_ns={d} maximum_tick_wall_ns={d} maximum_work_cpu_ns={d}", .{ ticks.cpu.exceeded, work.cpu.exceeded, ticks.cpu.maximum_ns, ticks.wall.maximum_ns, work.cpu.maximum_ns });
    return passed;
}

fn testSample(name: []const u8, id: u64, duration_ns: u64, phase: []const u8) Sample {
    return .{ .type = "observation", .name = name, .clock = if (std.mem.endsWith(u8, name, ".cpu")) "thread_cpu" else "wall", .sequence = id, .recorded_ns = if (std.mem.eql(u8, phase, "test")) 1 else -1, .value = duration_ns };
}

test "cpu budget includes tick and all following work, and a stalled wall does not fail it" {
    var ticks: Clocks = .{};
    var work: Clocks = .{};
    var tick: Tick = .{};
    // Tick 7 waited 160 ms for the machine but worked 40 ms.
    try tick.add(testSample("server.tick.cpu", 7, 30_000_000, "test"), &ticks, &work);
    try tick.add(testSample("server.tick", 7, 200_000_000, "test"), &ticks, &work);
    try tick.add(testSample("server.work.cpu", 7, 10_000_000, "test"), &ticks, &work);
    try tick.add(testSample("server.work", 7, 10_000_000, "test"), &ticks, &work);
    // Tick 8 worked 55 ms, its work included.
    try tick.add(testSample("server.tick.cpu", 8, 40_000_000, "test"), &ticks, &work);
    try tick.add(testSample("server.tick", 8, 40_000_000, "test"), &ticks, &work);
    try tick.add(testSample("server.work.cpu", 8, 15_000_000, "test"), &ticks, &work);
    try tick.add(testSample("server.work", 8, 15_000_000, "test"), &ticks, &work);
    try tick.finish(&ticks);
    try std.testing.expectEqual(@as(u64, 2), ticks.cpu.count);
    try std.testing.expectEqual(@as(u64, 1), ticks.cpu.exceeded);
    try std.testing.expectEqual(@as(u64, 55_000_000), ticks.cpu.maximum_ns);
    try std.testing.expectEqual(@as(u64, 8), ticks.cpu.worst_tick);
    try std.testing.expectEqual(@as(u64, 2), ticks.wall.exceeded);
    try std.testing.expectEqual(@as(u64, 7), ticks.wall.worst_tick);
    try std.testing.expectEqual(@as(u64, 2), work.cpu.count);
    try std.testing.expectEqual(@as(u64, 2), work.wall.count);
}

test "startup work does not become a partial test tick when clients start" {
    var ticks: Clocks = .{};
    var work: Clocks = .{};
    var tick: Tick = .{};
    try tick.add(testSample("server.tick.cpu", 1, 100_000_000, "startup"), &ticks, &work);
    try tick.add(testSample("server.work.cpu", 1, 100_000_000, "test"), &ticks, &work);
    try tick.add(testSample("server.tick.cpu", 2, 1_000_000, "test"), &ticks, &work);
    try tick.finish(&ticks);
    try std.testing.expectEqual(@as(u64, 1), ticks.cpu.count);
    try std.testing.expectEqual(@as(u64, 0), ticks.cpu.exceeded);
    try std.testing.expectEqual(@as(u64, 0), work.cpu.count);
    // A fresh recorder after reload may repeat tick IDs.
    try tick.add(testSample("server.tick.cpu", 2, 1_000_000, "test"), &ticks, &work);
    try tick.finish(&ticks);
    try std.testing.expectEqual(@as(u64, 2), ticks.cpu.count);
}

test "work must follow its tick, each timer keeps its clock, and a tick needs its cpu time" {
    var ticks: Clocks = .{};
    var work: Clocks = .{};
    var tick: Tick = .{};
    try std.testing.expectError(error.InvalidPerformanceSample, tick.add(testSample("server.work.cpu", 1, 1, "test"), &ticks, &work));
    var swapped = testSample("server.tick", 1, 1, "test");
    swapped.clock = "thread_cpu";
    try std.testing.expectError(error.InvalidPerformanceSample, tick.add(swapped, &ticks, &work));
    try tick.add(testSample("server.tick.cpu", 1, 1, "test"), &ticks, &work);
    try std.testing.expectError(error.InvalidPerformanceSample, tick.add(testSample("server.work", 2, 1, "test"), &ticks, &work));
    try tick.add(testSample("server.tick", 2, 1, "test"), &ticks, &work);
    try std.testing.expectError(error.InvalidPerformanceSample, tick.add(testSample("server.tick.cpu", 3, 1, "test"), &ticks, &work));
}

const tick_one = "{\"type\":\"observation\",\"name\":\"server.tick.cpu\",\"sequence\":1,\"recorded_ns\":1,\"clock\":\"thread_cpu\",\"value\":1000}\n" ++
    "{\"type\":\"observation\",\"name\":\"server.tick\",\"sequence\":1,\"recorded_ns\":1,\"clock\":\"wall\",\"value\":1000}\n";
const tick_two_over = "{\"type\":\"observation\",\"name\":\"server.tick.cpu\",\"sequence\":2,\"recorded_ns\":1,\"clock\":\"thread_cpu\",\"value\":60000000}\n" ++
    "{\"type\":\"observation\",\"name\":\"server.tick\",\"sequence\":2,\"recorded_ns\":1,\"clock\":\"wall\",\"value\":60000000}\n";
const tick_one_over = "{\"type\":\"observation\",\"name\":\"server.tick.cpu\",\"sequence\":1,\"recorded_ns\":1,\"clock\":\"thread_cpu\",\"value\":60000000}\n" ++
    "{\"type\":\"observation\",\"name\":\"server.tick\",\"sequence\":1,\"recorded_ns\":1,\"clock\":\"wall\",\"value\":60000000}\n";

test "only intentional crashes permit truncated records without hiding known breaches" {
    for ([_][]const u8{ "{", "{\"duration_ns\":100000000}" }) |tail| {
        const bytes = try std.mem.concat(std.testing.allocator, u8, &.{ tick_one, tick_two_over, tail });
        defer std.testing.allocator.free(bytes);
        var ticks: Clocks = .{};
        var work: Clocks = .{};
        var strict: std.Io.Reader = .fixed(bytes);
        try std.testing.expectError(error.TruncatedPerformanceSample, readSamples(&strict, std.testing.allocator, .complete, 0, &ticks, &work));
        ticks = .{};
        var crashed: std.Io.Reader = .fixed(bytes);
        try std.testing.expect((try readSamples(&crashed, std.testing.allocator, .intentional_crash, 0, &ticks, &work)).truncated);
        try std.testing.expectEqual(@as(u64, 2), ticks.cpu.count);
        try std.testing.expectEqual(@as(u64, 1), ticks.cpu.exceeded);
    }
    var ticks: Clocks = .{};
    var work: Clocks = .{};
    var complete: std.Io.Reader = .fixed(tick_one);
    const unsealed = try readSamples(&complete, std.testing.allocator, .complete, 0, &ticks, &work);
    try std.testing.expect(!unsealed.truncated and !unsealed.complete);
    try std.testing.expectEqual(@as(u64, 0), ticks.cpu.count);
    var partial: std.Io.Reader = .fixed(tick_one ++ "{");
    ticks = .{};
    try std.testing.expect((try readSamples(&partial, std.testing.allocator, .intentional_crash, 0, &ticks, &work)).truncated);
    try std.testing.expectEqual(@as(u64, 0), ticks.cpu.count);
    var terminated: std.Io.Reader = .fixed(tick_one);
    try std.testing.expect(!(try readSamples(&terminated, std.testing.allocator, .intentional_crash, 0, &ticks, &work)).complete);
    try std.testing.expectEqual(@as(u64, 0), ticks.cpu.count);
}

test "drain footers verify the captured prefix and preserve a known cutoff breach" {
    const footer = "{\"type\":\"end\",\"cutoff\":true,\"samples\":2}\n";
    var ticks: Clocks = .{};
    var work: Clocks = .{};
    var captured: std.Io.Reader = .fixed(tick_one_over ++ footer);
    const result = try readSamples(&captured, std.testing.allocator, .intentional_crash, 0, &ticks, &work);
    try std.testing.expect(result.complete and !result.truncated);
    try std.testing.expectEqual(@as(u64, 1), ticks.cpu.exceeded);
    var after_end: std.Io.Reader = .fixed(tick_one_over ++ footer ++ tick_one_over);
    try std.testing.expectError(error.InvalidPerformanceSample, readSamples(&after_end, std.testing.allocator, .intentional_crash, 0, &ticks, &work));
    var bad_count: std.Io.Reader = .fixed(footer);
    try std.testing.expectError(error.InvalidPerformanceSample, readSamples(&bad_count, std.testing.allocator, .complete, 0, &ticks, &work));
    const complete_footer = "{\"type\":\"end\",\"cutoff\":false,\"samples\":2}\n";
    ticks = .{};
    var clean: std.Io.Reader = .fixed(tick_one_over ++ complete_footer);
    try std.testing.expect((try readSamples(&clean, std.testing.allocator, .complete, 0, &ticks, &work)).complete);
    try std.testing.expectEqual(@as(u64, 1), ticks.cpu.count);
}

test "missing observation values and clocks cannot establish a passing budget" {
    const missing_value = "{\"type\":\"observation\",\"name\":\"server.tick.cpu\",\"clock\":\"thread_cpu\",\"sequence\":1,\"recorded_ns\":1}\n";
    const missing_clock = "{\"type\":\"observation\",\"name\":\"server.tick.cpu\",\"value\":1,\"sequence\":1,\"recorded_ns\":1}\n";
    for ([_][]const u8{ missing_value, missing_clock }) |bytes| {
        var reader: std.Io.Reader = .fixed(bytes);
        var ticks: Clocks = .{};
        var work: Clocks = .{};
        try std.testing.expectError(error.MissingField, readSamples(&reader, std.testing.allocator, .complete, 0, &ticks, &work));
        try std.testing.expectEqual(@as(u64, 0), ticks.cpu.count);
    }
}
