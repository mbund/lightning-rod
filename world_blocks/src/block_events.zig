//! Block events, as a chest's lid: what a block is to do once, later in the tick, and what those near
//! are then told. In the order they were added, one that is already waiting not twice, as vanilla's
//! linked set keeps them.

const std = @import("std");
const chunks = @import("chunks");
const system = @import("lightning_rod").system;

const assert = std.debug.assert;

pub const Event = struct { world: u32, position: chunks.Position, block: u16, a: u8, b: u8 };

/// Whether it did anything, so that those near are told.
pub const Handler = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, Event) anyerror!bool,

    pub fn init(comptime Context: type, context: *Context, comptime run: fn (*Context, Event) anyerror!bool) Handler {
        const Adapter = struct {
            fn call(raw: *anyopaque, event: Event) anyerror!bool {
                return run(@ptrCast(@alignCast(raw)), event);
            }
        };
        return .{ .context = context, .run = Adapter.call };
    }
};

/// Those that wait.
pub const Queue = struct {
    const Pages = system.Pages(4096);

    pool: *Pages.Pool,
    list: system.CursorList(Pages, Event),
    waiting: system.Sorted(Pages, u128, void),

    pub fn init(allocator: std.mem.Allocator, memory: usize) !Queue {
        const pool = try allocator.create(Pages.Pool);
        pool.* = try .init(allocator, memory);
        return .{ .pool = pool, .list = try .init(allocator, pool), .waiting = try .init(allocator, pool) };
    }

    pub fn add(self: *Queue, event: Event) !void {
        if (!try self.waiting.add(keyOf(event), {})) return;
        errdefer _ = self.waiting.remove(keyOf(event));
        (try self.list.add()).* = event;
    }

    /// How many may wait at the most.
    pub fn most(self: *const Queue) usize {
        return self.pool.pageCount() * @TypeOf(self.list).per_page;
    }

    pub fn count(self: *const Queue) usize {
        return @intCast(self.list.end - self.list.first);
    }

    /// The first, which may be added again at once.
    pub fn take(self: *Queue) ?Event {
        if (self.list.first == self.list.end) return null;
        const event = self.list.at(self.list.first).*;
        self.list.drop(self.list.first + 1);
        assert(self.waiting.remove(keyOf(event)) != null);
        return event;
    }

    fn keyOf(event: Event) u128 {
        const world: u128 = @as(u16, @intCast(event.world));
        const x: u128 = @as(u32, @bitCast(event.position.x));
        const z: u128 = @as(u32, @bitCast(event.position.z));
        const y: u128 = @as(u16, @bitCast(@as(i16, @intCast(event.position.y))));
        return world << 112 | x << 80 | z << 48 | y << 32 | @as(u128, event.block) << 16 | @as(u128, event.a) << 8 | event.b;
    }
};

const testing = std.testing;

test "events wait in the order they were added, each once, and memory used up loses none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var queue = try Queue.init(arena.allocator(), 24 * 4096);
    var model: std.ArrayList(Event) = .empty;
    defer model.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    var exhausted: usize = 0;
    var repeated: usize = 0;
    for (0..40_000) |step| {
        // Filled for a while, then emptied for one.
        if (random.uintLessThan(u8, 10) < @as(u8, if (step / 4000 % 2 == 0) 8 else 2)) {
            const event: Event = .{
                .world = random.uintLessThan(u32, 2),
                .position = .{ .x = random.intRangeAtMost(i32, -3, 3), .y = random.intRangeAtMost(i32, -2, 2), .z = random.intRangeAtMost(i32, -3, 3) },
                .block = random.uintLessThan(u16, 4),
                .a = random.uintLessThan(u8, 2),
                .b = random.uintLessThan(u8, 3),
            };
            const there = for (model.items) |held| {
                if (std.meta.eql(held, event)) break true;
            } else false;
            repeated += @intFromBool(there);
            if (queue.add(event)) {
                if (!there) try model.append(testing.allocator, event);
            } else |err| {
                try testing.expectEqual(error.MemoryExhausted, err);
                exhausted += 1;
            }
        } else {
            const expected: ?Event = if (model.items.len == 0) null else model.orderedRemove(0);
            try testing.expectEqual(expected, queue.take());
        }
        try testing.expectEqual(model.items.len, queue.count());
    }
    try testing.expect(exhausted > 100 and repeated > 1000);
}
