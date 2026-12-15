const records = @import("records");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;

pub const Weather = struct {
    pub const id = "minecraft:weather";
    pub const Configuration = struct { weather_cycle: bool = true };
    pub const Dependencies = struct { storage: lightning_rod.storage.Space, digests: *lightning_rod.Digests };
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
    saved: [24]u8 = @splat(0),

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Weather {
        const self = try allocate(allocator, configuration);
        if (try records.Value.init(deps.storage).read(&self.saved)) |length| {
            const bytes = &self.saved;
            if (length != bytes.len or bytes[0] != 2 or bytes[13] > 1 or bytes[14] > 1 or bytes[15] > 1) return error.CorruptWeather;
            self.clear_ticks = std.mem.readInt(i32, bytes[1..5], .little);
            self.rain_ticks = std.mem.readInt(i32, bytes[5..9], .little);
            self.thunder_ticks = std.mem.readInt(i32, bytes[9..13], .little);
            self.raining = bytes[13] != 0;
            self.thundering = bytes[14] != 0;
            self.weather_cycle = bytes[15] != 0;
            self.rain_level = @bitCast(std.mem.readInt(u32, bytes[16..20], .little));
            self.thunder_level = @bitCast(std.mem.readInt(u32, bytes[20..24], .little));
            if (self.clear_ticks < 0 or self.rain_ticks < 0 or self.thunder_ticks < 0 or
                !std.math.isFinite(self.rain_level) or self.rain_level < 0 or self.rain_level > 1 or
                !std.math.isFinite(self.thunder_level) or self.thunder_level < 0 or self.thunder_level > 1) return error.CorruptWeather;
        }
        try deps.digests.register(.init(Weather, self, id, digest));
        return self;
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
        const bytes = self.encode();
        if (std.mem.eql(u8, &bytes, &self.saved)) return;
        try records.Value.init(space).write(&bytes);
        self.saved = bytes;
    }

    /// The weather as it is saved.
    pub fn digest(self: *Weather) !u64 {
        return std.hash.Wyhash.hash(0, &self.encode());
    }

    fn encode(self: *const Weather) [24]u8 {
        var bytes: [24]u8 = undefined;
        bytes[0] = 2;
        std.mem.writeInt(i32, bytes[1..5], self.clear_ticks, .little);
        std.mem.writeInt(i32, bytes[5..9], self.rain_ticks, .little);
        std.mem.writeInt(i32, bytes[9..13], self.thunder_ticks, .little);
        bytes[13] = @intFromBool(self.raining);
        bytes[14] = @intFromBool(self.thundering);
        bytes[15] = @intFromBool(self.weather_cycle);
        std.mem.writeInt(u32, bytes[16..20], @bitCast(self.rain_level), .little);
        std.mem.writeInt(u32, bytes[20..24], @bitCast(self.thunder_level), .little);
        return bytes;
    }
};
