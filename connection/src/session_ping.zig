const std = @import("std");
const wire_1_21_5 = @import("wire_1_21_5");
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;

/// Answers a client's ping requests in play with their own ids, as vanilla does from its network
/// thread rather than in a tick, which a client times for the ping it shows. An answer goes once
/// the connection's output is free, behind what it was already sending, as vanilla's goes behind
/// what its connection had queued.
pub const Ping = struct {
    pub const id = "minecraft:ping";
    pub const Configuration = struct {};
    pub const Dependencies = struct { input: *protocols.Input, phases: *sessions.Phases };
    /// Requests not yet answered, oldest first. A client sends one at a time, waiting for each
    /// answer, so a few are room enough, and a client sending more loses the newest.
    pub const SessionPlayState = struct {
        pending: [4]i64 = undefined,
        count: u8 = 0,
    };
    pub const SessionState = struct { play: SessionPlayState = .{} };

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*Ping {
        const self = try allocator.create(Ping);
        try deps.input.play.on(.ping_request, self, onRequest);
        try deps.phases.onPlay(self, onPlay);
        return self;
    }

    fn onRequest(_: *Ping, _: sessions.InputScope, state: *SessionPlayState, packet: wire_1_21_5.play.toServer.packet_ping_request.Reader, _: []u8) !sessions.PlayInputEffect {
        const value, const done = try packet.time();
        try done.finish();
        if (state.count == state.pending.len) return .none;
        state.pending[state.count] = value;
        state.count += 1;
        return .poll;
    }

    fn onPlay(_: *Ping, profile: sessions.Profile, state: *SessionPlayState, event: sessions.protocol.PlayEvent, output: []u8) !?[]const u8 {
        switch (event) {
            .attached, .park, .disconnect => state.* = .{},
            .poll => {
                if (state.count == 0) return null;
                const value = state.pending[0];
                std.mem.copyForwards(i64, state.pending[0 .. state.count - 1], state.pending[1..state.count]);
                state.count -= 1;
                return try sessions.packet_api.encodeFor(protocols.implementations, writeResponse, profile.protocol, output, .{value});
            },
        }
        return null;
    }

    fn writeResponse(packet: wire_1_21_5.play.toClient.packet_pong_response.Writer, value: i64) ![]u8 {
        return (try packet.time(value)).finish();
    }
};
