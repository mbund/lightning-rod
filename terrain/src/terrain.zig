const std = @import("std");
const chunks = @import("chunks");
const loop = @import("lightning_rod").system.loop;
const Streaming = @import("streaming.zig").Streaming;
const BlockChanges = @import("block_changes.zig").BlockChanges;

pub const Terrain = struct {
    chunks: *chunks.Chunks,
    streaming: *Streaming,
    io: std.Io,
    /// Of the pass under way: the step it takes next, and whether any did something.
    next: usize = 0,
    progressed: bool = false,
    /// Another pass follows: it was rung since the last began, or that did something.
    again: bool = false,

    /// Terrain's work in the order a pass takes it, each step handing what it made to the next or to
    /// the tick: blocks generated, the chunk store's own work, the producer's steps, the frames and
    /// views the tick asked for, then the columns it asked for read, blocks and light. Last, saved
    /// columns counted in the background, only in a pass where nothing else had work, so the count
    /// never stands before a frame. The part takes one at a time, but for the blocks generated, which
    /// are the workers'. A test may take them all, and run the tick between any two.
    pub const Step = enum { generate, chunks, copy, solve, publish, prepare, columns, count };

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
        const preparing = &self.streaming.preparing;
        defer if (which != .prepare) {
            preparing.spent += began.durationTo(std.Io.Clock.now(.awake, self.io)).nanoseconds;
        };
        return switch (which) {
            .generate => try self.chunks.generation.processBatch(self.io) != 0,
            .chunks => try self.chunks.pass(),
            .copy => try preparing.produce(.copy),
            .solve => try preparing.produce(.solve),
            .publish => try preparing.produce(.publish),
            .prepare => try preparing.prepare(),
            .columns => self.streaming.deps.lighting.readColumns(),
            .count => try self.chunks.countSaved(),
        };
    }

    pub fn stop(self: *Terrain) void {
        self.chunks.stop();
        self.next = 0;
    }

    /// What `Parts.leave` does, for whoever steps terrain itself on the tick's thread.
    pub fn leave(self: *Terrain) !void {
        const lighting = self.streaming.deps.lighting;
        while (lighting.leave(self.chunks.ready())) while (!lighting.handedOut()) {
            for ([_]Step{ .generate, .chunks, .copy, .solve, .publish }) |which| _ = try self.step(which);
        };
    }

    pub fn part(self: *Terrain) loop.Part {
        return .init(Terrain, self, "terrain", self.chunks.ready(), .{ .begin = begin, .step = turn, .end = stop });
    }

    fn begin(self: *Terrain) !void {
        self.start();
    }

    /// One step of a pass. A pass begins once its bell rang or the last did something, and none does
    /// with nothing to look for.
    fn turn(self: *Terrain, told: loop.Part.Turn) !loop.Next {
        const steps = comptime std.enums.values(Step)[1..];
        comptime std.debug.assert(std.enums.values(Step)[0] == .generate);
        self.again = self.again or told.rung;
        if (told.resting) return .{ .rested = true };
        if (self.next == 0) {
            if (!self.again) return .{};
            self.again = false;
            self.progressed = false;
        }
        const which = steps[self.next];
        if (which != .count or !self.progressed) self.progressed = try self.step(which) or self.progressed;
        self.next = (self.next + 1) % steps.len;
        // A step may leave work for one before it, so a pass that did anything is followed by another,
        // and none has to ring. What only waits did nothing, and whoever ends the wait rings.
        if (self.next == 0) self.again = self.again or self.progressed;
        return .{ .worked = self.next != 0 or self.again };
    }
};

/// What players are sent and terrain is asked for as a tick ends. Last in the tick, after what the
/// tick changed is written.
pub const TickEnd = struct {
    pub const id = "lightning_rod:terrain_tick_end";
    pub const Configuration = struct {};
    pub const Dependencies = struct { streaming: *Streaming, changes: *BlockChanges };

    deps: Dependencies,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*TickEnd {
        const self = try allocator.create(TickEnd);
        self.* = .{ .deps = deps };
        return self;
    }

    pub fn tick(self: *TickEnd) !void {
        // What the tick changed goes out while every column changed is in memory, and to where
        // clients still have their columns.
        try self.deps.changes.finish();
        try self.deps.streaming.endTick();
    }
};
