//! A block face or a way to face, as vanilla's Direction.

/// Direction in Direction.values() order, by its 3D data value.
pub const Direction = enum(u3) {
    down,
    up,
    north,
    south,
    west,
    east,

    pub fn opposite(self: Direction) Direction {
        return @fromBackingInt(@intCast(@backingInt(self) ^ 1));
    }

    pub fn horizontal(self: Direction) bool {
        return @backingInt(self) >= 2;
    }

    pub fn axis(self: Direction) u2 {
        return switch (self) {
            .down, .up => 1,
            .north, .south => 2,
            .west, .east => 0,
        };
    }

    pub fn clockwise(self: Direction) Direction {
        return switch (self) {
            .north => .east,
            .east => .south,
            .south => .west,
            .west => .north,
            else => unreachable,
        };
    }

    pub fn counterClockwise(self: Direction) Direction {
        return self.clockwise().opposite();
    }

    pub fn step(self: Direction) [3]i32 {
        return switch (self) {
            .down => .{ 0, -1, 0 },
            .up => .{ 0, 1, 0 },
            .north => .{ 0, 0, -1 },
            .south => .{ 0, 0, 1 },
            .west => .{ -1, 0, 0 },
            .east => .{ 1, 0, 0 },
        };
    }

    /// Its bit among the full faces: west, east, north, south, down, up.
    pub fn sturdyBit(self: Direction) u8 {
        return @as(u8, 1) << switch (self) {
            .west => 0,
            .east => 1,
            .north => 2,
            .south => 3,
            .down => 4,
            .up => 5,
        };
    }

    /// Direction.get2DDataValue: south, west, north, east.
    pub fn horizontalIndex(self: Direction) u2 {
        return switch (self) {
            .south => 0,
            .west => 1,
            .north => 2,
            .east => 3,
            else => unreachable,
        };
    }

    pub fn fromHorizontalIndex(index: u2) Direction {
        return ([_]Direction{ .south, .west, .north, .east })[index];
    }

    /// Direction.fromYRot.
    pub fn fromYaw(yaw: f32) Direction {
        return fromHorizontalIndex(@truncate(@as(u32, @bitCast(@as(i32, @intFromFloat(@floor(@as(f64, yaw) / 90.0 + 0.5)))))));
    }

    pub fn name(self: Direction) []const u8 {
        return @tagName(self);
    }
};
