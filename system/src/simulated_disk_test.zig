//! The simulated disk held to a plain reference of what it promises, driven by system.model from
//! seeds: each file's working and durable bytes flat, the sectors written since its last sync,
//! names and the changes to them not yet durable, and what a crash keeps of each in every mode.
//! Images are worked on and imaged again, as the fuzzer's checks do.
const std = @import("std");
const SimulatedDisk = @import("simulated_disk.zig").SimulatedDisk;
const model = @import("model.zig");
const File = std.Io.File;
const Dir = std.Io.Dir;
const testing = std.testing;

const sector_bytes = 512;
const metadata_bytes = 4096;
/// Each file's bytes at most: offsets and lengths are drawn below it.
const bytes_max = 32 * 1024;
const paths = [2][3][]const u8{ .{ "a", "b", "c" }, .{ "d/a", "d/b", "d/c" } };
/// Files alive and changes pending at most, short of the disk's bounds: nothing here runs it out.
const files_max = 10;
const changes_max = 12;
/// The disk, and images of it or of each other.
const subjects = 3;

const Node = struct {
    serial: u32,
    working: [bytes_max]u8,
    working_len: usize,
    durable: [bytes_max]u8,
    durable_len: usize,
    dirty: std.bit_set.Static(bytes_max / sector_bytes),
};

/// Each name's file, by serial: the root's names, then those of the directory d.
const Names = [2][3]?u32;
const Place = struct { directory: u1, name: u2 };
const Change = struct {
    kind: enum { link, unlink, rename },
    from: Place,
    to: Place,
    serial: u32 = 0,

    fn touches(self: Change, directory: u1) bool {
        return switch (self.kind) {
            .link => self.to.directory == directory,
            .unlink => self.from.directory == directory,
            .rename => self.from.directory == directory or self.to.directory == directory,
        };
    }

    fn apply(self: Change, names: *Names) void {
        switch (self.kind) {
            .link => names[self.to.directory][self.to.name] = self.serial,
            .unlink => names[self.from.directory][self.from.name] = null,
            .rename => {
                const serial = names[self.from.directory][self.from.name] orelse return;
                names[self.from.directory][self.from.name] = null;
                names[self.to.directory][self.to.name] = serial;
            },
        }
    }
};

const Reference = struct {
    nodes: [files_max]Node,
    live: [files_max]bool,
    names: Names,
    durable: Names,
    changes: [changes_max]Change,
    changes_count: usize,
    /// Root is 0 and d is 1: files begin at 2, as the disk numbers what it creates.
    serial_next: u32,

    fn reset(self: *Reference) void {
        self.live = @splat(false);
        self.names = @splat(@splat(null));
        self.durable = @splat(@splat(null));
        self.changes_count = 0;
        self.serial_next = 2;
    }

    fn node(self: *Reference, serial: u32) *Node {
        for (&self.nodes, self.live) |*file, live| if (live and file.serial == serial) return file;
        unreachable;
    }

    fn liveCount(self: *const Reference) usize {
        return std.mem.count(bool, &self.live, &.{true});
    }

    fn record(self: *Reference, change: Change) void {
        self.changes[self.changes_count] = change;
        self.changes_count += 1;
    }

    fn create(self: *Reference, place: Place) void {
        const slot = std.mem.indexOfScalar(bool, &self.live, false).?;
        self.live[slot] = true;
        self.nodes[slot].serial = self.serial_next;
        self.nodes[slot].working_len = 0;
        self.nodes[slot].durable_len = 0;
        self.nodes[slot].dirty = .empty;
        self.names[place.directory][place.name] = self.serial_next;
        self.record(.{ .kind = .link, .from = place, .to = place, .serial = self.serial_next });
        self.serial_next += 1;
    }

    fn setLength(file: *Node, length: usize) void {
        const old = file.working_len;
        if (length == old) return;
        markDirty(file, @min(old, length), @max(old, length));
        if (length > old) @memset(file.working[old..length], 0);
        file.working_len = length;
    }

    fn write(file: *Node, offset: usize, bytes: []const u8) void {
        const end = offset + bytes.len;
        if (end > file.working_len) setLength(file, end);
        @memcpy(file.working[offset..end], bytes);
        markDirty(file, offset, end);
    }

    fn markDirty(file: *Node, begin: usize, end: usize) void {
        if (begin < end) file.dirty.setRangeValue(.{ .start = begin / sector_bytes, .end = (end + sector_bytes - 1) / sector_bytes }, true);
    }

    fn sync(file: *Node) void {
        @memcpy(file.durable[0..file.working_len], file.working[0..file.working_len]);
        file.durable_len = file.working_len;
        file.dirty = .empty;
    }

    fn syncDirectory(self: *Reference, directory: u1) void {
        var kept: usize = 0;
        for (self.changes[0..self.changes_count]) |change| {
            if (change.touches(directory)) change.apply(&self.durable) else {
                self.changes[kept] = change;
                kept += 1;
            }
        }
        self.changes_count = kept;
    }

    /// Frees each file nothing names, durably or not, and no pending link will.
    fn collect(self: *Reference) void {
        for (&self.nodes, &self.live) |*file, *live| {
            if (!live.* or named(self.names, file.serial) or named(self.durable, file.serial)) continue;
            for (self.changes[0..self.changes_count]) |change| {
                if (change.kind == .link and change.serial == file.serial) break;
            } else live.* = false;
        }
    }

    fn named(names: Names, serial: u32) bool {
        for (names) |directory| for (directory) |name| if (name == serial) return true;
        return false;
    }

    /// What a crash leaves: the durable names and the first changes the policy keeps, each file
    /// named its durable bytes and of each sector written since, what the mode keeps.
    fn image(self: *const Reference, target: *Reference, policy: SimulatedDisk.Crash) void {
        target.reset();
        target.serial_next = self.serial_next;
        var prng: std.Random.DefaultPrng = .init(policy.seed);
        const kept = switch (policy.mode) {
            .discard, .metadata_first_inverse => 0,
            .persist, .metadata_first => self.changes_count,
            else => prng.random().uintAtMost(usize, self.changes_count),
        };
        target.durable = self.durable;
        for (self.changes[0..kept]) |change| change.apply(&target.durable);
        target.names = target.durable;
        var slot: usize = 0;
        for (&self.nodes, self.live) |*source, live| {
            if (!live or !named(target.names, source.serial)) continue;
            target.live[slot] = true;
            surviving(source, &target.nodes[slot], policy.mode);
            slot += 1;
        }
    }

    fn surviving(source: *const Node, file: *Node, mode: SimulatedDisk.Mode) void {
        const len = switch (mode) {
            .discard => source.durable_len,
            .persist, .alternating_inverse, .torn_inverse, .metadata_first, .metadata_first_inverse => source.working_len,
            .alternating, .torn => @max(source.durable_len, source.working_len),
        };
        const durable = @min(len, source.durable_len);
        @memcpy(file.durable[0..durable], source.durable[0..durable]);
        @memset(file.durable[durable..len], 0);
        var dirty = source.dirty.iterator(.{});
        while (dirty.next()) |sector| {
            const offset = sector * sector_bytes;
            if (offset >= len) break;
            const end = @min(len, offset + sector_bytes);
            const even = (sector + source.serial) % 2 == 0;
            const keep = switch (mode) {
                .discard => false,
                .persist => true,
                .metadata_first => offset < metadata_bytes or even,
                .metadata_first_inverse => offset < metadata_bytes or !even,
                .alternating, .torn => even,
                .alternating_inverse, .torn_inverse => !even,
            };
            if (!keep) continue;
            const stop = if (mode == .torn or mode == .torn_inverse) offset + (end - offset) / 2 else end;
            const from = @max(offset, @min(stop, source.working_len));
            @memcpy(file.durable[offset..from], source.working[offset..from]);
            @memset(file.durable[from..stop], 0);
        }
        file.serial = source.serial;
        file.durable_len = len;
        file.working_len = len;
        @memcpy(file.working[0..len], file.durable[0..len]);
        file.dirty = .empty;
    }
};

const Subject = struct {
    disk: ?*SimulatedDisk = null,
    vtable: std.Io.VTable = undefined,
    io: std.Io = undefined,
};

const DiskModel = struct {
    environment: model.Environment,
    subjects: [subjects]Subject,
    /// The images' disks, owned here.
    images: [subjects]SimulatedDisk,
    /// One for each subject, and one more a crash in place is imaged from.
    references: *[subjects + 1]Reference,
    /// The subject the last step changed, and what of it is read back: reads make the blocks a
    /// crash mixed, so most steps read only the file they changed and some nothing, leaving the
    /// others to be written, cut and imaged again first.
    touched: usize,
    reads: enum { none, place, all },
    place: Place,
    checks: usize,
    data: [bytes_max]u8,

    fn driven(self: *DiskModel) model.Model {
        return .{ .name = "simulated disk", .context = self, .begin = begin, .step = step, .check = check, .end = end };
    }

    fn of(context: *anyopaque) *DiskModel {
        return @ptrCast(@alignCast(context));
    }

    fn begin(context: *anyopaque, environment: model.Environment, _: *model.Source) !void {
        const self = of(context);
        self.environment = environment;
        self.references = try testing.allocator.create([subjects + 1]Reference);
        for (self.references) |*reference| reference.reset();
        self.subjects = @splat(.{});
        self.subjects[0] = .{ .disk = environment.disk, .io = environment.io };
        self.touched = 0;
        self.reads = .all;
        self.checks = 0;
        try Dir.cwd().createDirPath(environment.io, "d");
        try root.sync(environment.io);
    }

    fn end(context: *anyopaque) void {
        const self = of(context);
        for (self.subjects[1..]) |subject| if (subject.disk) |disk| disk.deinit();
        testing.allocator.destroy(self.references);
    }

    const root: File = .{ .handle = std.posix.AT.FDCWD, .flags = .{ .nonblocking = false } };

    fn diskOf(raw: ?*anyopaque) *SimulatedDisk {
        return @ptrCast(@alignCast(raw.?));
    }

    const Operation = enum { create, write, set_length, sync, sync_directory, rename, delete, image, crash };

    fn step(context: *anyopaque, source: *model.Source, note: *model.Note) !model.Outcome {
        const self = of(context);
        const operation = source.pick(Operation, &.{ .create, .write, .write, .write, .set_length, .sync, .sync, .sync_directory, .rename, .delete, .image, .crash });
        var live: [subjects]usize = undefined;
        var count: usize = 0;
        for (self.subjects, 0..) |subject, index| if (subject.disk != null) {
            live[count] = index;
            count += 1;
        };
        const at = live[@intCast(source.below(count))];
        self.touched = at;
        const subject = &self.subjects[at];
        const io = subject.io;
        const reference = &self.references[at];
        const place: Place = .{ .directory = @intCast(source.below(2)), .name = @intCast(source.below(3)) };
        self.place = place;
        self.reads = if (source.chance(10)) .all else .place;
        const path = paths[place.directory][place.name];
        const serial = reference.names[place.directory][place.name];
        note.print("{t} on {d} {s}", .{ operation, at, path });
        switch (operation) {
            .create => {
                const truncate = source.chance(30);
                if (serial == null and (reference.liveCount() == files_max or reference.changes_count == changes_max)) return .done;
                (try Dir.cwd().createFile(io, path, .{ .truncate = truncate })).close(io);
                if (serial) |existing| {
                    if (truncate) Reference.setLength(reference.node(existing), 0);
                } else reference.create(place);
            },
            .write, .set_length, .sync => {
                const file = reference.node(serial orelse return .done);
                const handle = try Dir.cwd().openFile(io, path, .{ .mode = .read_write });
                defer handle.close(io);
                switch (operation) {
                    .write => {
                        const offset: usize = @intCast(source.below(bytes_max * 3 / 4));
                        const length: usize = @intCast(1 + source.below(@min(bytes_max - offset, 8 * 1024)));
                        const value = source.below(255);
                        for (self.data[0..length], 0..) |*byte, index| byte.* = @intCast(1 + (value + index) % 255);
                        note.print(" [{d}, {d})", .{ offset, offset + length });
                        try handle.writePositionalAll(io, self.data[0..length], offset);
                        Reference.write(file, offset, self.data[0..length]);
                    },
                    .set_length => {
                        const length: usize = @intCast(source.below(bytes_max + 1));
                        note.print(" {d}", .{length});
                        try handle.setLength(io, length);
                        Reference.setLength(file, length);
                    },
                    else => {
                        try handle.sync(io);
                        Reference.sync(file);
                    },
                }
            },
            .sync_directory => {
                if (place.directory == 0) try root.sync(io) else {
                    const directory = try Dir.cwd().openDir(io, "d", .{});
                    defer directory.close(io);
                    try (File{ .handle = directory.handle, .flags = .{ .nonblocking = false } }).sync(io);
                }
                reference.syncDirectory(place.directory);
            },
            .rename => {
                const to: Place = .{ .directory = @intCast(source.below(2)), .name = @intCast(source.below(3)) };
                note.print(" to {s}", .{paths[to.directory][to.name]});
                self.reads = .all;
                if (serial == null or reference.changes_count == changes_max) return .done;
                try Dir.cwd().rename(path, Dir.cwd(), paths[to.directory][to.name], io);
                if (std.meta.eql(place, to)) return .done;
                const change: Change = .{ .kind = .rename, .from = place, .to = to };
                change.apply(&reference.names);
                reference.record(change);
            },
            .delete => {
                if (serial == null or reference.changes_count == changes_max) return .done;
                try Dir.cwd().deleteFile(io, path);
                reference.names[place.directory][place.name] = null;
                reference.record(.{ .kind = .unlink, .from = place, .to = place });
            },
            .image => {
                const target = 1 + @as(usize, @intCast(source.below(subjects - 1)));
                if (target == at) return .done;
                const policy: SimulatedDisk.Crash = .{ .mode = source.pick(SimulatedDisk.Mode, std.enums.values(SimulatedDisk.Mode)), .seed = source.below(1 << 32) };
                note.print(" into {d} {t}", .{ target, policy.mode });
                const image = try subject.disk.?.image(testing.allocator, policy);
                if (self.subjects[target].disk) |old| old.deinit();
                self.images[target] = image;
                const into = &self.subjects[target];
                into.disk = &self.images[target];
                into.vtable = std.Options.debug_io.vtable.*;
                SimulatedDisk.install(&into.vtable, diskOf);
                into.io = .{ .userdata = into.disk, .vtable = &into.vtable };
                reference.image(&self.references[target], policy);
                self.touched = target;
                self.reads = if (source.chance(25)) .all else .none;
                return .crashed;
            },
            .crash => {
                const policy: SimulatedDisk.Crash = .{ .mode = source.pick(SimulatedDisk.Mode, std.enums.values(SimulatedDisk.Mode)), .seed = source.below(1 << 32) };
                note.print(" {t}", .{policy.mode});
                try subject.disk.?.crash(policy);
                const before = &self.references[subjects];
                before.* = reference.*;
                before.image(reference, policy);
                self.reads = if (source.chance(25)) .all else .none;
                return .crashed;
            },
        }
        reference.collect();
        return .done;
    }

    fn check(context: *anyopaque) !void {
        const self = of(context);
        // Every block counted by the tables holding it, now and then: the walk is long.
        self.checks += 1;
        if (self.checks % 16 == 0) {
            var live: [subjects]*const SimulatedDisk = undefined;
            var count: usize = 0;
            for (self.subjects) |subject| if (subject.disk) |disk| {
                live[count] = disk;
                count += 1;
            };
            SimulatedDisk.verify(self.environment.disk.disks, live[0..count]);
        }
        const subject = self.subjects[self.touched];
        const reference = &self.references[self.touched];
        var bytes: [bytes_max + 1]u8 = undefined;
        for (paths, 0..) |directory, d| for (directory, 0..) |path, n| {
            if (self.reads == .none or (self.reads == .place and (d != self.place.directory or n != self.place.name))) continue;
            const serial = reference.names[d][n] orelse {
                try testing.expectError(error.FileNotFound, Dir.cwd().openFile(subject.io, path, .{}));
                continue;
            };
            const file = reference.node(serial);
            const handle = try Dir.cwd().openFile(subject.io, path, .{});
            defer handle.close(subject.io);
            const length = try handle.readPositionalAll(subject.io, &bytes, 0);
            try testing.expectEqualSlices(u8, file.working[0..file.working_len], bytes[0..length]);
        };
    }
};

test "the simulated disk keeps what its reference keeps through writes, lengths, renames and crashes" {
    var state: DiskModel = undefined;
    try model.seeds(state.driven(), .{ .seeds = 24, .steps = 400, .reach = &.{ .done, .crashed } });
}
