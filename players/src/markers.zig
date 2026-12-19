//! Markers of what a client has applied, for whoever checks what it does against what it was
//! sent (an anticheat). Each tick a player is sent a ping before what the tick sends it and one
//! after, and its answers come back in that order: an answer says the client has applied all that
//! went before its ping. What the terrain thread sends goes after a tick's last ping and before
//! the next tick's first. Nothing is sent while nothing listens.
//!
//! The first ping follows the answers to the packets players sent this tick, as it is sent at
//! its turn in the plugin list, right after players.

const std = @import("std");
const sessions = @import("sessions");
const minecraft_packets = @import("minecraft_packets");
const wire_1_21_5 = @import("wire_1_21_5");
const Players = @import("players.zig").Players;
const Input = @import("input.zig").Input;

const assert = std.debug.assert;

pub const Phase = enum(u1) { start, end };
pub const Marker = struct { tick: u64, phase: Phase };

/// Told of every answer, in the order a client gives them.
pub const Listener = struct {
    context: *anyopaque,
    answered: *const fn (context: *anyopaque, slot: usize, marker: Marker) void,
};

/// Unanswered markers a client may hold: two a tick for vanilla's keepalive limit of fifteen
/// seconds, past which a client is disconnected anyway.
pub const unanswered_max = 2 * 15 * 20;

/// How far a slot's client has answered.
const Slot = struct {
    generation: u32 = 0,
    life: u32 = 0,
    /// The id of the oldest unanswered ping, and how many there are.
    oldest: u32 = 0,
    count: u32 = 0,
    sent: [unanswered_max]u64 = undefined,

    /// The id of a ping for `marker`, or null when the client holds as many as it may.
    fn send(self: *Slot, marker: Marker) ?u32 {
        if (self.count == unanswered_max) return null;
        const ping = self.oldest +% self.count;
        self.sent[ping % unanswered_max] = marker.tick << 1 | @intFromEnum(marker.phase);
        self.count += 1;
        return ping;
    }

    /// The marker an answer settles, or null for one out of order or never sent.
    fn answer(self: *Slot, ping: u32) ?Marker {
        if (self.count == 0 or ping != self.oldest) return null;
        const sent = self.sent[ping % unanswered_max];
        self.oldest +%= 1;
        self.count -= 1;
        return .{ .tick = sent >> 1, .phase = @enumFromInt(@as(u1, @truncate(sent))) };
    }
};

pub const Markers = struct {
    pub const id = "lightning_rod:markers";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        input: *Input,
        packets: *minecraft_packets.Packets,
    };
    const listeners_max = 4;

    deps: Dependencies,
    slots: []Slot,
    listeners: [listeners_max]Listener = undefined,
    listener_count: usize = 0,
    ticks: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Markers {
        const self = try allocator.create(Markers);
        self.* = .{ .deps = deps, .slots = try allocator.alloc(Slot, deps.players.records.len) };
        @memset(self.slots, .{});
        try deps.input.on(.pong, self, onPong);
        return self;
    }

    /// At startup: pings go out from now on, and every answer is told.
    pub fn listen(self: *Markers, listener: Listener) !void {
        if (self.listener_count == listeners_max) return error.TooManyListeners;
        self.listeners[self.listener_count] = listener;
        self.listener_count += 1;
    }

    /// The tick's first marker.
    pub fn tick(self: *Markers) !void {
        self.ticks += 1;
        try self.mark(.start);
    }

    /// The tick's last marker, after all that the tick sends.
    pub fn finish(self: *Markers) !void {
        try self.mark(.end);
    }

    fn mark(self: *Markers, phase: Phase) !void {
        if (self.listener_count == 0) return;
        const players = self.deps.players;
        for (players.activeSlots()) |index| {
            const player = &players.records[index];
            if (player.stage != .ready) continue;
            const handle = player.handle orelse continue;
            const slot = &self.slots[index];
            if (slot.generation != handle.generation or slot.life != player.life) slot.* = .{ .generation = handle.generation, .life = player.life };
            const ping = slot.send(.{ .tick = self.ticks, .phase = phase }) orelse {
                // Answers this far behind are what keepalive disconnects for.
                self.deps.players.deps.sessions.disconnect(handle);
                continue;
            };
            self.deps.packets.sendPacket(writePing, player.protocol, handle, .{@as(i32, @bitCast(ping))}, 16) catch |err| switch (err) {
                error.Closed => continue,
                else => return err,
            };
        }
    }

    fn onPong(self: *Markers, handle: sessions.Handle, body: wire_1_21_5.play.toServer.packet_pong.Reader) !void {
        const answer, const done = body.id() catch return error.InvalidPacket;
        done.finish() catch return error.InvalidPacket;
        const player = &self.deps.players.records[handle.index];
        const slot = &self.slots[handle.index];
        // Only the oldest may be answered: a client answers pings as it applies them, in order.
        if (slot.generation != handle.generation or slot.life != player.life) return error.InvalidPacket;
        const marker = slot.answer(@bitCast(answer)) orelse return error.InvalidPacket;
        for (self.listeners[0..self.listener_count]) |listener| listener.answered(listener.context, handle.index, marker);
    }

    fn writePing(packet: wire_1_21_5.play.toClient.packet_ping.Writer, ping: i32) ![]u8 {
        return (try packet.id(ping)).finish();
    }
};

/// The tick's last marker: last in the plugin list.
pub const MarkersEnd = struct {
    pub const id = "lightning_rod:markers_end";
    pub const Configuration = struct {};
    pub const Dependencies = struct { markers: *Markers };

    deps: Dependencies,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*MarkersEnd {
        const self = try allocator.create(MarkersEnd);
        self.* = .{ .deps = deps };
        return self;
    }

    pub fn tick(self: *MarkersEnd) !void {
        try self.deps.markers.finish();
    }
};

test "markers are answered once each, in the order sent, and no more are held than allowed" {
    // Fixed seeds, so the test fails the same way every run or never.
    for ([_]u64{ 1, 2, 3, 4 }) |seed| try markersAnswered(seed);
}

fn markersAnswered(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var slot: Slot = .{ .oldest = std.math.maxInt(u32) - 40 };
    // A model: the markers sent and not answered, oldest first.
    var model: [unanswered_max]Marker = undefined;
    var head: usize = 0;
    var held: usize = 0;
    var ticks: u64 = 0;
    var next: u32 = slot.oldest;
    for (0..20_000) |_| {
        // More sent than answered, so the bound is reached and held.
        if (random.uintLessThan(u8, 10) < 6) {
            ticks += 1;
            const marker: Marker = .{ .tick = ticks, .phase = random.enumValue(Phase) };
            const ping = slot.send(marker);
            if (held == unanswered_max) {
                try std.testing.expect(ping == null);
                continue;
            }
            try std.testing.expectEqual(next +% @as(u32, @intCast(held)), ping.?);
            model[(head + held) % unanswered_max] = marker;
            held += 1;
        } else {
            // Out of order, or past what was sent, is refused and changes nothing.
            if (random.uintLessThan(u8, 4) == 0) {
                try std.testing.expect(slot.answer(next +% @as(u32, @intCast(held)) +% 1) == null);
                continue;
            }
            const answered = slot.answer(next);
            if (held == 0) {
                try std.testing.expect(answered == null);
                continue;
            }
            try std.testing.expectEqual(model[head], answered.?);
            head = (head + 1) % unanswered_max;
            held -= 1;
            next +%= 1;
        }
        try std.testing.expectEqual(held, slot.count);
    }
}
