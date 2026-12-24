const std = @import("std");
const linux = std.os.linux;
const assert = std.debug.assert;
const SimulatedDisk = @import("simulated_disk.zig").SimulatedDisk;
const sleeps = @import("waits.zig");

/// One batch owns its buffers until poll reports completion, including on failure.
pub const FileBatch = struct {
    pub const Mode = enum {
        /// Execute through the supplied std.Io, including deterministic in-memory models. Given a
        /// simulated disk, each operation completes a drawn number of polls after it is
        /// submitted, those completing together in a drawn order, as the ring gives them.
        standard,
        /// Submit kernel work without waiting for completion.
        uring,
    };
    pub const Error = error{ DiskFull, IoFailure, Corrupt, Timeout };
    pub const Read = struct { file: std.Io.File, offset: u64, bytes: []u8 };
    pub const Write = struct { file: std.Io.File, offset: u64, bytes: []const u8 };
    const maximum_batch = 32;
    pub const Operation = union(enum) {
        read: Read,
        write: Write,
        open: struct { directory: std.Io.Dir, path: [:0]const u8 },
        rename: struct { directory: std.Io.Dir, from: [:0]const u8, to: [:0]const u8 },
        close: std.Io.File,
        sync: std.Io.File,
        /// Its data, and what of its metadata reading it back needs. Through std.Io, a whole sync.
        sync_data: std.Io.File,
        exists: struct { directory: std.Io.Dir, path: [:0]const u8, result: *bool },
    };
    io: std.Io,
    ring: ?linux.IoUring,
    simulated: ?*SimulatedDisk,
    operations: [maximum_batch]Operation = undefined,
    positions: [maximum_batch]usize = undefined,
    /// On the simulated disk, of each operation: polls left until it completes, none once it did,
    /// the node its handle named when submitted, what a sync covers, and the virtual time it
    /// completes at once its polls ran out, as the disk takes time over syncs.
    left: [maximum_batch]u8 = undefined,
    nodes: [maximum_batch]u32 = undefined,
    stamps: [maximum_batch]SimulatedDisk.Stamp = undefined,
    due: [maximum_batch]i96 = undefined,
    completed: std.bit_set.Integer(maximum_batch) = .empty,
    count: usize = 0,
    remaining: usize = 0,
    active: bool = false,
    failure: ?Error = null,
    opened: ?std.Io.File = null,
    stat: linux.Statx = undefined,

    pub fn init(io: std.Io, mode: Mode, simulated: ?*SimulatedDisk) !FileBatch {
        assert(simulated == null or mode == .standard);
        return .{ .io = io, .ring = if (mode == .uring) try linux.IoUring.init(64, 0) else null, .simulated = simulated };
    }

    pub fn submit(self: *FileBatch, operations: []const Operation) Error!void {
        assert(!self.active and operations.len > 0 and operations.len <= self.operations.len);
        var stats: usize = 0;
        for (operations) |operation| {
            stats += @intFromBool(operation == .exists);
        }
        assert(stats <= 1);
        self.active = true;
        self.failure = null;
        self.opened = null;
        self.count = operations.len;
        self.remaining = operations.len;
        self.completed = .empty;
        @memcpy(self.operations[0..self.count], operations);
        @memset(self.positions[0..self.count], 0);
        if (self.ring != null) {
            for (0..self.count) |index| self.queue(index);
            self.flush();
        } else if (self.simulated) |disk| {
            for (self.operations[0..self.count], 0..) |operation, index| {
                self.left[index] = disk.delay();
                self.nodes[index] = disk.stamp(handleOf(operation)).node;
                self.due[index] = 0;
                switch (operation) {
                    .sync, .sync_data => |file| {
                        self.stamps[index] = disk.stamp(file.handle);
                        self.due[index] = self.now() + disk.syncTime(file.handle);
                    },
                    else => {},
                }
            }
            // Those drawn no wait complete now, as they always do on a disk with no latency.
            self.completeDue();
        } else {
            for (operations) |operation| self.execute(operation) catch |err| {
                self.failure = err;
            };
            self.remaining = 0;
        }
    }

    fn queue(self: *FileBatch, index: usize) void {
        const ring = &self.ring.?;
        const operation = self.operations[index];
        const position = self.positions[index];
        const sqe = switch (operation) {
            .read => |read| ring.read(index, read.file.handle, .{ .buffer = read.bytes[position..] }, read.offset + position) catch unreachable,
            .write => |write| ring.write(index, write.file.handle, write.bytes[position..], write.offset + position) catch unreachable,
            else => ring.get_sqe() catch unreachable,
        };
        switch (operation) {
            .read, .write => {},
            .open => |open| sqe.prep_openat(open.directory.handle, open.path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600),
            .rename => |rename| sqe.prep_renameat(rename.directory.handle, rename.from, rename.directory.handle, rename.to, 0),
            .close => |file| sqe.prep_close(file.handle),
            .sync => |file| sqe.prep_fsync(file.handle, 0),
            .sync_data => |file| sqe.prep_fsync(file.handle, linux.IORING_FSYNC_DATASYNC),
            .exists => |exists| sqe.prep_statx(exists.directory.handle, exists.path, 0, .{ .TYPE = true }, &self.stat),
        }
        sqe.user_data = index;
        sqe.flags |= linux.IOSQE_ASYNC;
    }

    fn flush(self: *FileBatch) void {
        const ring = &self.ring.?;
        while (ring.sq_ready() != 0) {
            _ = ring.submit() catch |err| switch (err) {
                error.SignalInterrupt => continue,
                else => std.debug.panic("maintenance submission failed: {t}", .{err}),
            };
        }
    }

    pub fn poll(self: *FileBatch) Error!bool {
        assert(self.active);
        if (self.ring) |*ring| {
            var entries: [maximum_batch]linux.io_uring_cqe = undefined;
            const count = ring.copy_cqes(&entries, 0) catch |err| switch (err) {
                error.SignalInterrupt => return false,
                else => std.debug.panic("maintenance completion failed: {t}", .{err}),
            };
            for (entries[0..count]) |entry| {
                assert(self.remaining > 0 and entry.user_data < self.count);
                const index: usize = @intCast(entry.user_data);
                const operation = self.operations[index];
                if (operation == .exists and entry.err() == .NOENT) {
                    operation.exists.result.* = false;
                    self.remaining -= 1;
                    continue;
                }
                if (entry.res < 0) {
                    self.failure = switch (entry.err()) {
                        .NOSPC, .DQUOT, .FBIG => error.DiskFull,
                        else => error.IoFailure,
                    };
                } else switch (operation) {
                    .read, .write => {
                        const length = switch (operation) {
                            .read => |read| read.bytes.len,
                            .write => |write| write.bytes.len,
                            else => unreachable,
                        };
                        const bytes: usize = @intCast(entry.res);
                        if (bytes == 0 or bytes > length - self.positions[index]) {
                            self.failure = error.IoFailure;
                        } else {
                            self.positions[index] += bytes;
                            if (self.positions[index] < length) {
                                self.queue(index);
                                continue;
                            }
                        }
                    },
                    .exists => |exists| exists.result.* = true,
                    .open => {
                        assert(self.opened == null);
                        self.opened = .{ .handle = entry.res, .flags = .{ .nonblocking = false } };
                    },
                    else => if (entry.res != 0) {
                        self.failure = error.IoFailure;
                    },
                }
                self.remaining -= 1;
            }
            if (ring.sq_ready() != 0) self.flush();
        } else if (self.simulated != null and self.remaining != 0) {
            for (self.left[0..self.count], 0..) |*left, index| if (!self.completed.isSet(index)) {
                left.* -|= 1;
            };
            self.completeDue();
        }
        if (self.remaining != 0) return false;
        self.active = false;
        if (self.failure) |err| return err;
        return true;
    }

    /// The handle an operation is given, file or directory.
    fn handleOf(operation: Operation) std.Io.File.Handle {
        return switch (operation) {
            .read => |read| read.file.handle,
            .write => |write| write.file.handle,
            .open => |open| open.directory.handle,
            .rename => |rename| rename.directory.handle,
            .close, .sync, .sync_data => |file| file.handle,
            .exists => |exists| exists.directory.handle,
        };
    }

    /// Whether every operation in flight still has the handle it was given naming what it named
    /// when submitted: a file is never closed with I/O on it in flight.
    pub fn handlesOpen(self: *const FileBatch) bool {
        const disk = self.simulated.?;
        for (self.operations[0..self.count], 0..) |operation, index| {
            if (self.completed.isSet(index)) continue;
            const handle = handleOf(operation);
            if (!disk.opensAs(handle, self.nodes[index])) return false;
        }
        return true;
    }

    /// The operations whose wait ran out complete, those together in a drawn order. On a disk with
    /// no latency, all as they are submitted, in the order given.
    fn completeDue(self: *FileBatch) void {
        const disk = self.simulated.?;
        var due: [maximum_batch]u8 = undefined;
        var count: usize = 0;
        const moment = self.now();
        for (self.left[0..self.count], self.due[0..self.count], 0..) |left, at, index| if (left == 0 and at <= moment and !self.completed.isSet(index)) {
            due[count] = @intCast(index);
            count += 1;
        };
        if (count > 1 and disk.latency > 0) disk.order(due[0..count]);
        for (due[0..count]) |index| {
            const operation = self.operations[index];
            assert(disk.opensAs(handleOf(operation), self.nodes[index]));
            const result = switch (operation) {
                .sync, .sync_data => |file| disk.syncAsOf(file.handle, self.stamps[index]) catch |err| failed(err),
                else => self.execute(operation),
            };
            result catch |err| {
                self.failure = err;
            };
            self.completed.set(index);
            self.remaining -= 1;
        }
    }

    /// The virtual time, read only on a disk whose syncs take some: reading it moves it.
    fn now(self: *const FileBatch) i96 {
        if (!self.simulated.?.timed()) return 0;
        return std.Io.Clock.now(.awake, self.io).nanoseconds;
    }

    /// What a failed operation through std.Io tells its caller: a full disk, or a failure.
    fn failed(err: anyerror) Error {
        return switch (err) {
            error.NoSpaceLeft, error.DiskQuota, error.FileTooBig => error.DiskFull,
            else => error.IoFailure,
        };
    }

    fn execute(self: *FileBatch, operation: Operation) Error!void {
        switch (operation) {
            .read => |read| if ((read.file.readPositionalAll(self.io, read.bytes, read.offset) catch return error.IoFailure) != read.bytes.len) {
                return error.Corrupt;
            },
            .write => |write| write.file.writePositionalAll(self.io, write.bytes, write.offset) catch |err| return failed(err),
            .open => |open| self.opened = open.directory.createFile(self.io, open.path, .{ .read = true, .truncate = true }) catch |err| return failed(err),
            .rename => |rename| rename.directory.rename(rename.from, rename.directory, rename.to, self.io) catch |err| return failed(err),
            .close => |file| file.close(self.io),
            .sync, .sync_data => |file| file.sync(self.io) catch |err| return failed(err),
            .exists => |exists| {
                exists.result.* = true;
                exists.directory.access(self.io, exists.path, .{}) catch |err| switch (err) {
                    error.FileNotFound => exists.result.* = false,
                    else => return error.IoFailure,
                };
            },
        }
    }

    /// Only shutdown and reload may wait for outstanding buffer loans.
    pub fn wait(self: *FileBatch, deadline: ?std.Io.Clock.Timestamp) Error!void {
        while (self.active) {
            if (try self.poll()) break;
            if (self.ring == null) {
                // A waiter lets time pass, as long as the last sync in flight takes: everything in
                // flight completes, in a drawn order.
                @memset(self.left[0..self.count], 0);
                var last: i96 = 0;
                for (self.due[0..self.count], 0..) |at, index| {
                    if (!self.completed.isSet(index)) last = @max(last, at);
                }
                self.simulated.?.sleep(@max(0, last - self.now()));
                self.completeDue();
                continue;
            }
            const slept = sleeps.sleeping(.file);
            defer slept.end();
            if (deadline) |until| {
                const remaining = until.raw.nanoseconds - std.Io.Clock.now(until.clock, self.io).nanoseconds;
                if (remaining <= 0) return error.Timeout;
                var descriptors = [_]std.posix.pollfd{.{ .fd = self.ring.?.fd, .events = std.posix.POLL.IN, .revents = 0 }};
                const timeout: std.posix.timespec = .{ .sec = @intCast(@divTrunc(remaining, std.time.ns_per_s)), .nsec = @intCast(@mod(remaining, std.time.ns_per_s)) };
                _ = std.posix.ppoll(&descriptors, &timeout, null) catch |err| switch (err) {
                    error.SignalInterrupt => continue,
                    else => return error.IoFailure,
                };
            } else {
                _ = self.ring.?.submit_and_wait(1) catch |err| switch (err) {
                    error.SignalInterrupt => continue,
                    else => return error.IoFailure,
                };
            }
        }
    }

    pub fn drain(self: *FileBatch) Error!void {
        return self.wait(null);
    }

    pub fn deinit(self: *FileBatch) void {
        self.drain() catch {};
        assert(!self.active);
        if (self.ring) |*ring| ring.deinit();
    }
};

test "a failed batch retains other destinations until every request completes" {
    const io = std.testing.io;
    var batch = try FileBatch.init(io, .uring, null);
    defer batch.deinit();
    const raw = linux.eventfd(0, linux.EFD.CLOEXEC);
    try std.testing.expectEqual(.SUCCESS, linux.errno(raw));
    const file: std.Io.File = .{ .handle = @intCast(raw), .flags = .{ .nonblocking = false } };
    defer file.close(io);
    var first: [8]u8 = undefined;
    var second: [8]u8 = undefined;
    try batch.submit(&.{
        .{ .read = .{ .file = .{ .handle = -1, .flags = .{ .nonblocking = false } }, .offset = 0, .bytes = &first } },
        .{ .read = .{ .file = file, .offset = 0, .bytes = &second } },
    });
    const value: u64 = 1;
    var released = false;
    defer if (!released) {
        _ = linux.write(file.handle, std.mem.asBytes(&value).ptr, @sizeOf(u64));
        batch.drain() catch {};
    };
    try std.testing.expect(!try batch.poll());
    try std.testing.expect(batch.active);
    try std.testing.expectEqual(@as(usize, 8), linux.write(file.handle, std.mem.asBytes(&value).ptr, @sizeOf(u64)));
    released = true;
    try std.testing.expectError(error.IoFailure, batch.drain());
    try std.testing.expect(!batch.active);
    try std.testing.expectEqual(value, std.mem.bytesToValue(u64, &second));
}

const DeterministicIo = @import("deterministic_io.zig").DeterministicIo;

test "on a simulated disk an operation completes within its latency, a read as the file is then" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 7, .faults = .{ .latency = SimulatedDisk.latency_max } });
    defer deterministic.deinit();
    const io = deterministic.io();
    const file = try std.Io.Dir.cwd().createFile(io, "f", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "before", 0);
    var batch = try FileBatch.init(io, .standard, deterministic.disk);
    defer batch.deinit();
    var waits: [SimulatedDisk.latency_max + 1]usize = @splat(0);
    for (0..64) |_| {
        var bytes: [6]u8 = undefined;
        try batch.submit(&.{.{ .read = .{ .file = file, .offset = 0, .bytes = &bytes } }});
        // In flight, it reads what is written meanwhile.
        const late = batch.remaining != 0;
        if (late) try file.writePositionalAll(io, "after!", 0);
        var polls: usize = 1;
        while (!try batch.poll()) polls += 1;
        try std.testing.expect(polls <= SimulatedDisk.latency_max);
        waits[if (late) polls else 0] += 1;
        try std.testing.expectEqualStrings(if (late) "after!" else "before", &bytes);
        try file.writePositionalAll(io, "before", 0);
    }
    // Every wait is drawn, none at all among them.
    for (waits) |count| try std.testing.expect(count > 0);
}

test "a sync on a simulated disk that takes time completes once the Io's time passes it, and a wait moves time" {
    const sync_ns = 100 * std.time.ns_per_ms;
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 5, .faults = .{ .sync_ns = sync_ns } });
    defer deterministic.deinit();
    const io = deterministic.io();
    const file = try std.Io.Dir.cwd().createFile(io, "f", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "synced", 0);
    var batch = try FileBatch.init(io, .standard, deterministic.disk);
    defer batch.deinit();
    // Polled, it is out until the time passes, however often it is polled.
    try batch.submit(&.{.{ .sync_data = file }});
    for (0..8) |_| try std.testing.expect(!try batch.poll());
    try io.sleep(.fromNanoseconds(sync_ns), .awake);
    try std.testing.expect(try batch.poll());
    // Waited for, the time passes.
    const before = std.Io.Clock.now(.awake, io).nanoseconds;
    try batch.submit(&.{.{ .sync = file }});
    try batch.drain();
    try std.testing.expect(std.Io.Clock.now(.awake, io).nanoseconds - before >= sync_ns);
    // As it does for a sync that blocks.
    const blocked = std.Io.Clock.now(.awake, io).nanoseconds;
    try file.sync(io);
    try std.testing.expect(std.Io.Clock.now(.awake, io).nanoseconds - blocked >= sync_ns);
}

test "an operation in flight on a simulated disk is told when its handle no longer names its file" {
    var deterministic: DeterministicIo = try .init(std.testing.allocator, .{ .seed = 3, .faults = .{ .latency = SimulatedDisk.latency_max } });
    defer deterministic.deinit();
    const io = deterministic.io();
    const file = try std.Io.Dir.cwd().createFile(io, "f", .{ .read = true });
    try file.writePositionalAll(io, "kept", 0);
    var batch = try FileBatch.init(io, .standard, deterministic.disk);
    defer batch.deinit();
    var bytes: [4]u8 = undefined;
    while (true) {
        try batch.submit(&.{.{ .read = .{ .file = file, .offset = 0, .bytes = &bytes } }});
        if (batch.remaining != 0) break;
        try std.testing.expect(try batch.poll());
    }
    try std.testing.expect(batch.handlesOpen());
    // Closed, and its handle given to another file: completing now would fail its assertion.
    file.close(io);
    try std.testing.expect(!batch.handlesOpen());
    const other = try std.Io.Dir.cwd().createFile(io, "g", .{});
    try std.testing.expectEqual(file.handle, other.handle);
    try std.testing.expect(!batch.handlesOpen());
    other.close(io);
    const again = try std.Io.Dir.cwd().openFile(io, "f", .{});
    defer again.close(io);
    try std.testing.expect(batch.handlesOpen());
    try batch.drain();
    try std.testing.expectEqualStrings("kept", &bytes);
}
