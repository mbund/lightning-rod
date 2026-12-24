//! What the game hears of its players after a reload that failed: the server goes on, and every
//! connection joins again.
const std = @import("std");
const network = @import("networking");
const lightning_rod = @import("lightning_rod");
const metrics = @import("metrics");
const sessions = @import("sessions.zig");
const protocol = @import("protocol.zig");

/// A protocol no byte ever reaches: these connections only join, leave and start over.
const Endpoint = struct {
    pub const versions = .{};
    pub const Protocols = struct { values: [1]protocol.Protocol = .{.{ .number = 1 }} };
    pub const Connection = u8;
    pub const Workspaces = struct {};
    pub const Stream = struct { connection: *Connection, bytes: []u8 };
    pub fn initWorkspaces(_: std.mem.Allocator) !Workspaces {
        return .{};
    }
    pub fn deinitWorkspaces(_: *Workspaces) void {}
    pub fn needsDecoded(_: ?usize) bool {
        return false;
    }
    pub fn compressed(_: *const Connection) bool {
        return false;
    }
    pub fn encrypted(_: *const Connection) bool {
        return false;
    }
    pub fn playBorrowed(_: *const Connection) bool {
        return true;
    }
    pub fn clear(_: *Connection) void {}
    pub fn advance(comptime Observer: type, _: *Connection, event: protocol.Event, _: protocol.Context(Observer)) !?[]const u8 {
        std.debug.assert(event == .restore);
        return null;
    }
    pub fn init(_: i32, _: protocol.Handshake.Intent) !Connection {
        unreachable;
    }
    pub fn restore(_: i32, _: u64, _: []const u8) !Connection {
        unreachable;
    }
    pub fn send(_: *Connection, _: []u8) void {
        unreachable;
    }
    pub fn receive(_: *Connection, _: []u8) void {
        unreachable;
    }
    pub fn encryptStreams(_: []const Stream) void {
        unreachable;
    }
    pub fn frame(_: ?*const Connection, _: []const u8, _: usize) !protocol.Frame {
        unreachable;
    }
    pub fn decode(_: *Connection, _: *Workspaces, _: []const u8, _: []u8, _: ?usize) ![]const u8 {
        unreachable;
    }
    pub fn control(_: *Connection, _: *Workspaces, _: protocol.Packet, _: []u8, _: ?usize) !protocol.Fragments {
        unreachable;
    }
    pub fn sharedFrame(_: i32, _: *Workspaces, _: []u8, _: usize, _: ?usize, _: []u8) ![]const u8 {
        unreachable;
    }
    pub fn preparedFrame(_: i32, _: *Workspaces, _: []u8, _: usize, _: usize, _: ?usize, _: []u8) ![]const u8 {
        unreachable;
    }
};
/// A session server takes no plugins without one that reads handshakes.
const Handshake = struct {
    pub const id = "test:handshake";
    pub const SessionState = struct {};
    pub const Configuration = struct {};
    pub const Dependencies = struct { handshake: *sessions.HandshakeInput };

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*Handshake {
        const self = try allocator.create(Handshake);
        try deps.handshake.on(self, read);
        return self;
    }
    fn read(_: *Handshake, _: []const u8) !protocol.Handshake {
        unreachable;
    }
};
const plugins = .{lightning_rod.plugin.configured(Handshake, .{})};
const Network = sessions.Embedded(Endpoint, @TypeOf(plugins), sessions.SingleSimulation);
const connections = 2;

const Server = struct {
    memory: lightning_rod.Memory,
    registry: metrics.Registry,
    protocols: Endpoint.Protocols,
    service: *sessions.Service,
    network: *Network,
    /// Whom the game knows of, by slot.
    known: [connections]?network.Handle,

    fn init(self: *Server) !void {
        const io = std.testing.io;
        self.* = .{ .memory = .init(std.testing.allocator, io), .registry = try .init(std.testing.allocator, io, .{}), .protocols = .{}, .service = undefined, .network = undefined, .known = @splat(null) };
        errdefer self.memory.deinit();
        errdefer self.registry.deinit();
        self.network = try .init(std.testing.allocator, io, .{
            .plugins = plugins,
            .protocols = &self.protocols,
            .router = .{},
            .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } },
            .max_players = connections - 1,
            .pending_connections = 1,
            .settings = .{ .buffer_bytes = 512, .max_pending_wire_bytes = 1024 },
            .endpoints = &.{.{ .id = 0, .connections = connections, .output = &self.service }},
        }, .{ .memory = &self.memory, .metrics = &self.registry });
    }

    fn deinit(self: *Server) void {
        self.network.deinit();
        self.registry.deinit();
        self.memory.deinit();
    }

    fn arrive(self: *Server, index: u32) !void {
        const worker = self.network.core.worker;
        const handle: network.Handle = .{ .index = index, .generation = 1 };
        const connection = &worker.engine.connections[index];
        worker.engine.setHandle(index, handle);
        connection.protocol = &self.protocols.values[0];
        connection.lifecycle = 0;
        connection.state = .{ .phase = .play, .uuid = index + 1 };
        try std.testing.expect(worker.attached(std.testing.io, .{ .connection = handle, .protocol = 1, .uuid = index + 1, .name = "" }));
    }

    fn leave(self: *Server, index: u32) !void {
        const worker = self.network.core.worker;
        const handle = worker.engine.connections[index].handle.?;
        try std.testing.expect(worker.detached(std.testing.io, handle));
        worker.closed(handle);
        worker.engine.connections[index].lifecycle = null;
        worker.engine.setHandle(index, null);
    }

    /// One tick of a game that holds what it hears against whom it knows of.
    fn tick(self: *Server) !void {
        self.service.beginTick();
        defer self.service.endTick(true);
        for (self.service.input_events) |event| switch (event) {
            .joined => |joined| {
                try std.testing.expectEqual(null, self.known[joined.handle.index]);
                self.known[joined.handle.index] = joined.handle;
            },
            .left => |handle| {
                try std.testing.expectEqual(handle, self.known[handle.index]);
                self.known[handle.index] = null;
            },
            else => {},
        };
    }

    /// A reload whose new image did not start: what no tick took is thrown away, then it goes on.
    fn failReload(self: *Server) !void {
        const worker = self.network.core.worker;
        for (worker.engine.connections) |*connection| connection.parked = connection.handle != null;
        worker.discardInputs();
        worker.reload_state.store(.parked, .release);
        try self.network.resumeReload();
    }

    /// The game knows exactly those connected, each by the slot it has.
    fn settled(self: *Server) !void {
        const bindings = self.network.core.worker.bindings;
        var here: [connections]?network.Handle = @splat(null);
        for (bindings) |binding| if (binding) |value| {
            here[value.handle.index] = value.handle;
        };
        try std.testing.expectEqualSlices(?network.Handle, &here, &self.known);
        for (here, self.service.occupied) |handle, *occupied| try std.testing.expectEqual(handle != null, occupied.load(.acquire));
    }
};

test "a player who comes back after a reload that failed keeps the slot" {
    var server: Server = undefined;
    try server.init();
    defer server.deinit();
    try server.arrive(0);
    try server.tick();
    try server.settled();
    try server.failReload();
    try server.tick();
    try server.settled();
}

test "a reload that failed tells of no departure of a player the game never heard join" {
    var server: Server = undefined;
    try server.init();
    defer server.deinit();
    try server.arrive(0);
    try server.failReload();
    try server.tick();
    try server.settled();
}

test "a departure thrown away by a reload that failed is told after all" {
    var server: Server = undefined;
    try server.init();
    defer server.deinit();
    try server.arrive(0);
    try server.arrive(1);
    try server.tick();
    try server.leave(1);
    try server.failReload();
    try server.tick();
    try server.settled();
}
