const std = @import("std");
const values = @import("content_values.zig");
const assert = std.debug.assert;

pub fn Registry(comptime Owner: type) type {
    return struct {
        const Self = @This();
        const Definitions = Owner.Definitions;
        const Data = Owner.Data;
        pub const Configuration = struct { prepared: ?*const Owner = null, definitions: Definitions = .{} };
        /// The definitions an exclusion takes from. A registry with none of its own, which compiles
        /// what others hold, has nothing to exclude.
        const ExcludedField = if (@typeInfo(Definitions).@"struct".field_names.len == 0) enum { none } else std.meta.FieldEnum(Definitions);
        pub const Exclusion = struct {
            field: ExcludedField,
            name: []const u8,
            registry: []const u8 = "",
        };
        pub const Contribution = struct { definitions: Definitions, exclusions: []const Exclusion = &.{} };
        const Key = struct { name: []const u8, registry: []const u8 };
        const KeyContext = struct {
            pub fn hash(_: @This(), key: Key) u64 {
                var value = std.hash.Wyhash.init(0);
                value.update(key.registry);
                value.update(&.{0});
                value.update(key.name);
                return value.final();
            }
            pub fn eql(_: @This(), a: Key, b: Key) bool {
                return std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.registry, b.registry);
            }
        };
        const Version = struct {
            backing: std.mem.Allocator,
            memory: std.heap.ArenaAllocator,
            definitions: Definitions,
            sources: []const Contribution,
            data: Data,
            users: std.atomic.Value(usize) = .init(1),
        };
        const Listener = struct {
            next: ?*Listener = null,
            context: *anyopaque,
            vtable: *const VTable,
            const VTable = struct { invoke: *const fn (*anyopaque) anyerror!void };
        };
        /// A registry compiled from this one's data, staged, committed and cancelled with it.
        const Follower = struct {
            next: ?*Follower = null,
            context: *anyopaque,
            vtable: *const VTable,
            const VTable = struct {
                stage: *const fn (*anyopaque) anyerror!void,
                commit: *const fn (*anyopaque) anyerror!void,
                cancel: *const fn (*anyopaque) void,
            };
        };
        owner: *Owner,
        allocator: std.mem.Allocator,
        version: *Version,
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
        staged: bool = false,
        failed: bool = false,
        publishing: bool = false,

        pub fn init(owner: *Owner, allocator: std.mem.Allocator, configuration: Configuration) !void {
            const self = &owner.registry;
            if (configuration.prepared) |prepared| {
                assert(!prepared.registry.failed and !prepared.registry.staged);
                inline for (@typeInfo(Definitions).@"struct".field_names) |field| if (@field(configuration.definitions, field).len != 0) return error.PreparedRegistryCannotRegister;
                const previous = prepared.registry.version;
                const users = previous.users.fetchAdd(1, .monotonic);
                assert(users > 0 and users < std.math.maxInt(usize));
                self.* = .{ .owner = owner, .allocator = allocator, .version = previous };
                self.install(previous.data);
                return;
            }
            self.* = .{ .owner = owner, .allocator = allocator, .version = undefined };
            self.version = try self.build(null, .{ .definitions = configuration.definitions }, false);
            self.install(self.version.data);
        }

        fn build(self: *Self, replace: ?usize, contribution: Contribution, initialized: bool) !*Version {
            const version = try self.allocator.create(Version);
            version.* = .{ .backing = self.allocator, .memory = .init(self.allocator), .definitions = undefined, .sources = undefined, .data = undefined };
            errdefer {
                version.memory.deinit();
                self.allocator.destroy(version);
            }
            const allocator = version.memory.allocator();
            const previous = if (initialized) self.version.sources else &.{};
            const sources = try allocator.alloc(Contribution, previous.len + @intFromBool(replace == null));
            for (previous, sources[0..previous.len], 0..) |source, *target, index| target.* = try values.clone(allocator, if (replace == index) contribution else source, 0);
            if (replace == null) sources[sources.len - 1] = try values.clone(allocator, contribution, 0);
            version.sources = sources;
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const temporary = scratch.allocator();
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
                    var excluded: std.HashMapUnmanaged(Key, void, KeyContext, 80) = .empty;
                    var index = sources.len;
                    while (index > 0) {
                        index -= 1;
                        const source = sources[index];
                        const part = @field(source.definitions, field);
                        var at = part.len;
                        while (at > 0) {
                            at -= 1;
                            if (comptime @typeInfo(T) == .@"struct" and @hasField(T, "name")) {
                                const key: Key = .{ .name = part[at].name, .registry = if (@hasField(T, "registry")) part[at].registry else "" };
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
            version.definitions = combined;
            version.data = try self.owner.compile(allocator, scratch.allocator(), combined);
            return version;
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

            pub fn commit(self: *Change) !void {
                assert(!self.finished and self.registry.staged and self.registry.round == self.round);
                self.finished = true;
                try self.registry.commitHold();
            }
        };

        pub fn stage(self: *Self, source: ?Source, definitions: Definitions) !Change {
            return self.stageExcluded(source, definitions, &.{});
        }

        pub fn stageExcluded(self: *Self, source: ?Source, definitions: Definitions, exclusions: []const Exclusion) !Change {
            if (source) |handle| assert(handle.registry == self and handle.index < self.version.sources.len);
            const index = if (source) |handle| handle.index else self.version.sources.len;
            try self.hold(if (source) |_| index else null, .{ .definitions = definitions, .exclusions = exclusions });
            return .{ .registry = self, .round = self.round, .source = .{ .registry = self, .index = index } };
        }

        /// Stages a version and holds it until a commit for each stage. A registry staged again
        /// before its round is committed, by a source or as a follower, compiles once more from
        /// what is staged, and the round publishes at its last commit. A failure cancels the round.
        fn hold(self: *Self, replace: ?usize, contribution: Contribution) !void {
            assert(!self.publishing and !self.failed);
            const first = !self.staged;
            const next = self.build(replace, contribution, true) catch |err| {
                if (!first) self.cancelRound();
                return err;
            };
            const current = self.version;
            if (first) {
                self.before = current;
                self.round +%= 1;
                self.staged = true;
            } else destroy(current);
            self.version = next;
            self.install(next.data);
            self.holds += 1;
            var follower = self.first_follower;
            while (follower) |entry| : (follower = entry.next) entry.vtable.stage(entry.context) catch |err| {
                self.cancelRound();
                return err;
            };
        }

        fn restage(self: *Self) !void {
            try self.hold(0, self.version.sources[0]);
        }

        fn commitHold(self: *Self) !void {
            assert(self.staged and self.holds > 0 and !self.failed and !self.publishing);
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
            destroy(self.version);
            self.version = self.before;
            self.install(self.before.data);
            self.staged = false;
            self.holds = 0;
            self.round +%= 1;
            var follower = self.first_follower;
            while (follower) |entry| : (follower = entry.next) entry.vtable.cancel(entry.context);
        }

        /// A version built for a round, and never shared.
        fn destroy(version: *Version) void {
            assert(version.users.load(.monotonic) == 1);
            version.memory.deinit();
            version.backing.destroy(version);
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
            const first = self.version.sources[0];
            var change = try self.stageExcluded(.{ .registry = self, .index = 0 }, first.definitions, first.exclusions);
            try change.commit();
        }
        pub fn contributions(self: *const Self) []const Contribution {
            return self.version.sources;
        }

        pub fn onChange(self: *Self, owner: anytype, comptime callback: anytype) !void {
            try self.listen(owner, callback, false);
        }
        /// Makes a registry whose compile reads this one's data follow it: it compiles again
        /// whenever this one stages, so it sees what is staged, and a failure there fails the stage.
        /// It commits and cancels with this one.
        pub fn addFollower(self: *Self, follower: anytype) !void {
            assert(!self.staged and !self.publishing and !self.failed);
            const Adapter = struct {
                const vtable: Follower.VTable = .{ .stage = stageFollower, .commit = commitFollower, .cancel = cancelFollower };
                fn stageFollower(raw: *anyopaque) !void {
                    const typed: @TypeOf(follower) = @ptrCast(@alignCast(raw));
                    try typed.registry.restage();
                }
                fn commitFollower(raw: *anyopaque) !void {
                    const typed: @TypeOf(follower) = @ptrCast(@alignCast(raw));
                    try typed.registry.commitHold();
                }
                fn cancelFollower(raw: *anyopaque) void {
                    const typed: @TypeOf(follower) = @ptrCast(@alignCast(raw));
                    typed.registry.cancelRound();
                }
            };
            const entry = try self.allocator.create(Follower);
            entry.* = .{ .context = follower, .vtable = &Adapter.vtable };
            if (self.last_follower) |previous| previous.next = entry else self.first_follower = entry;
            self.last_follower = entry;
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

const Leader = struct {
    pub const Definitions = struct { values: []const u32 = &.{} };
    pub const Data = struct { sum: u32 };
    registry: Registry(Leader),
    sum: u32 = 0,
    pub fn compile(_: *Leader, _: std.mem.Allocator, _: std.mem.Allocator, definitions: Definitions) !Data {
        var sum: u32 = 0;
        for (definitions.values) |value| sum += value;
        return .{ .sum = sum };
    }
};

/// Doubles what its leader holds, and refuses a sum past its limit.
const Double = struct {
    pub const Definitions = struct {};
    pub const Data = struct { doubled: u32 };
    registry: Registry(Double),
    leader: *const Leader,
    doubled: u32 = 0,
    compiles: u32 = 0,
    published: u32 = 0,
    pub fn compile(self: *Double, _: std.mem.Allocator, _: std.mem.Allocator, _: Definitions) !Data {
        self.compiles += 1;
        if (self.leader.sum > 10) return error.TooLarge;
        return .{ .doubled = self.leader.sum * 2 };
    }
    fn publish(self: *Double) !void {
        self.published += 1;
    }
};

test "followers compile what is staged and commit, cancel and fail with their leader" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var leader: Leader = .{ .registry = undefined };
    try Registry(Leader).init(&leader, allocator, .{});
    var double: Double = .{ .registry = undefined, .leader = &leader };
    try Registry(Double).init(&double, allocator, .{});
    try double.registry.onChange(&double, Double.publish);
    try leader.registry.addFollower(&double);

    // A follower sees the staged data at once, and publishes with the commit.
    var change = try leader.registry.stage(null, .{ .values = &.{ 1, 2 } });
    try std.testing.expectEqual(@as(u32, 6), double.doubled);
    try std.testing.expectEqual(@as(u32, 0), double.published);
    try change.commit();
    try std.testing.expectEqual(@as(u32, 1), double.published);
    try std.testing.expect(!double.registry.staged);

    // Staged again by its own source in the same round, it compiles from what is staged and
    // publishes once, at the last commit.
    var again = try leader.registry.stage(null, .{ .values = &.{4} });
    var own = try double.registry.stage(null, .{});
    try std.testing.expectEqual(@as(u32, 14), double.doubled);
    try again.commit();
    try std.testing.expectEqual(@as(u32, 1), double.published);
    try own.commit();
    try std.testing.expectEqual(@as(u32, 2), double.published);

    // Cancelling the leader cancels the follower, and later cancels in the round do nothing.
    var cancelled = try leader.registry.stage(null, .{ .values = &.{1} });
    var follower_change = try double.registry.stage(null, .{});
    try std.testing.expectEqual(@as(u32, 16), double.doubled);
    cancelled.cancel();
    follower_change.cancel();
    try std.testing.expectEqual(@as(u32, 14), double.doubled);
    try std.testing.expectEqual(@as(u32, 7), leader.sum);
    try std.testing.expect(!leader.registry.staged and !double.registry.staged);

    // A follower's refusal refuses the leader's stage, and both keep what was published.
    const compiles = double.compiles;
    try std.testing.expectError(error.TooLarge, leader.registry.stage(null, .{ .values = &.{9} }));
    try std.testing.expectEqual(compiles + 1, double.compiles);
    try std.testing.expectEqual(@as(u32, 7), leader.sum);
    try std.testing.expectEqual(@as(u32, 14), double.doubled);
    try std.testing.expect(!leader.registry.staged and !double.registry.staged);
    try std.testing.expectEqual(@as(u32, 2), double.published);
}
