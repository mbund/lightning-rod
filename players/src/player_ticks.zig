//! A player's turns, as vanilla gives them: ServerPlayer.tick at its place among entities, and its
//! doTick as its connection ticks, after every world. Handlers take each turn in plugin order,
//! each player whole before the next.

const std = @import("std");
const entities = @import("entities");
const Players = @import("players.zig").Players;

const assert = std.debug.assert;

pub const Phase = enum(u2) {
    /// ServerPlayer.tick: at its place in the entity order.
    entity,
    /// Once the entities' pass is done: those who took their turn in it, for what goes out of
    /// all of them at once.
    after_entities,
    /// ServerPlayer.doTick: as connections tick, after the worlds, in the order players joined.
    connection,
};

/// Handlers are given players a batch at a time: in a turn of one player whole, a batch of one.
pub const Handler = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, slots: []const usize) anyerror!void,

    pub fn init(comptime Context: type, context: *Context, comptime run: fn (*Context, []const usize) anyerror!void) Handler {
        const Adapter = struct {
            fn call(raw: *anyopaque, slots: []const usize) anyerror!void {
                return run(@ptrCast(@alignCast(raw)), slots);
            }
        };
        return .{ .context = context, .run = Adapter.call };
    }
};

pub const PlayerTicks = struct {
    pub const id = "lightning_rod:player_ticks";
    pub const Configuration = struct {};
    pub const Dependencies = struct { players: *Players };
    const handlers_max = 32;

    deps: Dependencies,
    handlers: [3][handlers_max]Handler = undefined,
    counts: [3]usize = .{ 0, 0, 0 },
    /// Those who took their turn in this pass.
    taken: []usize,
    taken_count: usize = 0,
    /// Connected players in the order they joined, for the connection turn.
    joined: []usize,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*PlayerTicks {
        const self = try allocator.create(PlayerTicks);
        self.* = .{ .deps = deps, .joined = try allocator.alloc(usize, deps.players.records.len), .taken = try allocator.alloc(usize, deps.players.records.len) };
        const owned = deps.players.entities orelse return error.InvalidConfiguration;
        try owned.addTicker(.init(PlayerTicks, self, .of(&.{Players.entity_kind}), entities.Entities.run_max));
        return self;
    }

    /// At startup, in plugin order: the handler takes the turn from now on.
    pub fn on(self: *PlayerTicks, phase: Phase, handler: Handler) !void {
        const at = @intFromEnum(phase);
        if (self.counts[at] == handlers_max) return error.TooManyHandlers;
        self.handlers[at][self.counts[at]] = handler;
        self.counts[at] += 1;
    }

    pub fn prepareTick(self: *PlayerTicks) !void {
        self.taken_count = 0;
    }

    pub fn finishTick(self: *PlayerTicks) !void {
        const at = @intFromEnum(Phase.after_entities);
        for (self.handlers[at][0..self.counts[at]]) |handler| try handler.run(handler.context, self.taken[0..self.taken_count]);
    }

    /// Players met in the entity order, each its turn whole.
    pub fn tickRun(self: *PlayerTicks, stretch: entities.Entities.Stretch) !void {
        for (stretch.entries) |entry| {
            const slot = Players.playerOfEntity(entry.id);
            self.taken[self.taken_count] = slot;
            self.taken_count += 1;
            try self.turn(.entity, slot);
        }
    }

    /// Every player's connection turn, in the order they joined.
    pub fn tickConnections(self: *PlayerTicks) !void {
        if (self.counts[@intFromEnum(Phase.connection)] == 0) return;
        const players = self.deps.players;
        const active = players.activeSlots();
        const joined = self.joined[0..active.len];
        @memcpy(joined, active);
        std.sort.pdq(usize, joined, players, joinedFirst);
        for (joined) |slot| try self.turn(.connection, slot);
    }

    fn turn(self: *PlayerTicks, phase: Phase, slot: usize) !void {
        const at = @intFromEnum(phase);
        for (self.handlers[at][0..self.counts[at]]) |handler| try handler.run(handler.context, &.{slot});
    }

    fn joinedFirst(players: *const Players, a: usize, b: usize) bool {
        return players.joined_at[a] < players.joined_at[b];
    }
};

/// The players' connection turns, after the worlds: placed after the entities' turns.
pub const ConnectionTicks = struct {
    pub const id = "lightning_rod:connection_ticks";
    pub const Configuration = struct {};
    pub const Dependencies = struct { player_ticks: *PlayerTicks };

    deps: Dependencies,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*ConnectionTicks {
        const self = try allocator.create(ConnectionTicks);
        self.* = .{ .deps = deps };
        return self;
    }

    pub fn tick(self: *ConnectionTicks) !void {
        try self.deps.player_ticks.tickConnections();
    }
};
