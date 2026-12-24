//! A test's store with a keeper on a thread of its own, as a server has it.
const std = @import("std");
const records = @import("records");
const storage = @import("storage");
const loop = storage.system.loop;

pub const Kept = struct {
    keeper: *records.Keeper,
    disk: records.Disk,
    parts: [1]loop.Part,
    loops: loop.Loops,

    /// Before anything reads the store.
    pub fn open(self: *Kept, allocator: std.mem.Allocator, store: *storage.Store) !void {
        self.keeper = try records.Keeper.open(allocator, store.io, store, .{ .ring_bytes = 1024 * 1024, .buffer_bytes = 512 });
    }

    /// Once what lies in the store is opened: from here on it is the keeper's thread's.
    pub fn start(self: *Kept) !void {
        self.disk = .{ .keeper = self.keeper };
        self.parts = .{self.disk.part()};
        self.loops = .{ .io = self.keeper.io, .parts = &self.parts };
        try self.disk.start(true);
        try self.loops.start();
    }

    /// The store is its opener's alone again.
    pub fn close(self: *Kept) void {
        if (self.keeper.running.load(.acquire)) {
            self.loops.rest(null) catch {};
            self.keeper.stop();
        }
        self.keeper.close();
    }
};
