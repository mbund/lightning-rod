const std = @import("std");
const builtin = @import("builtin");
const network = @import("networking");
const worker_module = @import("worker.zig");
const service_module = @import("service.zig");
const protocol = @import("protocol.zig");
const router_module = @import("router.zig");
const framing = @import("framing.zig");
const metrics = @import("metrics");
const system = @import("system");
const Inputs = @import("lightning_rod").Inputs;

const Endpoint = struct {
    pub const versions = .{};
    pub const Protocols = struct { values: [1]protocol.Protocol = .{.{ .number = 1 }} };
    pub const Connection = struct { clears: *usize };
    pub const Workspaces = struct {};
    pub fn initWorkspaces(_: std.mem.Allocator) !Workspaces {
        return .{};
    }
    pub fn deinitWorkspaces(_: *Workspaces) void {}
    pub fn needsDecoded(_: ?usize) bool {
        return false;
    }
    pub fn clear(connection: *Connection) void {
        connection.clears.* += 1;
    }
};
const Hooks = struct {
    closed_count: usize = 0,
    pub fn closed(self: *Hooks, _: network.Handle) void {
        self.closed_count += 1;
    }
    pub fn notify(_: *Hooks, _: std.Io) void {}
    pub fn queueReceive(_: *Hooks, _: std.Io, _: network.Handle, _: []u8) network.QueueError!void {
        unreachable;
    }
    pub fn queueSend(_: *Hooks, _: std.Io, _: network.Handle, _: []const std.posix.iovec_const) network.QueueError!void {
        unreachable;
    }
    pub fn close(_: *Hooks, _: std.Io, _: network.Handle, _: network.CloseReason) void {
        unreachable;
    }
    pub fn releaseConnection(_: *Hooks, _: std.Io, _: network.Handle) void {
        unreachable;
    }
    pub fn poll(_: *Hooks, _: std.Io, _: []network.Event) !usize {
        unreachable;
    }
};
const Worker = worker_module.Worker(Endpoint, Hooks, router_module.SingleSimulation);
const protocols: Endpoint.Protocols = .{};

fn transport(hooks: *Hooks) network.Transport {
    return .{ .context = hooks, .vtable = network.Transport.adapter(Hooks) };
}
fn createEndpoint(allocator: std.mem.Allocator, hooks: *Hooks) !*service_module.Service {
    return createEndpointWithInputWork(allocator, hooks, service_module.Service.default_input_work);
}

fn createEndpointWithInputWork(allocator: std.mem.Allocator, hooks: *Hooks, input_work: system.work.Limits) !*service_module.Service {
    return service_module.Service.init(allocator, std.testing.io, transport(hooks), .{
        .connections = 2,
        .page_bytes = 128,
        .protocols = &protocols.values,
        .max_input_bytes = 509,
        .input_work = input_work,
    });
}

test "framed input retains packet boundaries and releases deferred loans on an aborted tick" {
    var hooks: Hooks = .{};
    const endpoint = try createEndpointWithInputWork(std.testing.allocator, &hooks, .{ .guaranteed = .{ .operations = 1, .bytes = 509 }, .burst = .{} });
    defer endpoint.deinit();
    const framed = [_]u8{ 2, 'a', 'b', 1, 'c', 3, 'd', 'e', 'f' };
    const handle: network.Handle = .{ .index = 0, .generation = 1 };
    try std.testing.expect(endpoint.push(.{ .input = .{ .handle = handle, .protocol = 1, .packets = .{ .framed = &framed } } }));
    endpoint.beginTick();
    var first = endpoint.input_events[0].input.packets;
    const body = (try first.next()).?;
    try std.testing.expectEqualSlices(u8, "ab", body);
    try std.testing.expectEqual(framed[1..].ptr, body.ptr);
    try std.testing.expectEqual(null, try first.next());
    endpoint.endTick(true);
    try std.testing.expectEqual(@as(u32, 0), endpoint.releases[0].load(.acquire));
    endpoint.beginTick();
    var second = endpoint.input_events[0].input.packets;
    try std.testing.expectEqualSlices(u8, "c", (try second.next()).?);
    endpoint.endTick(false);
    try std.testing.expectEqual(@as(u32, 1), endpoint.releases[0].swap(0, .acquire));
    try std.testing.expectEqual(@as(usize, 0), endpoint.pending_input_count);
    endpoint.discardInputs();
    try std.testing.expectEqual(@as(u32, 0), endpoint.releases[0].load(.acquire));
}
test "a tick's session events replay from its record to the same events" {
    var hooks: Hooks = .{};
    const live = try createEndpoint(std.testing.allocator, &hooks);
    defer live.deinit();
    const again = try createEndpoint(std.testing.allocator, &hooks);
    defer again.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var inputs: Inputs = .{ .keep = true };
    inputs.reserveSession(live.recordBytes());
    try inputs.allocate(arena.allocator(), std.testing.io);

    const framed = [_]u8{ 2, 'a', 'b', 1, 'c' };
    const handle: network.Handle = .{ .index = 1, .generation = 3 };
    try std.testing.expect(live.push(.{ .input = .{ .handle = handle, .protocol = 1, .packets = .{ .framed = &framed } } }));
    // A player who joined, with the profile the game reads of them, and is ready.
    const joined: network.Handle = .{ .index = 0, .generation = 2 };
    live.profiles[0] = .{ .view_distance = 9 };
    try live.profiles[0].setTextures("skin", "signed");
    try std.testing.expect(live.push(.{ .joined = .{ .handle = joined, .protocol = 1, .uuid = 7, .name = @splat('p'), .name_len = 1, .cause = .login, .ready = false } }));
    try std.testing.expect(live.push(.{ .ready = joined }));
    inputs.begin(1, 0);
    live.beginRecorded(&inputs);
    // Departures come first, as the tick reads them.
    try std.testing.expectEqual(@as(usize, 3), live.input_events.len);
    try std.testing.expect(live.input_events[0] == .joined and live.input_events[1] == .ready and live.input_events[2] == .input);
    try inputs.finish();
    const record = try arena.allocator().dupe(u8, inputs.record());
    live.endTick(true);
    // Its input is let go to the connection, which the replay has none of.
    try std.testing.expectEqual(handle.generation, live.releases[1].swap(0, .acquire));

    // Nothing reached the second endpoint: the record is all its tick takes.
    try inputs.load(record);
    again.beginRecorded(&inputs);
    try std.testing.expectEqual(@as(usize, 3), again.input_events.len);
    var packets = again.input_events[2].input.packets;
    try std.testing.expectEqual(handle, again.input_events[2].input.handle);
    try std.testing.expectEqualSlices(u8, "ab", (try packets.next()).?);
    try std.testing.expectEqualSlices(u8, "c", (try packets.next()).?);
    try std.testing.expectEqual(null, try packets.next());
    try std.testing.expectEqual(joined, again.input_events[0].joined.handle);
    try std.testing.expectEqual(@as(u128, 7), again.input_events[0].joined.uuid);
    try std.testing.expectEqual(joined, again.input_events[1].ready);
    try std.testing.expectEqual(@as(u8, 9), again.profiles[0].view_distance);
    try std.testing.expectEqualStrings("skin", again.profiles[0].textures().?.value);
    again.endTick(true);
    try std.testing.expectEqual(@as(usize, 0), again.pending_input_count);
    try std.testing.expectEqual(@as(u32, 0), again.releases[1].load(.acquire));
}

fn createWorker(allocator: std.mem.Allocator, hooks: *Hooks, router: *router_module.SingleSimulation, endpoints: []const *service_module.Service) !*Worker {
    return Worker.init(allocator, transport(hooks), .{
        .connections = 2,
        .max_players = 1,
        .settings = .{ .buffer_bytes = 512, .max_pending_wire_bytes = 1024 },
        .protocols = &protocols,
        .compression_threshold = null,
        .hooks = hooks,
        .router = router,
        .destinations = &.{0},
    }, endpoints);
}

test "unstarted worker rollback releases restored codec and endpoint ownership" {
    var hooks: Hooks = .{};
    var router: router_module.SingleSimulation = .{};
    const endpoint = try createEndpoint(std.testing.allocator, &hooks);
    defer endpoint.deinit();
    const endpoints = [_]*service_module.Service{endpoint};
    const worker = try createWorker(std.testing.allocator, &hooks, &router, &endpoints);
    var clears: usize = 0;
    const handle: network.Handle = .{ .index = 0, .generation = 1 };
    worker.engine.setHandle(0, handle);
    worker.engine.connections[0].lifecycle = .{ .clears = &clears };
    worker.engine.admit(0);
    worker.bindings[0] = .{ .endpoint = endpoint, .handle = handle, .native = handle };
    endpoint.routes[0] = handle;
    endpoint.occupied[0].store(true, .release);
    endpoint.releases[0].store(handle.generation, .release);
    try std.testing.expect(endpoint.push(.{ .left = handle }));
    worker.deinitUnstarted();
    try std.testing.expectEqual(@as(usize, 1), clears);
    try std.testing.expectEqual(@as(usize, 1), hooks.closed_count);
    try std.testing.expect(endpoint.owner == null);
    try std.testing.expect(endpoint.routes[0] == null);
    try std.testing.expect(!endpoint.occupied[0].load(.acquire));
    try std.testing.expectEqual(endpoint.event_write.load(.acquire), endpoint.event_read.load(.acquire));
}
test "endpoint readiness coalesces publication across bitmap words and rolls back transfers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const count = @bitSizeOf(usize) + 1;
    var hooks: Hooks = .{};
    var router: router_module.SingleSimulation = .{};
    var endpoints: [count]*service_module.Service = undefined;
    var destinations: [count]u32 = undefined;
    for (&endpoints, &destinations, 0..) |*endpoint, *destination, index| {
        endpoint.* = try createEndpoint(allocator, &hooks);
        destination.* = @intCast(index);
    }
    const worker = try Worker.init(allocator, transport(&hooks), .{
        .connections = 2,
        .max_players = 1,
        .settings = .{ .buffer_bytes = 512, .max_pending_wire_bytes = 1024 },
        .protocols = &protocols,
        .compression_threshold = null,
        .hooks = &hooks,
        .router = &router,
        .destinations = &destinations,
    }, &endpoints);
    defer {
        worker.abort(std.testing.io);
        worker.deinit();
        for (endpoints) |endpoint| endpoint.deinit();
    }
    const source = endpoints[count - 1];
    const handle: network.Handle = .{ .index = 1, .generation = 1 };
    source.credit[handle.index].store((@as(u64, 1) << 32) | service_module.Service.active | 512, .release);
    source.beginTick();
    try source.transfer(handle, endpoints[0]);
    const other: network.Handle = .{ .index = 0, .generation = 1 };
    source.credit[other.index].store((@as(u64, 1) << 32) | service_module.Service.active | 512, .release);
    try source.transfer(other, endpoints[0]);
    try std.testing.expectEqual(other.index, source.staged_move.?);
    try std.testing.expectEqual(handle.index, source.moves[other.index].next_staged.?);
    source.endTick(false);
    try std.testing.expectEqual(null, source.staged_move);
    try std.testing.expectEqual(null, source.moves[other.index].next_staged);
    try std.testing.expectEqual(.idle, source.moves[other.index].state.load(.acquire));
    try std.testing.expect(!endpoints[0].occupied[1].load(.acquire));
    try std.testing.expectEqual(.idle, source.moves[handle.index].state.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), worker.transfers_ready[1].load(.acquire));
    try std.testing.expect(!endpoints[0].occupied[0].load(.acquire));

    source.beginTick();
    try source.transfer(handle, endpoints[0]);
    try std.testing.expectEqual(@as(usize, 0), worker.transfers_ready[1].load(.acquire));
    source.endTick(true);
    try std.testing.expectEqual(.committed, source.moves[handle.index].state.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), worker.transfers_ready[0].load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), worker.transfers_ready[1].load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), source.committed_moves[0].load(.acquire));

    source.release(handle);
    try std.testing.expectEqual(@as(usize, 0), worker.inputs_ready[0].load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), worker.inputs_ready[1].load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), source.activity[0].load(.acquire));

    const output = endpoints[0];
    output.credit[0].store((@as(u64, 1) << 32) | service_module.Service.active | 512, .release);
    for (0..2) |index| {
        var packet = try output.reserve(1);
        packet.bytes[0] = @intCast(index);
        try packet.publish(1, &.{.{ .index = 0, .generation = 1 }});
    }
    try std.testing.expectEqual(@as(usize, 0), worker.output_ready[0].load(.acquire));
    output.flush();
    try std.testing.expectEqual(@as(usize, 1), worker.output_ready[0].swap(0, .acq_rel));
    const handed = output.log.published.load(.acquire);
    try std.testing.expectEqual(output.log.position(), handed);
    var later = try output.reserve(1);
    later.bytes[0] = 2;
    try later.publish(1, &.{.{ .index = 0, .generation = 1 }});
    output.flush();
    try std.testing.expect(output.log.published.load(.acquire) > handed);
    try std.testing.expectEqual(@as(usize, 1), worker.output_ready[0].load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), worker.output_ready[1].load(.acquire));
}

/// Answers a player in the tick's input phase, publishes early as the block changes do, then
/// sends a bundle, and fails the tick when told to.
const Answer = struct {
    pub const id = "test:answer";
    pub const Configuration = struct { ready: ?*std.atomic.Value(usize) = null };
    pub const Dependencies = struct { sessions: *service_module.Service };
    const handle: network.Handle = .{ .index = 0, .generation = 1 };

    deps: Dependencies,
    ready: *std.atomic.Value(usize),
    fail: bool = false,
    /// Before the early publish, after it, and after the bundle the tick wrote last.
    hidden: bool = false,
    shown: bool = false,
    woken: bool = false,
    bundle_hidden: bool = false,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Answer {
        const self = try allocator.create(Answer);
        self.* = .{ .deps = deps, .ready = config.ready.? };
        return self;
    }

    pub fn tick(self: *Answer) !void {
        const service = self.deps.sessions;
        const log = &service.log;
        var update = try service.reserve(1);
        update.bytes[0] = 'u';
        try update.publish(1, &.{handle});
        self.hidden = log.published.load(.acquire) < log.position();
        _ = self.ready.swap(0, .acq_rel);
        service.publishEarly();
        self.shown = log.published.load(.acquire) == log.position();
        self.woken = self.ready.load(.acquire) != 0;
        for ("[b]") |byte| {
            var packet = try service.reserve(1);
            packet.bytes[0] = byte;
            try packet.publish(1, &.{handle});
        }
        self.bundle_hidden = log.published.load(.acquire) < log.position();
        if (self.fail) return error.TickFailed;
    }
};

test "chunks go out where they were sent, and with no memory for one those it is for go" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var hooks: Hooks = .{};
    const endpoint = try createEndpoint(arena.allocator(), &hooks);
    const handles = [_]network.Handle{ .{ .index = 0, .generation = 1 }, .{ .index = 1, .generation = 1 } };
    for (handles) |handle| {
        endpoint.credit[handle.index].store((@as(u64, handle.generation) << 32) | service_module.Service.active, .release);
        endpoint.openOutput(handle);
    }
    const block = endpoint.reserveFrames(5).?;
    var chunk = std.mem.zeroes(@import("parcel.zig").Chunk);
    chunk.frame = endpoint.log.frames.put(block, "frame");
    endpoint.beginTick();
    try endpoint.append(&handles, .{}, "before");
    try std.testing.expect(endpoint.hasRoomFor(.{ .packets = 1, .chunks = 1, .recipients = 3, .bytes = 5 }));
    {
        const out = endpoint.beginChunks();
        defer out.end();
        out.packet(handles[0..1], .{}, "start");
        // One who is not there is left out.
        out.chunk(&.{ handles[0], handles[1], .{ .index = 1, .generation = 2 } }, &chunk, block);
    }
    try endpoint.append(&handles, .{}, "after");
    endpoint.endAndFlush(true);
    var at: u64 = 0;
    var scratch: [16]u8 = @splat(0);
    const end = endpoint.log.reach(0).lists;
    for ([_][]const u8{ "before", "start", "frame", "after" }, [_][]const u16{ &.{ 0, 1 }, &.{0}, &.{ 0, 1 }, &.{ 0, 1 } }) |packet, slots| {
        const list = endpoint.log.next(0, &at, end).?;
        const entry = endpoint.log.entry(list.at);
        try std.testing.expectEqualStrings(packet, if (entry.kind == .chunk) endpoint.log.frames.whole(entry.chunk().frame, &scratch) else entry.bytes.whole(&scratch));
        try std.testing.expectEqualSlices(u16, slots, list.slots);
    }
    try std.testing.expectEqual(null, endpoint.log.next(0, &at, end));

    // Every page taken: the next chunk has nowhere to go, and nobody waits for it.
    endpoint.beginTick();
    while (endpoint.log.memory.pool.take()) |_| {} else |_| {}
    try std.testing.expect(!endpoint.hasRoomFor(.{ .chunks = 1, .recipients = 2 }));
    while (true) endpoint.log.append(&.{1}, .{}, "x") catch break;
    const position = endpoint.log.position();
    {
        const out = endpoint.beginChunks();
        defer out.end();
        out.chunk(&handles, &chunk, block);
    }
    try std.testing.expectEqual(position, endpoint.log.position());
    for (handles) |handle| try std.testing.expect(!endpoint.reaches(handle));
    endpoint.endAndFlush(true);
}

test "an answer published at the block changes' turn is read before the tick ends, failed or not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const storage = @import("lightning_rod").storage;
    const deterministic = try arena.allocator().create(storage.system.DeterministicIo);
    deterministic.* = try .init(std.testing.allocator, .{ .threads = true });
    defer deterministic.deinit();
    var store = try storage.Store.init(std.testing.allocator, deterministic.io(), .{ .path = "world", .io_mode = .standard, .maximum_wal_pages = 1024 });
    defer store.deinit();

    var hooks: Hooks = .{};
    var router: router_module.SingleSimulation = .{};
    const endpoint = try createEndpoint(std.testing.allocator, &hooks);
    defer endpoint.deinit();
    const worker = try createWorker(std.testing.allocator, &hooks, &router, &.{endpoint});
    defer {
        worker.abort(std.testing.io);
        worker.deinit();
    }
    endpoint.credit[Answer.handle.index].store((@as(u64, Answer.handle.generation) << 32) | service_module.Service.active | 512, .release);

    const lightning_rod = @import("lightning_rod");
    const plugins = .{ lightning_rod.plugin.configured(@import("plugin.zig").World, .{ .endpoint = endpoint }), lightning_rod.plugin.configured(Answer, .{ .ready = &worker.output_ready[0] }) };
    const simulation = try lightning_rod.Simulation(@TypeOf(plugins)).init(std.testing.allocator, store.io, &store, .{
        .boundary = lightning_rod.Boundary.init(service_module.Service, endpoint, service_module.Service.beginRecorded, service_module.Service.endAndFlush),
        .memory_bytes = 4 * 1024 * 1024,
        .temporary_bytes = 1024,
        .metrics = .{ .enabled = false },
    });
    defer simulation.deinit(std.testing.allocator);
    try simulation.initialize(plugins, .{});
    const answer = simulation.get(Answer);

    // The answer can be read, and the drain is woken for it, while the tick goes on. What the
    // tick wrote after waits for its end, the bundle whole and after the answer.
    try simulation.tick(.{ .milliseconds = 0 });
    try std.testing.expect(answer.hidden and answer.shown and answer.woken and answer.bundle_hidden);
    try std.testing.expectEqual(endpoint.log.position(), endpoint.log.published.load(.acquire));
    var scratch: [16]u8 = undefined;
    var at: u64 = 0;
    for ("u[b]") |expected| {
        const list = endpoint.log.next(0, &at, endpoint.log.reach(0).lists).?;
        try std.testing.expectEqualSlices(u16, &.{Answer.handle.index}, list.slots);
        try std.testing.expectEqualSlices(u8, &.{expected}, endpoint.log.entry(list.at).bytes.whole(&scratch));
    }
    try std.testing.expectEqual(null, endpoint.log.next(0, &at, endpoint.log.reach(0).lists));

    // A tick that fails after the answer went out was seen in part. It is not committed, and the
    // simulation stays failed, so nothing runs it again as if it had not been.
    answer.fail = true;
    try std.testing.expectError(error.TickFailed, simulation.tick(.{ .milliseconds = 0 }));
    try std.testing.expect(answer.shown and answer.woken);
    try std.testing.expectEqual(.failed, simulation.state);
    try std.testing.expect(!endpoint.tick_active and !endpoint.published_early);
    try std.testing.expectEqualSlices(u8, "u", endpoint.log.entry(endpoint.log.next(0, &at, endpoint.log.reach(0).lists).?.at).bytes.whole(&scratch));
    try simulation.close(.fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromSeconds(5) }));
    try std.testing.expectEqual(@as(u64, 1), store.durableTick());
}
