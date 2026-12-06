//! A player's hunger, as vanilla's FoodData keeps it: the food level, the saturation that is spent
//! before it, the exhaustion that spends them, and the timer of healing and starving.

const std = @import("std");
const assert = std.debug.assert;

pub const max_food = 20;
/// FoodData.addExhaustion caps what is owed at this.
pub const max_exhaustion: f32 = 40;

/// The difficulty, as far as hunger reads it.
pub const Difficulty = enum { peaceful, easy, normal, hard };

pub const FoodData = struct {
    level: i32 = max_food,
    saturation: f32 = 5,
    exhaustion: f32 = 0,
    timer: i32 = 0,

    /// Version, level, saturation, exhaustion and timer.
    pub const encoded_size = 1 + 1 + 4 + 4 + 4;
    const encoded_version = 1;

    /// What a tick of hunger asks of the player's health.
    pub const Outcome = struct {
        /// Health to give back, from saturation or a full stomach.
        heal: f32 = 0,
        /// Whether starving hurts the player now.
        starve: bool = false,
    };

    /// FoodData.add: food up to full, and saturation no higher than the food.
    fn add(self: *FoodData, nutrition: i32, saturation: f32) void {
        self.level = std.math.clamp(nutrition + self.level, 0, max_food);
        self.saturation = std.math.clamp(saturation + self.saturation, 0, @as(f32, @floatFromInt(self.level)));
    }

    /// FoodData.eat of a food component, whose saturation is already worked out.
    pub fn eat(self: *FoodData, nutrition: i32, saturation: f32) void {
        self.add(nutrition, saturation);
    }

    /// FoodData.eat(int, float): nutrition and a saturation modifier, as a cake's slice gives them.
    pub fn eatModified(self: *FoodData, nutrition: i32, modifier: f32) void {
        self.add(nutrition, @as(f32, @floatFromInt(nutrition)) * modifier * 2.0);
    }

    pub fn addExhaustion(self: *FoodData, amount: f32) void {
        assert(std.math.isFinite(amount));
        self.exhaustion = @min(self.exhaustion + amount, max_exhaustion);
    }

    /// FoodData.needsFood.
    pub fn needsFood(self: FoodData) bool {
        return self.level < max_food;
    }

    /// FoodData.tick: exhaustion spends saturation, then food (not on peaceful). A full stomach
    /// with saturation heals every 10 ticks, one nearly full every 80, and an empty one starves
    /// every 80 down to what the difficulty spares. `health` is the player's now.
    pub fn tick(self: *FoodData, health: f32, max_health: f32, difficulty: Difficulty, natural_regeneration: bool) Outcome {
        if (self.exhaustion > 4.0) {
            self.exhaustion -= 4.0;
            if (self.saturation > 0) {
                self.saturation = @max(self.saturation - 1.0, 0);
            } else if (difficulty != .peaceful) {
                self.level = @max(self.level - 1, 0);
            }
        }
        // Player.isHurt.
        const hurt = health > 0 and health < max_health;
        if (natural_regeneration and self.saturation > 0 and hurt and self.level >= 20) {
            self.timer += 1;
            if (self.timer >= 10) {
                const spent = @min(self.saturation, 6.0);
                self.addExhaustion(spent);
                self.timer = 0;
                return .{ .heal = spent / 6.0 };
            }
        } else if (natural_regeneration and self.level >= 18 and hurt) {
            self.timer += 1;
            if (self.timer >= 80) {
                self.addExhaustion(6.0);
                self.timer = 0;
                return .{ .heal = 1.0 };
            }
        } else if (self.level <= 0) {
            self.timer += 1;
            if (self.timer >= 80) {
                self.timer = 0;
                const starves = health > 10.0 or difficulty == .hard or (health > 1.0 and difficulty == .normal);
                return .{ .starve = starves };
            }
        } else {
            self.timer = 0;
        }
        return .{};
    }

    pub fn encode(self: FoodData) [encoded_size]u8 {
        assert(self.level >= 0 and self.level <= max_food);
        var bytes: [encoded_size]u8 = undefined;
        var writer = std.Io.Writer.fixed(&bytes);
        writer.writeByte(encoded_version) catch unreachable;
        writer.writeByte(@intCast(self.level)) catch unreachable;
        writer.writeInt(u32, @bitCast(self.saturation), .little) catch unreachable;
        writer.writeInt(u32, @bitCast(self.exhaustion), .little) catch unreachable;
        writer.writeInt(i32, self.timer, .little) catch unreachable;
        assert(writer.end == bytes.len);
        return bytes;
    }

    /// Saturation may stand above the food on peaceful, which tops it up to 20 without the clamp.
    pub fn decode(bytes: []const u8) !FoodData {
        if (bytes.len != encoded_size or bytes[0] != encoded_version) return error.CorruptPlayer;
        const result: FoodData = .{
            .level = bytes[1],
            .saturation = @bitCast(std.mem.readInt(u32, bytes[2..6], .little)),
            .exhaustion = @bitCast(std.mem.readInt(u32, bytes[6..10], .little)),
            .timer = std.mem.readInt(i32, bytes[10..14], .little),
        };
        if (result.level > max_food) return error.CorruptPlayer;
        if (!std.math.isFinite(result.saturation) or result.saturation < 0 or result.saturation > 20) return error.CorruptPlayer;
        if (!std.math.isFinite(result.exhaustion) or result.exhaustion < 0 or result.exhaustion > max_exhaustion) return error.CorruptPlayer;
        if (result.timer < 0 or result.timer >= 80) return error.CorruptPlayer;
        return result;
    }
};

test "exhaustion spends saturation before food, and food only off peaceful" {
    var food: FoodData = .{ .saturation = 1, .exhaustion = 4.5 };
    _ = food.tick(20, 20, .normal, true);
    try std.testing.expectEqual(@as(f32, 0), food.saturation);
    try std.testing.expectEqual(@as(i32, 20), food.level);
    try std.testing.expectEqual(@as(f32, 0.5), food.exhaustion);
    food.exhaustion = 4.25;
    _ = food.tick(20, 20, .normal, true);
    try std.testing.expectEqual(@as(i32, 19), food.level);
    food.exhaustion = 4.25;
    _ = food.tick(20, 20, .peaceful, true);
    try std.testing.expectEqual(@as(i32, 19), food.level);
    // Exactly 4 owes nothing yet.
    food.exhaustion = 4;
    _ = food.tick(20, 20, .normal, true);
    try std.testing.expectEqual(@as(i32, 19), food.level);
}

test "a full stomach heals every 10 ticks from saturation, a nearly full one every 80" {
    var food: FoodData = .{ .saturation = 3 };
    for (0..9) |_| try std.testing.expectEqual(@as(f32, 0), food.tick(10, 20, .normal, true).heal);
    const healed = food.tick(10, 20, .normal, true);
    try std.testing.expectEqual(@as(f32, 0.5), healed.heal);
    try std.testing.expectEqual(@as(f32, 3), food.exhaustion);
    try std.testing.expectEqual(@as(i32, 0), food.timer);

    var nearly: FoodData = .{ .level = 18, .saturation = 0 };
    for (0..79) |_| try std.testing.expectEqual(@as(f32, 0), nearly.tick(10, 20, .normal, true).heal);
    try std.testing.expectEqual(@as(f32, 1), nearly.tick(10, 20, .normal, true).heal);
    try std.testing.expectEqual(@as(f32, 6), nearly.exhaustion);

    // Without the rule, or unhurt, nothing heals and the timer starts over.
    var unruled: FoodData = .{ .saturation = 3, .timer = 5 };
    _ = unruled.tick(10, 20, .normal, false);
    try std.testing.expectEqual(@as(i32, 0), unruled.timer);
    var whole: FoodData = .{ .saturation = 3, .timer = 5 };
    _ = whole.tick(20, 20, .normal, true);
    try std.testing.expectEqual(@as(i32, 0), whole.timer);
}

test "an empty stomach starves every 80 ticks down to what the difficulty spares" {
    const Case = struct { difficulty: Difficulty, health: f32, starves: bool };
    for ([_]Case{
        .{ .difficulty = .easy, .health = 11, .starves = true },
        .{ .difficulty = .easy, .health = 10, .starves = false },
        .{ .difficulty = .normal, .health = 2, .starves = true },
        .{ .difficulty = .normal, .health = 1, .starves = false },
        .{ .difficulty = .hard, .health = 1, .starves = true },
        .{ .difficulty = .peaceful, .health = 5, .starves = false },
    }) |case| {
        var food: FoodData = .{ .level = 0, .saturation = 0 };
        for (0..79) |_| try std.testing.expect(!food.tick(case.health, 20, case.difficulty, true).starve);
        try std.testing.expectEqual(case.starves, food.tick(case.health, 20, case.difficulty, true).starve);
        try std.testing.expectEqual(@as(i32, 0), food.timer);
    }
}

test "eating fills food to 20 and saturation up to the food, and exhaustion caps at 40" {
    var food: FoodData = .{ .level = 15, .saturation = 1 };
    food.eat(8, 12.8);
    try std.testing.expectEqual(@as(i32, 20), food.level);
    try std.testing.expectEqual(@as(f32, 12.8) + 1, food.saturation);
    var low: FoodData = .{ .level = 2, .saturation = 0 };
    low.eat(1, 9.6);
    try std.testing.expectEqual(@as(f32, 3), low.saturation);
    // A cake's slice: 2 food and 0.4 saturation.
    var cake: FoodData = .{ .level = 10, .saturation = 0 };
    cake.eatModified(2, 0.1);
    try std.testing.expectEqual(@as(i32, 12), cake.level);
    try std.testing.expectEqual(@as(f32, 0.4), cake.saturation);
    food.addExhaustion(39);
    food.addExhaustion(5);
    try std.testing.expectEqual(@as(f32, 40), food.exhaustion);
}

test "food records round trip, and malformed ones are refused" {
    const food: FoodData = .{ .level = 7, .saturation = 2.5, .exhaustion = 3.25, .timer = 41 };
    const bytes = food.encode();
    try std.testing.expectEqualDeep(food, try FoodData.decode(&bytes));
    var bad = bytes;
    bad[1] = 21;
    try std.testing.expectError(error.CorruptPlayer, FoodData.decode(&bad));
    bad = bytes;
    bad[0] = 2;
    try std.testing.expectError(error.CorruptPlayer, FoodData.decode(&bad));
    try std.testing.expectError(error.CorruptPlayer, FoodData.decode(bytes[0 .. bytes.len - 1]));
}
