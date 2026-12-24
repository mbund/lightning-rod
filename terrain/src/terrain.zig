const std = @import("std");
const chunks = @import("chunks");
const Streaming = @import("streaming.zig").Streaming;
const BlockSynchronization = @import("block_sync.zig").BlockSynchronization;
const BlockChanges = @import("block_changes.zig").BlockChanges;

pub const Terrain = struct {
    chunks: *chunks.Chunks,
    streaming: *Streaming,
    blocks: *BlockSynchronization,
    io: std.Io,

    /// The terrain thread's work in the order a pass takes it, each step handing what it made to
    /// the next or to the tick: blocks generated, the chunk store's own work, the producer's steps,
    /// the send that reads what they made, block changes, then the light the tick asked for taken
    /// and read. Last, saved columns counted in the background, only in a pass where nothing else
    /// had work, so the count never stands before a send. A thread runs whole passes. A test may
    /// run the tick between any two steps.
    pub const Step = enum { generate, chunks, copy, solve, publish, send, blocks, take_light, read_light, count };

    pub fn start(self: *Terrain) void {
        self.chunks.attach();
        self.chunks.ready().set(self.io);
    }

    pub fn poll(self: *Terrain) !void {
        var progressed = false;
        for (std.enums.values(Step)) |which| {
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
            .generate => !self.chunks.generation.parallel.load(.acquire) and try self.chunks.generation.processBatch(self.io) != 0,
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
};

pub const ThreadedTerrain = struct {
    // The DEFLATE initializer and its caller each hold a temporary compressor value in Debug.
    pub const stack_size = 768 * 1024;
    terrain: Terrain,
    io: std.Io,
    thread: ?std.Thread = null,
    mode: std.atomic.Value(enum(u8) { active, paused, stopped }) = .init(.active),
    initialized: std.Io.Event = .unset,
    parked: std.Io.Event = .unset,
    resumed: std.Io.Event = .unset,
    failure: ?anyerror = null,

    pub fn start(self: *ThreadedTerrain) !void {
        self.thread = try std.Thread.spawn(.{ .stack_size = stack_size }, execute, .{self});
        self.initialized.waitUncancelable(self.io);
    }

    fn execute(self: *ThreadedTerrain) void {
        // Named from within: named from its spawner, it may be gone, and its id another's.
        _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_NAME), @intFromPtr("terrain"), 0, 0, 0);
        self.terrain.start();
        self.initialized.set(self.io);
        while (self.mode.load(.acquire) != .stopped) {
            if (self.mode.load(.acquire) == .paused) {
                self.terrain.stop();
                self.parked.set(self.io);
                self.resumed.waitUncancelable(self.io);
                self.resumed.reset();
                if (self.mode.load(.acquire) == .stopped) return;
                self.terrain.start();
                self.initialized.set(self.io);
            }
            self.terrain.chunks.ready().waitUncancelable(self.io);
            self.terrain.chunks.ready().reset();
            self.terrain.poll() catch |err| {
                std.log.err("event=terrain_failed reason={t}", .{err});
                self.failure = err;
                self.terrain.stop();
                self.parked.set(self.io);
                return;
            };
        }
        self.terrain.stop();
    }

    pub fn check(self: *ThreadedTerrain) !void {
        if (self.parked.isSet()) if (self.failure) |err| return err;
    }

    pub fn pause(self: *ThreadedTerrain, deadline: std.Io.Clock.Timestamp) !void {
        self.mode.store(.paused, .release);
        self.terrain.chunks.ready().set(self.io);
        try self.parked.waitTimeout(self.io, .{ .deadline = deadline });
        try self.check();
    }

    pub fn resumeReload(self: *ThreadedTerrain) void {
        self.initialized.reset();
        self.parked.reset();
        self.mode.store(.active, .release);
        self.resumed.set(self.io);
        self.initialized.waitUncancelable(self.io);
    }

    /// The light the tick had in memory made into frames by the thread as the server stops, after
    /// the last tick and before the stop's commit, so a start after it reads frames of its blocks.
    pub fn leave(self: *ThreadedTerrain, deadline: std.Io.Clock.Timestamp) !void {
        const lighting = self.terrain.streaming.deps.lighting;
        while (lighting.leave()) {
            self.terrain.chunks.ready().set(self.io);
            try lighting.awaitHanded(deadline);
            try self.check();
        }
    }

    pub fn stop(self: *ThreadedTerrain) void {
        if (self.thread) |thread| {
            self.mode.store(.stopped, .release);
            self.terrain.chunks.ready().set(self.io);
            self.resumed.set(self.io);
            thread.join();
            self.thread = null;
        }
    }
};

/// What the terrain thread is handed as a tick ends: the views, the block changes and the light the
/// tick made, then the thread woken. Last in the tick, after what the tick changed is written.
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
        // What the tick changed goes out before the terrain thread is told of it.
        try self.deps.changes.finish();
        self.deps.blocks.endTick(true);
        self.deps.streaming.endTick(true);
        self.deps.streaming.publish();
        self.deps.blocks.publish();
    }
};
