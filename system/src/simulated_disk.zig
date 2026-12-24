//! A filesystem in memory, the disk of DeterministicIo. Every change is volatile until the sync
//! that makes it durable: a file's bytes and length by syncing the file, a name created, renamed
//! or removed by syncing its directory. Power is cut by a crash, which keeps what was durable and,
//! as its mode says, some of what was not, and gives the disk a restart would find.
//!
//! File contents are tables of 4 KiB blocks in one pool shared by a disk and every image of it,
//! each block counted by the tables that hold it. A sync shares the written blocks into the
//! durable table, an image copies tables, and a block is copied only when written while shared.
//! Everything is sized when the disks are made: nothing is allocated after.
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
    /// What a counted operation does: writes, lengths set, syncs of a file or a directory, names
    /// created, renamed or removed.
    pub const Kind = enum { writes, lengths, syncs, names, directory_syncs };
    /// What a crash keeps, by `mode`. `power`: the kernel went down with it, a power cut or an OS
    /// crash, so the restart is a new boot. Without, only the process ended: the kernel lives on
    /// with every write it was given, so nothing is lost, and the boot is the same.
    pub const Crash = struct {
        mode: Mode,
        seed: u64 = 0,
        power: bool = true,
    };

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

    /// The store's frame and page: most writes fill one block, and a copy on write copies one.
    pub const block_bytes = 4096;
    /// The most polls an operation waits: a ring's completions come back within a few loops.
    pub const latency_max = 4;
    const sector_bytes = 512;
    const sectors_per_block = block_bytes / sector_bytes;
    const metadata_bytes = 4096;
    /// Files and directories at once, the root among them: the store holds a database, its WAL
    /// and the WAL's replacement, a cache and two log segments beside its directories, seven
    /// measured. Every node but the root has at most one name and one durable name, so no list
    /// of names holds more.
    pub const nodes_max = 16;
    /// Names created, renamed or removed and not yet durable: three measured.
    pub const changes_max = 16;
    /// Files and directories open at once, those of the store, keeper, cache and log with margin.
    pub const handles_max = 32;
    /// The longest name measured is 22 bytes.
    pub const name_bytes_max = 64;
    /// Handles begin here, so no real descriptor is ever taken for one.
    const handle_base: File.Handle = 1 << 24;
    const root: u32 = 0;
    const nobody = std.math.maxInt(u32);
    /// A block of zeros nothing stores: holes and growth cost nothing.
    const zero: u32 = std.math.maxInt(u32);
    /// Where Linux gives the boot's id, a file of its own here: what `boot` says, whatever
    /// the disk holds. Its handle names `boot_node`.
    pub const boot_id_path = "/proc/sys/kernel/random/boot_id";
    const boot_node: u32 = nobody - 1;

    pub const Bounds = struct {
        /// What the files of one disk hold at most, each file the larger of its working and
        /// durable lengths: past it a write fails as on a full disk.
        capacity_bytes: u64 = 32 * 1024 * 1024,
        /// Disks at once on the same blocks: by default one, an image of it, and the one a crash
        /// in place of either is made in.
        disks_max: u32 = 3,
    };

    /// The blocks and the tables of every disk made from one, sized at the start.
    pub const Disks = struct {
        allocator: std.mem.Allocator,
        /// One for all of them: images share blocks, and a test may run threads on a disk.
        mutex: std.Io.Mutex = .init,
        capacity_blocks: u32,
        disks_max: u32,
        blocks: [][block_bytes]u8,
        /// The tables holding each block, for blocks taken at least once.
        refs: []u32,
        /// Blocks given back, taken again first, so the pages touched follow the most blocks
        /// live at once.
        free: []u32,
        free_count: u32 = 0,
        /// Blocks from here on were never taken.
        fresh: u32 = 0,
        /// Each disk's nodes' tables: `Table` many of `capacity_blocks` entries.
        tables: []u32,
        /// Each disk's nodes' masks: `Mask` many, zero but for listed blocks.
        masks: []u8,
        /// The disks, each with tables of its own: one is free until taken, and again once released.
        slots: []SimulatedDisk,

        /// A disk references at most its working, durable and pending blocks, each table at most
        /// its capacity, so the pool cannot run out.
        fn blocksMax(bounds: Bounds) u32 {
            return 3 * capacityBlocks(bounds) * bounds.disks_max;
        }

        fn capacityBlocks(bounds: Bounds) u32 {
            return @intCast(std.math.divCeil(u64, bounds.capacity_bytes, block_bytes) catch unreachable);
        }

        pub fn init(allocator: std.mem.Allocator, bounds: Bounds) error{OutOfMemory}!*Disks {
            assert(bounds.disks_max > 0 and bounds.capacity_bytes > 0);
            const capacity_blocks = capacityBlocks(bounds);
            const blocks_max = blocksMax(bounds);
            assert(blocks_max < zero);
            const self = try allocator.create(Disks);
            errdefer allocator.destroy(self);
            const blocks = try reserve(allocator, [block_bytes]u8, blocks_max);
            errdefer unreserve(allocator, [block_bytes]u8, blocks);
            const refs = try reserve(allocator, u32, blocks_max);
            errdefer unreserve(allocator, u32, refs);
            const free = try reserve(allocator, u32, blocks_max);
            errdefer unreserve(allocator, u32, free);
            const entries = @as(usize, bounds.disks_max) * nodes_max * capacity_blocks;
            const tables = try reserve(allocator, u32, entries * table_count);
            errdefer unreserve(allocator, u32, tables);
            const masks = try reserve(allocator, u8, entries * mask_count);
            errdefer unreserve(allocator, u8, masks);
            const slots = try allocator.alloc(SimulatedDisk, bounds.disks_max);
            for (slots, 0..) |*slot, region| slot.* = .{ .disks = self, .region = @intCast(region) };
            self.* = .{ .allocator = allocator, .capacity_blocks = capacity_blocks, .disks_max = bounds.disks_max, .blocks = blocks, .refs = refs, .free = free, .tables = tables, .masks = masks, .slots = slots };
            return self;
        }

        /// Address space, touched only where used: the allocator would fill all of it as undefined
        /// when given and when taken back, and the pool is sized for the worst case.
        fn reserve(allocator: std.mem.Allocator, comptime T: type, count: usize) error{OutOfMemory}![]T {
            const bytes = allocator.rawAlloc(count * @sizeOf(T), .of(T), @returnAddress()) orelse return error.OutOfMemory;
            return @as([*]T, @ptrCast(@alignCast(bytes)))[0..count];
        }

        fn unreserve(allocator: std.mem.Allocator, comptime T: type, memory: []T) void {
            allocator.rawFree(std.mem.sliceAsBytes(memory), .of(T), @returnAddress());
        }

        /// Every disk released, and every block with it.
        pub fn deinit(self: *Disks) void {
            for (self.slots) |*slot| assert(!slot.taken);
            assert(self.free_count == self.fresh);
            const allocator = self.allocator;
            unreserve(allocator, [block_bytes]u8, self.blocks);
            unreserve(allocator, u32, self.refs);
            unreserve(allocator, u32, self.free);
            unreserve(allocator, u32, self.tables);
            unreserve(allocator, u8, self.masks);
            allocator.free(self.slots);
            allocator.destroy(self);
        }

        /// Every table and mask as the invariants say, and every block counted by the tables that
        /// hold it: for tests, never on an operation.
        pub const verify = verifyAll;

        /// An empty disk, in a free slot: the caller holds at most `disks_max` at once.
        pub fn disk(self: *Disks) *SimulatedDisk {
            const slot = for (self.slots) |*slot| {
                if (!slot.taken) break slot;
            } else std.debug.panic("simulated disk: more than {d} disks at once", .{self.disks_max});
            // Its masks zeroed the first time its tables are used.
            if (!slot.masks_ready) @memset(slot.maskRegion(), 0);
            slot.* = .{ .disks = self, .region = slot.region, .taken = true, .masks_ready = true };
            slot.nodes[root] = .{ .kind = .directory };
            return slot;
        }

        fn takeBlock(self: *Disks) u32 {
            const block = if (self.free_count > 0) block: {
                self.free_count -= 1;
                break :block self.free[self.free_count];
            } else block: {
                // Sized from the bound: running out is a sizing bug.
                assert(self.fresh < self.blocks.len);
                self.fresh += 1;
                break :block self.fresh - 1;
            };
            self.refs[block] = 1;
            return block;
        }

        fn ref(self: *Disks, block: u32) void {
            if (block == zero) return;
            assert(self.refs[block] > 0);
            self.refs[block] += 1;
        }

        fn unref(self: *Disks, block: u32) void {
            if (block == zero) return;
            assert(self.refs[block] > 0);
            self.refs[block] -= 1;
            if (self.refs[block] == 0) {
                self.free[self.free_count] = block;
                self.free_count += 1;
            }
        }
    };

    /// `stamps` holds, of each block written since the last sync, the operation that first wrote it.
    const Table = enum { working, durable, kept, dirty_list, pending_list, stamps };
    const table_count = std.enums.values(Table).len;
    const Mask = enum { dirty, pending };
    const mask_count = std.enums.values(Mask).len;

    /// A file or directory. A file's bytes are its tables: `working` what reads see, `durable`
    /// what a crash keeps, equal but for blocks with sectors written since the last sync, which
    /// `dirty` marks and `dirty_list` lists. Of an image, a block a crash mixed is pending until
    /// first touched: both tables hold its durable block, `kept` the working block it was cut
    /// from, `pending` the sectors kept of it.
    const Node = struct {
        kind: enum { free, file, directory } = .free,
        /// The order it was made in: what alternating crashes go by, and its inode.
        serial: u32 = 0,
        working_len: u64 = 0,
        durable_len: u64 = 0,
        dirty_count: u32 = 0,
        pending_count: u32 = 0,
        /// What composing a pending block needs: the length the crash left and whether it tore.
        crash_len: u64 = 0,
        crash_torn: bool = false,
    };

    const Text = struct {
        len: u8 = 0,
        bytes: [name_bytes_max]u8 = undefined,

        fn of(name: []const u8) error{NameTooLong}!Text {
            if (name.len > name_bytes_max) return error.NameTooLong;
            var text: Text = .{ .len = @intCast(name.len) };
            @memcpy(text.bytes[0..name.len], name);
            return text;
        }

        fn slice(self: *const Text) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    /// A name in a directory.
    const Name = struct { parent: u32, text: Text, node: u32 };

    /// A change of names not yet durable, in the order made. A rename is durable once either of
    /// its directories is synced. A link names `node` at `to`, an unlink removes `from`.
    const Change = struct {
        kind: enum { link, unlink, rename },
        /// The operation that made it: a directory sync covers those made before it was submitted.
        stamp: u64 = 0,
        from: u32 = root,
        from_text: Text = .{},
        to: u32 = root,
        to_text: Text = .{},
        node: u32 = nobody,

        fn touches(self: *const Change, directory: u32) bool {
            return switch (self.kind) {
                .link => self.to == directory,
                .unlink => self.from == directory,
                .rename => self.from == directory or self.to == directory,
            };
        }
    };

    /// Names, at most one for each node but the root.
    const Names = struct {
        items: [nodes_max]Name = undefined,
        count: u32 = 0,

        fn slice(self: *const Names) []const Name {
            return self.items[0..self.count];
        }

        fn find(self: *const Names, parent: u32, name: []const u8) ?usize {
            for (self.slice(), 0..) |entry, at| if (entry.parent == parent and std.mem.eql(u8, entry.text.slice(), name)) return at;
            return null;
        }

        fn remove(self: *Names, parent: u32, name: []const u8) void {
            const at = self.find(parent, name) orelse return;
            std.mem.copyForwards(Name, self.items[at .. self.count - 1], self.items[at + 1 .. self.count]);
            self.count -= 1;
        }

        fn append(self: *Names, name: Name) void {
            assert(self.count < nodes_max);
            self.items[self.count] = name;
            self.count += 1;
        }

        fn apply(self: *Names, change: *const Change) void {
            switch (change.kind) {
                .link => {
                    self.remove(change.to, change.to_text.slice());
                    self.append(.{ .parent = change.to, .text = change.to_text, .node = change.node });
                },
                .unlink => self.remove(change.from, change.from_text.slice()),
                .rename => {
                    const at = self.find(change.from, change.from_text.slice()) orelse return;
                    const node = self.items[at].node;
                    self.remove(change.from, change.from_text.slice());
                    self.remove(change.to, change.to_text.slice());
                    self.append(.{ .parent = change.to, .text = change.to_text, .node = node });
                },
            }
        }

        fn holds(self: *const Names, node: u32) bool {
            for (self.slice()) |name| if (name.node == node or name.parent == node) return true;
            return false;
        }
    };

    const Open = struct {
        node: u32 = nobody,
        lock: File.Lock = .none,
    };

    disks: *Disks,
    /// Where its tables are: its own while it lives. A crash in place trades them with its image.
    region: u32,
    taken: bool = false,
    masks_ready: bool = false,
    nodes: [nodes_max]Node = @splat(.{}),
    serial_next: u32 = 1,
    names: Names = .{},
    durable_names: Names = .{},
    changes: [changes_max]Change = undefined,
    changes_count: u32 = 0,
    opens: [handles_max]Open = @splat(.{}),
    /// Counted operations so far: writes, lengths set, syncs, and names created, renamed or removed.
    operations: u64 = 0,
    /// What the last counted operation was: a hook after it may care.
    last: Kind = .writes,
    /// The operation from which on every one fails, as a kernel that died there.
    cut: u64 = std.math.maxInt(u64),
    /// The operation from which on the disk is full, as `fill` leaves it there.
    fill_from: u64 = std.math.maxInt(u64),
    failed: bool = false,
    /// Each write takes at most 1021 bytes of its first piece, for tests of the callers' loops.
    short_writes: bool = false,
    /// Blocks its files may hold, below what the disks have room for: a disk that filled up.
    limit: u64 = std.math.maxInt(u64),
    /// Polls an operation submitted to a FileBatch on it waits at most, each drawn from
    /// `latency_random`. None at all at 0.
    latency: u8 = 0,
    latency_random: std.Random.DefaultPrng = .init(0),
    /// How long a sync takes in the virtual time of the Io it is on: one that waits lets it pass,
    /// one submitted to a FileBatch completes once it has. None at 0.
    sync_ns: u64 = 0,
    /// What a sync takes besides, for each block it has to make durable: a disk flushes what is
    /// dirty, so one behind much data waits longer. None at 0.
    sync_block_ns: u64 = 0,
    /// The virtual time callers spent waiting on its syncs, which the Io's clocks count.
    slept_ns: i96 = 0,
    read_gate: ?*Gate = null,
    write_gate: ?*Gate = null,
    hook: ?Hook = null,
    /// The boot the machine is in: a crash with the power goes on to the next.
    boot: u64 = 0,

    /// Gives every block back, and the slot with them.
    pub fn release(self: *SimulatedDisk) void {
        assert(self.taken);
        for (0..nodes_max) |index| self.freeNode(@intCast(index));
        self.taken = false;
    }

    fn maskRegion(self: *const SimulatedDisk) []u8 {
        const entries = @as(usize, nodes_max) * mask_count * self.disks.capacity_blocks;
        return self.disks.masks[self.region * entries ..][0..entries];
    }

    fn table(self: *const SimulatedDisk, node: u32, which: Table) []u32 {
        const capacity = self.disks.capacity_blocks;
        const at = ((@as(usize, self.region) * nodes_max + node) * table_count + @intFromEnum(which)) * capacity;
        return self.disks.tables[at..][0..capacity];
    }

    fn mask(self: *const SimulatedDisk, node: u32, which: Mask) []u8 {
        const capacity = self.disks.capacity_blocks;
        const at = ((@as(usize, self.region) * nodes_max + node) * mask_count + @intFromEnum(which)) * capacity;
        return self.disks.masks[at..][0..capacity];
    }

    fn blocksOf(length: u64) u32 {
        return @intCast(std.math.divCeil(u64, length, block_bytes) catch unreachable);
    }

    /// Drops a node's blocks and marks: free for another.
    fn freeNode(self: *SimulatedDisk, index: u32) void {
        const node = &self.nodes[index];
        if (node.kind == .file) {
            const disks = self.disks;
            for (self.table(index, .working)[0..blocksOf(node.working_len)]) |block| disks.unref(block);
            for (self.table(index, .durable)[0..blocksOf(node.durable_len)]) |block| disks.unref(block);
            const dirty = self.mask(index, .dirty);
            for (self.table(index, .dirty_list)[0..node.dirty_count]) |block| dirty[block] = 0;
            const pending = self.mask(index, .pending);
            const kept = self.table(index, .kept);
            for (self.table(index, .pending_list)[0..node.pending_count]) |block| if (pending[block] != 0) {
                disks.unref(kept[block]);
                pending[block] = 0;
            };
        }
        node.* = .{};
    }

    /// Files and directories open now.
    pub fn openCount(self: *const SimulatedDisk) usize {
        var count: usize = 0;
        for (self.opens) |open| count += @intFromBool(open.node != nobody);
        return count;
    }

    /// The boot id file's bytes from `offset`, written as Linux writes its own.
    fn readBoot(self: *const SimulatedDisk, data: []const []u8, offset: u64) usize {
        var buffer: [37]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "00000000-0000-4000-8000-{x:0>12}\n", .{self.boot}) catch unreachable;
        var at: usize = @intCast(@min(offset, text.len));
        const begin = at;
        for (data) |bytes| {
            const count = @min(bytes.len, text.len - at);
            @memcpy(bytes[0..count], text[at..][0..count]);
            at += count;
        }
        return at - begin;
    }

    /// What a restart would find after power was cut now: a disk of its own on the same blocks,
    /// nothing open on it. A new boot, unless `policy` says the power stayed on.
    pub fn image(self: *SimulatedDisk, policy: Crash) *SimulatedDisk {
        assert(policy.power or policy.mode == .persist);
        const result = self.disks.disk();
        result.serial_next = self.serial_next;
        result.boot = self.boot + @intFromBool(policy.power);
        var prng: std.Random.DefaultPrng = .init(policy.seed);
        const pending: usize = self.changes_count;
        const kept = switch (policy.mode) {
            .discard, .metadata_first_inverse => 0,
            .persist, .metadata_first => pending,
            else => prng.random().uintAtMost(usize, pending),
        };
        result.durable_names = self.durable_names;
        for (self.changes[0..kept]) |*change| result.durable_names.apply(change);
        result.names = result.durable_names;
        // The same node numbers: what nothing names is gone.
        for (result.names.slice()) |name| {
            const node = &result.nodes[name.node];
            if (node.kind != .free) continue;
            const source = &self.nodes[name.node];
            node.kind = source.kind;
            node.serial = source.serial;
            if (source.kind == .file) self.imageFile(result, name.node, policy.mode);
        }
        return result;
    }

    /// Cuts the power: the disk is what a restart would find, and stays the disk it was, as late
    /// and as short in its writes. Nothing may be open on it.
    pub fn crash(self: *SimulatedDisk, policy: Crash) void {
        assert(self.openCount() == 0);
        const survived = self.image(policy);
        survived.short_writes = self.short_writes;
        survived.latency = self.latency;
        survived.latency_random = self.latency_random;
        survived.sync_ns = self.sync_ns;
        survived.sync_block_ns = self.sync_block_ns;
        survived.slept_ns = self.slept_ns;
        std.mem.swap(SimulatedDisk, self, survived);
        survived.release();
    }

    /// One file of an image: the durable table to the length the mode keeps, then of each block
    /// written since the last sync, the sectors it keeps.
    fn imageFile(self: *SimulatedDisk, result: *SimulatedDisk, index: u32, mode: Mode) void {
        const disks = self.disks;
        self.composeAll(index);
        const source = &self.nodes[index];
        const len = switch (mode) {
            .discard => source.durable_len,
            .persist, .alternating_inverse, .torn_inverse, .metadata_first, .metadata_first_inverse => source.working_len,
            .alternating, .torn => @max(source.durable_len, source.working_len),
        };
        const blocks = blocksOf(len);
        const durable_blocks = blocksOf(source.durable_len);
        const from = self.table(index, .durable);
        const durable = result.table(index, .durable);
        for (durable[0..blocks], 0..) |*block, at| {
            block.* = if (at < durable_blocks) from[at] else zero;
            disks.ref(block.*);
        }
        // Durable bytes past the length the crash keeps read as zeros.
        if (len < source.durable_len and len % block_bytes != 0 and durable[blocks - 1] != zero) {
            const tail = disks.takeBlock();
            const kept: usize = @intCast(len % block_bytes);
            @memcpy(disks.blocks[tail][0..kept], disks.blocks[durable[blocks - 1]][0..kept]);
            @memset(disks.blocks[tail][kept..], 0);
            disks.unref(durable[blocks - 1]);
            durable[blocks - 1] = tail;
        }
        const node = &result.nodes[index];
        node.crash_len = len;
        node.crash_torn = mode == .torn or mode == .torn_inverse;
        if (mode != .discard) for (self.table(index, .dirty_list)[0..source.dirty_count]) |block| {
            if (block < blocks) self.overlay(result, index, block, mode);
        };
        const working = result.table(index, .working);
        @memcpy(working[0..blocks], durable[0..blocks]);
        for (working[0..blocks]) |block| disks.ref(block);
        node.working_len = len;
        node.durable_len = len;
    }

    /// The sectors of one written block a crash keeps: the working block itself when it keeps
    /// all of it whole, pending otherwise.
    fn overlay(self: *SimulatedDisk, result: *SimulatedDisk, index: u32, block: u32, mode: Mode) void {
        const source = &self.nodes[index];
        const node = &result.nodes[index];
        const written = self.mask(index, .dirty)[block];
        var keep: u8 = 0;
        for (0..sectors_per_block) |within| {
            if (written & (@as(u8, 1) << @intCast(within)) == 0) continue;
            const sector = @as(u64, block) * sectors_per_block + within;
            const offset = sector * sector_bytes;
            if (offset >= node.crash_len) break;
            const even = (sector + source.serial) % 2 == 0;
            const kept = switch (mode) {
                .discard => false,
                .persist => true,
                .metadata_first => offset < metadata_bytes or even,
                .metadata_first_inverse => offset < metadata_bytes or !even,
                .alternating, .torn => even,
                .alternating_inverse, .torn_inverse => !even,
            };
            if (kept) keep |= @as(u8, 1) << @intCast(within);
        }
        if (keep == 0) return;
        const disks = self.disks;
        const working = if (block < blocksOf(source.working_len)) self.table(index, .working)[block] else zero;
        disks.ref(working);
        const durable = result.table(index, .durable);
        if (keep == 0xff and (@as(u64, block) + 1) * block_bytes <= node.crash_len) {
            disks.unref(durable[block]);
            durable[block] = working;
            return;
        }
        result.table(index, .kept)[block] = working;
        result.mask(index, .pending)[block] = keep;
        result.table(index, .pending_list)[node.pending_count] = block;
        node.pending_count += 1;
    }

    /// A pending block made: its durable block with the sectors the crash kept.
    fn compose(self: *SimulatedDisk, index: u32, block: u32) void {
        const pending = self.mask(index, .pending);
        const keep = pending[block];
        if (keep == 0) return;
        const disks = self.disks;
        const node = &self.nodes[index];
        const working = self.table(index, .working);
        const durable = self.table(index, .durable);
        const base = durable[block];
        assert(working[block] == base);
        const from = self.table(index, .kept)[block];
        const made = disks.takeBlock();
        const bytes = &disks.blocks[made];
        if (base == zero) @memset(bytes, 0) else bytes.* = disks.blocks[base];
        const start = @as(u64, block) * block_bytes;
        for (0..sectors_per_block) |within| {
            if (keep & (@as(u8, 1) << @intCast(within)) == 0) continue;
            const offset = within * sector_bytes;
            const end: usize = @intCast(@min(node.crash_len - start, offset + sector_bytes));
            const stop = if (node.crash_torn) offset + (end - offset) / 2 else end;
            // The working block is zeros past its file's length, as a kept sector there is.
            if (from == zero) @memset(bytes[offset..stop], 0) else @memcpy(bytes[offset..stop], disks.blocks[from][offset..stop]);
        }
        disks.ref(made);
        disks.unref(base);
        disks.unref(base);
        disks.unref(from);
        working[block] = made;
        durable[block] = made;
        pending[block] = 0;
    }

    fn composeAll(self: *SimulatedDisk, index: u32) void {
        const node = &self.nodes[index];
        for (self.table(index, .pending_list)[0..node.pending_count]) |block| self.compose(index, block);
        node.pending_count = 0;
    }

    /// Blocks every file holds: the larger of its working and durable tables, which is what an
    /// image of it holds at most too.
    fn footprint(self: *const SimulatedDisk) u64 {
        var blocks: u64 = 0;
        for (self.nodes) |node| if (node.kind == .file) {
            blocks += @max(blocksOf(node.working_len), blocksOf(node.durable_len));
        };
        return blocks;
    }

    /// The disk is full from now on: its files hold no more blocks than they hold now, until
    /// `lift`. An image of it has the disks' room again, as a disk space was freed on.
    pub fn fill(self: *SimulatedDisk) void {
        self.lock();
        defer self.unlock();
        self.limit = self.footprint();
    }

    pub fn lift(self: *SimulatedDisk) void {
        self.lock();
        defer self.unlock();
        self.limit = std.math.maxInt(u64);
    }

    /// Whether a file may grow to `length`: the disk is not full.
    fn room(self: *const SimulatedDisk, index: u32, length: u64) bool {
        const node = &self.nodes[index];
        const now = @max(blocksOf(node.working_len), blocksOf(node.durable_len));
        const after = @max(blocksOf(length), blocksOf(node.durable_len));
        return after <= now or self.footprint() - now + after <= @min(self.disks.capacity_blocks, self.limit);
    }

    // The filesystem's operations, as the std.Io vtable calls them.

    fn lock(self: *SimulatedDisk) void {
        self.disks.mutex.lockUncancelable(std.Options.debug_io);
    }

    fn unlock(self: *SimulatedDisk) void {
        self.disks.mutex.unlock(std.Options.debug_io);
    }

    /// One more counted operation: false once the kernel died.
    fn countOperation(self: *SimulatedDisk, kind: Kind) bool {
        if (self.failed) return false;
        self.last = kind;
        // Blocks keep the operation that wrote them in a table of u32.
        assert(self.operations < std.math.maxInt(u32));
        self.operations += 1;
        if (self.operations == self.fill_from) self.limit = self.footprint();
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
        if (handle < handle_base or handle - handle_base >= handles_max) return null;
        const node = self.opens[@intCast(handle - handle_base)].node;
        return if (node == nobody) null else node;
    }

    fn nodeOf(self: *SimulatedDisk, handle: File.Handle) u32 {
        return self.openOf(handle) orelse std.debug.panic("simulated disk: handle {d} is not open", .{handle});
    }

    fn opened(self: *SimulatedDisk, node: u32) error{ProcessFdQuotaExceeded}!File.Handle {
        for (&self.opens, 0..) |*open, index| if (open.node == nobody) {
            open.* = .{ .node = node };
            return handle_base + @as(File.Handle, @intCast(index));
        };
        return error.ProcessFdQuotaExceeded;
    }

    fn close(self: *SimulatedDisk, handle: File.Handle) void {
        if (handle == std.posix.AT.FDCWD) return;
        _ = self.nodeOf(handle);
        self.opens[@intCast(handle - handle_base)] = .{};
        self.collect();
    }

    /// Frees each node nothing names, durably or about to, nothing is in, and nothing has open.
    fn collect(self: *SimulatedDisk) void {
        for (self.nodes[1..], 1..) |node, index| {
            if (node.kind == .free) continue;
            const at: u32 = @intCast(index);
            if (self.names.holds(at) or self.durable_names.holds(at)) continue;
            for (self.opens) |open| {
                if (open.node == at) break;
            } else for (self.changes[0..self.changes_count]) |*change| {
                if (change.node == at or change.touches(at)) break;
            } else self.freeNode(at);
        }
    }

    fn lookup(self: *SimulatedDisk, parent: u32, name: []const u8) ?u32 {
        const at = self.names.find(parent, name) orelse return null;
        return self.names.items[at].node;
    }

    fn parentOf(self: *SimulatedDisk, node: u32) u32 {
        if (node == root) return root;
        for (self.names.slice()) |name| if (name.node == node) return name.parent;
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
        if (self.nodes[next].kind != .directory) return error.NotDir;
        return next;
    }

    fn resolve(self: *SimulatedDisk, start: u32, path: []const u8) error{ FileNotFound, NotDir }!u32 {
        const at = try self.resolveParent(start, path);
        if (std.mem.eql(u8, at.name, ".")) return at.parent;
        if (std.mem.eql(u8, at.name, "..")) return self.parentOf(at.parent);
        return self.lookup(at.parent, at.name) orelse error.FileNotFound;
    }

    fn record(self: *SimulatedDisk, change: Change) void {
        assert(self.changes_count < changes_max);
        self.changes[self.changes_count] = change;
        self.changes[self.changes_count].stamp = self.operations;
        self.changes_count += 1;
    }

    /// A new node named in a directory: none if the nodes or the changes are all taken.
    fn create(self: *SimulatedDisk, parent: u32, name: []const u8, kind: enum { file, directory }) error{ NoSpaceLeft, NameTooLong, InputOutput }!u32 {
        const text = try Text.of(name);
        if (!self.countOperation(.names)) return error.InputOutput;
        const index = for (self.nodes, 0..) |node, index| {
            if (node.kind == .free) break index;
        } else return error.NoSpaceLeft;
        if (self.changes_count == changes_max) return error.NoSpaceLeft;
        const node: u32 = @intCast(index);
        self.nodes[node] = .{ .kind = if (kind == .file) .file else .directory, .serial = self.serial_next };
        self.serial_next += 1;
        self.names.append(.{ .parent = parent, .text = text, .node = node });
        self.record(.{ .kind = .link, .to = parent, .to_text = text, .node = node });
        self.counted();
        return node;
    }

    fn markDirty(self: *SimulatedDisk, index: u32, begin: u64, end: u64) void {
        if (begin >= end) return;
        const node = &self.nodes[index];
        const dirty = self.mask(index, .dirty);
        const list = self.table(index, .dirty_list);
        const stamps = self.table(index, .stamps);
        var sector = begin / sector_bytes;
        const last = std.math.divCeil(u64, end, sector_bytes) catch unreachable;
        while (sector < last) : (sector += 1) {
            const block: u32 = @intCast(sector / sectors_per_block);
            if (dirty[block] == 0) {
                list[node.dirty_count] = block;
                node.dirty_count += 1;
                stamps[block] = @intCast(self.operations);
            }
            dirty[block] |= @as(u8, 1) << @intCast(sector % sectors_per_block);
        }
    }

    /// A block of the file's own to write into: a fresh one for a hole, a copy of a shared one.
    fn owned(self: *SimulatedDisk, index: u32, block: u32) *[block_bytes]u8 {
        const disks = self.disks;
        self.compose(index, block);
        const working = self.table(index, .working);
        const current = working[block];
        if (current != zero and disks.refs[current] == 1) return &disks.blocks[current];
        const fresh = disks.takeBlock();
        if (current == zero) @memset(&disks.blocks[fresh], 0) else disks.blocks[fresh] = disks.blocks[current];
        disks.unref(current);
        working[block] = fresh;
        return &disks.blocks[fresh];
    }

    /// Every sector between the old and new length changed. A cut block's tail reads as zeros,
    /// and blocks past the length are gone from the working table.
    fn setLength(self: *SimulatedDisk, index: u32, length: u64) void {
        const node = &self.nodes[index];
        const old = node.working_len;
        if (length == old) return;
        assert(blocksOf(length) <= self.disks.capacity_blocks);
        const old_blocks = blocksOf(old);
        const new_blocks = blocksOf(length);
        const working = self.table(index, .working);
        if (length > old) {
            @memset(working[old_blocks..new_blocks], zero);
        } else {
            for (new_blocks..old_blocks) |block| {
                // The durable table holds a pending block until a sync: made now, while it can be.
                self.compose(index, @intCast(block));
                self.disks.unref(working[block]);
            }
            const tail = length % block_bytes;
            if (tail != 0) @memset(self.owned(index, new_blocks - 1)[@intCast(tail)..], 0);
        }
        self.markDirty(index, @min(old, length), @max(old, length));
        node.working_len = length;
    }

    /// Polls an operation submitted now waits before it completes: none on a disk with no latency,
    /// drawing nothing.
    pub fn delay(self: *SimulatedDisk) u8 {
        self.lock();
        defer self.unlock();
        assert(self.latency <= latency_max);
        if (self.latency == 0) return 0;
        return self.latency_random.random().uintAtMost(u8, self.latency);
    }

    /// Whether its syncs take virtual time at all.
    pub fn timed(self: *const SimulatedDisk) bool {
        return self.sync_ns != 0 or self.sync_block_ns != 0;
    }

    /// How long a sync of a file takes, submitted now.
    pub fn syncTime(self: *SimulatedDisk, handle: File.Handle) u64 {
        self.lock();
        defer self.unlock();
        return self.syncTimeOf(self.nodeOf(handle));
    }

    fn syncTimeOf(self: *const SimulatedDisk, node: u32) u64 {
        return self.sync_ns + self.sync_block_ns * self.nodes[node].dirty_count;
    }

    /// A caller waited `ns` of virtual time on a sync.
    pub fn sleep(self: *SimulatedDisk, ns: i96) void {
        assert(ns >= 0);
        if (ns == 0) return;
        self.slept_ns += ns;
    }

    /// Operations completing together, in the order the disk gives them.
    pub fn order(self: *SimulatedDisk, indices: []u8) void {
        self.lock();
        defer self.unlock();
        self.latency_random.random().shuffle(u8, indices);
    }

    /// What a sync submitted now covers: the file or directory a handle names, the operations made
    /// so far, and a file's length now.
    pub const Stamp = struct { node: u32, operation: u64, length: u64 };

    /// A sync submitted now, to complete later with `syncAsOf`.
    pub fn stamp(self: *SimulatedDisk, handle: File.Handle) Stamp {
        self.lock();
        defer self.unlock();
        const node = self.nodeOf(handle);
        return .{ .node = node, .operation = self.operations, .length = self.nodes[node].working_len };
    }

    /// Whether a handle still names what it named when an operation on it was submitted: nothing
    /// in flight outlives the handle it was given.
    pub fn opensAs(self: *SimulatedDisk, handle: File.Handle, node: u32) bool {
        self.lock();
        defer self.unlock();
        return self.openOf(handle) == node;
    }

    /// A sync submitted at `at` completes, counted now: what was written before it was submitted
    /// is durable, and what was written since may be too, a block at a time, as a real one keeps.
    pub fn syncAsOf(self: *SimulatedDisk, handle: File.Handle, at: Stamp) error{InputOutput}!void {
        self.lock();
        defer self.unlock();
        assert(self.openOf(handle) == at.node);
        if (!self.countOperation(if (self.nodes[at.node].kind == .directory) .directory_syncs else .syncs)) return error.InputOutput;
        self.syncNode(at);
        self.counted();
    }

    /// A file's blocks first written at or before the stamp are shared into its durable table,
    /// with their bytes as they are now, and its durable length becomes its length at the stamp,
    /// capped by its length now. The rest stays written and not durable. A directory's changes
    /// made at or before the stamp are durable.
    fn syncNode(self: *SimulatedDisk, at: Stamp) void {
        const disks = self.disks;
        const index = at.node;
        const node = &self.nodes[index];
        switch (node.kind) {
            .free => unreachable,
            .file => {
                const length = @min(at.length, node.working_len);
                const old_blocks = blocksOf(node.durable_len);
                const new_blocks = blocksOf(length);
                const working_blocks = blocksOf(node.working_len);
                const working = self.table(index, .working);
                const durable = self.table(index, .durable);
                for (@min(new_blocks, old_blocks)..old_blocks) |block| {
                    // A block a crash mixed is made before its durable side goes.
                    self.compose(index, @intCast(block));
                    disks.unref(durable[block]);
                }
                if (new_blocks > old_blocks) @memset(durable[old_blocks..new_blocks], zero);
                // Each block written by then shared into the durable table: no bytes move.
                const dirty = self.mask(index, .dirty);
                const list = self.table(index, .dirty_list);
                const stamps = self.table(index, .stamps);
                var kept: u32 = 0;
                for (list[0..node.dirty_count]) |block| {
                    const covered = stamps[block] <= at.operation;
                    if (covered and block < new_blocks and durable[block] != working[block]) {
                        disks.ref(working[block]);
                        disks.unref(durable[block]);
                        durable[block] = working[block];
                    }
                    // Bytes the file holds past the durable length are still only written.
                    if (covered and (block < new_blocks or block >= working_blocks)) {
                        dirty[block] = 0;
                        continue;
                    }
                    list[kept] = block;
                    kept += 1;
                }
                node.dirty_count = kept;
                node.durable_len = length;
                // The block the length ends in holds nothing past it, and what the file holds there
                // is written and not durable.
                const tail = length % block_bytes;
                if (tail != 0) {
                    const last = new_blocks - 1;
                    self.compose(index, last);
                    const block = durable[last];
                    if (block != zero and !std.mem.allEqual(u8, disks.blocks[block][@intCast(tail)..], 0)) {
                        const cut = disks.takeBlock();
                        @memcpy(disks.blocks[cut][0..@intCast(tail)], disks.blocks[block][0..@intCast(tail)]);
                        @memset(disks.blocks[cut][@intCast(tail)..], 0);
                        disks.unref(block);
                        durable[last] = cut;
                    }
                    if (length < node.working_len) {
                        const start = @as(u64, last) * block_bytes;
                        const end = @min(node.working_len, start + block_bytes);
                        const listed = dirty[last] != 0;
                        var sector = tail / sector_bytes;
                        while (sector * sector_bytes < end - start) : (sector += 1) dirty[last] |= @as(u8, 1) << @intCast(sector);
                        if (!listed) {
                            list[node.dirty_count] = last;
                            node.dirty_count += 1;
                            stamps[last] = @intCast(at.operation);
                        }
                    }
                }
            },
            .directory => {
                var kept: u32 = 0;
                for (self.changes[0..self.changes_count]) |*change| {
                    if (change.touches(index) and change.stamp <= at.operation) {
                        self.durable_names.apply(change);
                        continue;
                    }
                    self.changes[kept] = change.*;
                    kept += 1;
                }
                self.changes_count = kept;
                self.collect();
            },
        }
    }

    fn verifyAll(disks: *Disks) void {
        var counts: []u32 = disks.allocator.alloc(u32, disks.fresh) catch @panic("out of memory");
        defer disks.allocator.free(counts);
        @memset(counts, 0);
        for (disks.slots) |*self| {
            if (!self.taken) continue;
            assert(self.disks == disks);
            assert(self.footprint() <= disks.capacity_blocks);
            for (self.nodes, 0..) |node, at| {
                const index: u32 = @intCast(at);
                if (node.kind != .file) continue;
                const working = self.table(index, .working);
                const durable = self.table(index, .durable);
                const dirty = self.mask(index, .dirty);
                const pending = self.mask(index, .pending);
                var listed: usize = 0;
                for (dirty) |bits| listed += @intFromBool(bits != 0);
                assert(listed == node.dirty_count);
                for (self.table(index, .dirty_list)[0..node.dirty_count]) |block| {
                    assert(dirty[block] != 0);
                    assert(self.table(index, .stamps)[block] <= self.operations);
                }
                listed = 0;
                for (pending) |bits| listed += @intFromBool(bits != 0);
                for (self.table(index, .pending_list)[0..node.pending_count]) |block| listed -= @intFromBool(pending[block] != 0);
                assert(listed == 0);
                const working_blocks = blocksOf(node.working_len);
                const durable_blocks = blocksOf(node.durable_len);
                for (0..@min(working_blocks, durable_blocks)) |block| {
                    if (dirty[block] == 0 or pending[block] != 0) assert(working[block] == durable[block]);
                }
                for (working[0..working_blocks]) |block| if (block != zero) {
                    counts[block] += 1;
                };
                for (durable[0..durable_blocks]) |block| if (block != zero) {
                    counts[block] += 1;
                };
                for (self.table(index, .pending_list)[0..node.pending_count]) |block| if (pending[block] != 0 and self.table(index, .kept)[block] != zero) {
                    counts[self.table(index, .kept)[block]] += 1;
                };
                // Nothing past a file's length.
                for ([_]struct { []u32, u64 }{ .{ working, node.working_len }, .{ durable, node.durable_len } }) |pair| {
                    const tail = pair[1] % block_bytes;
                    const last = blocksOf(pair[1]);
                    if (tail == 0 or pair[0][last - 1] == zero) continue;
                    for (disks.blocks[pair[0][last - 1]][@intCast(tail)..]) |byte| assert(byte == 0);
                }
            }
        }
        for (counts, disks.refs[0..disks.fresh]) |count, refs| assert(count == refs);
        for (disks.free[0..disks.free_count]) |block| assert(disks.refs[block] == 0);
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
                if (self.nodes[node].kind != .directory) return error.NotDir;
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
                    if (self.nodes[existing].kind != .file) return error.IsDir;
                    if (options.truncate and self.nodes[existing].working_len != 0) {
                        if (!self.countOperation(.lengths)) return error.Unexpected;
                        self.setLength(existing, 0);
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
                if (std.mem.eql(u8, path, boot_id_path)) {
                    if (options.isWrite()) return error.AccessDenied;
                    return .{ .handle = try self.opened(boot_node), .flags = .{ .nonblocking = false } };
                }
                const node = try self.resolve(self.nodeOf(dir.handle), path);
                if (self.nodes[node].kind != .file and (options.isWrite() or !options.allow_directory)) return error.IsDir;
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
                var best: ?*const Name = null;
                for (self.names.slice()) |*name| {
                    if (name.parent != directory) continue;
                    if (after) |last| if (!std.mem.lessThan(u8, last, name.text.slice())) continue;
                    if (best == null or std.mem.lessThan(u8, name.text.slice(), best.?.text.slice())) best = name;
                }
                const found = best orelse {
                    reader.state = .finished;
                    return 0;
                };
                const text = found.text.slice();
                @memcpy(reader.buffer[0..text.len], text);
                reader.end = text.len;
                reader.index = 1;
                const node = &self.nodes[found.node];
                entries[0] = .{ .name = reader.buffer[0..text.len], .kind = if (node.kind == .directory) .directory else .file, .inode = node.serial + 1 };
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
                if (self.nodes[node].kind == .directory) return error.IsDir;
                try self.removeLink(at.parent, at.name);
            }

            fn dirDeleteDir(raw: ?*anyopaque, dir: Dir, path: []const u8) Dir.DeleteDirError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const at = try self.resolveParent(self.nodeOf(dir.handle), path);
                const node = self.lookup(at.parent, at.name) orelse return error.FileNotFound;
                if (self.nodes[node].kind != .directory) return error.NotDir;
                for (self.names.slice()) |name| if (name.parent == node) return error.DirNotEmpty;
                try self.removeLink(at.parent, at.name);
            }

            fn dirRename(raw: ?*anyopaque, from_dir: Dir, from_path: []const u8, to_dir: Dir, to_path: []const u8) Dir.RenameError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const from = try self.resolveParent(self.nodeOf(from_dir.handle), from_path);
                const to = try self.resolveParent(self.nodeOf(to_dir.handle), to_path);
                const node = self.lookup(from.parent, from.name) orelse return error.FileNotFound;
                if (self.lookup(to.parent, to.name) == node) return;
                const change: Change = .{ .kind = .rename, .from = from.parent, .from_text = try Text.of(from.name), .to = to.parent, .to_text = try Text.of(to.name) };
                if (!self.countOperation(.names)) return error.Unexpected;
                if (self.changes_count == changes_max) return error.NoSpaceLeft;
                self.names.apply(&change);
                self.record(change);
                self.collect();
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
                return self.nodes[self.nodeOf(file.handle)].working_len;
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
                if (self.nodes[index].kind != .file) return error.NotOpenForWriting;
                // One piece at a time: callers write the rest.
                const bytes = if (header.len != 0) header else for (data, 0..) |piece, at| {
                    if (piece.len != 0 and (at + 1 < data.len or splat != 0)) break piece;
                } else &.{};
                if (bytes.len == 0) return 0;
                if (!self.countOperation(.writes)) return error.InputOutput;
                const length = if (self.short_writes) @min(bytes.len, 1021) else bytes.len;
                const end = offset + length;
                if (!self.room(index, end)) return error.NoSpaceLeft;
                if (end > self.nodes[index].working_len) self.setLength(index, end);
                var at = offset;
                while (at < end) {
                    const block: u32 = @intCast(at / block_bytes);
                    const within: usize = @intCast(at % block_bytes);
                    const count: usize = @intCast(@min(end - at, block_bytes - within));
                    @memcpy(self.owned(index, block)[within..][0..count], bytes[@intCast(at - offset)..][0..count]);
                    at += count;
                }
                self.markDirty(index, offset, end);
                self.counted();
                return length;
            }

            fn fileReadPositional(raw: ?*anyopaque, file: File, data: []const []u8, offset: u64) File.ReadPositionalError!usize {
                const self = disk(raw);
                self.pass(self.read_gate, file, offset);
                self.lock();
                defer self.unlock();
                const index = self.nodeOf(file.handle);
                if (index == boot_node) return self.readBoot(data, offset);
                const node = &self.nodes[index];
                if (node.kind != .file) return error.IsDir;
                const length = node.working_len;
                const working = self.table(index, .working);
                var at = @min(offset, length);
                const begin = at;
                for (data) |bytes| {
                    var filled: usize = 0;
                    while (filled < bytes.len and at < length) {
                        const block: u32 = @intCast(at / block_bytes);
                        const within: usize = @intCast(at % block_bytes);
                        const count: usize = @intCast(@min(bytes.len - filled, length - at, block_bytes - within));
                        self.compose(index, block);
                        const out = bytes[filled..][0..count];
                        if (working[block] == zero) @memset(out, 0) else @memcpy(out, self.disks.blocks[working[block]][within..][0..count]);
                        filled += count;
                        at += count;
                    }
                    if (at == length) break;
                }
                return @intCast(at - begin);
            }

            fn fileSync(raw: ?*anyopaque, file: File) File.SyncError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const node = self.nodeOf(file.handle);
                if (!self.countOperation(if (self.nodes[node].kind == .directory) .directory_syncs else .syncs)) return error.InputOutput;
                const took = self.syncTimeOf(node);
                // A sync that waits covers everything written before it returns, and takes its time.
                self.syncNode(.{ .node = node, .operation = self.operations, .length = self.nodes[node].working_len });
                self.sleep(took);
                self.counted();
            }

            fn fileSetLength(raw: ?*anyopaque, file: File, length: u64) File.SetLengthError!void {
                const self = disk(raw);
                self.lock();
                defer self.unlock();
                const index = self.nodeOf(file.handle);
                if (self.nodes[index].kind != .file) return error.NonResizable;
                if (!self.countOperation(.lengths)) return error.InputOutput;
                if (!self.room(index, length)) return error.FileTooBig;
                self.setLength(index, length);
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
                self.opens[@intCast(file.handle - handle_base)].lock = .none;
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

    /// A name removed: none if the changes are all taken, which no error of an unlink says but
    /// a kernel short of what it needs.
    fn removeLink(self: *SimulatedDisk, parent: u32, name: []const u8) error{ SystemResources, Unexpected }!void {
        const text = Text.of(name) catch unreachable;
        if (!self.countOperation(.names)) return error.Unexpected;
        if (self.changes_count == changes_max) return error.SystemResources;
        self.record(.{ .kind = .unlink, .from = parent, .from_text = text });
        self.names.remove(parent, name);
        self.collect();
        self.counted();
    }

    fn statOf(self: *SimulatedDisk, index: u32) File.Stat {
        const node = &self.nodes[index];
        return .{
            .inode = node.serial + 1,
            .nlink = 1,
            .size = node.working_len,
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
            const name = for (self.names.slice()) |*name| {
                if (name.node == at) break name;
            } else return error.NameTooLong;
            const text = name.text.slice();
            if (end < text.len + 1) return error.NameTooLong;
            end -= text.len;
            @memcpy(buffer[end..][0..text.len], text);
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
        if (kind != .none) for (self.opens, 0..) |open, index| {
            if (index == mine or open.node != node or open.lock == .none) continue;
            if (kind == .exclusive or open.lock == .exclusive) return false;
        };
        self.opens[mine].lock = kind;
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
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .disks_max = 4 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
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
    const lost = disk.image(.{ .mode = .discard });
    defer lost.release();
    try testing.expectEqual(@as(u32, 0), lost.names.count);
    try (File{ .handle = std.posix.AT.FDCWD, .flags = .{ .nonblocking = false } }).sync(io);
    const again = try Dir.cwd().openDir(io, "world", .{});
    try (File{ .handle = again.handle, .flags = .{ .nonblocking = false } }).sync(io);
    again.close(io);
    disk.crash(.{ .mode = .discard });
    var buffer: [16]u8 = undefined;
    const reopened = try Dir.cwd().openFile(io, "world/synced", .{});
    defer reopened.close(io);
    try testing.expectEqualStrings("durable", buffer[0..try reopened.readPositionalAll(io, &buffer, 0)]);
    const other = try Dir.cwd().openFile(io, "world/unsynced", .{});
    defer other.close(io);
    try testing.expectEqualStrings("lost", buffer[0..try other.readPositionalAll(io, &buffer, 0)]);
}

test "a rename is durable with its directory, and a crash keeps renames in order" {
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .disks_max = 4 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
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
        const survived = disk.image(.{ .mode = .torn, .seed = seed });
        defer survived.release();
        var survived_vtable: std.Io.VTable = undefined;
        const after = testIo(survived, &survived_vtable);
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
    disk.crash(.{ .mode = .discard });
    try testing.expectEqual(@as(u32, 0), disk.names.count);
}

test "torn and alternating crashes keep sectors of what was written since the sync" {
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .disks_max = 4 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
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
            const bytes = try testing.allocator.alloc(u8, 2048);
            defer testing.allocator.free(bytes);
            try testing.expectEqual(bytes.len, try opened.readPositionalAll(after, bytes, 0));
            for (expected, 0..) |value, sector| try testing.expectEqual(value, bytes[sector * 512 + 1]);
        }
    };
    const alternating = disk.image(.{ .mode = .alternating });
    defer alternating.release();
    // The file's node is 1: even sectors with it are odd ones.
    try expect.sectors(alternating, &.{ 1, 2, 1, 2 });
    const torn = disk.image(.{ .mode = .torn_inverse });
    defer torn.release();
    try expect.sectors(torn, &.{ 2, 1, 2, 1 });
    const persist = disk.image(.{ .mode = .persist });
    defer persist.release();
    try expect.sectors(persist, &.{ 2, 2, 2, 2 });
}

test "a torn crash of a truncation keeps the durable bytes of every sector it does not keep" {
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .disks_max = 4 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
    const file = try Dir.cwd().createFile(io, "f", .{});
    try (File{ .handle = std.posix.AT.FDCWD, .flags = .{ .nonblocking = false } }).sync(io);
    try file.writePositionalAll(io, &@as([2048]u8, @splat(1)), 0);
    try file.sync(io);
    try file.setLength(io, 0);
    file.close(io);
    const torn = disk.image(.{ .mode = .torn });
    defer torn.release();
    var torn_vtable: std.Io.VTable = undefined;
    const after = testIo(torn, &torn_vtable);
    const opened = try Dir.cwd().openFile(after, "f", .{});
    defer opened.close(after);
    const bytes = try testing.allocator.alloc(u8, 2048);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(bytes.len, try opened.readPositionalAll(after, bytes, 0));
    // The file's node is 1: its odd sectors are kept, torn, the first half of each written. their first halves cut to zeros. The
    // even sectors are not kept and hold what was durable.
    for (0..4) |sector| {
        const kept = sector % 2 == 1;
        try testing.expectEqual(@as(u8, if (kept) 0 else 1), bytes[sector * 512 + 1]);
        try testing.expectEqual(@as(u8, 1), bytes[sector * 512 + 300]);
    }
}

test "a cut fails its operation and every one after it" {
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .disks_max = 4 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
    const file = try Dir.cwd().createFile(io, "f", .{});
    defer file.close(io);
    disk.cut = disk.operations + 2;
    try file.writePositionalAll(io, "one", 0);
    try testing.expectError(error.InputOutput, file.sync(io));
    try testing.expectError(error.InputOutput, file.writePositionalAll(io, "two", 0));
    try testing.expect(disk.failed);
}

test "a late sync keeps what was written before it was submitted, a block written since whole" {
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .disks_max = 2 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
    const file = try Dir.cwd().createFile(io, "f", .{ .read = true });
    try root_file.sync(io);
    try file.writePositionalAll(io, &@as([SimulatedDisk.block_bytes]u8, @splat(1)), 0);
    const stamp = disk.stamp(file.handle);
    // After it was submitted: a block of its own past its length, and the first block again.
    try file.writePositionalAll(io, &@as([SimulatedDisk.block_bytes]u8, @splat(2)), SimulatedDisk.block_bytes);
    try file.writePositionalAll(io, &@as([100]u8, @splat(3)), 0);
    try disk.syncAsOf(file.handle, stamp);
    try testing.expect(disk.opensAs(file.handle, stamp.node));
    file.close(io);
    try testing.expect(!disk.opensAs(file.handle, stamp.node));
    disks.verify();
    const kept = disk.image(.{ .mode = .discard });
    defer kept.release();
    var kept_vtable: std.Io.VTable = undefined;
    const after = testIo(kept, &kept_vtable);
    const opened = try Dir.cwd().openFile(after, "f", .{});
    defer opened.close(after);
    var bytes: [2 * SimulatedDisk.block_bytes]u8 = undefined;
    // Its length when the sync was submitted, the block written before and since as it is now.
    try testing.expectEqual(@as(usize, SimulatedDisk.block_bytes), try opened.readPositionalAll(after, &bytes, 0));
    try testing.expectEqual(@as(u8, 3), bytes[99]);
    try testing.expectEqual(@as(u8, 1), bytes[100]);
}

test "a late sync past which the file was cut and grown keeps nothing past its length" {
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .disks_max = 3 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
    const file = try Dir.cwd().createFile(io, "f", .{ .read = true });
    defer file.close(io);
    try root_file.sync(io);
    try file.writePositionalAll(io, &@as([SimulatedDisk.block_bytes]u8, @splat(1)), 0);
    try file.sync(io);
    try file.setLength(io, 100);
    const stamp = disk.stamp(file.handle);
    try file.writePositionalAll(io, &@as([100]u8, @splat(2)), 1000);
    try disk.syncAsOf(file.handle, stamp);
    disks.verify();
    // Durable to 100 bytes, what lies past them written and not durable: a crash keeping it all
    // has the file as it is.
    const discarded = disk.image(.{ .mode = .discard });
    defer discarded.release();
    try testing.expectEqual(@as(u64, 100), discarded.nodes[stamp.node].working_len);
    disks.verify();
    const persisted = disk.image(.{ .mode = .persist });
    defer persisted.release();
    try testing.expectEqual(@as(u64, 1100), persisted.nodes[stamp.node].working_len);
}

test "directories list their names in order while names are removed" {
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .disks_max = 4 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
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

const root_file: File = .{ .handle = std.posix.AT.FDCWD, .flags = .{ .nonblocking = false } };

test "a disk past its capacity refuses writes and lengths, as a full one does" {
    // Sixteen blocks: a file holds the larger of its working and durable tables.
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .capacity_bytes = 16 * SimulatedDisk.block_bytes, .disks_max = 2 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
    const a = try Dir.cwd().createFile(io, "a", .{});
    defer a.close(io);
    try a.writePositionalAll(io, &@as([15 * SimulatedDisk.block_bytes]u8, @splat(1)), 0);
    try a.sync(io);
    // Cut but not synced: its durable blocks are still held.
    try a.setLength(io, 0);
    const b = try Dir.cwd().createFile(io, "b", .{});
    defer b.close(io);
    try b.writePositionalAll(io, &@as([SimulatedDisk.block_bytes]u8, @splat(2)), 0);
    try testing.expectError(error.NoSpaceLeft, b.writePositionalAll(io, "x", SimulatedDisk.block_bytes));
    try testing.expectError(error.FileTooBig, b.setLength(io, SimulatedDisk.block_bytes + 1));
    // Shrinking needs no room, and the full disk's image holds what it does.
    try b.setLength(io, 100);
    const full = disk.image(.{ .mode = .torn, .seed = 3 });
    disks.verify();
    full.release();
    try a.sync(io);
    try b.writePositionalAll(io, &@as([15 * SimulatedDisk.block_bytes]u8, @splat(3)), SimulatedDisk.block_bytes);
    try testing.expectEqual(@as(u64, 16), disk.footprint());
    disks.verify();
}

test "nodes, changes, handles and names past their bounds fail as a kernel short of each does" {
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .capacity_bytes = 16 * SimulatedDisk.block_bytes, .disks_max = 1 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
    try testing.expectError(error.NameTooLong, Dir.cwd().createFile(io, &@as([SimulatedDisk.name_bytes_max + 1]u8, @splat('n')), .{}));
    // The root is a node: fifteen files fill the rest.
    var name: [2]u8 = undefined;
    for (1..SimulatedDisk.nodes_max) |index| {
        (try Dir.cwd().createFile(io, try std.fmt.bufPrint(&name, "{x}", .{index}), .{})).close(io);
    }
    try testing.expectError(error.NoSpaceLeft, Dir.cwd().createFile(io, "g", .{}));
    try testing.expectError(error.NoSpaceLeft, Dir.cwd().createDir(io, "g", .default_dir));
    try root_file.sync(io);
    // A node is free again once nothing names it, durably or not: its number is not reused.
    try Dir.cwd().deleteFile(io, "1");
    try testing.expectError(error.NoSpaceLeft, Dir.cwd().createFile(io, "g", .{}));
    try root_file.sync(io);
    const g = try Dir.cwd().createFile(io, "g", .{});
    try testing.expectEqual(@as(u64, SimulatedDisk.nodes_max + 1), (try g.stat(io)).inode);
    g.close(io);
    try root_file.sync(io);
    // Changes not yet durable fill up.
    for (0..SimulatedDisk.changes_max / 2) |_| {
        try Dir.cwd().rename("2", Dir.cwd(), "h", io);
        try Dir.cwd().rename("h", Dir.cwd(), "2", io);
    }
    try testing.expectError(error.NoSpaceLeft, Dir.cwd().rename("2", Dir.cwd(), "h", io));
    try testing.expectError(error.SystemResources, Dir.cwd().deleteFile(io, "2"));
    try root_file.sync(io);
    try Dir.cwd().rename("2", Dir.cwd(), "h", io);
    // Handles run out.
    var files: [SimulatedDisk.handles_max]File = undefined;
    for (&files) |*file| file.* = try Dir.cwd().openFile(io, "h", .{});
    try testing.expectError(error.ProcessFdQuotaExceeded, Dir.cwd().openFile(io, "h", .{}));
    for (files) |file| file.close(io);
    disks.verify();
}

test "an image makes the blocks a crash mixed only when something touches them" {
    const disks = try SimulatedDisk.Disks.init(testing.allocator, .{ .capacity_bytes = 16 * SimulatedDisk.block_bytes, .disks_max = 4 });
    defer disks.deinit();
    const disk = disks.disk();
    defer disk.release();
    var vtable: std.Io.VTable = undefined;
    const io = testIo(disk, &vtable);
    const file = try Dir.cwd().createFile(io, "f", .{});
    try root_file.sync(io);
    try file.writePositionalAll(io, &@as([4 * SimulatedDisk.block_bytes]u8, @splat(1)), 0);
    try file.sync(io);
    try file.writePositionalAll(io, &@as([4 * SimulatedDisk.block_bytes]u8, @splat(2)), 0);
    file.close(io);
    const node = disk.lookup(SimulatedDisk.root, "f").?;
    // Persist shares the whole blocks written, torn mixes every one of them.
    const persist = disk.image(.{ .mode = .persist });
    defer persist.release();
    try testing.expectEqual(@as(u32, 0), persist.nodes[node].pending_count);
    try testing.expectEqual(disk.table(node, .working)[0], persist.table(node, .durable)[0]);
    const torn = disk.image(.{ .mode = .torn });
    defer torn.release();
    try testing.expectEqual(@as(u32, 4), torn.nodes[node].pending_count);
    disks.verify();
    var torn_vtable: std.Io.VTable = undefined;
    const after = testIo(torn, &torn_vtable);
    const opened = try Dir.cwd().openFile(after, "f", .{});
    var bytes: [2]u8 = undefined;
    // The file's node is 1: its odd sectors are kept, torn, the first half of each written.
    try testing.expectEqual(@as(usize, 2), try opened.readPositionalAll(after, &bytes, 2 * SimulatedDisk.block_bytes + 767));
    try testing.expectEqualSlices(u8, &.{ 2, 1 }, &bytes);
    opened.close(after);
    const pending = torn.mask(node, .pending);
    try testing.expectEqualSlices(u8, &.{ 0xaa, 0xaa, 0, 0xaa }, pending[0..4]);
    disks.verify();
    // An image of the image makes the rest first, and releasing both gives every block back.
    const again = torn.image(.{ .mode = .discard });
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, pending[0..4]);
    again.release();
}
