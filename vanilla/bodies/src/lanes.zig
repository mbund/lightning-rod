//! Vanilla's arithmetic over lanes, one entity a lane, as wide as the machine's vectors: Java's
//! random, each lane its own seed and drawing only where its mask is set, and Mth's angles. Each
//! gives every lane what the scalar form in java_random.zig or mth.zig gives it, bit for bit, so
//! a kind writes its tick once over lanes and a short tail is only a mask.

const std = @import("std");

/// As many 32-bit values as the target's vectors hold; the wider ones take two.
pub const count = std.simd.suggestVectorLength(f32) orelse 1;

pub const U64 = @Vector(count, u64);
pub const I32 = @Vector(count, i32);
pub const U32 = @Vector(count, u32);
pub const F32 = @Vector(count, f32);
pub const F64 = @Vector(count, f64);
pub const Mask = @Vector(count, bool);

pub const none: Mask = @splat(false);

/// The first `active` lanes.
pub fn first(active: usize) Mask {
    std.debug.assert(active <= count);
    const indices = std.simd.iota(u32, count);
    return indices < @as(U32, @splat(@intCast(active)));
}

pub fn any(mask: Mask) bool {
    return @reduce(.Or, mask);
}

const multiplier: u64 = 25214903917;
const seed_mask: u64 = (1 << 48) - 1;

/// JavaRandom, a seed a lane.
pub const Random = struct {
    seed: U64,

    /// JavaRandom.next for the lanes that draw, which alone move their seed.
    pub fn next(self: *Random, drawing: Mask, comptime bits: u6) I32 {
        const advanced = (self.seed *% @as(U64, @splat(multiplier)) +% @as(U64, @splat(11))) & @as(U64, @splat(seed_mask));
        self.seed = @select(u64, drawing, advanced, self.seed);
        const shifted: U32 = @truncate(advanced >> @splat(48 - @as(u7, bits)));
        return @bitCast(shifted);
    }

    /// JavaRandom.nextIntBounded, a bound a lane. A lane whose draw Java would reject draws
    /// again, alone.
    pub fn nextIntBounded(self: *Random, drawing: Mask, bound: I32) I32 {
        std.debug.assert(!any(drawing & (bound <= @as(I32, @splat(0)))));
        const one: I32 = @splat(1);
        const power = (bound & (bound -% one)) == @as(I32, @splat(0));
        var bits = self.next(drawing, 31);
        const wide: @Vector(count, i64) = bits;
        const scaled: I32 = @intCast((wide * @as(@Vector(count, i64), bound)) >> @splat(31));
        // Lanes not drawing keep a bound of one, so the remainder never divides by zero.
        const divisor = @select(i32, drawing, bound, one);
        var value = @rem(bits, divisor);
        // Java tests bits - value + (bound - 1) < 0 in 32 bit arithmetic, which overflows.
        var rejected = drawing & !power & ((bits -% value +% (divisor -% one)) < @as(I32, @splat(0)));
        while (any(rejected)) {
            bits = self.next(rejected, 31);
            const again = @rem(bits, divisor);
            value = @select(i32, rejected, again, value);
            rejected = rejected & ((bits -% again +% (divisor -% one)) < @as(I32, @splat(0)));
        }
        return @select(i32, power, scaled, value);
    }

    pub fn nextFloat(self: *Random, drawing: Mask) F32 {
        return @as(F32, @floatFromInt(self.next(drawing, 24))) * @as(F32, @splat(5.9604645e-8));
    }

    pub fn nextDouble(self: *Random, drawing: Mask) F64 {
        const high: @Vector(count, i64) = self.next(drawing, 26);
        const low: @Vector(count, i64) = self.next(drawing, 27);
        return @as(F64, @floatFromInt((high << @splat(27)) + low)) * @as(F64, @splat(1.1102230246251565e-16));
    }
};

/// Mth.wrapDegrees: Java's float remainder by 360, then into [-180, 180).
pub fn wrapDegrees(value: F32) F32 {
    const zero: F32 = @splat(0);
    const turn: F32 = @splat(360.0);
    const size = @abs(value);
    // Below 720 one turn off is exact (Sterbenz), as mth.remainder360 has it.
    const reduced = @select(f32, value > zero, value - turn, value + turn);
    const signed_zero = @select(f32, value < zero, @as(F32, @splat(-0.0)), zero);
    const near = @select(f32, reduced == zero, signed_zero, reduced);
    var wrapped = @select(f32, size < turn, value, near);
    if (any(size >= @as(F32, @splat(720.0)))) wrapped = @select(f32, size >= @as(F32, @splat(720.0)), @rem(value, turn), wrapped);
    wrapped = @select(f32, wrapped >= @as(F32, @splat(180.0)), wrapped - turn, wrapped);
    wrapped = @select(f32, wrapped < @as(F32, @splat(-180.0)), wrapped + turn, wrapped);
    return wrapped;
}

pub fn clamp(value: F32, minimum: F32, maximum: F32) F32 {
    return @select(f32, value < minimum, minimum, @min(value, maximum));
}

/// Mth.rotateTowards.
pub fn rotateTowards(angle: F32, target: F32, limit: F32) F32 {
    return angle + clamp(wrapDegrees(target - angle), -limit, limit);
}

/// Mth.rotateIfNecessary.
pub fn rotateIfNecessary(angle: F32, target: F32, limit: F32) F32 {
    return target - clamp(wrapDegrees(target - angle), -limit, limit);
}

const testing = std.testing;
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;
const mth = @import("mth.zig");

test "lanes draw as Java's random does, each lane alone" {
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    for (0..2000) |_| {
        var scalar: [count]JavaRandom = undefined;
        var seeds: [count]u64 = undefined;
        var drawing_lanes: [count]bool = undefined;
        var bounds: [count]i32 = undefined;
        for (0..count) |lane| {
            scalar[lane] = .init(random.int(i64));
            seeds[lane] = scalar[lane].state();
            drawing_lanes[lane] = random.boolean();
            // Bounds near a power of two above 2^30 reject often.
            bounds[lane] = switch (random.uintLessThan(u8, 4)) {
                0 => random.intRangeAtMost(i32, 1, 1000),
                1 => @as(i32, 1) << random.uintLessThan(u5, 31),
                2 => random.intRangeAtMost(i32, (1 << 30) + 1, std.math.maxInt(i32)),
                else => random.intRangeAtMost(i32, 1, std.math.maxInt(i32)),
            };
        }
        const drawing: Mask = drawing_lanes;
        var lanes: Random = .{ .seed = seeds };
        const values: [count]i32 = lanes.nextIntBounded(drawing, bounds);
        const floats: [count]f32 = lanes.nextFloat(drawing);
        const doubles: [count]f64 = lanes.nextDouble(drawing);
        const after: [count]u64 = lanes.seed;
        for (0..count) |lane| {
            if (!drawing_lanes[lane]) {
                try testing.expectEqual(scalar[lane].state(), after[lane]);
                continue;
            }
            try testing.expectEqual(scalar[lane].nextIntBounded(bounds[lane]), values[lane]);
            try testing.expectEqual(scalar[lane].nextFloat(), floats[lane]);
            try testing.expectEqual(scalar[lane].nextDouble(), doubles[lane]);
            try testing.expectEqual(scalar[lane].state(), after[lane]);
        }
    }
}

test "angles turn as Mth's do" {
    var prng = std.Random.DefaultPrng.init(2);
    const random = prng.random();
    for (0..5000) |_| {
        var angle: [count]f32 = undefined;
        var target: [count]f32 = undefined;
        var limit: [count]f32 = undefined;
        for (0..count) |lane| {
            const scale: f32 = if (random.boolean()) 400 else 5000;
            angle[lane] = (random.float(f32) - 0.5) * scale;
            target[lane] = (random.float(f32) - 0.5) * scale;
            limit[lane] = random.float(f32) * 90;
        }
        // Whole turns, signed zeros and the edges of the fast path.
        if (random.uintLessThan(u8, 4) == 0) angle[0] = @as(f32, @floatFromInt(random.intRangeAtMost(i32, -4, 4))) * 360.0;
        if (random.uintLessThan(u8, 8) == 0) target[0] = -0.0;
        const towards: [count]f32 = rotateTowards(angle, target, limit);
        const necessary: [count]f32 = rotateIfNecessary(angle, target, limit);
        const wrapped: [count]f32 = wrapDegrees(@as(F32, target) - @as(F32, angle));
        for (0..count) |lane| {
            try testing.expectEqual(@as(u32, @bitCast(mth.wrapDegrees(target[lane] - angle[lane]))), @as(u32, @bitCast(wrapped[lane])));
            try testing.expectEqual(@as(u32, @bitCast(mth.rotateTowards(angle[lane], target[lane], limit[lane]))), @as(u32, @bitCast(towards[lane])));
            try testing.expectEqual(@as(u32, @bitCast(mth.rotateIfNecessary(angle[lane], target[lane], limit[lane]))), @as(u32, @bitCast(necessary[lane])));
        }
    }
}
