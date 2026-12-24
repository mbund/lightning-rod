const std = @import("std");
const chunks = @import("chunks");
const loop = @import("lightning_rod").system.loop;
const Streaming = @import("streaming.zig").Streaming;
const BlockSynchronization = @import("block_sync.zig").BlockSynchronization;
const BlockChanges = @import("block_changes.zig").BlockChanges;

pub const Terrain = struct {
    chunks: *chunks.Chunks,
    streaming: *Streaming,
    blocks: *BlockSynchronization,
    io: std.Io,
    /// Of the pass under way: the step it takes next, and whether any did something.
    next: usize = 0,
    progressed: bool = false,
    /// Rung since the pass under way began, or its last if none is: another follows.
    again: bool = false,
    /// Until when, as it comes to rest, it makes frames of the light the tick has in memory, as a
    /// server that stops has it do. Set before it is told to rest.
    leave_by: ?i96 = null,
    handing: bool = false,

    /// Terrain's work in the order a pass takes it, each step handing what it made to the next or to
    /// the tick: blocks generated, the chunk store's own work, the producer's steps, the send that
    /// reads what they made, block changes, then the light the tick asked for taken and read. Last,
    /// saved columns counted in the background, only in a pass where nothing else had work, so the
    /// count never stands before a send. The part takes one at a time, but for the blocks generated,
    /// which are the workers'. A test may take them all, and run the tick between any two.
    pub const Step = enum { generate, chunks, copy, solve, publish, send, blocks, take_light, read_light, count };

    pub fn start(self: *Terrain) void {
        self.chunks.attach();
        self.chunks.ready().set(self.io);
    }

    /// A whole pass, for whoever steps terrain itself.
    pub fn poll(self: *Terrain) !void {
        _ = try self.step(.generate);
        try self.pass();
    }

    /// A whole pass where workers generate.
    pub fn pass(self: *Terrain) !void {
        var progressed = false;
        for (std.enums.values(Step)[1..]) |which| {
            if (which == .count and progressed) continue;
            progressed = try self.step(which) or progressed;
        }
    }

    /// One step. Whether it did anything, as what makes the terrain thread run another pass.
    pub fn step(self: *Terrain, which: Step) !bool {
        const began = std.Io.Clock.now(.awake, self.io);
        defer if (which != .send) {
            self.streaming.spent += began.durationTo(std.Io.Clock.now(.awake, self.io)).nanoseconds;
        };
        return switch (which) {
            .generate => try self.chunks.generation.processBatch(self.io) != 0,
            .chunks => try self.chunks.pass(),
            .copy => try self.streaming.produce(.copy),
            .solve => try self.streaming.produce(.solve),
            .publish => try self.streaming.produce(.publish),
            .send => try self.streaming.send(self.io),
            .blocks => try self.blocks.poll(self.io),
            .take_light => self.streaming.deps.lighting.takeMemory(),
            .read_light => try self.streaming.pollLight(),
            .count => try self.chunks.countSaved(),
        };
    }

    pub fn stop(self: *Terrain) void {
        self.streaming.releaseTile();
        self.chunks.stop();
        self.next = 0;
        self.handing = false;
    }

    /// The light the tick had in memory made into frames as the server stops, after the last tick
    /// and before the stop's commit, which takes what terrain writes meanwhile, so a start after it
    /// reads frames of its blocks. A pass makes a frame of what was handed, or finishes the tile it
    /// held first, or waits on blocks being generated.
    pub fn leave(self: *Terrain) !void {
        const lighting = self.streaming.deps.lighting;
        while (lighting.leave()) while (!lighting.handedOut()) {
            for ([_]Step{ .generate, .chunks, .copy, .solve, .publish }) |which| _ = try self.step(which);
        };
    }

    pub fn part(self: *Terrain) loop.Part {
        return .init(Terrain, self, "terrain", self.chunks.ready(), .{ .begin = begin, .step = turn, .end = stop });
    }

    fn begin(self: *Terrain) !void {
        self.start();
    }

    /// One step of a pass. A pass begins once its bell rang, and none does with nothing to look for.
    fn turn(self: *Terrain, told: loop.Part.Turn) !loop.Next {
        const steps = comptime std.enums.values(Step)[1..];
        comptime std.debug.assert(std.enums.values(Step)[0] == .generate);
        self.again = self.again or told.rung;
        if (told.resting and !self.handsOver()) return .{ .rested = true };
        const due = if (told.resting) self.leave_by.? else loop.Next.never;
        if (self.next == 0) {
            if (!self.again) return .{ .due = due };
            self.again = false;
            self.progressed = false;
        }
        const which = steps[self.next];
        if (which != .count or !self.progressed) self.progressed = try self.step(which) or self.progressed;
        self.next = (self.next + 1) % steps.len;
        return .{ .worked = self.next != 0 or self.again, .due = due };
    }

    /// As `leave` does, a step at a time: whether light the tick had in memory is still made into
    /// frames. That is given up at the deadline.
    fn handsOver(self: *Terrain) bool {
        const by = self.leave_by orelse return false;
        const lighting = self.streaming.deps.lighting;
        if (!self.handing or lighting.handedOut()) {
            self.handing = lighting.leave();
            self.again = self.again or self.handing;
        } else if (std.Io.Clock.now(.awake, self.io).nanoseconds >= by) {
            std.log.warn("event=light_handover_incomplete reason=Timeout", .{});
            return false;
        }
        return self.handing;
    }
};

/// What terrain is handed as a tick ends: the views, the block changes and the light the tick made,
/// then its bell rung. Last in the tick, after what the tick changed is written.
pub const TickEnd = struct {
    pub const id = "lightning_rod:terrain_tick_end";
    pub const Configuration = struct {};
    pub const Dependencies = struct { streaming: *Streaming, blocks: *BlockSynchronization, changes: *BlockChanges };

    deps: Dependencies,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*TickEnd {
        const self = try allocator.create(TickEnd);
        self.* = .{ .deps = deps };
        return self;
    }

    pub fn tick(self: *TickEnd) !void {
        // What the tick changed goes out before terrain is told of it.
        try self.deps.changes.finish();
        self.deps.blocks.endTick(true);
        self.deps.streaming.endTick(true);
        self.deps.streaming.publish();
        self.deps.blocks.publish();
    }
};
