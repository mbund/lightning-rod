//! Biome.getPrecipitationAt: whether it rains or snows at a place while the weather is wet, by the
//! biome's temperature, which falls with height above the sea and, in frozen oceans, is noisy.
//! The noise is vanilla's PerlinSimplexNoise over SimplexNoise, seeded as Biome seeds it.

const std = @import("std");
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;

/// SimplexNoise, in two dimensions, as PerlinSimplexNoise reads it.
const Simplex = struct {
    xo: f64,
    yo: f64,
    zo: f64,
    p: [256]u8,

    // In doubles, as Java computes them, not at comptime's greater precision.
    const sqrt_3: f64 = @sqrt(@as(f64, 3.0));
    const f2: f64 = 0.5 * (sqrt_3 - 1.0);
    const g2: f64 = (3.0 - sqrt_3) / 6.0;
    const gradient = [16][3]i32{
        .{ 1, 1, 0 }, .{ -1, 1, 0 }, .{ 1, -1, 0 }, .{ -1, -1, 0 },
        .{ 1, 0, 1 }, .{ -1, 0, 1 }, .{ 1, 0, -1 }, .{ -1, 0, -1 },
        .{ 0, 1, 1 }, .{ 0, -1, 1 }, .{ 0, 1, -1 }, .{ 0, -1, -1 },
        .{ 1, 1, 0 }, .{ 0, -1, 1 }, .{ -1, 1, 0 }, .{ 0, -1, -1 },
    };

    fn init(random: *JavaRandom) Simplex {
        var self: Simplex = .{ .xo = random.nextDouble() * 256.0, .yo = random.nextDouble() * 256.0, .zo = random.nextDouble() * 256.0, .p = undefined };
        for (&self.p, 0..) |*entry, index| entry.* = @intCast(index);
        for (0..256) |index| {
            const other = index + @as(usize, @intCast(random.nextIntBounded(@intCast(256 - index))));
            std.mem.swap(u8, &self.p[index], &self.p[other]);
        }
        return self;
    }

    fn at(self: *const Simplex, index: i32) i32 {
        return self.p[@as(u8, @truncate(@as(u32, @bitCast(index))))];
    }

    fn corner(index: i32, x: f64, y: f64) f64 {
        var e = 0.5 - x * x - y * y;
        if (e < 0.0) return 0.0;
        e *= e;
        const g = gradient[@intCast(index)];
        return e * e * (@as(f64, @floatFromInt(g[0])) * x + @as(f64, @floatFromInt(g[1])) * y);
    }

    fn value(self: *const Simplex, x: f64, y: f64) f64 {
        const skew = (x + y) * f2;
        const i: i32 = @intFromFloat(@floor(x + skew));
        const j: i32 = @intFromFloat(@floor(y + skew));
        const unskew = @as(f64, @floatFromInt(i + j)) * g2;
        const k = x - (@as(f64, @floatFromInt(i)) - unskew);
        const l = y - (@as(f64, @floatFromInt(j)) - unskew);
        const m: i32, const n: i32 = if (k > l) .{ 1, 0 } else .{ 0, 1 };
        const o = k - @as(f64, @floatFromInt(m)) + g2;
        const q = l - @as(f64, @floatFromInt(n)) + g2;
        const r = k - 1.0 + 2.0 * g2;
        const s = l - 1.0 + 2.0 * g2;
        const t = i & 0xff;
        const u = j & 0xff;
        const v = @rem(self.at(t + self.at(u)), 12);
        const w = @rem(self.at(t + m + self.at(u + n)), 12);
        const z = @rem(self.at(t + 1 + self.at(u + 1)), 12);
        return 70.0 * (corner(v, k, l) + corner(w, o, q) + corner(z, r, s));
    }
};

/// PerlinSimplexNoise over octaves from `lowest` up to zero, as Biome makes its noises.
fn Perlin(comptime levels: usize) type {
    return struct {
        const Self = @This();
        noise: [levels]Simplex,

        fn init(seed: i64) Self {
            var random: JavaRandom = .init(seed);
            var self: Self = undefined;
            // The highest octave first, then each lower from the same random.
            for (&self.noise) |*level| level.* = Simplex.init(&random);
            return self;
        }

        fn value(self: *const Self, x: f64, y: f64) f64 {
            var total: f64 = 0;
            var input: f64 = 1.0;
            var weight: f64 = 1.0 / (std.math.pow(f64, 2.0, @floatFromInt(levels)) - 1.0);
            for (&self.noise) |*level| {
                total += level.value(x * input, y * input) * weight;
                input /= 2.0;
                weight *= 2.0;
            }
            return total;
        }
    };
}

pub const Precipitation = enum { none, rain, snow };

/// A biome's climate, as its registry entry says.
pub const Biome = struct {
    has_precipitation: bool = true,
    temperature: f32 = 0.5,
    /// Biome.TemperatureModifier.FROZEN, which frozen oceans have.
    frozen: bool = false,
};

pub const Climate = struct {
    temperature: Perlin(1),
    frozen_temperature: Perlin(3),
    biome_info: Perlin(1),

    pub fn init() Climate {
        return .{ .temperature = .init(1234), .frozen_temperature = .init(3456), .biome_info = .init(2345) };
    }

    /// Biome.getPrecipitationAt.
    pub fn precipitation(self: *const Climate, biome: Biome, position: [3]i32, sea_level: i32) Precipitation {
        if (!biome.has_precipitation) return .none;
        return if (self.heightAdjustedTemperature(biome, position, sea_level) < 0.15) .snow else .rain;
    }

    /// Biome.getHeightAdjustedTemperature.
    pub fn heightAdjustedTemperature(self: *const Climate, biome: Biome, position: [3]i32, sea_level: i32) f32 {
        const base = if (biome.frozen) self.frozen(position, biome.temperature) else biome.temperature;
        const above = sea_level + 17;
        if (position[1] <= above) return base;
        const x = @as(f32, @floatFromInt(position[0])) / 8.0;
        const z = @as(f32, @floatFromInt(position[2])) / 8.0;
        const noise: f32 = @floatCast(self.temperature.value(x, z) * 8.0);
        return base - (noise + @as(f32, @floatFromInt(position[1])) - @as(f32, @floatFromInt(above))) * 0.05 / 40.0;
    }

    /// TemperatureModifier.FROZEN: patches of a frozen ocean warm to 0.2.
    fn frozen(self: *const Climate, position: [3]i32, temperature: f32) f32 {
        const x: f64 = @floatFromInt(position[0]);
        const z: f64 = @floatFromInt(position[2]);
        const cold = self.frozen_temperature.value(x * 0.05, z * 0.05) * 7.0;
        const info = self.biome_info.value(x * 0.2, z * 0.2);
        if (cold + info < 0.3) {
            if (self.biome_info.value(x * 0.09, z * 0.09) < 0.8) return 0.2;
        }
        return temperature;
    }

    /// The noises as vanilla samples them, for the oracle's test.
    fn sample(self: *const Climate, which: u2, x: f64, z: f64) f64 {
        return switch (which) {
            0 => self.temperature.value(x, z),
            1 => self.frozen_temperature.value(x, z),
            else => self.biome_info.value(x, z),
        };
    }
};

test "noise matches vanilla's PerlinSimplexNoise" {
    const golden = @embedFile("testdata/climate_noise.txt");
    const climate: Climate = .init();
    var lines = std.mem.tokenizeScalar(u8, golden, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const which = try std.fmt.parseInt(u2, fields.next().?, 10);
        const x: f64 = @bitCast(try std.fmt.parseInt(u64, fields.next().?, 10));
        const z: f64 = @bitCast(try std.fmt.parseInt(u64, fields.next().?, 10));
        const expected: f64 = @bitCast(try std.fmt.parseInt(u64, fields.next().?, 10));
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(climate.sample(which, x, z))));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 3000), count);
}
