const std = @import("std");
const storage = @import("storage");
const Keeper = @import("keeper.zig").Keeper;
const loop = storage.system.loop;

/// A world's writes as a part of a server's loop: the rows handed over go to the log and the tables,
/// the log is synced, the store's pages are committed, and its WAL is folded into the database.
/// What fails in any of it is the keeper's failure, after which it still answers calls.
pub const Disk = struct {
    keeper: *Keeper,
    bell: loop.Bell = .{},

    /// Before its loop starts: rows go to the keeper from here on. `apart` is whether that loop is on
    /// another thread than those that wait for the keeper, until the part rests.
    pub fn start(self: *Disk, apart: bool) !void {
        if (!self.keeper.running.load(.acquire)) try self.keeper.start();
        self.keeper.bell = &self.bell;
        self.keeper.apart = apart;
    }

    pub fn part(self: *Disk) loop.Part {
        return .init(Disk, self, "disk", &self.bell, .{ .begin = begin, .step = step, .end = end });
    }

    /// The kernel rings its loop as I/O of its rings ends.
    fn begin(self: *Disk) !void {
        for (self.rings()) |batch| if (batch.ring) |*ring| try ring.register_eventfd(self.bell.fd);
        self.keeper.store.resources.maintainer.store(&self.bell, .release);
        if (self.keeper.apart) self.keeper.thread_waits.store(storage.system.waits.mine(), .release);
    }

    /// At rest, what is handed over is taken and synced, and the I/O under way ends first, as the
    /// kernel cancels what a thread that ends began.
    fn step(self: *Disk, turn: loop.Part.Turn) !loop.Next {
        const store = self.keeper.store;
        store.resources.maintaining.store(std.Thread.getCurrentId(), .monotonic);
        defer store.resources.maintaining.store(0, .monotonic);
        const took = self.keeper.step(std.math.maxInt(usize));
        const failed = self.keeper.failed.load(.monotonic);
        if (turn.resting) return .{ .worked = took, .rested = !took and self.keeper.quiet() and (failed or store.quiet() catch |err| quiet: {
            self.keeper.fail(err);
            break :quiet true;
        }) };
        const result = if (failed) .idle else store.maintain() catch |err| maintained: {
            self.keeper.fail(err);
            break :maintained .idle;
        };
        return .{ .worked = took or result == .progressed };
    }

    fn end(self: *Disk) void {
        self.keeper.thread_waits.store(null, .release);
        self.release();
        self.keeper.store.resources.maintainer.store(null, .release);
        for (self.rings()) |batch| if (batch.ring) |*ring| ring.unregister_eventfd() catch unreachable;
    }

    /// Whoever waits for the keeper from here on steps it, and the keeper knows nothing of the part.
    pub fn release(self: *Disk) void {
        self.keeper.apart = false;
        self.keeper.bell = null;
    }

    fn rings(self: *Disk) [3]*storage.system.FileBatch {
        const store = self.keeper.store;
        return .{ &store.maintenance_io, &store.wal_sync, &self.keeper.syncs };
    }
};
