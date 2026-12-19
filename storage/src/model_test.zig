//! The storage model: pages, roots, leases, commits and the WAL's maintenance against what each
//! space holds as of each commit. Capacities are drawn small, so writes run out of WAL and page
//! room and leases out of cache, and power is lost at any write or sync of a window of work. The
//! disk's faults are drawn as every fuzzer draws them: a sync completes polls after it is asked
//! for, while commits go on, so a commit is durable when the store says so and must survive any
//! power lost after.
const std = @import("std");
const storage = @import("storage");
const SimulatedDisk = storage.system.SimulatedDisk;
const model = storage.system.model;

const spaces_max = 4;
const slots_max = 5;
const commits_max = 12;
const leases_max = 4;
const reads_max = 6;
const names = [spaces_max][]const u8{ "s0", "s1", "s2", "s3" };

/// Bytes that differ from their neighbours, so a page shifted or cut short reads differently.
const noise: [storage.page_size + 256]u8 = blk: {
    @setEvalBranchQuota(20_000);
    var bytes: [storage.page_size + 256]u8 = undefined;
    var state: u32 = 0x9e3779b9;
    for (&bytes) |*value| {
        state = state *% 1_103_515_245 +% 12_345;
        value.* = @truncate(state >> 16);
    }
    break :blk bytes;
};

/// A page's bytes: `length` bytes of noise from `fill` on, then zeros. A page never written is all zero.
const Content = struct {
    fill: u8 = 0,
    length: u16 = 0,

    fn byte(self: Content, index: usize) u8 {
        return if (index < self.length) noise[self.fill + index] else 0;
    }

    fn render(self: Content, page: *storage.Page) void {
        @memcpy(page[0..self.length], noise[self.fill..][0..self.length]);
        @memset(page[self.length..], 0);
    }
};

const Slot = struct { id: storage.PageId, content: Content };
const Space = struct { slots: [slots_max]?Slot = @splat(null), root: ?usize = null };
/// The last space lives in a scope, whose page holds its root and a tick of its own.
const State = struct { spaces: [spaces_max]Space = @splat(.{}), scope_tick: ?u64 = null };
/// `id` is the store's, of a commit not yet known durable, none for one it never answered.
const Commit = struct { tick: u64, state: State, id: storage.CommitId = @enumFromInt(std.math.maxInt(u64)) };
const Lease = struct { lease: storage.PageLease, content: Content };

const Storage = struct {
    environment: model.Environment,
    options: storage.Store.Options,
    resources: *storage.Resources,
    memory: storage.system.Memory,
    store: storage.Store,
    spaces: [spaces_max]storage.Space,
    directory: storage.Space = undefined,
    scope: storage.Scope = undefined,
    open: bool = false,
    current: State = .{},
    /// The last commit known durable, and those after it that may or may not have reached disk.
    durable: Commit = .{ .tick = 0, .state = .{} },
    commits: [commits_max]Commit = undefined,
    commits_count: usize = 0,
    leases: [leases_max]Lease = undefined,
    leases_count: usize = 0,
    pages: [reads_max]storage.Page = undefined,
    expected: storage.Page = undefined,

    fn driven(self: *Storage) model.Model {
        return .{ .name = "storage", .context = self, .begin = begin, .step = step, .check = check, .end = end };
    }

    fn of(context: *anyopaque) *Storage {
        return @ptrCast(@alignCast(context));
    }

    fn begin(context: *anyopaque, environment: model.Environment, source: *model.Source) !void {
        const self = of(context);
        const resources = try storage.Resources.init(std.testing.allocator, environment.io, .{
            .cache_pages = source.pick(usize, &.{ 1, 2, 3, 8 }),
            .io_mode = .standard,
            .simulated = environment.disk,
        });
        errdefer resources.deinit();
        self.* = .{
            .environment = environment,
            .resources = resources,
            .options = .{
                .path = environment.path,
                .io_mode = .standard,
                .resources = resources,
                .maximum_wal_pages = source.pick(u32, &.{ 32, 48, 96, 160 }),
                .maximum_pages = source.pick(u64, &.{ 40, 1 << 32 }),
                .checkpoint_bytes = source.pick(u64, &.{ 64, 64 * 1024 }),
            },
            .memory = undefined,
            .store = undefined,
            .spaces = undefined,
        };
        try self.reopen(self.options, environment.io);
        // The scope's page is made and saved once, before anything else.
        try self.store.waitDurable(try self.store.commit(0));
        self.durable.state = self.current;
    }

    fn end(context: *anyopaque) void {
        const self = of(context);
        if (self.open) self.close();
        self.resources.deinit();
    }

    /// Opens the store and finds which commit it holds: the last durable one or one after it.
    fn reopen(self: *Storage, options: storage.Store.Options, io: std.Io) !void {
        if (self.open) self.close();
        self.memory = .init(std.testing.allocator, io);
        self.store = storage.Store.init(self.memory.allocator("storage"), io, options) catch |err| {
            self.memory.deinit();
            return err;
        };
        // Nothing is allocated after opening: commits, recovery and maintenance reuse what is.
        self.memory.seal();
        self.open = true;
        const tick = self.store.lastTick();
        if (tick != self.durable.tick) {
            const found = for (self.commits[0..self.commits_count]) |commit| {
                if (commit.tick == tick) break commit;
            } else {
                std.debug.print("storage reopened at tick {d}, durable {d}, {d} commits after\n", .{ tick, self.durable.tick, self.commits_count });
                return error.LostDurableCommit;
            };
            self.durable = found;
        }
        self.commits_count = 0;
        self.current = self.durable.state;
        for (self.spaces[0 .. spaces_max - 1], names[0 .. spaces_max - 1]) |*space, name| space.* = try self.store.openSpace(name);
        self.directory = try self.store.openSpace("scopes");
        const root = try self.directory.getRoot();
        if ((root == null) != (self.current.scope_tick == null)) return error.ScopeDiffers;
        if (root) |id| {
            self.scope = try storage.Scope.open(self.directory, id);
        } else {
            self.scope = try storage.Scope.create(self.directory);
            try self.directory.setRoot(self.scope.page);
            self.current.scope_tick = 0;
        }
        self.spaces[spaces_max - 1] = try self.scope.transaction().openSpace(names[spaces_max - 1]);
    }

    fn close(self: *Storage) void {
        self.releaseLeases();
        self.store.deinit();
        self.memory.deinit();
        self.open = false;
    }

    fn releaseLeases(self: *Storage) void {
        for (self.leases[0..self.leases_count]) |lease| lease.lease.release();
        self.leases_count = 0;
    }

    fn leased(self: *const Storage, id: storage.PageId) bool {
        for (self.leases[0..self.leases_count]) |lease| if (lease.lease.content().page == id) return true;
        return false;
    }

    fn lastTick(self: *const Storage) u64 {
        return if (self.commits_count == 0) self.durable.tick else self.commits[self.commits_count - 1].tick;
    }

    const Operation = enum { write, free, root, churn, read, borrow, release, commit, durable, maintenance, settle, tick, reopen, outside, crash };
    const weights = [_]struct { Operation, u8 }{
        .{ .write, 24 }, .{ .free, 7 },     .{ .root, 6 },        .{ .churn, 5 },   .{ .read, 12 },    .{ .borrow, 6 },  .{ .release, 6 },
        .{ .commit, 12 }, .{ .durable, 4 }, .{ .maintenance, 12 }, .{ .settle, 2 }, .{ .tick, 3 }, .{ .reopen, 3 }, .{ .outside, 1 }, .{ .crash, 2 },
    };

    fn draw(source: *model.Source, comptime window: bool) Operation {
        var total: u64 = 0;
        for (weights) |weight| total += if (window and !windowed(weight[0])) 0 else weight[1];
        var at = source.below(total);
        for (weights) |weight| {
            if (window and !windowed(weight[0])) continue;
            if (at < weight[1]) return weight[0];
            at -= weight[1];
        }
        unreachable;
    }

    /// What runs while power may be lost: work that writes, syncs or reads, and no reopening.
    fn windowed(operation: Operation) bool {
        return switch (operation) {
            .borrow, .release, .reopen, .outside, .crash => false,
            else => true,
        };
    }

    fn step(context: *anyopaque, source: *model.Source, note: *model.Note) !model.Outcome {
        const self = of(context);
        const operation = draw(source, false);
        note.print("{t}", .{operation});
        switch (operation) {
            .reopen => {
                var options = self.options;
                if (source.chance(30)) {
                    options.maximum_wal_pages = storage.batch_size;
                    options.maximum_pages = source.pick(u64, &.{ 3, 8, self.options.maximum_pages });
                    note.print(" smaller wal={d} pages={d}", .{ options.maximum_wal_pages, options.maximum_pages });
                }
                self.reopen(options, self.environment.io) catch |err| switch (err) {
                    // A smaller limit than the store holds refuses to open, and truncates nothing.
                    error.NoSpace => {
                        try self.reopen(self.options, self.environment.io);
                        return .exhausted;
                    },
                    else => return err,
                };
                return .done;
            },
            .outside => return self.outside(source, note),
            .crash => return self.crash(source, note),
            .borrow => return self.borrow(source, note),
            else => {
                self.apply(operation, source, note) catch |err| switch (err) {
                    // The store refuses the transaction: it reopens at a commit it made.
                    error.NoSpace => {
                        note.print(" no space", .{});
                        // Nothing of a refused transaction is committed.
                        if (source.chance(50)) {
                            if (self.store.commit(self.lastTick() + 1)) |_| return error.CommittedRefused else |failure| if (failure != error.FailedTransaction) return failure;
                        }
                        try self.reopen(self.options, self.environment.io);
                        return .exhausted;
                    },
                    else => return err,
                };
                self.observe();
                return .done;
            },
        }
    }

    fn apply(self: *Storage, operation: Operation, source: *model.Source, note: *model.Note) !void {
        switch (operation) {
            .write => {
                const index = source.below(spaces_max);
                const space = &self.current.spaces[index];
                var writes: [4]storage.Write = undefined;
                const count = 1 + source.below(writes.len);
                note.print(" space={d}", .{index});
                var written: usize = 0;
                for (0..count) |_| {
                    const slot = source.below(slots_max);
                    if (space.slots[slot] == null) {
                        var ids: [1]storage.PageId = undefined;
                        try self.spaces[index].allocatePages(&ids);
                        space.slots[slot] = .{ .id = ids[0], .content = .{} };
                        // A page allocated and never written reads as zeros, whatever it held before.
                        if (source.chance(20)) {
                            note.print(" {d}:zero", .{slot});
                            continue;
                        }
                    }
                    const page = &self.pages[written];
                    const length: u16 = @intCast(if (source.chance(60)) storage.page_size else source.below(storage.page_size + 1));
                    const content: Content = .{ .fill = @intCast(source.below(256)), .length = length };
                    content.render(page);
                    writes[written] = .{ .id = space.slots[slot].?.id, .source = page[0..length] };
                    written += 1;
                    space.slots[slot].?.content = content;
                    note.print(" {d}:{d}/{d}", .{ slot, content.fill, length });
                }
                try self.spaces[index].writePages(writes[0..written]);
            },
            .free => {
                const index = source.below(spaces_max);
                const space = &self.current.spaces[index];
                const slot = source.below(slots_max);
                note.print(" space={d} slot={d}", .{ index, slot });
                const page = space.slots[slot] orelse return;
                if (self.leased(page.id)) return;
                if (space.root == slot) {
                    try self.spaces[index].setRoot(null);
                    space.root = null;
                }
                try self.spaces[index].freePages(&.{page.id});
                space.slots[slot] = null;
            },
            .root => {
                const index = source.below(spaces_max);
                const space = &self.current.spaces[index];
                const slot = source.below(slots_max + 1);
                const root: ?usize = if (slot < slots_max and space.slots[slot] != null) slot else null;
                note.print(" space={d} root={?d}", .{ index, root });
                try self.spaces[index].setRoot(if (root) |at| space.slots[at].?.id else null);
                space.root = root;
            },
            .churn => {
                // Pages that come and go in one transaction: room in the WAL and the file, and reuse.
                const index = source.below(spaces_max);
                var ids: [storage.batch_size]storage.PageId = undefined;
                var writes: [storage.batch_size]storage.Write = undefined;
                const count = 1 + source.below(ids.len);
                note.print(" space={d} pages={d}", .{ index, count });
                try self.spaces[index].allocatePages(ids[0..count]);
                for (writes[0..count], ids[0..count]) |*write, id| write.* = .{ .id = id, .source = &self.expected };
                @memset(&self.expected, 0xc5);
                if (source.chance(70)) try self.spaces[index].writePages(writes[0..count]);
                try self.spaces[index].freePages(ids[0..count]);
            },
            .read => {
                var reads: [reads_max]storage.Read = undefined;
                var contents: [reads_max]Content = undefined;
                var count: usize = 0;
                const index = source.below(spaces_max);
                for (0..1 + source.below(reads_max)) |_| {
                    const page = self.current.spaces[index].slots[source.below(slots_max)] orelse continue;
                    const offset: u16 = @intCast(source.below(storage.page_size));
                    const length = if (source.chance(50)) storage.page_size - offset else source.below(storage.page_size - offset + 1);
                    reads[count] = .{
                        .id = page.id,
                        .destination = self.pages[count][0..length],
                        .offset = offset,
                        .cache = if (source.chance(25)) .stream else .retain,
                    };
                    contents[count] = page.content;
                    note.print(" {d}@{d}+{d}", .{ @backingInt(page.id), offset, length });
                    count += 1;
                }
                if (count == 0) return;
                try self.spaces[index].readPages(reads[0..count]);
                for (reads[0..count], contents[0..count]) |read, content| {
                    content.render(&self.expected);
                    if (!std.mem.eql(u8, read.destination, self.expected[read.offset..][0..read.destination.len])) return error.ReadDiffers;
                }
            },
            .release => {
                if (self.leases_count == 0) return;
                const at = source.below(self.leases_count);
                self.leases[at].lease.release();
                self.leases[at] = self.leases[self.leases_count - 1];
                self.leases_count -= 1;
            },
            .commit => {
                const commit = try self.commitNext(note);
                if (source.chance(40)) {
                    note.print(" waited", .{});
                    try self.store.waitDurable(commit);
                    self.durable = self.commits[self.commits_count - 1];
                    self.commits_count = 0;
                } else if (source.chance(50)) {
                    // Asked for and not waited on, as a server does: commits go on while its sync
                    // is in flight.
                    note.print(" asked", .{});
                    try self.store.submitSync(commit);
                }
            },
            .durable => {
                try self.store.waitDurable(self.store.lastCommit());
                if (self.commits_count == 0) return;
                self.durable = self.commits[self.commits_count - 1];
                self.commits_count = 0;
            },
            .maintenance => {
                const budget: storage.MaintenanceBudget = .{
                    .index_entries = source.pick(usize, &.{ 1, 2, 8, 64 }),
                    .pages = source.pick(usize, &.{ 1, 2, 8, 32 }),
                };
                const polls = 1 + source.below(24);
                note.print(" polls={d} entries={d} pages={d}", .{ polls, budget.index_entries, budget.pages });
                for (0..polls) |_| _ = try self.store.pollMaintenance(budget);
            },
            .tick => {
                const tick = self.current.scope_tick.?;
                if (tick != 0 and source.chance(25)) {
                    if (self.scope.setTick(tick - 1)) |_| return error.TickWentBack else |err| if (err != error.InvalidArgument) return err;
                }
                const next = tick + source.below(3);
                note.print(" {d}", .{next});
                try self.scope.setTick(next);
                self.current.scope_tick = next;
            },
            .settle => try self.settle(),
            .borrow, .reopen, .outside, .crash => unreachable,
        }
    }

    /// The next commit, recorded before it is asked for: one that fails partway may still be on
    /// disk.
    fn commitNext(self: *Storage, note: *model.Note) !storage.CommitId {
        if (self.commits_count == commits_max) {
            try self.store.waitDurable(self.store.lastCommit());
            self.durable = self.commits[self.commits_count - 1];
            self.commits_count = 0;
        }
        const next = self.lastTick() + 1;
        self.commits[self.commits_count] = .{ .tick = next, .state = self.current };
        self.commits_count += 1;
        const commit = try self.store.commit(next);
        self.commits[self.commits_count - 1].id = commit;
        note.print(" tick={d}", .{next});
        return commit;
    }

    /// A commit asked durable, another made while its sync is in flight, and the store's word
    /// taken once the sync completed: what it says is durable then, power lost before the next
    /// sync must keep.
    fn inFlight(self: *Storage, note: *model.Note) !void {
        try self.store.submitSync(try self.commitNext(note));
        _ = try self.commitNext(note);
        for (0..SimulatedDisk.latency_max) |_| try self.store.progress();
        self.observe();
    }

    /// The store's own word: no power cut may lose a commit it says is durable, or one before it.
    fn observe(self: *Storage) void {
        var last: ?usize = null;
        for (self.commits[0..self.commits_count], 0..) |commit, at| {
            if (self.store.isDurable(commit.id)) last = at;
        }
        const at = last orelse return;
        self.durable = self.commits[at];
        std.mem.copyForwards(Commit, self.commits[0 .. self.commits_count - at - 1], self.commits[at + 1 .. self.commits_count]);
        self.commits_count -= at + 1;
    }

    /// Once every commit is durable, maintenance runs to its end in bounded polls: the copy to
    /// the database, the WAL's replacement and the reclaiming of what it no longer holds.
    fn settle(self: *Storage) !void {
        try self.store.waitDurable(self.store.lastCommit());
        if (self.commits_count != 0) self.durable = self.commits[self.commits_count - 1];
        self.commits_count = 0;
        const started = self.store.end;
        for (0..4096) |_| {
            if (try self.store.pollMaintenance(.{ .index_entries = 64, .pages = storage.batch_size }) != .idle) continue;
            // A WAL past its threshold, with nothing written since its last commit, is replaced by an empty one.
            if (self.store.dirty_count == 0 and started >= self.options.checkpoint_bytes and self.store.end != 64) return error.WalNotRecycled;
            return;
        }
        return error.MaintenanceDidNotSettle;
    }

    /// Leases keep the bytes they were given, whatever is written after. A full cache refuses
    /// the whole batch and admits none of it.
    fn borrow(self: *Storage, source: *model.Source, note: *model.Note) !model.Outcome {
        const index = source.below(spaces_max);
        var ids: [3]storage.PageId = undefined;
        var contents: [3]Content = undefined;
        var count: usize = 0;
        const first = source.below(slots_max);
        for (0..@min(1 + source.below(ids.len), leases_max - self.leases_count)) |at| {
            const page = self.current.spaces[index].slots[(first + at) % slots_max] orelse continue;
            ids[count] = page.id;
            contents[count] = page.content;
            note.print(" {d}", .{@backingInt(page.id)});
            count += 1;
        }
        var output: [3]storage.PageLease = undefined;
        self.spaces[index].borrowPages(ids[0..count], output[0..count]) catch |err| switch (err) {
            error.CachePinned => return .exhausted,
            else => return err,
        };
        for (output[0..count], contents[0..count]) |lease, content| {
            self.leases[self.leases_count] = .{ .lease = lease, .content = content };
            self.leases_count += 1;
        }
        return .done;
    }

    /// Another program commits to the store between two openings, with its own cache.
    fn outside(self: *Storage, source: *model.Source, note: *model.Note) !model.Outcome {
        try self.reopen(self.options, self.environment.io);
        self.close();
        var options = self.options;
        options.resources = null;
        const outcome: model.Outcome = outcome: {
            var other = try storage.Store.init(std.testing.allocator, self.environment.io, options);
            defer other.deinit();
            const index = source.below(spaces_max - 1);
            const slot = source.below(slots_max);
            const space = try other.openSpace(names[index]);
            const target = &self.current.spaces[index].slots[slot];
            if (target.* == null) {
                var ids: [1]storage.PageId = undefined;
                space.allocatePages(&ids) catch |err| break :outcome try full(err);
                target.* = .{ .id = ids[0], .content = .{} };
            }
            const content: Content = .{ .fill = @intCast(source.below(256)), .length = storage.page_size };
            content.render(&self.expected);
            space.writePages(&.{.{ .id = target.*.?.id, .source = &self.expected }}) catch |err| break :outcome try full(err);
            target.*.?.content = content;
            const next = self.durable.tick + 1;
            try other.waitDurable(try other.commit(next));
            self.durable = .{ .tick = next, .state = self.current };
            note.print(" space={d} slot={d} tick={d}", .{ index, slot, next });
            break :outcome .done;
        };
        try self.reopen(self.options, self.environment.io);
        return outcome;
    }

    /// Power is lost at a write, sync or change of names of a window of work, or just after it.
    /// The disk keeps what was synced and, as the drawn mode says, some of what was not.
    fn crash(self: *Storage, source: *model.Source, note: *model.Note) !model.Outcome {
        const disk = self.environment.disk;
        // Often opened afresh, so nothing is under way as power is lost, otherwise with what is: a
        // sync in flight, which a commit made since it was asked for may not wait on.
        const fresh = source.chance(50);
        if (fresh) try self.reopen(self.options, self.environment.io);
        const cut = 1 + source.below(400);
        const policy: SimulatedDisk.Crash = .{ .mode = self.environment.faults.mode(source.random()), .seed = source.below(1 << 32) };
        note.print(" fresh={} cut={d} mode={t} seed={d}:", .{ fresh, cut, policy.mode, policy.seed });
        disk.cut = disk.operations + cut;
        defer {
            disk.cut = std.math.maxInt(u64);
            disk.failed = false;
        }
        const whole = for (0..1 + source.below(12)) |at| {
            // Often a whole replacement first, so power is lost during or after one.
            const operation = if (at == 0 and source.chance(30)) .settle else draw(source, true);
            note.print(" {t}", .{operation});
            self.apply(operation, source, note) catch |err| switch (err) {
                error.IoFailure, error.FailedTransaction, error.NoSpace => break false,
                else => return err,
            };
            self.observe();
            if (disk.failed) break false;
        } else true;
        // Often power is lost just after the store's word on a sync that was in flight.
        if (whole and source.chance(30)) {
            note.print(" in_flight", .{});
            self.inFlight(note) catch |err| switch (err) {
                error.IoFailure, error.FailedTransaction, error.NoSpace => {},
                else => return err,
            };
        }
        self.close();
        disk.crash(policy);
        disk.cut = std.math.maxInt(u64);
        disk.failed = false;
        try self.reopen(self.options, self.environment.io);
        return .crashed;
    }

    fn check(context: *anyopaque) !void {
        const self = of(context);
        for (self.current.spaces, self.spaces, 0..) |space, handle, index| {
            const root = try handle.getRoot();
            const expected: ?storage.PageId = if (space.root) |slot| space.slots[slot].?.id else null;
            if (root != expected) {
                std.debug.print("space {d} root {?d}, expected {?d}\n", .{ index, if (root) |id| @backingInt(id) else null, if (expected) |id| @backingInt(id) else null });
                return error.RootDiffers;
            }
            for (space.slots) |slot| {
                const page = slot orelse continue;
                try handle.readPages(&.{.{ .id = page.id, .destination = &self.pages[0] }});
                page.content.render(&self.expected);
                if (!std.mem.eql(u8, &self.expected, &self.pages[0])) {
                    std.debug.print("space {d} page {d} differs, expected fill {d} length {d}\n", .{ index, @backingInt(page.id), page.content.fill, page.content.length });
                    return error.PageDiffers;
                }
            }
        }
        if (self.scope.tick != self.current.scope_tick.?) return error.TickDiffers;
        for (self.leases[0..self.leases_count]) |lease| {
            lease.content.render(&self.expected);
            if (!std.mem.eql(u8, &self.expected, lease.lease.bytes())) return error.LeaseChanged;
        }
    }
};

/// A full WAL or file refuses the other program's transaction, and it changes nothing.
fn full(err: anyerror) !model.Outcome {
    return if (err == error.NoSpace) .exhausted else err;
}

test "storage holds what each commit held through exhaustion, maintenance and power loss" {
    var state: Storage = undefined;
    try model.seeds(state.driven(), .{ .seeds = 24, .steps = 300 });
}

/// The fuzz target's body: fuzzer bytes drive the same model.
pub fn fuzz(environment: model.Environment, bytes: []const u8) !void {
    var state: Storage = undefined;
    try model.fuzz(state.driven(), environment, bytes);
}
