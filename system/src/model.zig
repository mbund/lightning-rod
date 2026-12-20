//! Seeded models: random operations driven against a subject and a plain reference, compared
//! after every one. The same body runs from fixed seeds in `zig build test` and from fuzzer bytes
//! in fuzz/. Time and randomness come from a DeterministicIo seeded like the operations, so a seed
//! replays exactly, and so does its disk's faults, drawn from a stream of the seed's own as every
//! fuzzer draws them. A failure prints its seed, the faults and the last operations. The seeds of a
//! test must run out of memory and lose power at least once each, so those paths are proven
//! reached. `zig build test` runs the same seeds every time: new ones only through LR_SEED.
const std = @import("std");
const assert = std.debug.assert;
const DeterministicIo = @import("deterministic_io.zig").DeterministicIo;
const SimulatedDisk = @import("simulated_disk.zig").SimulatedDisk;
const DiskFaults = @import("disk_faults.zig").DiskFaults;

/// What operations are drawn from: a seeded generator, or fuzzer bytes until they run out.
pub const Source = struct {
    prng: std.Random.DefaultPrng,
    bytes: ?[]const u8,
    at: usize = 0,

    pub fn seeded(seed: u64) Source {
        return .{ .prng = .init(seed), .bytes = null };
    }

    pub fn fuzzed(bytes: []const u8) Source {
        return .{ .prng = .init(0), .bytes = bytes };
    }

    /// A number below `bound`. Fuzzer bytes give zero once they run out.
    pub fn below(self: *Source, bound: u64) u64 {
        assert(bound > 0);
        const bytes = self.bytes orelse return self.prng.random().uintLessThan(u64, bound);
        const width: usize = if (bound <= 1 << 8) 1 else if (bound <= 1 << 16) 2 else 8;
        var value: u64 = 0;
        for (0..width) |_| {
            if (self.at == bytes.len) break;
            value = value << 8 | bytes[self.at];
            self.at += 1;
        }
        return value % bound;
    }

    /// True `percent` times in a hundred.
    pub fn chance(self: *Source, percent: u8) bool {
        assert(percent <= 100);
        return self.below(100) < percent;
    }

    /// One of a list, uniformly.
    pub fn pick(self: *Source, comptime T: type, items: []const T) T {
        return items[@intCast(self.below(items.len))];
    }

    /// The source as a std.Random, for what others draw from it.
    pub fn random(self: *Source) std.Random {
        return .init(self, fill);
    }

    fn fill(self: *Source, bytes: []u8) void {
        for (bytes) |*byte| byte.* = @intCast(self.below(256));
    }

    pub fn ended(self: *const Source) bool {
        const bytes = self.bytes orelse return false;
        return self.at == bytes.len;
    }
};

pub const Outcome = enum {
    /// The operation took effect, in subject and reference alike.
    done,
    /// The subject ran out of memory or room: it must equal the reference without the operation,
    /// or, where a failure ends the transaction, the reference at its last commit.
    exhausted,
    /// Power was lost: the subject reopened equals the reference at a commit it may have reached.
    crashed,
};

/// What one step did, in words, for the failure report.
pub const Note = struct {
    bytes: [255]u8 = undefined,
    len: u8 = 0,

    pub fn print(self: *Note, comptime format: []const u8, arguments: anytype) void {
        const written = std.fmt.bufPrint(self.bytes[self.len..], format, arguments) catch self.bytes[self.len..];
        self.len += @intCast(written.len);
    }

    pub fn text(self: *const Note) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Where a run works: its Io, whose disk is simulated with the faults drawn for it, and a path
/// nothing else uses. A power cut keeps what one of the faults' modes keeps.
pub const Environment = struct { io: std.Io, disk: *SimulatedDisk, faults: DiskFaults, path: []const u8 };

/// A subject and its reference, driven by the same operations.
pub const Model = struct {
    name: []const u8,
    context: *anyopaque,
    /// A fresh subject and reference, with capacities drawn small enough to run out.
    begin: *const fn (context: *anyopaque, environment: Environment, source: *Source) anyerror!void,
    /// Draws one operation and applies it to both.
    step: *const fn (context: *anyopaque, source: *Source, note: *Note) anyerror!Outcome,
    /// Every answer the subject gives equals the reference's.
    check: *const fn (context: *anyopaque) anyerror!void,
    end: *const fn (context: *anyopaque) void,
};

pub const Counts = std.EnumArray(Outcome, u64);

pub const Options = struct {
    steps: u32,
    seeds: u32,
    /// What some seed must reach. A subject with no power to lose leaves out `crashed`.
    reach: []const Outcome = &.{ .done, .exhausted, .crashed },
    /// The disks of each seed, for a model that holds images of its own.
    bounds: SimulatedDisk.Bounds = .{},
};

const history_max = 64;

const History = struct {
    notes: [history_max]Note = undefined,
    outcomes: [history_max]?Outcome = undefined,
    steps: u64 = 0,

    fn next(self: *History) *Note {
        const slot = self.steps % history_max;
        self.notes[slot] = .{};
        self.outcomes[slot] = null;
        self.steps += 1;
        return &self.notes[slot];
    }

    fn print(self: *const History, name: []const u8) void {
        const first = self.steps -| history_max;
        std.debug.print("model {s}: failed at step {d}, the last {d} operations:\n", .{ name, self.steps -| 1, self.steps - first });
        for (first..self.steps) |step| {
            const slot = step % history_max;
            const outcome = if (self.outcomes[slot]) |outcome| @tagName(outcome) else "failed";
            std.debug.print("  {d} {s} -> {s}\n", .{ step, self.notes[slot].text(), outcome });
        }
    }
};

/// Runs one model for at most `steps` operations, or until fuzzer bytes run out.
pub fn run(model: Model, environment: Environment, source: *Source, steps: u32) !Counts {
    var counts: Counts = .initFill(0);
    var history: History = .{};
    try model.begin(model.context, environment, source);
    defer model.end(model.context);
    errdefer history.print(model.name);
    try model.check(model.context);
    for (0..steps) |_| {
        if (source.ended()) break;
        const note = history.next();
        const outcome = try model.step(model.context, source, note);
        history.outcomes[(history.steps - 1) % history_max] = outcome;
        counts.getPtr(outcome).* += 1;
        try model.check(model.context);
    }
    return counts;
}

/// The faults of a seed's disk, from a stream of its own. A model arms no bound of them: its
/// crash step cuts power at an operation it draws itself.
pub fn faultsOf(seed: u64, steps: u64) DiskFaults {
    var drawing: std.Random.DefaultPrng = .init(seed ^ 0xd15c_fa17);
    return .draw(drawing.random(), @max(steps, 1));
}

fn report(name: []const u8, seed: u64, faults: *const DiskFaults) void {
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    faults.print(&writer.writer) catch {};
    std.debug.print("model {s}: seed {d} failed, LR_SEED={d} runs it alone, its{s}\n", .{ name, seed, seed, writer.written() });
}

/// The unit test: seeds 0 to `options.seeds`, or the one in LR_SEED. Fails unless every outcome of
/// `options.reach` happened at least once.
pub fn seeds(model: Model, options: Options) !void {
    const chosen: ?u64 = if (std.testing.environ.getPosix("LR_SEED")) |text| try std.fmt.parseInt(u64, text, 0) else null;
    const first = chosen orelse 0;
    const last = if (chosen) |seed| seed + 1 else options.seeds;
    var counts: Counts = .initFill(0);
    for (first..last) |seed| {
        const faults = faultsOf(seed, options.steps);
        errdefer report(model.name, seed, &faults);
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = seed, .bounds = options.bounds, .faults = faults });
        defer deterministic.deinit();
        const path = try std.fmt.allocPrint(std.testing.allocator, "model/{s}", .{model.name});
        defer std.testing.allocator.free(path);
        const environment: Environment = .{ .io = deterministic.io(), .disk = deterministic.disk, .faults = faults, .path = path };
        var source: Source = .seeded(seed);
        const seen = try run(model, environment, &source, options.steps);
        for (std.enums.values(Outcome)) |outcome| counts.getPtr(outcome).* += seen.get(outcome);
    }
    if (chosen != null) return;
    for (options.reach) |outcome| if (counts.get(outcome) == 0) {
        std.debug.print("model {s}: no seed reached the outcome {t}\n", .{ model.name, outcome });
        return error.OutcomeNeverReached;
    };
}

/// The fuzz target: fuzzer bytes are the operations.
pub fn fuzz(model: Model, environment: Environment, bytes: []const u8) !void {
    var source: Source = .fuzzed(bytes);
    _ = try run(model, environment, &source, @intCast(bytes.len + 1));
}

test "fuzzer bytes are read in order and give zero once spent" {
    var source: Source = .fuzzed(&.{ 7, 1, 2, 253 });
    try std.testing.expectEqual(@as(u64, 7), source.below(10));
    try std.testing.expectEqual(@as(u64, 0x0102 % 1000), source.below(1000));
    try std.testing.expectEqual(@as(u64, 3), source.below(10));
    try std.testing.expect(source.ended());
    try std.testing.expectEqual(@as(u64, 0), source.below(10));
}
