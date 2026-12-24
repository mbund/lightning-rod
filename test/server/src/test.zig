const std = @import("std");
const connection_plugins = @import("connection").plugins;
const Client = @import("client").Client;
const host = @import("host");
const lightning_rod = @import("lightning_rod");
const Players = @import("players").players.Players;
const protocols = @import("protocols");
const reload = @import("reload");
const sessions = @import("sessions");
const vanilla = @import("vanilla");
const testing = std.testing;

const players_max = 4;
const session_plugins = lightning_rod.plugin.compose(.{ lightning_rod.plugin.configured(protocols.Handshake, .{}), connection_plugins(@as(*protocols.Default, undefined)) });
const plugins = lightning_rod.plugin.compose(.{
    lightning_rod.plugin.replace(vanilla.plugins(), .{lightning_rod.plugin.configured(Players, .{ .maximum = players_max, .render_distance = 8 })}),
    lightning_rod.plugin.configured(Building, .{}),
});
const Process = host.Process(@TypeOf(plugins), sessions.Network(protocols.Endpoint, @TypeOf(session_plugins), sessions.SingleSimulation));

/// Sets blocks around where players join, every tick once told to: light to make again, sections and
/// rows to write.
const Building = struct {
    pub const id = "test:building";
    pub const Configuration = struct {};
    pub const Dependencies = struct { blocks: *vanilla.WorldBlocks, worlds: *vanilla.VanillaWorlds };

    deps: Dependencies,
    random: ?std.Random = null,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Building {
        const self = try allocator.create(Building);
        self.* = .{ .deps = deps };
        return self;
    }

    pub fn tick(self: *Building) !void {
        const random = self.random orelse return;
        const lamp: u16 = @intCast(protocols.registry.blockStateId("minecraft:glowstone") orelse return error.UnknownBlockState);
        var edits: [16]vanilla.BlockEdit = undefined;
        for (&edits) |*edit| edit.* = .{
            .position = .{ .x = random.intRangeLessThan(i32, -64, 64), .y = random.intRangeLessThan(i32, 60, 80), .z = random.intRangeLessThan(i32, -64, 64) },
            .state = if (random.boolean()) lamp else 0,
        };
        try self.deps.blocks.set(self.deps.worlds.overworld, &edits, .{});
    }
};

/// A whole server over a world of its own, as `Server.run` serves one, ticked by the test.
const Running = struct {
    memory: lightning_rod.Memory,
    arena: std.heap.ArenaAllocator,
    environment: std.process.Environ.Map,
    selected: protocols.Default,
    process: *Process,

    fn open(self: *Running, directory: std.Io.Dir, name: []const u8, apart: bool) !void {
        const io = testing.io;
        self.memory = .init(std.heap.page_allocator, io);
        errdefer self.memory.deinit();
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        self.environment = .init(testing.allocator);
        errdefer self.environment.deinit();
        self.selected = try .init(testing.allocator);
        errdefer self.selected.deinit(testing.allocator);
        var path: [std.fs.max_path_bytes]u8 = undefined;
        const world = try std.fs.path.join(self.arena.allocator(), &.{ path[0..try directory.realPath(io, &path)], name });
        const init: std.process.Init = .{ .minimal = .{ .environ = .empty, .args = undefined }, .arena = &self.arena, .gpa = testing.allocator, .io = io, .environ_map = &self.environment, .preopens = .empty };
        self.process = try Process.init(&self.memory, init, .{
            .plugins = plugins,
            .network = .{
                .plugins = lightning_rod.plugin.compose(.{ lightning_rod.plugin.configured(protocols.Handshake, .{}), connection_plugins(&self.selected) }),
                .protocols = &self.selected,
                .router = .{},
                .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } },
                .max_players = players_max,
                .endpoints = &.{.{ .id = 0, .connections = players_max }},
            },
            .storage_path = world,
            .reload = null,
        }, .{});
        errdefer self.process.deinit();
        const simulation = self.process.simulation;
        try vanilla.definition_provider.configureProtocols(vanilla.definition_provider.from(@TypeOf(simulation.*), simulation), protocols.Endpoint.Protocols, self.memory.allocator("content_protocols"), &self.selected);
        self.process.parts.loops.apart = apart;
        try self.process.parts.start();
        try self.process.ready();
    }

    fn close(self: *Running) void {
        self.process.deinit();
        self.selected.deinit(testing.allocator);
        self.environment.deinit();
        self.arena.deinit();
        self.memory.deinit();
    }

    fn stop(self: *Running, deadline: std.Io.Clock.Timestamp) !void {
        try self.process.parts.leave(deadline);
        try self.process.stop();
    }

    fn address(self: *Running) !std.Io.net.IpAddress {
        var bound: std.posix.sockaddr.in = undefined;
        var length: std.posix.socklen_t = @sizeOf(@TypeOf(bound));
        if (std.os.linux.errno(std.os.linux.getsockname(self.process.network.transport.listenerDescriptor(), @ptrCast(&bound), &length)) != .SUCCESS) return error.NoAddress;
        return .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = std.mem.bigToNative(u16, bound.port) } };
    }

    fn tick(self: *Running, count: usize) !void {
        for (0..count) |_| {
            try self.process.simulation.tick(.now(testing.io));
            try self.process.simulation.poll();
            try self.process.parts.until(std.Io.Clock.now(.awake, testing.io).nanoseconds + 10 * std.time.ns_per_ms);
        }
    }
};

/// As many steps as a part may take in a tick with nobody online: a few for what the tick hands it,
/// each ring of its bell a round. One that keeps itself awake takes thousands.
const steps_idle = 32;

test "every part of a server with nobody online sleeps between ticks" {
    for ([_]bool{ true, false }) |apart| {
        var temporary = testing.tmpDir(.{});
        defer temporary.cleanup();
        var running: Running = undefined;
        try running.open(temporary.dir, "world", apart);
        defer running.close();
        // What a start leaves to do is done first.
        try running.tick(100);
        var before: [8]u64 = undefined;
        const parts = running.process.parts.loops.parts;
        for (parts, before[0..parts.len]) |*part, *steps| steps.* = part.steps.load(.monotonic);
        try running.tick(100);
        for (parts, before[0..parts.len]) |*part, steps| {
            const took = part.steps.load(.monotonic) - steps;
            errdefer std.log.err("{s} took {d} steps in 100 idle ticks", .{ part.name, took });
            try testing.expect(took <= 100 * steps_idle);
        }
        try running.stop(host.timing.shutdownDeadline(testing.io));
    }
}

test "a stop ends whatever is under way" {
    // Players still there or just gone, a world still generating or loaded again, blocks set up to
    // the last tick, and parts that rested and went on, as for a reload that failed. One that never
    // ends says in its log which part it waits on.
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    var temporary = testing.tmpDir(.{});
    defer temporary.cleanup();
    var online: usize = 0;
    var handed: usize = 0;
    for (0..32) |number| {
        var clients: [players_max]Client = undefined;
        var threads: [players_max]std.Thread = undefined;
        var count: usize = 0;
        // After the server, which closes the connections of those that stay.
        defer for (threads[0..count]) |thread| thread.join();
        var running: Running = undefined;
        // Three times over the same world, then a fresh one.
        try running.open(temporary.dir, &.{'a' + @as(u8, @intCast(number / 3))}, number % 2 == 0);
        defer running.close();
        for (0..random.uintAtMost(usize, players_max)) |index| {
            const client = &clients[index];
            client.* = .{ .io = testing.io, .address = try running.address(), .index = index };
            if (random.boolean()) client.leaves_after = random.intRangeAtMost(usize, 1, 200);
            threads[index] = try std.Thread.spawn(.{}, Client.run, .{client});
            count += 1;
        }
        running.process.simulation.get(Building).random = random;
        try running.tick(random.uintLessThan(usize, 100));
        online += running.process.simulation.get(Players).activeSlots().len;
        if (random.boolean()) {
            var image: reload.Compatibility = .{ .length = 12 };
            std.mem.writeInt(i32, image.bytes[0..4], protocols.version("26.2").protocol_number, .little);
            const network = running.process.network;
            try network.prepareReload(image);
            try running.process.parts.rest(null);
            try network.resumeReload();
            try running.process.parts.start();
            // Long enough that players are sent land by the threads they rested in and by those after.
            try running.tick(random.uintLessThan(usize, 60));
        }
        // Some leave no time to make frames of the light in memory, and some leave the rest of the
        // stop to the teardown, as a server does that failed.
        const by: std.Io.Clock.Timestamp = if (random.uintLessThan(u8, 4) == 0) .now(testing.io, .awake) else host.timing.shutdownDeadline(testing.io);
        const frames = &running.process.parts.worlds[0].terrain.streaming.deps.lighting.handed_frames;
        const before = frames.value();
        if (random.boolean()) try running.stop(by) else try running.process.parts.leave(by);
        handed += frames.value() - before;
    }
    // The stops had players, and light in memory to make into frames.
    try testing.expect(online > 0);
    try testing.expect(handed > 0);
}
