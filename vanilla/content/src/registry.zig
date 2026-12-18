const std = @import("std");
const values = @import("content_values.zig");
const assert = std.debug.assert;

/// What a version of a registry is compiled from: its owner, the key of each of its sources, and
/// the key of each registry it follows. Versions of one key compile alike, so the build compiles
/// them and a server references what it compiled (`Configuration.compiled`). A source with no key,
/// or a leader on a version with none, leaves the version with none: it compiles.
pub const Key = u64;

/// A registry another follows: the follower's compile reads its data, so its key is part of the
/// follower's, and the follower is staged and compiled with it.
pub const Leader = struct {
    context: *anyopaque,
    vtable: *const VTable,
    pub const VTable = struct {
        /// The key of the version its data is now.
        key: *const fn (*anyopaque) ?Key,
        rank: *const fn (*anyopaque) u32,
        add: *const fn (*anyopaque, *Follower) void,
    };
};

/// A registry compiled from others' data, staged, committed and cancelled with them.
pub const Follower = struct {
    next: ?*Follower = null,
    context: *anyopaque,
    vtable: *const VTable,
    pub const VTable = struct {
        /// Staged with its leader, its compile left for the leader's commit.
        mark: *const fn (*anyopaque) void,
        /// What a stage left uncompiled at a rank compiled, in it and its followers. The highest
        /// rank among them.
        compile: *const fn (*anyopaque, u32) anyerror!u32,
        commit: *const fn (*anyopaque) anyerror!void,
        cancel: *const fn (*anyopaque) void,
        /// Ranked past a leader, and its own followers past it.
        raise: *const fn (*anyopaque, u32) void,
    };
};

pub fn Registry(comptime Owner: type) type {
    return struct {
        const Self = @This();
        const Definitions = Owner.Definitions;
        const Data = Owner.Data;
        /// A version the build compiled, by its key.
        pub const Compiled = struct { key: Key, data: Data };
        pub const Configuration = struct {
            prepared: ?*const Owner = null,
            definitions: Definitions = .{},
            /// The key of `definitions` when they are not empty: given by an owner whose
            /// definitions come from the game's data alone, so the build has them alike.
            key: ?Key = null,
            /// What the build compiled: a version of one of these keys takes its data and compiles
            /// nothing.
            compiled: []const Compiled = &.{},
            /// The build's own: each version it compiles is appended here and kept for good.
            recorded: ?*std.ArrayList(Compiled) = null,
        };
        /// The definitions an exclusion takes from. A registry with none of its own, which compiles
        /// what others hold, has nothing to exclude.
        const ExcludedField = if (@typeInfo(Definitions).@"struct".field_names.len == 0) enum { none } else std.meta.FieldEnum(Definitions);
        pub const Exclusion = struct {
            field: ExcludedField,
            name: []const u8,
            registry: []const u8 = "",
        };
        pub const Contribution = struct {
            definitions: Definitions,
            exclusions: []const Exclusion = &.{},
            /// Lives as long as the program, as generated definitions do: every version references it
            /// and none clones it. A contribution its caller frees after the stage is not static.
            static: bool = false,
            /// Given by whoever makes the same contribution in the build, from the game's data
            /// alone. One with nothing in it has a key of its own.
            key: ?Key = null,
        };
        const Excluded = struct { name: []const u8, registry: []const u8 };
        const ExcludedContext = struct {
            pub fn hash(_: @This(), key: Excluded) u64 {
                var value = std.hash.Wyhash.init(0);
                value.update(key.registry);
                value.update(&.{0});
                value.update(key.name);
                return value.final();
            }
            pub fn eql(_: @This(), a: Excluded, b: Excluded) bool {
                return std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.registry, b.registry);
            }
        };
        const Version = struct {
            backing: std.mem.Allocator,
            memory: std.heap.ArenaAllocator,
            sources: []const Contribution,
            data: Data,
            key: ?Key,
            users: std.atomic.Value(usize) = .init(1),
        };
        const Listener = struct {
            next: ?*Listener = null,
            context: *anyopaque,
            vtable: *const VTable,
            const VTable = struct { invoke: *const fn (*anyopaque) anyerror!void };
        };
        owner: *Owner,
        allocator: std.mem.Allocator,
        version: *Version,
        compiled: []const Compiled,
        recorded: ?*std.ArrayList(Compiled),
        /// What this one's compile reads besides its definitions, in the order it began to follow.
        leaders: std.ArrayList(Leader) = .empty,
        first: ?*Listener = null,
        last: ?*Listener = null,
        first_check: ?*Listener = null,
        last_check: ?*Listener = null,
        first_follower: ?*Follower = null,
        last_follower: ?*Follower = null,
        /// The published version, while a round is staged.
        before: *Version = undefined,
        holds: u32 = 0,
        round: u32 = 0,
        /// Above every registry this one follows: a commit compiles followers rank by rank, so
        /// each compiles once, after all it reads.
        rank: u32 = 0,
        staged: bool = false,
        /// Staged by a leader and not compiled since.
        dirty: bool = false,
        failed: bool = false,
        publishing: bool = false,

        /// Follows `leaders` before its first compile, which reads them.
        pub fn init(owner: *Owner, allocator: std.mem.Allocator, configuration: Configuration, leaders: []const Leader) !void {
            const self = &owner.registry;
            self.* = .{ .owner = owner, .allocator = allocator, .version = undefined, .compiled = configuration.compiled, .recorded = configuration.recorded };
            for (leaders) |followed| try self.follow(followed);
            if (configuration.prepared) |prepared| {
                assert(!prepared.registry.failed and !prepared.registry.staged);
                inline for (@typeInfo(Definitions).@"struct".field_names) |field| if (@field(configuration.definitions, field).len != 0) return error.PreparedRegistryCannotRegister;
                const previous = prepared.registry.version;
                const users = previous.users.fetchAdd(1, .monotonic);
                assert(users > 0 and users < std.math.maxInt(usize));
                self.version = previous;
                self.install(previous.data);
                return;
            }
            self.version = try self.build(null, .{ .definitions = configuration.definitions, .key = configuration.key }, false);
            self.install(self.version.data);
        }

        fn build(self: *Self, replace: ?usize, contribution: Contribution, initialized: bool) !*Version {
            const version = try self.allocator.create(Version);
            version.* = .{ .backing = self.allocator, .memory = .init(self.allocator), .sources = undefined, .data = undefined, .key = null };
            errdefer {
                version.memory.deinit();
                self.allocator.destroy(version);
            }
            const allocator = version.memory.allocator();
            const previous = if (initialized) self.version.sources else &.{};
            const sources = try allocator.alloc(Contribution, previous.len + @intFromBool(replace == null));
            for (previous, sources[0..previous.len], 0..) |source, *target, index| target.* = try own(allocator, if (replace == index) contribution else source);
            if (replace == null) sources[sources.len - 1] = try own(allocator, contribution);
            version.sources = sources;
            version.key = self.keyOf(sources);
            if (version.key) |key| for (self.compiled) |compiled| if (compiled.key == key) {
                version.data = compiled.data;
                return version;
            };
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            version.data = try self.owner.compile(allocator, scratch.allocator(), try combine(allocator, scratch.allocator(), sources));
            if (self.recorded) |recorded| if (version.key) |key| {
                const known = for (recorded.items) |compiled| {
                    if (compiled.key == key) break true;
                } else false;
                if (!known) {
                    try recorded.append(self.allocator, .{ .key = key, .data = version.data });
                    // Recorded data stays where the version keeps it.
                    _ = version.users.fetchAdd(1, .monotonic);
                }
            };
            return version;
        }

        /// The key of a version of these sources, read now: none if a source or a leader has none.
        fn keyOf(self: *const Self, sources: []const Contribution) ?Key {
            var hasher = std.hash.Wyhash.init(0);
            hasher.update(Owner.id);
            for (sources) |source| hashKey(&hasher, keyOfSource(source) orelse return null);
            for (self.leaders.items) |followed| hashKey(&hasher, followed.vtable.key(followed.context) orelse return null);
            return hasher.final();
        }

        fn keyOfSource(source: Contribution) ?Key {
            if (source.key) |key| return key;
            if (source.exclusions.len != 0) return null;
            inline for (@typeInfo(Definitions).@"struct".field_names) |field| if (@field(source.definitions, field).len != 0) return null;
            return 0;
        }

        fn hashKey(hasher: *std.hash.Wyhash, key: Key) void {
            var bytes: [8]u8 = undefined;
            std.mem.writeInt(Key, &bytes, key, .little);
            hasher.update(&bytes);
        }

        /// Every source's definitions in order, those an exclusion of a later source names left out.
        fn combine(allocator: std.mem.Allocator, temporary: std.mem.Allocator, sources: []const Contribution) !Definitions {
            var combined: Definitions = .{};
            const info = @typeInfo(Definitions).@"struct";
            inline for (info.field_names, info.field_types) |field, Field| {
                const T = @typeInfo(Field).pointer.child;
                var count: usize = 0;
                var filtered = false;
                for (sources) |source| {
                    count = try std.math.add(usize, count, @field(source.definitions, field).len);
                    for (source.exclusions) |exclusion| {
                        filtered = filtered or exclusion.field == @field(std.meta.FieldEnum(Definitions), field);
                    }
                }
                if (!filtered) {
                    const entries = try allocator.alloc(T, count);
                    var written: usize = 0;
                    for (sources) |source| {
                        const part = @field(source.definitions, field);
                        @memcpy(entries[written..][0..part.len], part);
                        written += part.len;
                    }
                    assert(written == entries.len);
                    @field(combined, field) = entries;
                } else {
                    var entries: std.ArrayList(T) = .empty;
                    var excluded: std.HashMapUnmanaged(Excluded, void, ExcludedContext, 80) = .empty;
                    var index = sources.len;
                    while (index > 0) {
                        index -= 1;
                        const source = sources[index];
                        const part = @field(source.definitions, field);
                        var at = part.len;
                        while (at > 0) {
                            at -= 1;
                            if (comptime @typeInfo(T) == .@"struct" and @hasField(T, "name")) {
                                const key: Excluded = .{ .name = part[at].name, .registry = if (@hasField(T, "registry")) part[at].registry else "" };
                                if (excluded.contains(key)) continue;
                            }
                            try entries.append(temporary, part[at]);
                        }
                        for (source.exclusions) |exclusion| {
                            if (exclusion.field != @field(std.meta.FieldEnum(Definitions), field)) continue;
                            assert(comptime @typeInfo(T) == .@"struct" and @hasField(T, "name"));
                            try excluded.put(temporary, .{ .name = exclusion.name, .registry = exclusion.registry }, {});
                        }
                    }
                    std.mem.reverse(T, entries.items);
                    @field(combined, field) = try allocator.dupe(T, entries.items);
                }
            }
            return combined;
        }

        /// A contribution as a version keeps it: referenced if static, else cloned into its memory.
        fn own(allocator: std.mem.Allocator, contribution: Contribution) !Contribution {
            if (contribution.static) return contribution;
            return values.clone(allocator, contribution, 0);
        }

        fn install(self: *Self, data: Data) void {
            inline for (@typeInfo(Data).@"struct".field_names) |field| @field(self.owner, field) = @field(data, field);
        }

        pub const Source = struct {
            registry: *Self,
            index: usize,
            pub fn replace(self: Source, definitions: Definitions) !void {
                var change = try self.registry.stage(self, definitions);
                try change.commit();
            }
        };
        pub const Change = struct {
            registry: *Self,
            round: u32,
            source: Source,
            finished: bool = false,

            /// Cancels the whole round this change is part of, and those of its followers. A
            /// change in a round already cancelled has nothing left to undo.
            pub fn cancel(self: *Change) void {
                if (self.finished) return;
                self.finished = true;
                if (self.registry.staged and self.registry.round == self.round) self.registry.cancelRound();
            }

            /// Compiles the followers its round's stages left, each once from all that is staged,
            /// then commits. A follower's failure cancels the round, as a stage's does.
            pub fn commit(self: *Change) !void {
                assert(!self.finished and self.registry.staged and self.registry.round == self.round);
                self.registry.compileFollowers() catch |err| {
                    self.registry.cancelRound();
                    return err;
                };
                self.finished = true;
                try self.registry.commitHold();
            }
        };

        pub fn stage(self: *Self, source: ?Source, definitions: Definitions) !Change {
            return self.stageExcluded(source, definitions, &.{});
        }

        pub fn stageExcluded(self: *Self, source: ?Source, definitions: Definitions, exclusions: []const Exclusion) !Change {
            return self.stageContribution(source, .{ .definitions = definitions, .exclusions = exclusions });
        }

        pub fn stageContribution(self: *Self, source: ?Source, contribution: Contribution) !Change {
            if (source) |handle| assert(handle.registry == self and handle.index < self.version.sources.len);
            const index = if (source) |handle| handle.index else self.version.sources.len;
            try self.hold(if (source) |_| index else null, contribution);
            return .{ .registry = self, .round = self.round, .source = .{ .registry = self, .index = index } };
        }

        /// Stages a version and holds it until a commit for each stage. A registry staged again
        /// before its round is committed, by a source, compiles once more from what is staged,
        /// and the round publishes at its last commit. Its followers are staged uncompiled: they
        /// compile at the commit. A failure cancels the round.
        fn hold(self: *Self, replace: ?usize, contribution: Contribution) !void {
            assert(!self.publishing and !self.failed);
            const first = !self.staged;
            const next = self.build(replace, contribution, true) catch |err| {
                if (!first) self.cancelRound();
                return err;
            };
            self.begin();
            self.replaceStaged(next);
            self.holds += 1;
            self.markFollowers();
        }

        /// The round begins, its version until now kept to go back to.
        fn begin(self: *Self) void {
            if (self.staged) return;
            self.before = self.version;
            self.round +%= 1;
            self.staged = true;
        }

        /// A version built in this round in place of the one staged, which only the round held.
        fn replaceStaged(self: *Self, next: *Version) void {
            assert(self.staged and next != self.before);
            if (self.version != self.before) release(self.version);
            self.version = next;
            self.install(next.data);
        }

        /// Staged as a follower: held until its leader commits, compiled before that.
        fn mark(self: *Self) void {
            assert(!self.publishing and !self.failed);
            self.begin();
            self.dirty = true;
            self.holds += 1;
            self.markFollowers();
        }

        fn markFollowers(self: *Self) void {
            var follower = self.first_follower;
            while (follower) |entry| : (follower = entry.next) entry.vtable.mark(entry.context);
        }

        /// Every follower a stage left uncompiled compiled, rank by rank, so each reads leaders
        /// already compiled and compiles once however many leaders staged it.
        fn compileFollowers(self: *Self) !void {
            var rank = self.rank + 1;
            while (true) : (rank += 1) {
                var highest = self.rank;
                var follower = self.first_follower;
                while (follower) |entry| : (follower = entry.next) highest = @max(highest, try entry.vtable.compile(entry.context, rank));
                if (highest <= rank) return;
            }
        }

        /// This one compiled if a stage left it and its rank is `rank`, and its followers looked
        /// at. The highest rank among them.
        fn compileRank(self: *Self, rank: u32) !u32 {
            if (self.rank == rank and self.dirty) {
                assert(self.staged);
                const next = try self.build(0, self.version.sources[0], true);
                self.replaceStaged(next);
                self.dirty = false;
            }
            var highest = self.rank;
            var follower = self.first_follower;
            while (follower) |entry| : (follower = entry.next) highest = @max(highest, try entry.vtable.compile(entry.context, rank));
            return highest;
        }

        fn raise(self: *Self, rank: u32) void {
            if (self.rank >= rank) return;
            self.rank = rank;
            var follower = self.first_follower;
            while (follower) |entry| : (follower = entry.next) entry.vtable.raise(entry.context, rank + 1);
        }

        fn commitHold(self: *Self) !void {
            assert(self.staged and self.holds > 0 and !self.failed and !self.publishing and !self.dirty);
            errdefer self.failed = true;
            self.holds -= 1;
            if (self.holds == 0) {
                self.staged = false;
                self.publishing = true;
                defer self.publishing = false;
                var listener = self.first;
                while (listener) |entry| : (listener = entry.next) try entry.vtable.invoke(entry.context);
                release(self.before);
            }
            var follower = self.first_follower;
            while (follower) |entry| : (follower = entry.next) try entry.vtable.commit(entry.context);
        }

        fn cancelRound(self: *Self) void {
            if (!self.staged) return;
            assert(!self.publishing);
            if (self.version != self.before) release(self.version);
            self.version = self.before;
            self.install(self.before.data);
            self.staged = false;
            self.dirty = false;
            self.holds = 0;
            self.round +%= 1;
            var follower = self.first_follower;
            while (follower) |entry| : (follower = entry.next) entry.vtable.cancel(entry.context);
        }

        /// Initialization only. Definitions are owned and handler owners are borrowed.
        pub fn add(self: *Self, definitions: Definitions) !void {
            _ = try self.register(definitions);
        }
        pub fn register(self: *Self, definitions: Definitions) !Source {
            var change = try self.stage(null, definitions);
            try change.commit();
            return change.source;
        }
        pub fn refresh(self: *Self) !void {
            if (self.staged) return;
            var change = try self.stageContribution(.{ .registry = self, .index = 0 }, self.version.sources[0]);
            try change.commit();
        }
        pub fn contributions(self: *const Self) []const Contribution {
            return self.version.sources;
        }

        pub fn onChange(self: *Self, owner: anytype, comptime callback: anytype) !void {
            try self.listen(owner, callback, false);
        }

        /// This one, for a registry whose compile reads its data.
        pub fn leader(self: *Self) Leader {
            const Adapter = struct {
                const vtable: Leader.VTable = .{ .key = key, .rank = rankOf, .add = addFollower };
                fn key(raw: *anyopaque) ?Key {
                    const registry: *Self = @ptrCast(@alignCast(raw));
                    return registry.version.key;
                }
                fn rankOf(raw: *anyopaque) u32 {
                    const registry: *Self = @ptrCast(@alignCast(raw));
                    return registry.rank;
                }
                fn addFollower(raw: *anyopaque, follower: *Follower) void {
                    const registry: *Self = @ptrCast(@alignCast(raw));
                    assert(!registry.staged and !registry.publishing and !registry.failed);
                    if (registry.last_follower) |previous| previous.next = follower else registry.first_follower = follower;
                    registry.last_follower = follower;
                }
            };
            return .{ .context = self, .vtable = &Adapter.vtable };
        }

        /// Follows a registry its compile reads: staged whenever it stages, and compiled once at
        /// the commit from all that is staged, so a failure there fails the commit and cancels the
        /// round. It commits and cancels with it. Its data is read as it is at each compile, so its
        /// key is part of this one's.
        pub fn follow(self: *Self, followed: Leader) !void {
            assert(!self.staged and !self.publishing and !self.failed);
            const Adapter = struct {
                const vtable: Follower.VTable = .{ .mark = markFollower, .compile = compileFollower, .commit = commitFollower, .cancel = cancelFollower, .raise = raiseFollower };
                fn markFollower(raw: *anyopaque) void {
                    const registry: *Self = @ptrCast(@alignCast(raw));
                    registry.mark();
                }
                fn compileFollower(raw: *anyopaque, rank: u32) !u32 {
                    const registry: *Self = @ptrCast(@alignCast(raw));
                    return registry.compileRank(rank);
                }
                fn commitFollower(raw: *anyopaque) !void {
                    const registry: *Self = @ptrCast(@alignCast(raw));
                    try registry.commitHold();
                }
                fn cancelFollower(raw: *anyopaque) void {
                    const registry: *Self = @ptrCast(@alignCast(raw));
                    registry.cancelRound();
                }
                fn raiseFollower(raw: *anyopaque, rank: u32) void {
                    const registry: *Self = @ptrCast(@alignCast(raw));
                    registry.raise(rank);
                }
            };
            try self.leaders.append(self.allocator, followed);
            const entry = try self.allocator.create(Follower);
            entry.* = .{ .context = self, .vtable = &Adapter.vtable };
            followed.vtable.add(followed.context, entry);
            self.raise(followed.vtable.rank(followed.context) + 1);
        }
        pub fn checkWith(self: *Self, owner: anytype, comptime callback: anytype) !void {
            try self.listen(owner, callback, true);
        }
        fn listen(self: *Self, owner: anytype, comptime callback: anytype, check: bool) !void {
            assert(!self.failed and !self.publishing);
            const Adapter = struct {
                const vtable: Listener.VTable = .{ .invoke = invoke };
                fn invoke(raw: *anyopaque) !void {
                    const typed: @TypeOf(owner) = @ptrCast(@alignCast(raw));
                    try callback(typed);
                }
            };
            const entry = try self.allocator.create(Listener);
            entry.* = .{ .context = owner, .vtable = &Adapter.vtable };
            const first = if (check) &self.first_check else &self.first;
            const last = if (check) &self.last_check else &self.last;
            if (last.*) |previous| previous.next = entry else first.* = entry;
            last.* = entry;
        }
        pub fn validate(self: *const Self) !void {
            assert(!self.failed and !self.staged and !self.publishing);
            var entry = self.first_check;
            while (entry) |check| : (entry = check.next) try check.vtable.invoke(check.context);
        }
        pub fn close(self: *Self) void {
            const users = self.version.users.fetchSub(1, .acq_rel);
            assert(users > 0);
        }
        fn release(version: *Version) void {
            const users = version.users.fetchSub(1, .acq_rel);
            assert(users > 0);
            if (users == 1) {
                version.memory.deinit();
                version.backing.destroy(version);
            }
        }
    };
}

const TestLeader = struct {
    pub const id = "test:leader";
    pub const Definitions = struct { values: []const u32 = &.{} };
    pub const Data = struct { sum: u32 };
    registry: Registry(TestLeader),
    sum: u32,
    compiles: u32 = 0,

    fn init(self: *TestLeader, allocator: std.mem.Allocator, configuration: Registry(TestLeader).Configuration) !void {
        self.compiles = 0;
        try Registry(TestLeader).init(self, allocator, configuration, &.{});
    }

    pub fn compile(self: *TestLeader, _: std.mem.Allocator, _: std.mem.Allocator, definitions: Definitions) !Data {
        self.compiles += 1;
        var sum: u32 = 0;
        for (definitions.values) |value| sum += value;
        return .{ .sum = sum };
    }
};

/// Follows two leaders, or one leader and a follower: what it reads, and how often it compiled.
const TestFollower = struct {
    pub const id = "test:follower";
    pub const Definitions = struct {};
    pub const Data = struct { total: u32 };
    registry: Registry(TestFollower),
    total: u32,
    reads: [2]*const u32,
    compiles: u32 = 0,

    fn init(self: *TestFollower, allocator: std.mem.Allocator, reads: [2]*const u32, leaders: []const Leader, configuration: Registry(TestFollower).Configuration) !void {
        self.reads = reads;
        self.compiles = 0;
        try Registry(TestFollower).init(self, allocator, configuration, leaders);
    }

    pub fn compile(self: *TestFollower, _: std.mem.Allocator, _: std.mem.Allocator, _: Definitions) !Data {
        self.compiles += 1;
        const total = self.reads[0].* + self.reads[1].*;
        if (total > 100) return error.TestTotalTooLarge;
        return .{ .total = total };
    }
};

test "followers compile once a commit, after what they follow, and a failure cancels the round" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var first: TestLeader = undefined;
    var second: TestLeader = undefined;
    try first.init(allocator, .{ .definitions = .{ .values = &.{1} } });
    try second.init(allocator, .{ .definitions = .{ .values = &.{2} } });
    // Follows both leaders. The book follows the first leader and the follower, so it ranks past both.
    var follower: TestFollower = undefined;
    try follower.init(allocator, .{ &first.sum, &second.sum }, &.{ first.registry.leader(), second.registry.leader() }, .{});
    var book: TestFollower = undefined;
    try book.init(allocator, .{ &first.sum, &follower.total }, &.{ first.registry.leader(), follower.registry.leader() }, .{});
    try std.testing.expectEqual(1, follower.registry.rank);
    try std.testing.expectEqual(2, book.registry.rank);
    try std.testing.expectEqual(3, follower.total);

    // Both leaders staged, then committed: each follower compiles once, the book after the follower.
    var one = try first.registry.stage(null, .{ .values = &.{10} });
    var two = try second.registry.stage(null, .{ .values = &.{20} });
    try std.testing.expectEqual(1, follower.compiles);
    try std.testing.expectEqual(1, book.compiles);
    try one.commit();
    try two.commit();
    try std.testing.expectEqual(2, follower.compiles);
    try std.testing.expectEqual(2, book.compiles);
    try std.testing.expectEqual(33, follower.total);
    try std.testing.expectEqual(11 + 33, book.total);
    try std.testing.expect(!follower.registry.staged and !book.registry.staged);

    // A follower refusing what is staged refuses the commit: every registry is as it was.
    var refused = try first.registry.stage(null, .{ .values = &.{90} });
    try std.testing.expectError(error.TestTotalTooLarge, refused.commit());
    refused.cancel();
    try std.testing.expectEqual(11, first.sum);
    try std.testing.expectEqual(33, follower.total);
    try std.testing.expectEqual(44, book.total);
    try std.testing.expect(!first.registry.staged and !follower.registry.staged and !book.registry.staged);
    try std.testing.expect(!follower.registry.dirty and !book.registry.dirty);

    // The next round goes through.
    try first.registry.add(.{ .values = &.{5} });
    try std.testing.expectEqual(38, follower.total);
    try std.testing.expectEqual(16 + 38, book.total);
}

test "a static contribution is referenced by every version, a transient one cloned before its caller frees it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var leader: TestLeader = undefined;
    try leader.init(arena.allocator(), .{});
    const constant = [_]u32{ 3, 4 };
    var change = try leader.registry.stageContribution(null, .{ .definitions = .{ .values = &constant }, .static = true });
    try change.commit();
    const transient = try std.testing.allocator.dupe(u32, &.{5});
    const freed = transient.ptr;
    try leader.registry.add(.{ .values = transient });
    @memset(transient, 0);
    std.testing.allocator.free(transient);
    // Each later version is built again from every source: the static one stays referenced.
    try leader.registry.add(.{ .values = &.{1} });
    try leader.registry.refresh();
    const sources = leader.registry.contributions();
    try std.testing.expectEqual(4, sources.len);
    try std.testing.expect(sources[1].static and sources[1].definitions.values.ptr == &constant);
    try std.testing.expect(!sources[2].static and sources[2].definitions.values.ptr != freed);
    try std.testing.expectEqualSlices(u32, &.{5}, sources[2].definitions.values);
    try std.testing.expectEqual(3 + 4 + 5 + 1, leader.sum);
}

test "what the build compiled is taken by the key of what it was compiled from, and nothing else" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const keyed = [_]u32{ 3, 4 };
    // The build: every version with a key recorded, as the generator runs it.
    var leader_built: std.ArrayList(Registry(TestLeader).Compiled) = .empty;
    var follower_built: std.ArrayList(Registry(TestFollower).Compiled) = .empty;
    {
        var leader: TestLeader = undefined;
        try leader.init(allocator, .{ .recorded = &leader_built });
        var follower: TestFollower = undefined;
        try follower.init(allocator, .{ &leader.sum, &leader.sum }, &.{leader.registry.leader()}, .{ .recorded = &follower_built });
        var change = try leader.registry.stageContribution(null, .{ .definitions = .{ .values = &keyed }, .static = true, .key = 7 });
        try change.commit();
        try std.testing.expectEqual(14, follower.total);
    }
    try std.testing.expectEqual(2, leader_built.items.len);
    try std.testing.expectEqual(2, follower_built.items.len);

    // A server: the same versions compile nothing, and take what the build compiled.
    var leader: TestLeader = undefined;
    try leader.init(allocator, .{ .compiled = leader_built.items });
    var follower: TestFollower = undefined;
    try follower.init(allocator, .{ &leader.sum, &leader.sum }, &.{leader.registry.leader()}, .{ .compiled = follower_built.items });
    var change = try leader.registry.stageContribution(null, .{ .definitions = .{ .values = &keyed }, .static = true, .key = 7 });
    try change.commit();
    try std.testing.expectEqual(0, leader.compiles);
    try std.testing.expectEqual(0, follower.compiles);
    try std.testing.expectEqual(7, leader.sum);
    try std.testing.expectEqual(14, follower.total);

    // A source without a key compiles, and so does every follower of it.
    try leader.registry.add(.{ .values = &.{1} });
    try std.testing.expectEqual(1, leader.compiles);
    try std.testing.expectEqual(1, follower.compiles);
    try std.testing.expectEqual(16, follower.total);
}
