const records = @import("records");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;

pub const Weather = struct {
    pub const id = "minecraft:weather";
    pub const Configuration = struct { weather_cycle: bool = true };
    pub const Dependencies = struct { storage: lightning_rod.storage.Space, record_workspaces: *records.Workspaces, inputs: *lightning_rod.Inputs, digests: *lightning_rod.Digests };
    pub const Kind = enum { clear, rain, thunder };
    /// ServerLevel's UniformInt durations, in ticks, which the cycle and the command sample.
    pub const Range = struct {
        minimum: i32,
        maximum: i32,

        pub fn sample(self: Range, random: *JavaRandom) i32 {
            return random.nextIntBetweenInclusive(self.minimum, self.maximum);
        }
    };
    pub const rain_delay: Range = .{ .minimum = 12000, .maximum = 180000 };
    pub const rain_duration: Range = .{ .minimum = 12000, .maximum = 24000 };
    pub const thunder_delay: Range = .{ .minimum = 12000, .maximum = 180000 };
    pub const thunder_duration: Range = .{ .minimum = 3600, .maximum = 15600 };

    clear_ticks: i32 = 0,
    rain_ticks: i32 = 0,
    thunder_ticks: i32 = 0,
    raining: bool = false,
    thundering: bool = false,
    weather_cycle: bool,
    rain_level: f32 = 0,
    thunder_level: f32 = 0,
    /// Its row as last written: none yet while the version byte is zero.
    saved: Encoded = @splat(0),
    /// What its row is written through, and the tick each write is as of, from the server's start on.
    resources: *records.Resources = undefined,
    inputs: *const lightning_rod.Inputs = undefined,

    const Encoded = [34]u8;
    const version = 3;
    /// Which of the flags byte's bits says what: the weather, the cycle, and which timers count down
    /// a tick a tick, kept as the tick they run out at so their row stays as it is meanwhile.
    const Flag = enum(u3) { raining, thundering, cycle, clear_counts, rain_counts, thunder_counts };

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Weather {
        const self = try allocate(allocator, configuration);
        self.resources = deps.record_workspaces.resources;
        self.inputs = deps.inputs;
        if (try records.Value.init(deps.storage, deps.record_workspaces.resources).read(&self.saved)) |length| {
            const bytes = &self.saved;
            if (length != bytes.len or bytes[0] != version or bytes[1] >> 6 != 0) return error.CorruptWeather;
            const flags = bytes[1];
            const tick: i64 = @bitCast(deps.inputs.tick);
            self.raining = has(flags, .raining);
            self.thundering = has(flags, .thundering);
            self.weather_cycle = has(flags, .cycle);
            self.clear_ticks = try timer(bytes[2..10], has(flags, .clear_counts), tick);
            self.rain_ticks = try timer(bytes[10..18], has(flags, .rain_counts), tick);
            self.thunder_ticks = try timer(bytes[18..26], has(flags, .thunder_counts), tick);
            self.rain_level = @bitCast(std.mem.readInt(u32, bytes[26..30], .little));
            self.thunder_level = @bitCast(std.mem.readInt(u32, bytes[30..34], .little));
            if (!std.math.isFinite(self.rain_level) or self.rain_level < 0 or self.rain_level > 1 or
                !std.math.isFinite(self.thunder_level) or self.thunder_level < 0 or self.thunder_level > 1) return error.CorruptWeather;
        }
        try deps.digests.register(.init(Weather, self, id, digest));
        return self;
    }

    fn has(flags: u8, flag: Flag) bool {
        return flags & (@as(u8, 1) << @intFromEnum(flag)) != 0;
    }

    /// A timer as its row keeps it: the tick it runs out at while it counts down, else its ticks.
    fn timer(bytes: *const [8]u8, counts: bool, tick: i64) !i32 {
        const kept = std.mem.readInt(i64, bytes, .little);
        return std.math.cast(i32, if (counts) kept -% tick else kept) orelse error.CorruptWeather;
    }

    pub fn allocate(allocator: std.mem.Allocator, configuration: Configuration) !*Weather {
        const self = try allocator.create(Weather);
        self.* = .{ .weather_cycle = configuration.weather_cycle };
        return self;
    }

    /// Duration is in simulation ticks. The visual levels still transition gradually.
    pub fn set(self: *Weather, kind: Kind, duration: i32) void {
        std.debug.assert(duration > 0);
        self.clear_ticks = if (kind == .clear) duration else 0;
        self.rain_ticks = if (kind == .clear) 0 else duration;
        self.thunder_ticks = if (kind == .clear) 0 else duration;
        self.raining = kind != .clear;
        self.thundering = kind == .thunder;
    }

    pub fn checkpoint(self: *Weather, space: lightning_rod.storage.Space) !void {
        try self.write(space, self.inputs.tick);
    }

    /// Its row as of `tick`, written only when it changed: while the weather holds, only the levels
    /// fading in or out change it.
    pub fn write(self: *Weather, space: lightning_rod.storage.Space, tick: u64) !void {
        const bytes = self.encode(tick);
        if (std.mem.eql(u8, &bytes, &self.saved)) return;
        try records.Value.init(space, self.resources).write(&bytes);
        self.saved = bytes;
    }

    /// The weather itself, whatever the tick.
    pub fn digest(self: *Weather) !u64 {
        return std.hash.Wyhash.hash(0, &self.encode(0));
    }

    /// As the environment's next tick takes it: with the cycle on, the clear timer counts down
    /// while it runs, and once it is out the rain and thunder timers count down while they do.
    fn encode(self: *const Weather, tick: u64) Encoded {
        const at: i64 = @bitCast(tick);
        const clear_counts = self.weather_cycle and self.clear_ticks > 0;
        const rain_counts = self.weather_cycle and self.clear_ticks == 0 and self.rain_ticks > 0;
        const thunder_counts = self.weather_cycle and self.clear_ticks == 0 and self.thunder_ticks > 0;
        var bytes: Encoded = undefined;
        bytes[0] = version;
        bytes[1] = 0;
        for ([_]struct { Flag, bool }{ .{ .raining, self.raining }, .{ .thundering, self.thundering }, .{ .cycle, self.weather_cycle }, .{ .clear_counts, clear_counts }, .{ .rain_counts, rain_counts }, .{ .thunder_counts, thunder_counts } }) |entry| {
            if (entry[1]) bytes[1] |= @as(u8, 1) << @intFromEnum(entry[0]);
        }
        std.mem.writeInt(i64, bytes[2..10], @as(i64, self.clear_ticks) +% if (clear_counts) at else 0, .little);
        std.mem.writeInt(i64, bytes[10..18], @as(i64, self.rain_ticks) +% if (rain_counts) at else 0, .little);
        std.mem.writeInt(i64, bytes[18..26], @as(i64, self.thunder_ticks) +% if (thunder_counts) at else 0, .little);
        std.mem.writeInt(u32, bytes[26..30], @bitCast(self.rain_level), .little);
        std.mem.writeInt(u32, bytes[30..34], @bitCast(self.thunder_level), .little);
        return bytes;
    }
};
