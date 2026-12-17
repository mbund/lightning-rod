//! A filesystem in memory, the disk of DeterministicIo. Every change is volatile until the sync
//! that makes it durable: a file's bytes and length by syncing the file, a name created, renamed
//! or removed by syncing its directory. Power is cut by a crash, which keeps what was durable and,
//! as its mode says, some of what was not, and gives the disk a restart would find.
//!
//! Operations that change something are counted. A test can fail every one from a count on, as a
//! kernel that died there would, or look at the disk after each.
const std = @import("std");
const assert = std.debug.assert;
const File = std.Io.File;
const Dir = std.Io.Dir;

pub const SimulatedDisk = struct {
    /// What a crash keeps of what was not durable. Bytes go by sectors: none, all, every other
    /// one, half of every other one (torn), or the first 4 KB of each file and every other sector.
    /// Names created, renamed or removed and not synced go in the order they were made: none, all,
    /// or the first of them, as many as the crash's seed says.
    pub const Mode = enum { discard, persist, alternating, alternating_inverse, torn, torn_inverse, metadata_first, metadata_first_inverse };
    pub const Crash = struct { mode: Mode, seed: u64 = 0 };

    /// Holds the reads or writes at an offset of a file, on one thread, until released: for tests
    /// of what another thread does meanwhile.
    pub const Gate = struct {
        file: File,
        offset: u64,
        thread: std.atomic.Value(std.Thread.Id) = .init(0),
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
    };

    /// Told after each counted operation, with the disk as it is then.
    pub const Hook = struct {
        context: *anyopaque,
        run: *const fn (context: *anyopaque, disk: *SimulatedDisk) void,
    };

    const sector_bytes = 512;
    const metadata_bytes = 4096;
    /// Handles begin here, so no real descriptor is ever taken for one.
    const handle_base: File.Handle = 1 << 24;
    const root: u32 = 0;
    const nobody = std.math.maxInt(u32);

    const Node = struct {
        kind: enum { file, directory, gone },
        working: std.ArrayList(u8) = .empty,
        durable: std.ArrayList(u8) = .empty,
        /// Sectors changed since the last sync.
        dirty: std.DynamicBitSetUnmanaged = .{},
    };

    /// A name in a directory.
    const Name = struct { parent: u32, name: []const u8, node: u32 };

    /// A change of names not yet durable, in the order made. A rename is durable once either of
    /// its directories is synced.
    const Change = union(enum) {
        link: Name,
        unlink: struct { parent: u32, name: []const u8 },
        rename: struct { from: u32, from_name: []const u8, to: u32, to_name: []const u8 },

        fn touches(self: Change, directory: u32) bool {
            return switch (self) {
                .link => |link| link.parent == directory,
                .unlink => |removal| removal.parent == directory,
                .rename => |rename| rename.from == directory or rename.to == directory,
            };
        }
    };

    const Open = struct {
        node: u32 = nobody,
        lock: File.Lock = .none,
    };

    allocator: std.mem.Allocator,
    /// The disk is shared by threads where a test runs them.
    mutex: std.Io.Mutex = .init,
    nodes: std.ArrayList(Node) = .empty,
    names: std.ArrayList(Name) = .empty,
    durable_names: std.ArrayList(Name) = .empty,
    changes: std.ArrayList(Change) = .empty,
    opens: std.ArrayList(Open) = .empty,
    /// Counted operations so far: writes, lengths set, syncs, and names created, renamed or removed.
    operations: u64 = 0,
    /// The operation from which on every one fails, as a kernel that died there.
    cut: u64 = std.math.maxInt(u64),
    failed: bool = false,
    /// Each write takes at most 1021 bytes of its first piece, for tests of the callers' loops.
    short_writes: bool = false,
    read_gate: ?*Gate = null,
    write_gate: ?*Gate = null,
    hook: ?Hook = null,

    pub fn init(allocator: std.mem.Allocator) error{OutOfMemory}!SimulatedDisk {
        var self: SimulatedDisk = .{ .allocator = allocator };
        try self.nodes.append(allocator, .{ .kind = .directory });
        return self;
    }

    pub fn deinit(self: *SimulatedDisk) void {
        for (self.nodes.items) |*node| freeNode(self.allocator, node);
        self.nodes.deinit(self.allocator);
        for (self.names.items) |name| self.allocator.free(name.name);
        self.names.deinit(self.allocator);
        for (self.durable_names.items) |name| self.allocator.free(name.name);
        self.durable_names.deinit(self.allocator);
        for (self.changes.items) |change| self.freeChange(change);
        self.changes.deinit(self.allocator);
        self.opens.deinit(self.allocator);
        self.* = undefined;
    }

    fn freeNode(allocator: std.mem.Allocator, node: *Node) void {
        node.working.deinit(allocator);
        node.durable.deinit(allocator);
        node.dirty.deinit(allocator);
        node.* = .{ .kind = .gone };
    }

    fn freeChange(self: *SimulatedDisk, change: Change) void {
        switch (change) {
            .link => |link| self.allocator.free(link.name),
            .unlink => |removal| self.allocator.free(removal.name),
            .rename => |rename| {
                self.allocator.free(rename.from_name);
                self.allocator.free(rename.to_name);
            },
        }
    }

    /// Files and directories open now.
    pub fn openCount(self: *const SimulatedDisk) usize {
        var count: usize = 0;
        for (self.opens.items) |open| count += @intFromBool(open.node != nobody);
        return count;
    }

    /// What a restart would find after power was cut now: a disk of its own, nothing open on it.
    pub fn image(self: *SimulatedDisk, allocator: std.mem.Allocator, policy: Crash) error{OutOfMemory}!SimulatedDisk {
        var result = try init(allocator);
        errdefer result.deinit();
        var prng: std.Random.DefaultPrng = .init(policy.seed);
        const pending = self.changes.items.len;
        const kept = switch (policy.mode) {
            .discard, .metadata_first_inverse => 0,
            .persist, .metadata_first => pending,
            else => prng.random().uintAtMost(usize, pending),
        };
        var names: std.ArrayList(Name) = .empty;
        defer {
            for (names.items) |name| allocator.free(name.name);
            names.deinit(allocator);
        }
        for (self.durable_names.items) |name| try names.append(allocator, .{ .parent = name.parent, .name = try allocator.dupe(u8, name.name), .node = name.node });
        for (self.changes.items[0..kept]) |change| try applyChange(allocator, &names, change);
        // The same node numbers: what nothing names is gone.
        try result.nodes.resize(allocator, self.nodes.items.len);
        for (result.nodes.items[1..]) |*node| node.* = .{ .kind = .gone };
        for (names.items) |name| {
            const source = &self.nodes.items[name.node];
            const node = &result.nodes.items[name.node];
            if (node.kind != .gone) continue;
            node.kind = source.kind;
            if (source.kind != .file) continue;
            const bytes = try survivingBytes(allocator, source, name.node, policy.mode);
            node.durable = bytes;
            node.working = try bytes.clone(allocator);
            node.dirty = try .initEmpty(allocator, 0);
        }
        // Each name points at a node that is there.
        for (names.items) |name| {
            const name_copy = try allocator.dupe(u8, name.name);
            errdefer allocator.free(name_copy);
            try result.names.append(allocator, .{ .parent = name.parent, .name = name_copy, .node = name.node });
            const durable_copy = try allocator.dupe(u8, name.name);
            errdefer allocator.free(durable_copy);
            try result.durable_names.append(allocator, .{ .parent = name.parent, .name = durable_copy, .node = name.node });
        }
        return result;
    }

    /// Cuts the power: the disk is what a restart would find. Nothing may be open on it.
    pub fn crash(self: *SimulatedDisk, policy: Crash) error{OutOfMemory}!void {
        assert(self.openCount() == 0);
        const survived = try self.image(self.allocator, policy);
        self.deinit();
        self.* = survived;
    }

    /// A file's bytes after a crash: what was durable, and of each sector changed since, what the
    /// mode keeps.
    fn survivingBytes(allocator: std.mem.Allocator, node: *const Node, index: u32, mode: Mode) error{OutOfMemory}!std.ArrayList(u8) {
        const durable_len = node.durable.items.len;
        const working_len = node.working.items.len;
        const len = switch (mode) {
            .discard => durable_len,
            .persist, .alternating_inverse, .torn_inverse, .metadata_first, .metadata_first_inverse => working_len,
            .alternating, .torn => @max(durable_len, working_len),
        };
        var bytes: std.ArrayList(u8) = try .initCapacity(allocator, len);
        bytes.appendSliceAssumeCapacity(node.durable.items[0..@min(len, durable_len)]);
        bytes.appendNTimesAssumeCapacity(0, len - bytes.items.len);
        var dirty = node.dirty.iterator(.{});
        while (dirty.next()) |sector| {
            const offset = sector * sector_bytes;
            if (offset >= len) break;
            const end = @min(len, offset + sector_bytes);
            const even = (sector + index) % 2 == 0;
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
            // A kept sector past the working length is zeros from its own offset, never before it.
            const from = @max(offset, @min(stop, working_len));
            if (from > offset) @memcpy(bytes.items[offset..from], node.working.items[offset..from]);
            @memset(bytes.items[from..stop], 0);
        }
        return bytes;
    }

    fn applyChange(allocator: std.mem.Allocator, names: *std.ArrayList(Name), change: Change) error{OutOfMemory}!void {
        switch (change) {
            .link => |link| {
                removeName(allocator, names, link.parent, link.name);
                try names.append(allocator, .{ .parent = link.parent, .name = try allocator.dupe(u8, link.name), .node = link.node });
            },
            .unlink => |removal| removeName(allocator, names, removal.parent, removal.name),
            .rename => |rename| {
                const at = findName(names.items, rename.from, rename.from_name) orelse return;
                const node = names.items[at].node;
                removeName(allocator, names, rename.from, rename.from_name);
                removeName(allocator, names, rename.to, rename.to_name);
                try names.append(allocator, .{ .parent = rename.to, .name = try allocator.dupe(u8, rename.to_name), .node = node });
            },
        }
    }

    fn findName(names: []const Name, parent: u32, name: []const u8) ?usize {
        for (names, 0..) |entry, at| if (entry.parent == parent and std.mem.eql(u8, entry.name, name)) return at;
        return null;
    }

    fn removeName(allocator: std.mem.Allocator, names: *std.ArrayList(Name), parent: u32, name: []const u8) void {
        const at = findName(names.items, parent, name) orelse return;
        allocator.free(names.items[at].name);
        _ = names.orderedRemove(at);
    }

    // The filesystem's operations, as the std.Io vtable calls them.

    fn lock(self: *SimulatedDisk) void {
        self.mutex.lockUncancelable(std.Options.debug_io);
    }

    fn unlock(self: *SimulatedDisk) void {
        self.mutex.unlock(std.Options.debug_io);
    }

    /// One more counted operation: false once the kernel died.
    fn countOperation(self: *SimulatedDisk) bool {
        if (self.failed) return false;
        self.operations += 1;
        if (self.operations >= self.cut) {
            self.failed = true;
            return false;
        }
        return true;
    }

    fn counted(self: *SimulatedDisk) void {
        if (self.hook) |hook| hook.run(hook.context, self);
    }

    fn openOf(self: *SimulatedDisk, handle: File.Handle) ?u32 {
        if (handle == std.posix.AT.FDCWD) return root;
        if (handle < handle_base) return null;
        const index: usize = @intCast(handle - handle_base);
        if (index >= self.opens.items.len) return null;
        const node = self.opens.items[index].node;
        return if (node == nobody) null else node;
    }

    fn nodeOf(self: *SimulatedDisk, handle: File.Handle) u32 {
        return self.openOf(handle) orelse std.debug.panic("simulated disk: handle {d} is not open", .{handle});
    }

    fn opened(self: *SimulatedDisk, node: u32) error{SystemResources}!File.Handle {
        for (self.opens.items, 0..) |*open, index| if (open.node == nobody) {
            open.* = .{ .node = node };
            return handle_base + @as(File.Handle, @intCast(index));
        };
        self.opens.append(self.allocator, .{ .node = node }) catch return error.SystemResources;
        return handle_base + @as(File.Handle, @intCast(self.opens.items.len - 1));
    }

    fn close(self: *SimulatedDisk, handle: File.Handle) void {
        if (handle == std.posix.AT.FDCWD) return;
        const node = self.nodeOf(handle);
        self.opens.items[@intCast(handle - handle_base)] = .{};
        self.collect(node);
    }

    /// Frees a node nothing names, durably or not, and nothing has open.
    fn collect(self: *SimulatedDisk, node: u32) void {
        if (node == root) return;
        for (self.opens.items) |open| if (open.node == node) return;
        for (self.names.items) |name| if (name.node == node) return;
        for (self.durable_names.items) |name| if (name.node == node) return;
        for (self.changes.items) |change| if (change == .link and change.link.node == node) return;
        freeNode(self.allocator, &self.nodes.items[node]);
    }

    fn lookup(self: *SimulatedDisk, parent: u32, name: []const u8) ?u32 {
        const at = findName(self.names.items, parent, name) orelse return null;
        return self.names.items[at].node;
    }

    fn parentOf(self: *SimulatedDisk, node: u32) u32 {
        if (node == root) return root;
        for (self.names.items) |name| if (name.node == node) return name.parent;
        return root;
    }

    const Resolved = struct { parent: u32, name: []const u8 };

    /// The directory a path's last part is in, and that part.
    fn resolveParent(self: *SimulatedDisk, start: u32, path: []const u8) error{ FileNotFound, NotDir }!Resolved {
        var directory = if (std.fs.path.isAbsolute(path)) root else start;
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var last: []const u8 = ".";
        while (parts.next()) |part| {
            if (parts.peek() == null) {
                last = part;
                break;
            }
            directory = try self.step(directory, part);
        }
        return .{ .parent = directory, .name = last };
    }

    fn step(self: *SimulatedDisk, directory: u32, part: []const u8) error{ FileNotFound, NotDir }!u32 {
        if (std.mem.eql(u8, part, ".")) return directory;
        if (std.mem.eql(u8, part, "..")) return self.parentOf(directory);
        const next = self.lookup(directory, part) orelse return error.FileNotFound;
        if (self.nodes.items[next].kind != .directory) return error.NotDir;
        return next;
    }

    fn resolve(self: *SimulatedDisk, start: u32, path: []const u8) error{ FileNotFound, NotDir }!u32 {
        const at = try self.resolveParent(start, path);
        if (std.mem.eql(u8, at.name, ".")) return at.parent;
        if (std.mem.eql(u8, at.name, "..")) return self.parentOf(at.parent);
        return self.lookup(at.parent, at.name) orelse error.FileNotFound;
    }

    fn record(self: *SimulatedDisk, change: Change) error{SystemResources}!void {
        self.changes.append(self.allocator, change) catch return error.SystemResources;
    }

    /// A new node named in a directory.
    fn create(self: *SimulatedDisk, parent: u32, name: []const u8, kind: enum { file, directory }) error{ SystemResources, InputOutput }!u32 {
        if (!self.countOperation()) return error.InputOutput;
        self.nodes.append(self.allocator, .{ .kind = if (kind == .file) .file else .directory }) catch return error.SystemResources;
        const node: u32 = @intCast(self.nodes.items.len - 1);
        const working = self.allocator.dupe(u8, name) catch return error.SystemResources;
        self.names.append(self.allocator, .{ .parent = parent, .name = working, .node = node }) catch {
            self.allocator.free(working);
            return error.SystemResources;
        };
        const pending = self.allocator.dupe(u8, name) catch return error.SystemResources;
        self.record(.{ .link = .{ .parent = parent, .name = pending, .node = node } }) catch {
            self.allocator.free(pending);
            return error.SystemResources;
        };
        self.counted();
        return node;
    }

    fn markDirty(self: *SimulatedDisk, node: *Node, begin: usize, end: usize) error{SystemResources}!void {
        if (begin >= end) return;
        const sectors = (@max(node.working.items.len, node.durable.items.len, end) + sector_bytes - 1) / sector_bytes;
        if (node.dirty.bit_length < sectors) node.dirty.resize(self.allocator, sectors, false) catch return error.SystemResources;
        node.dirty.setRangeValue(.{ .start = begin / sector_bytes, .end = (end + sector_bytes - 1) / sector_bytes }, true);
    }

    fn setLength(self: *SimulatedDisk, node: *Node, length: usize) error{SystemResources}!void {
        const old = node.working.items.len;
        if (length == old) return;
        try self.markDirty(node, @min(old, length), @max(old, length));
        if (length > old) {
            node.working.appendNTimes(self.allocator, 0, length - old) catch return error.SystemResources;
        } else node.working.shrinkRetainingCapacity(length);
    }

    fn syncNode(self: *SimulatedDisk, index: u32) error{SystemResources}!void {
        const node = &self.nodes.items[index];
        switch (node.kind) {
            .gone => unreachable,
            .file => {
                const length = node.working.items.len;
                const old = node.durable.items.len;
                if (length > old) node.durable.appendNTimes(self.allocator, 0, length - old) catch return error.SystemResources;
                node.durable.shrinkRetainingCapacity(length);
                var dirty = node.dirty.iterator(.{});
                while (dirty.next()) |sector| {
                    const offset = sector * sector_bytes;
                    if (offset >= length) break;
                    const end = @min(length, offset + sector_bytes);
                    @memcpy(node.durable.items[offset..end], node.working.items[offset..end]);
                }
                node.dirty.unsetAll();
            },
            .directory => {
                var at: usize = 0;
                while (at < self.changes.items.len) {
                    const change = self.changes.items[at];
                    if (!change.touches(index)) {
                        at += 1;
                        continue;
                    }
                    applyChange(self.allocator, &self.durable_names, change) catch return error.SystemResources;
                    _ = self.changes.orderedRemove(at);
                    self.freeChange(change);
                }
            },
        }
    }

    // The vtable's functions. `disk` gives the disk of the Io's userdata.

    pub fn install(vtable: *std.Io.VTable, comptime disk: fn (?*anyopaque) *SimulatedDisk) void {
        const Functions = struct {
            fn dirCreateDir(raw: ?*anyopaque, dir: Dir, path: []const u8, _: Dir.Permissions) Dir.CreateDirError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const at = try self.resolveParent(self.nodeOf(dir.handle), path);
                if (self.lookup(at.parent, at.name) != null) return error.PathAlreadyExists;
                _ = self.create(at.parent, at.name, .directory) catch |err| return switch (err) {
                    error.InputOutput => error.Unexpected,
                    else => |other| other,
                };
            }

            fn dirCreateDirPath(raw: ?*anyopaque, dir: Dir, path: []const u8, _: Dir.Permissions) Dir.CreateDirPathError!Dir.CreatePathStatus {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                _, const status = try self.createPath(self.nodeOf(dir.handle), path);
                return status;
            }

            fn dirCreateDirPathOpen(raw: ?*anyopaque, dir: Dir, path: []const u8, _: Dir.Permissions, _: Dir.OpenOptions) Dir.CreateDirPathOpenError!Dir {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const node, _ = try self.createPath(self.nodeOf(dir.handle), path);
                return .{ .handle = try self.opened(node) };
            }

            fn dirOpenDir(raw: ?*anyopaque, dir: Dir, path: []const u8, _: Dir.OpenOptions) Dir.OpenError!Dir {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const node = try self.resolve(self.nodeOf(dir.handle), path);
                if (self.nodes.items[node].kind != .directory) return error.NotDir;
                return .{ .handle = try self.opened(node) };
            }

            fn dirStat(raw: ?*anyopaque, dir: Dir) Dir.StatError!Dir.Stat {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                return self.statOf(self.nodeOf(dir.handle));
            }

            fn dirStatFile(raw: ?*anyopaque, dir: Dir, path: []const u8, _: Dir.StatFileOptions) Dir.StatFileError!File.Stat {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                return self.statOf(try self.resolve(self.nodeOf(dir.handle), path));
            }

            fn dirAccess(raw: ?*anyopaque, dir: Dir, path: []const u8, _: Dir.AccessOptions) Dir.AccessError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                _ = self.resolve(self.nodeOf(dir.handle), path) catch return error.FileNotFound;
            }

            fn dirCreateFile(raw: ?*anyopaque, dir: Dir, path: []const u8, options: Dir.CreateFileOptions) File.OpenError!File {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const at = try self.resolveParent(self.nodeOf(dir.handle), path);
                const node = if (self.lookup(at.parent, at.name)) |existing| node: {
                    if (options.exclusive) return error.PathAlreadyExists;
                    if (self.nodes.items[existing].kind != .file) return error.IsDir;
                    if (options.truncate and self.nodes.items[existing].working.items.len != 0) {
                        if (!self.countOperation()) return error.Unexpected;
                        try self.setLength(&self.nodes.items[existing], 0);
                        self.counted();
                    }
                    break :node existing;
                } else self.create(at.parent, at.name, .file) catch |err| return switch (err) {
                    error.InputOutput => error.Unexpected,
                    else => |other| other,
                };
                const handle = try self.opened(node);
                if (options.lock != .none and !self.tryLock(handle, options.lock)) {
                    self.close(handle);
                    return error.WouldBlock;
                }
                return .{ .handle = handle, .flags = .{ .nonblocking = false } };
            }

            fn dirOpenFile(raw: ?*anyopaque, dir: Dir, path: []const u8, options: Dir.OpenFileOptions) File.OpenError!File {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const node = try self.resolve(self.nodeOf(dir.handle), path);
                if (self.nodes.items[node].kind != .file and (options.isWrite() or !options.allow_directory)) return error.IsDir;
                const handle = try self.opened(node);
                if (options.lock != .none and !self.tryLock(handle, options.lock)) {
                    self.close(handle);
                    return error.WouldBlock;
                }
                return .{ .handle = handle, .flags = .{ .nonblocking = false } };
            }

            fn dirClose(raw: ?*anyopaque, dirs: []const Dir) void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                for (dirs) |dir| self.close(dir.handle);
            }

            /// One name at a time, in order of names, each after the last given: names removed
            /// meanwhile change nothing of what is left.
            fn dirRead(raw: ?*anyopaque, reader: *Dir.Reader, entries: []Dir.Entry) Dir.Reader.Error!usize {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                if (entries.len == 0) return 0;
                if (reader.state == .reset) {
                    reader.state = .reading;
                    reader.end = 0;
                    reader.index = 0;
                }
                if (reader.state == .finished) return 0;
                const directory = self.nodeOf(reader.dir.handle);
                const after: ?[]const u8 = if (reader.index == 0) null else reader.buffer[0..reader.end];
                var best: ?Name = null;
                for (self.names.items) |name| {
                    if (name.parent != directory) continue;
                    if (after) |last| if (!std.mem.lessThan(u8, last, name.name)) continue;
                    if (best == null or std.mem.lessThan(u8, name.name, best.?.name)) best = name;
                }
                const found = best orelse {
                    reader.state = .finished;
                    return 0;
                };
                @memcpy(reader.buffer[0..found.name.len], found.name);
                reader.end = found.name.len;
                reader.index = 1;
                entries[0] = .{ .name = reader.buffer[0..found.name.len], .kind = if (self.nodes.items[found.node].kind == .directory) .directory else .file, .inode = found.node + 1 };
                return 1;
            }

            fn dirRealPath(raw: ?*anyopaque, dir: Dir, buffer: []u8) Dir.RealPathError!usize {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                return self.pathOf(self.nodeOf(dir.handle), buffer);
            }

            fn dirRealPathFile(raw: ?*anyopaque, dir: Dir, path: []const u8, buffer: []u8) Dir.RealPathFileError!usize {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                return self.pathOf(try self.resolve(self.nodeOf(dir.handle), path), buffer);
            }

            fn dirDeleteFile(raw: ?*anyopaque, dir: Dir, path: []const u8) Dir.DeleteFileError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const at = try self.resolveParent(self.nodeOf(dir.handle), path);
                const node = self.lookup(at.parent, at.name) orelse return error.FileNotFound;
                if (self.nodes.items[node].kind == .directory) return error.IsDir;
                try self.removeLink(at.parent, at.name, node);
            }

            fn dirDeleteDir(raw: ?*anyopaque, dir: Dir, path: []const u8) Dir.DeleteDirError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const at = try self.resolveParent(self.nodeOf(dir.handle), path);
                const node = self.lookup(at.parent, at.name) orelse return error.FileNotFound;
                if (self.nodes.items[node].kind != .directory) return error.NotDir;
                for (self.names.items) |name| if (name.parent == node) return error.DirNotEmpty;
                try self.removeLink(at.parent, at.name, node);
            }

            fn dirRename(raw: ?*anyopaque, from_dir: Dir, from_path: []const u8, to_dir: Dir, to_path: []const u8) Dir.RenameError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const from = try self.resolveParent(self.nodeOf(from_dir.handle), from_path);
                const to = try self.resolveParent(self.nodeOf(to_dir.handle), to_path);
                const node = self.lookup(from.parent, from.name) orelse return error.FileNotFound;
                const replaced = self.lookup(to.parent, to.name);
                if (replaced == node) return;
                if (!self.countOperation()) return error.Unexpected;
                const from_name = self.allocator.dupe(u8, from.name) catch return error.SystemResources;
                const to_name = self.allocator.dupe(u8, to.name) catch {
                    self.allocator.free(from_name);
                    return error.SystemResources;
                };
                const change: Change = .{ .rename = .{ .from = from.parent, .from_name = from_name, .to = to.parent, .to_name = to_name } };
                applyChange(self.allocator, &self.names, change) catch {
                    self.freeChange(change);
                    return error.SystemResources;
                };
                self.record(change) catch {
                    self.freeChange(change);
                    return error.SystemResources;
                };
                if (replaced) |gone| self.collect(gone);
                self.counted();
            }

            fn fileStat(raw: ?*anyopaque, file: File) File.StatError!File.Stat {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                return self.statOf(self.nodeOf(file.handle));
            }

            fn fileLength(raw: ?*anyopaque, file: File) File.LengthError!u64 {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                return self.nodes.items[self.nodeOf(file.handle)].working.items.len;
            }

            fn fileClose(raw: ?*anyopaque, files: []const File) void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                for (files) |file| self.close(file.handle);
            }

            fn fileWritePositional(raw: ?*anyopaque, file: File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) File.WritePositionalError!usize {
                const self = disk(raw);
                self.pass(self.write_gate, file, offset);
                self.lock();
                defer self.unlock();
                const index = self.nodeOf(file.handle);
                const node = &self.nodes.items[index];
                if (node.kind != .file) return error.NotOpenForWriting;
                // One piece at a time: callers write the rest.
                const bytes = if (header.len != 0) header else for (data, 0..) |piece, at| {
                    if (piece.len != 0 and (at + 1 < data.len or splat != 0)) break piece;
                } else &.{};
                if (bytes.len == 0) return 0;
                if (!self.countOperation()) return error.InputOutput;
                const length = if (self.short_writes) @min(bytes.len, 1021) else bytes.len;
                const begin: usize = @intCast(offset);
                const end = begin + length;
                if (end > node.working.items.len) try self.setLength(node, end);
                @memcpy(node.working.items[begin..end], bytes[0..length]);
                try self.markDirty(node, begin, end);
                self.counted();
                return length;
            }

            fn fileReadPositional(raw: ?*anyopaque, file: File, data: []const []u8, offset: u64) File.ReadPositionalError!usize {
                const self = disk(raw);
                self.pass(self.read_gate, file, offset);
                self.lock();
                defer self.unlock();
                const node = &self.nodes.items[self.nodeOf(file.handle)];
                if (node.kind != .file) return error.IsDir;
                const length = node.working.items.len;
                var at: usize = @intCast(@min(offset, length));
                const begin = at;
                for (data) |bytes| {
                    const n = @min(bytes.len, length - at);
                    @memcpy(bytes[0..n], node.working.items[at..][0..n]);
                    at += n;
                    if (at == length) break;
                }
                return at - begin;
            }

            fn fileSync(raw: ?*anyopaque, file: File) File.SyncError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const node = self.nodeOf(file.handle);
                if (!self.countOperation()) return error.InputOutput;
                self.syncNode(node) catch return error.InputOutput;
                self.counted();
            }

            fn fileSetLength(raw: ?*anyopaque, file: File, length: u64) File.SetLengthError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const node = &self.nodes.items[self.nodeOf(file.handle)];
                if (node.kind != .file) return error.NonResizable;
                if (!self.countOperation()) return error.InputOutput;
                self.setLength(node, @intCast(length)) catch return error.InputOutput;
                self.counted();
            }

            fn fileLock(raw: ?*anyopaque, file: File, kind: File.Lock) File.LockError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                // Nothing else runs to let a lock go.
                if (!self.tryLock(file.handle, kind)) @panic("simulated disk: a lock nothing can release");
            }

            fn fileTryLock(raw: ?*anyopaque, file: File, kind: File.Lock) File.LockError!bool {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                return self.tryLock(file.handle, kind);
            }

            fn fileUnlock(raw: ?*anyopaque, file: File) void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                _ = self.nodeOf(file.handle);
                self.opens.items[@intCast(file.handle - handle_base)].lock = .none;
            }

            fn fileRealPath(raw: ?*anyopaque, file: File, buffer: []u8) File.RealPathError!usize {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                return self.pathOf(self.nodeOf(file.handle), buffer);
            }

            fn unsupportedPath(_: ?*anyopaque, _: Dir, _: []const u8, _: []const u8, _: Dir.SymLinkFlags) Dir.SymLinkError!void {
                @panic("simulated disk: symbolic links are not simulated");
            }

            fn unsupportedAtomic(_: ?*anyopaque, _: Dir, _: []const u8, _: Dir.CreateFileAtomicOptions) Dir.CreateFileAtomicError!File.Atomic {
                @panic("simulated disk: atomic files are not simulated");
            }

            fn unsupportedHardLink(_: ?*anyopaque, _: Dir, _: []const u8, _: Dir, _: []const u8, _: Dir.HardLinkOptions) Dir.HardLinkError!void {
                @panic("simulated disk: hard links are not simulated");
            }

            fn unsupportedRenamePreserve(_: ?*anyopaque, _: Dir, _: []const u8, _: Dir, _: []const u8) Dir.RenamePreserveError!void {
                @panic("simulated disk: renames that keep the target are not simulated");
            }
        };
        vtable.dirCreateDir = Functions.dirCreateDir;
        vtable.dirCreateDirPath = Functions.dirCreateDirPath;
        vtable.dirCreateDirPathOpen = Functions.dirCreateDirPathOpen;
        vtable.dirOpenDir = Functions.dirOpenDir;
        vtable.dirStat = Functions.dirStat;
        vtable.dirStatFile = Functions.dirStatFile;
        vtable.dirAccess = Functions.dirAccess;
        vtable.dirCreateFile = Functions.dirCreateFile;
        vtable.dirCreateFileAtomic = Functions.unsupportedAtomic;
        vtable.dirOpenFile = Functions.dirOpenFile;
        vtable.dirClose = Functions.dirClose;
        vtable.dirRead = Functions.dirRead;
        vtable.dirRealPath = Functions.dirRealPath;
        vtable.dirRealPathFile = Functions.dirRealPathFile;
        vtable.dirDeleteFile = Functions.dirDeleteFile;
        vtable.dirDeleteDir = Functions.dirDeleteDir;
        vtable.dirRename = Functions.dirRename;
        vtable.dirRenamePreserve = Functions.unsupportedRenamePreserve;
        vtable.dirSymLink = Functions.unsupportedPath;
        vtable.dirHardLink = Functions.unsupportedHardLink;
        vtable.fileStat = Functions.fileStat;
        vtable.fileLength = Functions.fileLength;
        vtable.fileClose = Functions.fileClose;
        vtable.fileWritePositional = Functions.fileWritePositional;
        vtable.fileReadPositional = Functions.fileReadPositional;
        vtable.fileSync = Functions.fileSync;
        vtable.fileSetLength = Functions.fileSetLength;
        vtable.fileLock = Functions.fileLock;
        vtable.fileTryLock = Functions.fileTryLock;
        vtable.fileUnlock = Functions.fileUnlock;
        vtable.fileRealPath = Functions.fileRealPath;
    }

    /// Each directory of a path, made if missing: the last one, and whether it was made.
    fn createPath(self: *SimulatedDisk, start: u32, path: []const u8) Dir.CreateDirPathError!struct { u32, Dir.CreatePathStatus } {
        var directory = if (std.fs.path.isAbsolute(path)) root else start;
        var status: Dir.CreatePathStatus = .existed;
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            directory = self.step(directory, part) catch |err| switch (err) {
                error.NotDir => return error.NotDir,
                error.FileNotFound => made: {
                    status = .created;
                    break :made self.create(directory, part, .directory) catch |failure| return switch (failure) {
                        error.InputOutput => error.Unexpected,
                        else => |other| other,
                    };
                },
            };
        }
        return .{ directory, status };
    }

    fn removeLink(self: *SimulatedDisk, parent: u32, name: []const u8, node: u32) error{ SystemResources, Unexpected }!void {
        if (!self.countOperation()) return error.Unexpected;
        const pending = self.allocator.dupe(u8, name) catch return error.SystemResources;
        self.record(.{ .unlink = .{ .parent = parent, .name = pending } }) catch {
            self.allocator.free(pending);
            return error.SystemResources;
        };
        removeName(self.allocator, &self.names, parent, name);
        self.collect(node);
        self.counted();
    }

    fn statOf(self: *SimulatedDisk, index: u32) File.Stat {
        const node = &self.nodes.items[index];
        return .{
            .inode = index + 1,
            .nlink = 1,
            .size = node.working.items.len,
            .permissions = if (node.kind == .directory) .default_dir else .default_file,
            .kind = if (node.kind == .directory) .directory else .file,
            .atime = null,
            .mtime = .{ .nanoseconds = 0 },
            .ctime = .{ .nanoseconds = 0 },
            .block_size = sector_bytes,
        };
    }

    fn pathOf(self: *SimulatedDisk, node: u32, buffer: []u8) error{NameTooLong}!usize {
        // Built from the end: each name, then the slash before it.
        var end = buffer.len;
        var at = node;
        while (at != root) {
            const index = for (self.names.items, 0..) |name, index| {
                if (name.node == at) break index;
            } else return error.NameTooLong;
            const name = self.names.items[index];
            if (end < name.name.len + 1) return error.NameTooLong;
            end -= name.name.len;
            @memcpy(buffer[end..][0..name.name.len], name.name);
            end -= 1;
            buffer[end] = '/';
            at = name.parent;
        }
        if (end == buffer.len) {
            if (buffer.len == 0) return error.NameTooLong;
            end -= 1;
            buffer[end] = '/';
        }
        const length = buffer.len - end;
        std.mem.copyForwards(u8, buffer[0..length], buffer[end..]);
        return length;
    }

    fn tryLock(self: *SimulatedDisk, handle: File.Handle, kind: File.Lock) bool {
        const node = self.nodeOf(handle);
        const mine: usize = @intCast(handle - handle_base);
        if (kind != .none) for (self.opens.items, 0..) |open, index| {
            if (index == mine or open.node != node or open.lock == .none) continue;
            if (kind == .exclusive or open.lock == .exclusive) return false;
        };
        self.opens.items[mine].lock = kind;
        return true;
    }

    fn pass(self: *SimulatedDisk, gate: ?*Gate, file: File, offset: u64) void {
        const held = gate orelse return;
        if (file.handle != held.file.handle or offset != held.offset or held.thread.load(.acquire) != std.Thread.getCurrentId()) return;
        _ = self;
        held.entered.set(std.Options.debug_io);
        held.release.waitUncancelable(std.Options.debug_io);
    }
};

const testing = std.testing;

fn testDisk(raw: ?*anyopaque) *SimulatedDisk {
    return @ptrCast(@alignCast(raw.?));
}

fn testIo(disk: *SimulatedDisk, vtable: *std.Io.VTable) std.Io {
    vtable.* = std.Options.debug_io.vtable.*;
    SimulatedDisk.install(vtable, testDisk);
    return .{ .userdata = disk, .vtable = vtable };
}

test "only synced bytes and names survive a crash that keeps nothing else" {
    var disk = try SimulatedDisk.init(testing.allocator);
    defer disk.deinit();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(&disk, &vtable);
    try Dir.cwd().createDirPath(io, "world");
    const directory = try Dir.cwd().openDir(io, "world", .{ .iterate = true });
    const synced = try directory.createFile(io, "synced", .{});
    try synced.writePositionalAll(io, "durable", 0);
    try synced.sync(io);
    try synced.writePositionalAll(io, "volatile", 0);
    synced.close(io);
    const unsynced = try directory.createFile(io, "unsynced", .{});
    try unsynced.writePositionalAll(io, "lost", 0);
    try unsynced.sync(io);
    unsynced.close(io);
    // The root and world are not synced, so world and both names in it are lost.
    directory.close(io);
    var lost = try disk.image(testing.allocator, .{ .mode = .discard });
    defer lost.deinit();
    try testing.expectEqual(@as(usize, 0), lost.names.items.len);
    try (File{ .handle = std.posix.AT.FDCWD, .flags = .{ .nonblocking = false } }).sync(io);
    const again = try Dir.cwd().openDir(io, "world", .{});
    try (File{ .handle = again.handle, .flags = .{ .nonblocking = false } }).sync(io);
    again.close(io);
    try disk.crash(.{ .mode = .discard });
    var buffer: [16]u8 = undefined;
    const reopened = try Dir.cwd().openFile(io, "world/synced", .{});
    defer reopened.close(io);
    try testing.expectEqualStrings("durable", buffer[0..try reopened.readPositionalAll(io, &buffer, 0)]);
    const other = try Dir.cwd().openFile(io, "world/unsynced", .{});
    defer other.close(io);
    try testing.expectEqualStrings("lost", buffer[0..try other.readPositionalAll(io, &buffer, 0)]);
}

test "a rename is durable with its directory, and a crash keeps renames in order" {
    var disk = try SimulatedDisk.init(testing.allocator);
    defer disk.deinit();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(&disk, &vtable);
    const root_file: File = .{ .handle = std.posix.AT.FDCWD, .flags = .{ .nonblocking = false } };
    for ([_][]const u8{ "a", "b" }) |name| {
        const file = try Dir.cwd().createFile(io, name, .{});
        try file.writePositionalAll(io, name, 0);
        try file.sync(io);
        file.close(io);
    }
    try root_file.sync(io);
    try Dir.cwd().rename("a", Dir.cwd(), "b", io);
    try Dir.cwd().deleteFile(io, "b");
    for (0..8) |seed| {
        var survived = try disk.image(testing.allocator, .{ .mode = .torn, .seed = seed });
        defer survived.deinit();
        var survived_vtable: std.Io.VTable = undefined;
        const after = testIo(&survived, &survived_vtable);
        var buffer: [4]u8 = undefined;
        // Either nothing happened, a became b, or b is gone too: never a and a removed b.
        const b = Dir.cwd().openFile(after, "b", .{}) catch |err| {
            try testing.expectError(error.FileNotFound, Dir.cwd().access(after, "a", .{}));
            try testing.expectEqual(error.FileNotFound, err);
            continue;
        };
        defer b.close(after);
        const content = buffer[0..try b.readPositionalAll(after, &buffer, 0)];
        if (std.mem.eql(u8, content, "a")) {
            try testing.expectError(error.FileNotFound, Dir.cwd().access(after, "a", .{}));
        } else {
            try testing.expectEqualStrings("b", content);
            try Dir.cwd().access(after, "a", .{});
        }
    }
    try root_file.sync(io);
    try disk.crash(.{ .mode = .discard });
    try testing.expectEqual(@as(usize, 0), disk.names.items.len);
}

test "torn and alternating crashes keep sectors of what was written since the sync" {
    var disk = try SimulatedDisk.init(testing.allocator);
    defer disk.deinit();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(&disk, &vtable);
    const file = try Dir.cwd().createFile(io, "f", .{ .read = true });
    try (File{ .handle = std.posix.AT.FDCWD, .flags = .{ .nonblocking = false } }).sync(io);
    try file.writePositionalAll(io, &@as([2048]u8, @splat(1)), 0);
    try file.sync(io);
    try file.writePositionalAll(io, &@as([2048]u8, @splat(2)), 0);
    file.close(io);
    const expect = struct {
        fn sectors(survivor: *SimulatedDisk, expected: []const u8) !void {
            var survivor_vtable: std.Io.VTable = undefined;
            const after = testIo(survivor, &survivor_vtable);
            const opened = try Dir.cwd().openFile(after, "f", .{});
            defer opened.close(after);
            var bytes: [2048]u8 = undefined;
            try testing.expectEqual(bytes.len, try opened.readPositionalAll(after, &bytes, 0));
            for (expected, 0..) |value, sector| try testing.expectEqual(value, bytes[sector * 512 + 1]);
        }
    };
    var alternating = try disk.image(testing.allocator, .{ .mode = .alternating });
    defer alternating.deinit();
    // The file's node is 1: even sectors with it are odd ones.
    try expect.sectors(&alternating, &.{ 1, 2, 1, 2 });
    var torn = try disk.image(testing.allocator, .{ .mode = .torn_inverse });
    defer torn.deinit();
    try expect.sectors(&torn, &.{ 2, 1, 2, 1 });
    var persist = try disk.image(testing.allocator, .{ .mode = .persist });
    defer persist.deinit();
    try expect.sectors(&persist, &.{ 2, 2, 2, 2 });
}

test "a torn crash of a truncation keeps the durable bytes of every sector it does not keep" {
    var disk = try SimulatedDisk.init(testing.allocator);
    defer disk.deinit();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(&disk, &vtable);
    const file = try Dir.cwd().createFile(io, "f", .{});
    try (File{ .handle = std.posix.AT.FDCWD, .flags = .{ .nonblocking = false } }).sync(io);
    try file.writePositionalAll(io, &@as([2048]u8, @splat(1)), 0);
    try file.sync(io);
    try file.setLength(io, 0);
    file.close(io);
    var torn = try disk.image(testing.allocator, .{ .mode = .torn });
    defer torn.deinit();
    var torn_vtable: std.Io.VTable = undefined;
    const after = testIo(&torn, &torn_vtable);
    const opened = try Dir.cwd().openFile(after, "f", .{});
    defer opened.close(after);
    var bytes: [2048]u8 = undefined;
    try testing.expectEqual(bytes.len, try opened.readPositionalAll(after, &bytes, 0));
    // The file's node is 1: its odd sectors are kept, torn, their first halves cut to zeros. The
    // even sectors are not kept and hold what was durable.
    for (0..4) |sector| {
        const kept = sector % 2 == 1;
        try testing.expectEqual(@as(u8, if (kept) 0 else 1), bytes[sector * 512 + 1]);
        try testing.expectEqual(@as(u8, 1), bytes[sector * 512 + 300]);
    }
}

test "a cut fails its operation and every one after it" {
    var disk = try SimulatedDisk.init(testing.allocator);
    defer disk.deinit();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(&disk, &vtable);
    const file = try Dir.cwd().createFile(io, "f", .{});
    defer file.close(io);
    disk.cut = disk.operations + 2;
    try file.writePositionalAll(io, "one", 0);
    try testing.expectError(error.InputOutput, file.sync(io));
    try testing.expectError(error.InputOutput, file.writePositionalAll(io, "two", 0));
    try testing.expect(disk.failed);
}

test "directories list their names in order while names are removed" {
    var disk = try SimulatedDisk.init(testing.allocator);
    defer disk.deinit();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(&disk, &vtable);
    for ([_][]const u8{ "c", "a", "b" }) |name| (try Dir.cwd().createFile(io, name, .{})).close(io);
    var iterator = Dir.cwd().iterate();
    var seen: [3]u8 = undefined;
    var count: usize = 0;
    while (try iterator.next(io)) |entry| {
        seen[count] = entry.name[0];
        count += 1;
        try Dir.cwd().deleteFile(io, entry.name);
    }
    try testing.expectEqualStrings("abc", seen[0..count]);
    var buffer: [64]u8 = undefined;
    try Dir.cwd().createDirPath(io, "x/y");
    const nested = try Dir.cwd().openDir(io, "x/y", .{});
    defer nested.close(io);
    try testing.expectEqualStrings("/x/y", buffer[0..try nested.realPath(io, &buffer)]);
}
