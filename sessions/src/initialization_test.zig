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
    notifications: usize = 0,
    pub fn closed(self: *Hooks, _: network.Handle) void {
        self.closed_count += 1;
    }
    pub fn notify(self: *Hooks, _: std.Io) void {
        _ = @atomicRmw(usize, &self.notifications, .Add, 1, .monotonic);
    }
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
    pub fn submit(_: *Hooks, _: std.Io) !void {
        unreachable;
    }
    pub fn poll(_: *Hooks, _: std.Io, _: ?std.Io.Timeout, _: []network.Event) !usize {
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
        .output_bytes = 1024 * 1024,
        .output_reserve = 256 * 1024,
        .credit_bytes = 512,
        .pages = 4,
        .page_bytes = 128,
        .protocols = &protocols.values,
        .max_input_bytes = 509,
        .input_work = input_work,
    });
}

test "input rounds preserve borrowed suffixes and reserve progress before sharing burst work" {
    var hooks: Hooks = .{};
    const endpoint = try createEndpointWithInputWork(std.testing.allocator, &hooks, .{ .guaranteed = .{ .operations = 1, .bytes = 1 }, .burst = .{ .operations = 1, .bytes = 512 } });
    defer endpoint.deinit();
    const first = [_][]const u8{ "a", "b", "c", "d", "e", "f" };
    const second = [_][]const u8{ "g", "h", "i", "j", "k", "l" };
    for ([_][]const []const u8{ &first, &second }, 0..) |packets, index| try std.testing.expect(endpoint.push(.{ .input = .{ .handle = .{ .index = index, .generation = 1 }, .protocol = 1, .packets = .{ .packets = packets } } }));
    var consumed: [2]usize = .{ 0, 0 };
    for (0..4) |round| {
        endpoint.beginTick();
        var counts: [2]usize = .{ 0, 0 };
        for (endpoint.input_events) |event| {
            var packets = event.input.packets;
            const index = event.input.handle.index;
            while (try packets.next()) |packet| {
                const original = if (index == 0) first[consumed[index]] else second[consumed[index]];
                try std.testing.expectEqual(original.ptr, packet.ptr);
                consumed[index] += 1;
                counts[index] += 1;
            }
        }
        try std.testing.expect(counts[0] + counts[1] <= 3);
        if (round < 2) {
            try std.testing.expectEqual(@as(usize, if (round == 0) 2 else 1), counts[0]);
            try std.testing.expectEqual(@as(usize, if (round == 0) 1 else 2), counts[1]);
        }
        endpoint.endTick(true);
        for (endpoint.releases) |*release| _ = release.swap(0, .acquire);
    }
    try std.testing.expectEqual([2]usize{ 6, 6 }, consumed);
    try std.testing.expectEqual(@as(usize, 0), endpoint.pending_input_count);
}

test "large input packets take fair burst turns and shutdown releases deferred loans" {
    var hooks: Hooks = .{};
    const endpoint = try createEndpointWithInputWork(std.testing.allocator, &hooks, .{ .guaranteed = .{ .operations = 1, .bytes = 1 }, .burst = .{ .operations = 1, .bytes = 512 } });
    defer endpoint.deinit();
    const bytes: [400]u8 = @splat(7);
    const packets = [_][]const u8{ &bytes, &bytes };
    for (0..2) |index| try std.testing.expect(endpoint.push(.{ .input = .{ .handle = .{ .index = index, .generation = 1 }, .protocol = 1, .packets = .{ .packets = &packets } } }));
    for (0..2) |round| {
        endpoint.beginTick();
        try std.testing.expectEqual(@as(usize, 1), endpoint.input_events.len);
        try std.testing.expectEqual(round, endpoint.input_events[0].input.handle.index);
        try std.testing.expectEqual(@as(usize, 1), endpoint.input_events[0].input.packets.packets.len);
        endpoint.endTick(true);
        try std.testing.expectEqual(@as(u32, 0), endpoint.releases[round].load(.acquire));
    }
    const notifications = hooks.notifications;
    endpoint.discardInputs();
    try std.testing.expectEqual(notifications + 1, hooks.notifications);
    for (endpoint.releases) |*release| try std.testing.expectEqual(@as(u32, 1), release.swap(0, .acquire));
    try std.testing.expectEqual(@as(usize, 0), endpoint.pending_input_count);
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
fn createWorker(allocator: std.mem.Allocator, hooks: *Hooks, router: *router_module.SingleSimulation, endpoints: []const *service_module.Service) !*Worker {
    return Worker.init(allocator, transport(hooks), .{
        .connections = 2,
        .max_players = 1,
        .buffer_bytes = 512,
        .max_pending_wire_bytes = 1024,
        .protocols = &protocols,
        .compression_threshold = null,
        .hooks = hooks,
        .router = router,
        .destinations = &.{0},
    }, endpoints);
}

test "typed destinations survive endpoint growth and reordering" {
    const Key = struct { uuid: u128, region: enum { primary, secondary } };
    const Router = struct {
        pub const Destination = Key;
        decision: router_module.Route(Key),
        pub fn route(self: *@This(), _: protocol.Profile) router_module.Route(Key) {
            return self.decision;
        }
    };
    const TypedWorker = worker_module.Worker(Endpoint, Hooks, Router);
    const home: Key = .{ .uuid = 0xfedcba98765432100123456789abcdef, .region = .secondary };
    const other: Key = .{ .uuid = 7, .region = .primary };
    const added: Key = .{ .uuid = 9, .region = .primary };
    var hooks: Hooks = .{};
    const first = try createEndpoint(std.testing.allocator, &hooks);
    defer first.deinit();
    const second = try createEndpoint(std.testing.allocator, &hooks);
    defer second.deinit();
    const third = try createEndpoint(std.testing.allocator, &hooks);
    defer third.deinit();
    for ([_]usize{ 2, 3 }) |count| {
        var ids = if (count == 2) [_]Key{ home, other, added } else [_]Key{ added, other, home };
        const endpoints = if (count == 2) [_]*service_module.Service{ first, second, third } else [_]*service_module.Service{ third, second, first };
        const expected: usize = if (count == 2) 0 else 2;
        var router: Router = .{ .decision = .{ .destination = home } };
        const worker = try TypedWorker.init(std.testing.allocator, transport(&hooks), .{
            .connections = 2,
            .max_players = 1,
            .buffer_bytes = 512,
            .max_pending_wire_bytes = 1024,
            .protocols = &protocols,
            .compression_threshold = null,
            .hooks = &hooks,
            .router = &router,
            .destinations = ids[0..count],
        }, endpoints[0..count]);
        defer worker.deinit();
        ids[expected] = added;
        var player: protocol.Profile = .{ .connection = .{ .index = 0, .generation = 1 }, .protocol = 1, .uuid = 123, .name = "player" };
        const selected = worker.select(player);
        try std.testing.expectEqual(expected, selected.destination);
        try std.testing.expect(worker.endpoints[selected.destination] == first);
        player.connection.generation += 1;
        router.decision = .{ .destination = .{ .uuid = home.uuid, .region = .primary } };
        try std.testing.expectEqual(router_module.Route(usize).reject, worker.select(player));
        router.decision = .pending;
        try std.testing.expectEqual(router_module.Route(usize).pending, worker.select(player));
        router.decision = .reject;
        try std.testing.expectEqual(router_module.Route(usize).reject, worker.select(player));
    }
}

test "what a tick sends is handed over once, as it ends" {
    var hooks: Hooks = .{};
    const endpoint = try createEndpoint(std.testing.allocator, &hooks);
    defer endpoint.deinit();
    const handle: network.Handle = .{ .index = 0, .generation = 1 };
    endpoint.credit[0].store((@as(u64, 1) << 32) | service_module.Service.active, .release);
    endpoint.beginTick();
    for (0..2) |i| {
        var packet = try endpoint.reserve(8);
        defer packet.cancel();
        packet.bytes[0] = @intCast(i + 1);
        try packet.publish(1, &.{handle});
        // Not while the tick goes on, whoever asks.
        endpoint.flush();
        try std.testing.expectEqual(@as(u64, 0), endpoint.log.published.load(.acquire));
    }
    endpoint.endTick(true);
    try std.testing.expectEqual(@as(usize, 0), hooks.notifications);
    endpoint.flush();
    try std.testing.expectEqual(@as(usize, 1), hooks.notifications);
    try std.testing.expectEqual(endpoint.log.position(), endpoint.log.published.load(.acquire));
    for (0..2) |i| try std.testing.expectEqual(@as(u8, @intCast(i + 1)), endpoint.take().?.bytes[0]);
    try std.testing.expect(endpoint.take() == null);
    endpoint.flush();
    try std.testing.expectEqual(@as(usize, 1), hooks.notifications);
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

fn initialize(allocator: std.mem.Allocator) !void {
    var hooks: Hooks = .{};
    var router: router_module.SingleSimulation = .{};
    const endpoint = try createEndpoint(allocator, &hooks);
    defer endpoint.deinit();
    const endpoints = [_]*service_module.Service{endpoint};
    const worker = try createWorker(allocator, &hooks, &router, &endpoints);
    worker.deinitUnstarted();
}
test "worker initialization allocation failures release owned buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, initialize, .{});
}

test "background publication rejects a packet encoded across a gameplay tick" {
    var hooks: Hooks = .{};
    const endpoint = try createEndpoint(std.testing.allocator, &hooks);
    defer endpoint.deinit();
    const handle: network.Handle = .{ .index = 0, .generation = 1 };
    endpoint.credit[0].store((@as(u64, 1) << 32) | service_module.Service.active | 512, .release);
    var stale = try endpoint.reserveBackground(8, endpoint.backgroundEpoch());
    defer stale.cancel();
    stale.bytes[0] = 1;
    endpoint.beginTick();
    try std.testing.expectError(error.Backpressured, endpoint.reserveBackground(8, endpoint.backgroundEpoch()));
    endpoint.endTick(true);
    try std.testing.expectError(error.Backpressured, stale.publish(1, &.{handle}));
    try std.testing.expect(endpoint.take() == null);
    var current = try endpoint.reserveBackground(8, endpoint.backgroundEpoch());
    defer current.cancel();
    current.bytes[0] = 2;
    try current.publish(1, &.{handle});
    try std.testing.expectEqual(@as(u8, 2), endpoint.take().?.bytes[0]);
}

test "output progress wakes independent producers and detaches their events" {
    var hooks: Hooks = .{};
    const endpoint = try createEndpoint(std.testing.allocator, &hooks);
    defer endpoint.deinit();
    var a: std.Io.Event = .unset;
    var b: std.Io.Event = .unset;
    try endpoint.subscribeOutput(&a);
    defer endpoint.unsubscribeOutput(&a);
    try endpoint.subscribeOutput(&b);
    try std.testing.expectError(error.DuplicateOutputSubscription, endpoint.subscribeOutput(&a));
    endpoint.notifyOutput(std.testing.io);
    try std.testing.expect(a.isSet());
    try std.testing.expect(b.isSet());
    endpoint.unsubscribeOutput(&b);
    a.reset();
    b.reset();
    endpoint.notifyOutput(std.testing.io);
    try std.testing.expect(a.isSet());
    try std.testing.expect(!b.isSet());
}

test "a held output reservation cannot publish after shutdown begins" {
    var hooks: Hooks = .{};
    const endpoint = try createEndpoint(std.testing.allocator, &hooks);
    defer endpoint.deinit();
    const handle: network.Handle = .{ .index = 0, .generation = 1 };
    endpoint.credit[0].store((@as(u64, 1) << 32) | service_module.Service.active | 512, .release);
    var packet = try endpoint.reserveBackground(8, endpoint.backgroundEpoch());
    packet.bytes[0] = 1;
    endpoint.stopping.store(true, .release);
    try std.testing.expectError(error.Closed, packet.publish(1, &.{handle}));
    try std.testing.expect(endpoint.take() == null);
}

test "fanout batches protocols while preserving independent target arrival" {
    const First = struct {
        pub const protocol_number: i32 = 1;
    };
    const Second = struct {
        pub const protocol_number: i32 = 2;
    };
    const Arguments = struct { value: u8, calls: *[2]usize };
    const Encoder = struct {
        pub fn writeGroup(comptime Version: type, buffers: []const []u8, lengths: []usize, arguments: Arguments) !void {
            arguments.calls[Version.protocol_number - 1] += 1;
            buffers[0][0] = @intCast(Version.protocol_number);
            buffers[0][1] = arguments.value;
            lengths[0] = 2;
        }
    };
    var hooks: Hooks = .{};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const endpoint = try service_module.Service.init(failing.allocator(), std.testing.io, transport(&hooks), .{
        .connections = 3,
        .credit_bytes = 512,
        .pages = 4,
        .page_bytes = 128,
        .protocols = &.{ .{ .number = 1 }, .{ .number = 2 } },
    });
    defer endpoint.deinit();
    for (endpoint.credit, 0..) |*credit, index| credit.store((@as(u64, 1) << 32) | if (index == 2) 0 else service_module.Service.active, .release);
    const targets = [_]service_module.Service.Target{
        .{ .handle = .{ .index = 1, .generation = 1 }, .protocol = 2 },
        .{ .handle = .{ .index = 0, .generation = 1 }, .protocol = 1 },
        .{ .handle = .{ .index = 2, .generation = 1 }, .protocol = 1 },
    };
    var delivered: [3]service_module.Service.Delivery = undefined;
    var calls: [2]usize = @splat(0);
    const allocated = failing.alloc_index;
    failing.fail_index = allocated;
    try endpoint.fanout(.{ First, Second }, Encoder, &targets, Arguments{ .value = 77, .calls = &calls }, &.{8}, &delivered);
    try std.testing.expectEqual(allocated, failing.alloc_index);
    try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, &calls);
    try std.testing.expectEqualSlices(service_module.Service.Delivery, &.{ .queued, .queued, .closed }, &delivered);
    for ([_][2]u8{ .{ 1, 77 }, .{ 2, 77 } }, [_]u32{ 0, 1 }) |bytes, index| {
        const packet = endpoint.take().?;
        try std.testing.expectEqualSlices(u8, &bytes, packet.bytes);
        try std.testing.expect(packet.recipients.len == 1 and packet.recipients.at(0).index == index);
        try std.testing.expectEqual(@as(i32, bytes[0]), packet.meta.protocol);
    }
    try std.testing.expect(endpoint.take() == null);
}

test "ending a tick releases the input batch with one notification" {
    var hooks: Hooks = .{};
    const endpoint = try createEndpoint(std.testing.allocator, &hooks);
    defer endpoint.deinit();
    defer for (endpoint.releases) |*release| release.store(0, .release);
    for (0..2) |index| try std.testing.expect(endpoint.push(.{ .input = .{
        .handle = .{ .index = @intCast(index), .generation = 1 },
        .protocol = 1,
        .packets = .{ .packets = &.{"packet"} },
    } }));
    endpoint.beginTick();
    try std.testing.expectEqual(@as(usize, 2), endpoint.input_events.len);
    const before = hooks.notifications;
    endpoint.endTick(true);
    try std.testing.expectEqual(before + 1, hooks.notifications);
    try std.testing.expectEqual(@as(u64, 0), endpoint.backgroundEpoch() & 1);
    for (endpoint.releases[0..2]) |*release| try std.testing.expectEqual(@as(u32, 1), release.load(.acquire));
    try std.testing.expectEqual(@as(usize, 3), endpoint.activity[0].load(.acquire));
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
        .buffer_bytes = 512,
        .max_pending_wire_bytes = 1024,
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

test "prepared publications charge decoded capacity through cancellation batching and groups" {
    var hooks: Hooks = .{};
    const endpoint = try createEndpoint(std.testing.allocator, &hooks);
    defer endpoint.deinit();
    const handle: network.Handle = .{ .index = 0, .generation = 1 };
    for (0..3) |mode| {
        endpoint.credit[0].store(@as(u64, 1) << 32 | service_module.Service.active | 512, .release);
        var packet = try endpoint.reserve(128);
        @memset(packet.bytes[0..8], 37);
        packet.prepare(100);
        if (mode == 0) {
            var credits = endpoint.reserveRecipients(&.{packet}, &.{handle});
            credits.finish(&packet, handle, 8);
            credits.release();
            packet.cancel();
            try std.testing.expectEqual(@as(usize, 512), endpoint.outputCredit(handle));
            continue;
        }
        if (mode == 1) {
            var recipients = [_]network.Handle{handle};
            var accepted: [1]usize = undefined;
            endpoint.publishManyReady(&.{.{ .packet = &packet, .length = 8, .recipients = &recipients }}, &accepted);
            try std.testing.expectEqual(@as(usize, 1), accepted[0]);
        } else {
            var result = [_]service_module.Service.Delivery{.backpressured};
            endpoint.publishGroups(&.{.{ .packets = &.{.{ .packet = &packet, .length = 8 }}, .protocol = 1, .targets = &.{.{ .handle = handle, .protocol = 1 }}, .delivered = &result }});
            try std.testing.expectEqual(service_module.Service.Delivery.queued, result[0]);
        }
        endpoint.flush();
        try std.testing.expectEqual(@as(usize, 512 - endpoint.framedBound(100)), endpoint.outputCredit(handle));
        const sent = endpoint.take().?;
        try std.testing.expectEqual(@as(usize, 8), sent.bytes.len);
        try std.testing.expectEqual(@as(u32, 100), sent.meta.decoded);
        try std.testing.expect(endpoint.take() == null);
        try std.testing.expectEqual(@as(usize, 512), endpoint.outputCredit(handle));
    }
}

test "input lent before a tick grows until the tick takes it" {
    var hooks: Hooks = .{};
    const endpoint = try createEndpoint(std.testing.allocator, &hooks);
    defer endpoint.deinit();
    const packets = [_][]const u8{ "move", "end", "use", "late" };
    try std.testing.expect(endpoint.push(.{ .input = .{ .handle = .{ .index = 0, .generation = 1 }, .protocol = 1, .packets = .{ .packets = packets[0..2] } } }));
    // An action arriving before the tick joins the batch already waiting.
    try std.testing.expect(endpoint.extendInput(0, 3));
    endpoint.beginTick();
    // Once the tick holds the batch, it grows no more: what comes next waits for it.
    try std.testing.expect(!endpoint.extendInput(0, 4));
    var seen: usize = 0;
    for (endpoint.input_events) |event| {
        var incoming = event.input.packets;
        while (try incoming.next()) |packet| {
            try std.testing.expectEqual(packets[seen].ptr, packet.ptr);
            seen += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), seen);
    endpoint.endTick(true);
    try std.testing.expectEqual(@as(u32, 1), endpoint.releases[0].swap(0, .acquire));
    try std.testing.expect(!endpoint.extendInput(0, 4));
}

test "a prepared packet is charged the frame it goes out as" {
    var endpoint: service_module.Service = undefined;
    endpoint.config = .{ .protocols = &.{}, .compression_threshold = 256 };
    // Compressed at its size, a prepared packet goes out as stored.
    try std.testing.expectEqual(@as(usize, 300), endpoint.chargedLength(300, 4000));
    // Below the threshold, or with compression off, it goes out decoded.
    try std.testing.expectEqual(@as(usize, 200), endpoint.chargedLength(100, 200));
    endpoint.config.compression_threshold = null;
    try std.testing.expectEqual(@as(usize, 4000), endpoint.chargedLength(300, 4000));
    // A packet that is not prepared goes out as its bytes, compressed or not.
    try std.testing.expectEqual(@as(usize, 300), endpoint.chargedLength(300, 0));
}
