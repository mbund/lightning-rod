//! Players on their way in: the game hears of one once its rows are here, with what it sent
//! meanwhile, and the rows are the last written.
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const network = @import("networking");
const system = @import("system");
const service_module = @import("service.zig");
const framing = @import("framing.zig");
const protocol = @import("protocol.zig");
const SingleSimulation = @import("router.zig").SingleSimulation;
const Worker = @import("worker.zig").Worker;

const Inputs = lightning_rod.Inputs;
const records = lightning_rod.records;
const storage = lightning_rod.storage;
const Service = service_module.Service;
const Event = service_module.Event;
const testing = std.testing;

/// The sockets of the clients that connect, where a test has any.
const Hooks = struct {
    sockets: [4]Socket = @splat(.{}),

    const Socket = struct {
        generation: u32 = 0,
        state: enum { free, connecting, open, closing, closed } = .free,
        /// Sent by the client and not received yet, and whether it hung up after that.
        bytes: [256]u8 = undefined,
        read: usize = 0,
        write: usize = 0,
        gone: bool = false,
        receiving: ?[]u8 = null,
        sending: usize = 0,

        /// What happens to it next, one thing a turn.
        fn next(self: *Socket, handle: network.Handle) ?network.Event {
            if (self.state == .connecting) {
                self.state = .open;
                return .{ .accepted = handle };
            }
            if (self.sending != 0) {
                defer self.sending = 0;
                return .{ .sent = .{ .handle = handle, .result = .{ .bytes = self.sending } } };
            }
            if (self.receiving) |buffer| {
                const count = @min(buffer.len, self.write - self.read);
                if (count == 0 and !self.gone and self.state != .closing) return null;
                @memcpy(buffer[0..count], self.bytes[self.read..][0..count]);
                self.read += count;
                self.receiving = null;
                return .{ .received = .{ .handle = handle, .result = .{ .bytes = count } } };
            }
            if (self.state != .closing) return null;
            self.state = .closed;
            return .{ .closed = .{ .handle = handle, .reason = .local_close } };
        }
    };

    pub fn closed(_: *Hooks, _: network.Handle) void {}
    pub fn handshake(_: *Hooks, _: []const u8) !protocol.Handshake {
        return .{ .protocol = 1, .intent = .login };
    }
    pub fn notify(_: *Hooks, _: std.Io) void {}
    pub fn queueReceive(self: *Hooks, _: std.Io, handle: network.Handle, bytes: []u8) network.QueueError!void {
        self.sockets[handle.index].receiving = bytes;
    }
    pub fn queueSend(self: *Hooks, _: std.Io, handle: network.Handle, vectors: []const std.posix.iovec_const) network.QueueError!void {
        for (vectors) |vector| self.sockets[handle.index].sending += vector.len;
    }
    pub fn close(self: *Hooks, _: std.Io, handle: network.Handle, _: network.CloseReason) void {
        self.sockets[handle.index].state = .closing;
    }
    pub fn releaseConnection(self: *Hooks, _: std.Io, handle: network.Handle) void {
        self.sockets[handle.index].state = .free;
    }
    pub fn poll(self: *Hooks, _: std.Io, events: []network.Event) !usize {
        var count: usize = 0;
        for (&self.sockets, 0..) |*socket, index| {
            events[count] = socket.next(.{ .index = @intCast(index), .generation = socket.generation }) orelse continue;
            count += 1;
        }
        return count;
    }
};

/// A protocol of plain frames: a handshake, then a byte that says who logs in, then play.
const Wire = struct {
    pub const versions = .{};
    pub const Connection = u8;
    pub const Protocols = struct { values: [1]protocol.Protocol = .{.{ .number = 1 }} };
    pub const Workspaces = struct {};
    pub fn initWorkspaces(_: std.mem.Allocator) !Workspaces {
        return .{};
    }
    pub fn deinitWorkspaces(_: *Workspaces) void {}
    pub fn needsDecoded(_: ?usize) bool {
        return false;
    }
    pub fn init(_: i32, _: protocol.Handshake.Intent) !Connection {
        return 0;
    }
    pub fn encrypted(_: *const Connection) bool {
        return false;
    }
    pub fn compressed(_: *const Connection) bool {
        return false;
    }
    pub fn clear(_: *Connection) void {}
    pub fn receive(_: *Connection, _: []u8) void {}
    pub fn send(_: *Connection, _: []u8) void {}
    pub fn frame(_: ?*const Connection, bytes: []const u8, maximum: usize) !protocol.Frame {
        const parsed = try framing.frame(bytes, maximum);
        return .{ .body = parsed.body, .length = parsed.length };
    }
    pub fn playBorrowed(_: *const Connection) bool {
        return true;
    }
    pub fn decode(_: *Connection, _: *Workspaces, bytes: []const u8, _: []u8, _: ?usize) ![]const u8 {
        return bytes;
    }
    pub const Stream = struct { connection: *Connection, bytes: []u8 };
    pub fn encryptStreams(_: []const Stream) void {}
    pub fn sharedFrame(_: i32, _: *Workspaces, storage_: []u8, length: usize, _: ?usize, _: []u8) ![]const u8 {
        return storage_[framing.headroom..][0..length];
    }
    pub fn preparedFrame(_: i32, _: *Workspaces, storage_: []u8, length: usize, _: usize, _: ?usize, _: []u8) ![]const u8 {
        return storage_[framing.headroom..][0..length];
    }
    pub const Bootstrap = struct {
        pub fn control(packet: protocol.Packet, _: []u8) !protocol.Fragments {
            return .{ .first = switch (packet) {
                .buffered => |value| value.storage[framing.headroom..][0..value.length],
                .borrowed => |bytes| bytes,
            } };
        }
    };
    pub fn control(_: *Connection, _: *Workspaces, packet: protocol.Packet, output: []u8, _: ?usize) !protocol.Fragments {
        return Bootstrap.control(packet, output);
    }
    pub fn advance(comptime Observer: type, _: *Connection, event: protocol.Event, context: protocol.Context(Observer)) !?[]const u8 {
        switch (event) {
            .packet => |bytes| if (context.state.phase == .negotiating) {
                context.state.uuid = bytes[0];
                context.state.name[0] = 'p';
                context.state.name_len = 1;
                context.state.phase = .admitting;
            },
            .admitted => |rejection| context.state.phase = if (rejection == null) .attaching else .rejected,
            .attached => context.state.phase = .play,
            .poll => {},
            else => return error.UnexpectedEvent,
        }
        return null;
    }
};

/// A service whose players each have a row, and a keeper the test steps where it has one.
const World = struct {
    arena: std.heap.ArenaAllocator,
    hooks: Hooks,
    store: storage.Store,
    keeper: ?*records.Keeper,
    workspaces: *records.Workspaces,
    table: records.Table,
    rows: records.Arriving,
    service: *Service,

    const Kept = enum { answered_at_once, stepped };

    fn init(self: *World, io: std.Io, kept: Kept) !void {
        self.arena = .init(testing.allocator);
        const allocator = self.arena.allocator();
        self.hooks = .{};
        self.store = try .init(testing.allocator, io, .{ .path = "joining", .io_mode = .standard });
        self.workspaces = try .init(allocator, io, .{});
        self.table = .init(try self.store.openSpace("rows"), self.workspaces.resources);
        self.rows = try self.workspaces.players.bring(self.table, .uuid_little, &.{null});
        self.keeper = null;
        if (kept == .stepped) {
            self.keeper = try .open(allocator, io, &self.store, .{ .ring_bytes = 1024 * 1024 });
            try self.keeper.?.start();
        }
        self.service = try Service.init(testing.allocator, io, .{ .context = &self.hooks, .vtable = network.Transport.adapter(Hooks) }, .{ .connections = 4, .page_bytes = 128, .protocols = &.{.{ .number = 1 }}, .max_input_bytes = 509 });
        self.service.arrivals = &self.workspaces.players;
    }

    fn deinit(self: *World) void {
        self.service.deinit();
        if (self.keeper) |keeper| {
            keeper.stop();
            keeper.close();
        }
        self.store.deinit();
        self.arena.deinit();
    }

    fn put(self: *World, uuid: u128, value: []const u8) !void {
        try self.table.put(&std.mem.toBytes(std.mem.nativeToLittle(u128, uuid)), value);
    }

    fn join(self: *World, index: u32, uuid: u128) !network.Handle {
        const handle: network.Handle = .{ .index = index, .generation = @intCast(self.service.credit[index].load(.acquire) >> 32) };
        self.service.occupied[index].store(true, .release);
        try self.push(.{ .joined = .{ .handle = handle, .protocol = 1, .uuid = uuid, .name = @splat('p'), .name_len = 1, .cause = .login, .ready = false } });
        return handle;
    }

    fn resumed(self: *World, index: u32, uuid: u128) !network.Handle {
        const handle: network.Handle = .{ .index = index, .generation = @intCast(self.service.credit[index].load(.acquire) >> 32) };
        self.service.occupied[index].store(true, .release);
        try self.push(.{ .joined = .{ .handle = handle, .protocol = 1, .uuid = uuid, .name = @splat('p'), .name_len = 1, .cause = .reload, .ready = false } });
        return handle;
    }

    fn push(self: *World, event: Event) !void {
        try testing.expect(self.service.push(event));
    }

    /// The keeper does all it can, or nothing, and a tick begins.
    fn begin(self: *World, keeps: bool) ![]const Event {
        if (keeps) {
            while (self.keeper.?.step(1)) {}
            try self.keeper.?.check();
        }
        self.workspaces.players.take();
        self.service.beginTick();
        return self.service.input_events;
    }

    fn end(self: *World) void {
        self.service.endTick(true);
        self.workspaces.players.release();
    }

    fn expectRow(self: *World, uuid: u128, value: ?[]const u8) !void {
        const row = self.rows.row(uuid, 0);
        if (value) |wanted| try testing.expectEqualStrings(wanted, row.?) else try testing.expectEqual(null, row);
    }
};

test "a player joins with its rows, in the order they came, and no tick waits for them" {
    var deterministic: system.DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    var world: World = undefined;
    try world.init(deterministic.io(), .stepped);
    defer world.deinit();
    try world.put(7, "seven");

    const first = try world.join(2, 7);
    try world.push(.{ .ready = first });
    const second = try world.join(0, 8);
    try testing.expectEqual(0, (try world.begin(true)).len);
    world.end();
    // The keeper is slow: ticks go on without them.
    for (0..5) |_| {
        try testing.expectEqual(0, (try world.begin(false)).len);
        world.end();
    }
    const events = try world.begin(true);
    try testing.expectEqual(3, events.len);
    try testing.expectEqual(first, events[0].joined.handle);
    try testing.expectEqual(first, events[1].ready);
    try testing.expectEqual(second, events[2].joined.handle);
    try world.expectRow(7, "seven");
    try world.expectRow(8, null);
    world.end();

    // What comes later comes as it does.
    try world.push(.{ .ready = second });
    const after = try world.begin(true);
    try testing.expectEqual(1, after.len);
    try testing.expectEqual(second, after[0].ready);
    world.end();
}

test "players who come over in a reload are all in the first tick, whatever room their rows need" {
    for ([_]usize{ 8, 5 * 1024 * 1024 }) |size| {
        var deterministic: system.DeterministicIo = try .init(testing.allocator, .{ .bounds = .{ .capacity_bytes = 128 * 1024 * 1024 } });
        defer deterministic.deinit();
        var world: World = undefined;
        try world.init(deterministic.io(), .answered_at_once);
        defer world.deinit();
        const value = try testing.allocator.alloc(u8, size);
        defer testing.allocator.free(value);
        for (0..4) |index| {
            @memset(value, @intCast('a' + index));
            try world.put(index + 1, value);
            _ = try world.resumed(@intCast(index), index + 1);
        }
        try world.service.resumePlayers();
        // Nothing ran in between: the keeper begins with the first tick.
        world.keeper = try .open(world.arena.allocator(), deterministic.io(), &world.store, .{ .ring_bytes = 1024 * 1024 });
        try world.keeper.?.start();

        try testing.expectEqual(4, (try world.begin(false)).len);
        for (world.service.input_events, 0..) |event, index| {
            try testing.expectEqual(index, event.joined.handle.index);
            @memset(value, @intCast('a' + index));
            try world.expectRow(index + 1, value);
        }
        world.end();
    }
}

/// Clients that connect to a world through the worker, as they do to a server, and all the game is
/// told of them, in order: J and the row a player joins with, L as it leaves, and what it sent, the
/// last of which is its row from then on.
const Clients = struct {
    world: World,
    router: SingleSimulation,
    protocols: Wire.Protocols,
    endpoints: [1]*Service,
    owner: *Owner,
    told: std.ArrayList(u8),

    const Owner = Worker(Wire, Hooks, SingleSimulation);

    fn init(self: *Clients, io: std.Io) !void {
        try self.world.init(io, .stepped);
        errdefer self.world.deinit();
        self.router = .{};
        self.protocols = .{};
        self.endpoints = .{self.world.service};
        self.told = .empty;
        self.owner = try Owner.init(testing.allocator, .{ .context = &self.world.hooks, .vtable = network.Transport.adapter(Hooks) }, .{
            .connections = 4,
            .max_players = 4,
            .settings = .{ .buffer_bytes = 4096, .connection_bytes = 512, .output_bytes = 4096, .max_pending_wire_bytes = 8192 },
            .compression_threshold = null,
            .protocols = &self.protocols,
            .hooks = &self.world.hooks,
            .router = &self.router,
            .destinations = &.{0},
        }, &self.endpoints);
    }

    fn deinit(self: *Clients) void {
        self.owner.abort(self.world.service.io);
        self.owner.deinit();
        self.told.deinit(testing.allocator);
        self.world.deinit();
    }

    fn connect(self: *Clients, index: usize, uuid: u8) !void {
        const socket = &self.world.hooks.sockets[index];
        try testing.expectEqual(.free, socket.state);
        socket.* = .{ .generation = socket.generation + 1, .state = .connecting };
        self.send(index, "hello");
        self.send(index, &.{uuid});
        try self.turn();
    }

    fn send(self: *Clients, index: usize, body: []const u8) void {
        const socket = &self.world.hooks.sockets[index];
        socket.bytes[socket.write] = @intCast(body.len);
        @memcpy(socket.bytes[socket.write + 1 ..][0..body.len], body);
        socket.write += 1 + body.len;
    }

    fn hangUp(self: *Clients, index: usize) !void {
        self.world.hooks.sockets[index].gone = true;
        try self.turn();
    }

    /// The sessions thread does all it can.
    fn turn(self: *Clients) !void {
        for (0..12) |_| try testing.expect(try self.owner.advance(self.world.service.io));
    }

    /// A tick, and what the sessions do after it.
    fn tick(self: *Clients, keeps: bool) !void {
        for (try self.world.begin(keeps)) |event| switch (event) {
            .joined => |joined| try self.told.print(testing.allocator, "J({s})", .{self.world.rows.row(joined.uuid, 0) orelse "new"}),
            .left => try self.told.append(testing.allocator, 'L'),
            .ready => return error.UnexpectedEvent,
            .input => |input| {
                var packets = input.packets;
                while (try packets.next()) |packet| {
                    try self.told.appendSlice(testing.allocator, packet);
                    try self.world.put(7, packet);
                }
            },
        };
        self.world.end();
        try self.turn();
    }

    fn taken(self: *const Clients) !usize {
        var count: usize = 0;
        for (self.world.service.occupied) |*occupied| count += @intFromBool(occupied.load(.acquire));
        return count;
    }
};

test "what a client sends while its rows are on the way comes after it joined, whole and in order" {
    var deterministic: system.DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    var clients: Clients = undefined;
    try clients.init(deterministic.io());
    defer clients.deinit();
    try clients.world.put(7, "seven");
    try clients.connect(0, 7);
    // The first tick asks for them, and the keeper is slow: moves, chat and answers come meanwhile.
    for ([_][]const u8{ "m1", "m2", "m3", "m4", "m5" }) |move| {
        clients.send(0, move);
        clients.send(0, "chat");
        clients.send(0, "alive");
        try clients.turn();
        try clients.tick(false);
        try testing.expectEqualStrings("", clients.told.items);
    }
    for (0..4) |_| try clients.tick(true);
    try testing.expectEqualStrings("J(seven)m1chatalivem2chatalivem3chatalivem4chatalivem5chatalive", clients.told.items);
    clients.send(0, "after");
    try clients.turn();
    try clients.tick(true);
    try testing.expect(std.mem.endsWith(u8, clients.told.items, "aliveafter"));
}

test "a client that sent something and hangs up while its rows are on the way joins, is heard and leaves, and is back only then" {
    var deterministic: system.DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    var clients: Clients = undefined;
    try clients.init(deterministic.io());
    defer clients.deinit();
    try clients.world.put(7, "seven");
    try clients.connect(0, 7);
    clients.send(0, "a");
    try clients.turn();
    for (0..3) |_| try clients.tick(false);
    clients.send(0, "b");
    try clients.hangUp(0);
    for (0..3) |_| try clients.tick(false);
    // It is still connected as far as the server knows, so it is refused.
    try clients.connect(1, 7);
    try clients.tick(false);
    try testing.expectEqual(.free, clients.world.hooks.sockets[1].state);
    try testing.expectEqualStrings("", clients.told.items);
    for (0..5) |_| try clients.tick(true);
    try testing.expectEqualStrings("J(seven)abL", clients.told.items);
    try testing.expectEqual(0, try clients.taken());

    try clients.connect(1, 7);
    for (0..3) |_| try clients.tick(true);
    try testing.expectEqualStrings("J(seven)abLJ(b)", clients.told.items);
}

test "a login right after a player who changed something and hung up has the change, however slow the keeper" {
    for (0..4) |slow| {
        var deterministic: system.DeterministicIo = try .init(testing.allocator, .{});
        defer deterministic.deinit();
        var clients: Clients = undefined;
        try clients.init(deterministic.io());
        defer clients.deinit();
        try clients.world.put(7, "seven");
        try clients.connect(0, 7);
        for (0..3) |_| try clients.tick(true);
        try testing.expectEqualStrings("J(seven)", clients.told.items);
        // The change, the departure and the login are all there before the next tick.
        clients.send(0, "sword");
        try clients.turn();
        try clients.hangUp(0);
        // It leaves once the tick that takes its change is over, and nobody else is it till then.
        try clients.tick(false);
        try clients.connect(1, 7);
        for (0..slow) |_| try clients.tick(false);
        for (0..3) |_| try clients.tick(true);
        try testing.expectEqualStrings("J(seven)swordLJ(sword)", clients.told.items);
    }
}

test "a client that hangs up and logs in again while its rows are on the way joins once" {
    var deterministic: system.DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    var clients: Clients = undefined;
    try clients.init(deterministic.io());
    defer clients.deinit();
    try clients.world.put(7, "seven");
    // Each is gone before its rows were read, and the next is there while they are on the way.
    for (0..3) |index| {
        try clients.connect(index, 7);
        try clients.tick(false);
        try clients.hangUp(index);
    }
    try clients.connect(3, 7);
    clients.send(3, "back");
    try clients.turn();
    for (0..3) |_| try clients.tick(false);
    try testing.expectEqualStrings("", clients.told.items);
    try testing.expectEqual(4, try clients.taken());
    for (0..3) |_| try clients.tick(true);
    try testing.expectEqualStrings("J(seven)back", clients.told.items);
    try testing.expectEqual(1, try clients.taken());
    try testing.expectEqual(0, clients.world.service.joining_count);
}

test "a player who leaves while its rows are on the way never joins, and its slot is free" {
    var deterministic: system.DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    var world: World = undefined;
    try world.init(deterministic.io(), .stepped);
    defer world.deinit();

    const handle = try world.join(1, 7);
    _ = try world.begin(false);
    world.end();
    try world.push(.{ .ready = handle });
    try world.push(.{ .left = handle });
    try testing.expectEqual(0, (try world.begin(false)).len);
    world.end();
    try testing.expect(world.service.occupied[1].load(.acquire));
    try testing.expectEqual(0, (try world.begin(true)).len);
    world.end();
    try testing.expect(!world.service.occupied[1].load(.acquire));
    try testing.expectEqual(0, world.service.joining_count);
}

test "a player who comes back in the next tick, or the same, has what was last written of it" {
    for ([_]bool{ false, true }) |same_tick| {
        var deterministic: system.DeterministicIo = try .init(testing.allocator, .{});
        defer deterministic.deinit();
        var world: World = undefined;
        try world.init(deterministic.io(), .stepped);
        defer world.deinit();
        try world.put(7, "first");
        const before = try world.join(0, 7);
        _ = try world.begin(true);
        world.end();
        try testing.expectEqual(1, (try world.begin(true)).len);
        try world.expectRow(7, "first");
        world.end();

        // It leaves, and is saved in that tick, after which nobody writes its rows until it is back.
        // The keeper has taken none of it in as they are asked for.
        try world.push(.{ .left = before });
        if (same_tick) _ = try world.join(3, 7);
        try testing.expectEqual(1, (try world.begin(false)).len);
        try world.put(7, "left");
        world.end();
        if (!same_tick) _ = try world.join(3, 7);
        _ = try world.begin(false);
        world.end();
        const events = try world.begin(true);
        try testing.expectEqual(1, events.len);
        try testing.expectEqual(3, events[0].joined.handle.index);
        try world.expectRow(7, "left");
        world.end();
    }
}

test "a tick replayed asks for rows where the recorded one did, and has those of who joins in it" {
    var deterministic: system.DeterministicIo = try .init(testing.allocator, .{});
    defer deterministic.deinit();
    var again_deterministic: system.DeterministicIo = try .init(testing.allocator, .{});
    defer again_deterministic.deinit();
    var worlds: [2]World = undefined;
    try worlds[0].init(deterministic.io(), .answered_at_once);
    defer worlds[0].deinit();
    try worlds[1].init(again_deterministic.io(), .answered_at_once);
    defer worlds[1].deinit();
    for (&worlds) |*world| try world.put(7, "seven");
    const live = &worlds[0];
    var inputs: Inputs = .{ .keep = true };
    inputs.reserveSession(live.service.recordBytes());
    inputs.reserve(1);
    try inputs.allocate(live.arena.allocator(), deterministic.io());

    const handle = try live.join(0, 7);
    var kept: [2][]const u8 = undefined;
    for (&kept, 1..) |*record, tick| {
        inputs.begin(tick, 0);
        try inputs.takeRows(.player_rows, &live.workspaces.players);
        live.service.beginRecorded(&inputs);
        try testing.expectEqual(tick - 1, live.service.input_events.len);
        if (tick == 2) try live.expectRow(7, "seven");
        try inputs.finish();
        record.* = try live.arena.allocator().dupe(u8, inputs.record());
        live.end();
        try testing.expectEqual(1, live.workspaces.players.asked);
    }

    // The first tick's record says whom it asked for, and the second's who joins.
    for (kept, 1..) |record, tick| {
        try inputs.load(record);
        try inputs.takeRows(.player_rows, &worlds[1].workspaces.players);
        worlds[1].service.beginRecorded(&inputs);
        try testing.expectEqual(tick - 1, worlds[1].service.input_events.len);
        if (tick == 2) {
            try testing.expectEqual(handle, worlds[1].service.input_events[0].joined.handle);
            try worlds[1].expectRow(7, "seven");
        }
        worlds[1].end();
        try testing.expectEqual(1, worlds[1].workspaces.players.asked);
    }
}
