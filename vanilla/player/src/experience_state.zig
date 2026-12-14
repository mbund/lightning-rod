const std = @import("std");

pub const State = struct {
    pub const encoded_size = 16;
    progress: f32 = 0,
    level: i32 = 0,
    total: i32 = 0,
    score: i32 = 0,

    pub fn encode(self: State) [encoded_size]u8 {
        var bytes: [encoded_size]u8 = undefined;
        std.mem.writeInt(u32, bytes[0..4], @bitCast(self.progress), .little);
        std.mem.writeInt(i32, bytes[4..8], self.level, .little);
        std.mem.writeInt(i32, bytes[8..12], self.total, .little);
        std.mem.writeInt(i32, bytes[12..16], self.score, .little);
        return bytes;
    }

    pub fn decode(bytes: []const u8) !State {
        if (bytes.len != encoded_size) return error.CorruptExperience;
        const state: State = .{ .progress = @bitCast(std.mem.readInt(u32, bytes[0..4], .little)), .level = std.mem.readInt(i32, bytes[4..8], .little), .total = std.mem.readInt(i32, bytes[8..12], .little), .score = std.mem.readInt(i32, bytes[12..16], .little) };
        if (!std.math.isFinite(state.progress) or state.progress < 0 or state.progress >= 1 or state.level < 0 or state.total < 0) return error.CorruptExperience;
        return state;
    }

    pub fn needed(self: State) i32 {
        if (self.level >= 30) return 112 +% (self.level -% 30) *% 9;
        if (self.level >= 15) return 37 +% (self.level -% 15) *% 5;
        return 7 +% self.level *% 2;
    }

    pub fn points(self: *State, amount: i32) void {
        _ = self.pointsWithSound(amount);
    }

    pub fn pointsWithSound(self: *State, amount: i32) ?i32 {
        var sound: ?i32 = null;
        self.score +%= amount;
        self.progress += @as(f32, @floatFromInt(amount)) / @as(f32, @floatFromInt(self.needed()));
        self.total = @max(0, self.total +% amount);
        while (self.progress < 0) {
            const remainder = self.progress * @as(f32, @floatFromInt(self.needed()));
            if (self.level > 0) {
                self.levels(-1);
                self.progress = 1 + remainder / @as(f32, @floatFromInt(self.needed()));
            } else {
                self.levels(-1);
                self.progress = 0;
            }
        }
        while (self.progress >= 1) {
            self.progress = (self.progress - 1) * @as(f32, @floatFromInt(self.needed()));
            self.levels(1);
            if (sound == null and @mod(self.level, 5) == 0) sound = self.level;
            self.progress /= @as(f32, @floatFromInt(self.needed()));
        }
        return sound;
    }

    pub fn levels(self: *State, amount: i32) void {
        self.level = self.level +| amount;
        if (self.level < 0) self.* = .{ .score = self.score };
    }

    pub fn deathReward(self: State) i32 {
        return @min(self.level *% 7, 100);
    }
};

pub const denominations = [_]i32{ 2477, 1237, 617, 307, 149, 73, 37, 17, 7, 3, 1 };

pub fn denomination(amount: i32) i32 {
    std.debug.assert(amount > 0);
    for (denominations) |value| if (amount >= value) return value;
    unreachable;
}
