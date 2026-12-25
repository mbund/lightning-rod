//! Tests of the checks a fuzzer makes of what is prepared: that they hold while columns are edited,
//! left, come back to and read again after a restart, and fail once one message is lost.

const std = @import("std");
const chunks = @import("chunks");
const game_data = @import("game_data");
const metrics = @import("metrics");
const network = @import("networking");
const protocols = @import("minecraft_packets").protocols;
const records = @import("records");
const sessions = @import("sessions");
const storage = @import("storage");
const worlds = @import("worlds");
const lightning_rod = @import("lightning_rod");
const drift = @import("drift.zig");
const frame_check = @import("frame_check.zig");
const memory_light = @import("memory_light.zig");
const preparing = @import("preparing.zig");
const repair = @import("repair.zig");
const test_blocks = @import("test_blocks.zig");
const Eye = @import("floods.zig").Eye;
const Lighting = @import("lighting.zig").Lighting;

const Preparing = preparing.Preparing;
const Choosing = @import("choosing.zig").Choosing;
const Place = @import("choosing.zig").Place;
const DeterministicIo = storage.system.DeterministicIo;
const sections = 8;
const view_radius = 2;
/// More than two batches read at once.
const slots = Choosing.slotCount(1);
const stone: u16 = @intCast(game_data.registry.block_stone_default_state);

/// Nothing is sent in these tests.
const Sink = struct {
    pub fn notify(_: *Sink, _: std.Io) void {}
    pub fn queueReceive(_: *Sink, _: std.Io, _: network.Handle, _: []u8) network.QueueError!void {
        unreachable;
    }
    pub fn queueSend(_: *Sink, _: std.Io, _: network.Handle, _: []const std.posix.iovec_const) network.QueueError!void {
        unreachable;
    }
    pub fn close(_: *Sink, _: std.Io, _: network.Handle, _: network.CloseReason) void {
        unreachable;
    }
    pub fn releaseConnection(_: *Sink, _: std.Io, _: network.Handle) void {
        unreachable;
    }
    pub fn submit(_: *Sink, _: std.Io) !void {
        unreachable;
    }
    pub fn poll(_: *Sink, _: std.Io, _: []network.Event) !usize {
        unreachable;
    }
};

/// Hills of stone under air, with a hole through every fifth column.
const Land = struct {
    fn state(section: chunks.Section, local: usize) u16 {
        const x = section.x * 16 + @as(i32, @intCast(local % 16));
        const y = section.y * 16 + @as(i32, @intCast(local / 256));
        const z = section.z * 16 + @as(i32, @intCast(local / 16 % 16));
        const height = 56 + @mod(x * 3 + @divFloor(z, 2) * 5, 13);
        if (y > height) return 0;
        if (@mod(section.x + 2 * section.z, 5) == 0 and @mod(x, 16) == 7 and y > 20) return 0;
        return stone;
    }

    fn read(_: *Land, _: std.Io, batch: chunks.Source.Batch) void {
        for (batch.requests) |*request| {
            request.output[0] = 3;
            for (0..64) |cell| std.mem.writeInt(u16, request.output[1 + cell * 2 ..][0..2], @intCast(game_data.registry.biomeId("minecraft:plains").?), .little);
            const blocks = request.output[chunks.encoding.biome_header_bytes..];
            blocks[0] = 1;
            for (0..4096) |local| std.mem.writeInt(u16, blocks[1 + local * 2 ..][0..2], state(request.section, local), .little);
            request.result = chunks.encoding.maximum_decoded_bytes;
        }
    }
};

/// A server's prepare side and nothing else of it, for one player, over a store that outlives it.
const Fixture = struct {
    deterministic: DeterministicIo,
    io: std.Io,
    lasting: std.heap.ArenaAllocator,
    store: storage.Store,
    space: storage.Space,
    dimensions: *worlds.Worlds,
    world: u32,
    catalog: protocols.Default,
    sink: Sink,
    service: *sessions.Service,
    land: Land,

    // Made anew by a restart.
    arena: std.heap.ArenaAllocator,
    registry: metrics.Registry,
    terrain: *chunks.Chunks,
    lighting: *Lighting,
    preparing: Preparing,
    reader: chunks.Chunks.Client,
    drift: drift.Drift,
    answers: []preparing.Answer,
    /// Blocks frames are put in that have not come back.
    lent: usize,
    answered: lightning_rod.system.IndexSet,
    landed: [slots]u32,
    /// The next changes are told to nobody.
    lose: bool,

    fn init(self: *Fixture) !void {
        self.deterministic = try .init(std.testing.allocator, .{});
        errdefer self.deterministic.deinit();
        self.io = self.deterministic.io();
        self.lasting = .init(std.testing.allocator);
        errdefer self.lasting.deinit();
        const allocator = self.lasting.allocator();
        self.store = try .init(std.testing.allocator, self.io, .{ .path = "drift", .io_mode = .standard });
        errdefer self.store.deinit();
        self.dimensions = try worlds.Worlds.init(allocator, .{ .maximum = 1 }, .{ .storage = try self.store.openSpace("worlds"), .record_workspaces = try records.Workspaces.init(allocator, self.io, .{}) });
        self.world = try self.dimensions.create(.{ .name = "test:drift", .dimension = .{ .name = "test:drift", .minimum_section = 0, .section_count = sections, .skylight = true } });
        self.catalog = try protocols.Default.init(allocator);
        self.sink = .{};
        self.land = .{};
        self.service = try sessions.Service.init(allocator, self.io, .{ .context = &self.sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 1, .page_bytes = 128 * 1024, .protocols = &self.catalog.values });
        errdefer self.service.deinit();
        try self.open();
    }

    fn deinit(self: *Fixture) void {
        self.shut();
        self.service.deinit();
        self.catalog.deinit(self.lasting.allocator());
        self.store.deinit();
        self.lasting.deinit();
        self.deterministic.deinit();
    }

    fn open(self: *Fixture) !void {
        self.arena = .init(std.testing.allocator);
        errdefer self.arena.deinit();
        const allocator = self.arena.allocator();
        self.registry = try .init(std.testing.allocator, self.io, .{ .capacity = 256 });
        errdefer self.registry.deinit();
        self.lose = false;
        self.space = try self.store.openSpace(chunks.Chunks.id);
        self.terrain = try chunks.Chunks.init(allocator, self.io, .{ .cache_sections = 192, .cache_groups = 4 }, .{ .metrics = &self.registry, .storage = self.space, .record_workspaces = try records.Workspaces.init(allocator, self.io, .{}) });
        self.terrain.setSource(chunks.Source.init(&self.land, Land.read));
        self.reader = try self.terrain.client(.{ .name = "drift", .sections = 1 });
        const properties = try test_blocks.vanilla(allocator);
        properties.seal();
        self.lighting = try Lighting.init(allocator, .{ .chunk_sections = 24 }, .{ .metrics = &self.registry, .blocks = properties, .chunks = self.terrain, .worlds = self.dimensions });
        self.preparing = try .init(allocator, self.io, .{ .chunk_sections = 24, .geometry_memory = 4 * chunks.section_tables.Pages.page_bytes }, .{ .metrics = &self.registry, .chunks = self.terrain, .sessions = self.service, .worlds = self.dimensions, .lighting = self.lighting, .blocks = properties }, 1, slots, view_radius);
        try self.preparing.settle(allocator);
        try self.terrain.observe(chunks.Observer.init(self, changed));
        self.drift = try .init(allocator, &self.preparing.floods.geometry);
        self.answers = try Preparing.initAnswers(allocator, 1, view_radius);
        self.lent = 0;
        self.lend();
        self.answered = try .init(allocator, 1);
        self.terrain.attach();
    }

    fn shut(self: *Fixture) void {
        const exchange = &self.preparing.exchange;
        if (self.preparing.filling) |block| self.service.letGoOf(&.{block});
        self.service.letGoOf(exchange.lent[0..exchange.lent_count]);
        self.service.letGoOf(exchange.sealed[0..exchange.sealed_count]);
        self.terrain.stop();
        self.registry.deinit();
        self.arena.deinit();
    }

    /// Stops with all of it written, and starts over the same store.
    fn restart(self: *Fixture) !void {
        try self.terrain.checkpoint(self.space);
        self.shut();
        try self.open();
    }

    fn changed(self: *Fixture, section: chunks.Section, edits: []const chunks.BlockEdit, previous: []const u16) void {
        if (!self.lose) self.preparing.blocksChanged(section, edits, previous);
    }

    fn set(self: *Fixture, x: i32, y: i32, z: i32, state: u16) !void {
        try self.terrain.setBlock(self.world, .{ .x = x, .y = y, .z = z }, state);
    }

    fn look(self: *Fixture, x: i32, y: i32, z: i32, anew: bool) void {
        const eye: Eye = .{ .world = self.world, .point = .{ x, y, z }, .center = .{ .x = x >> 4, .z = z >> 4 }, .radius = view_radius, .there = true, .hides = true };
        self.preparing.look(&.{0}, &.{eye}, &.{anew});
    }

    fn tick(self: *Fixture) !void {
        try self.terrain.checkpoint(self.space);
        self.preparing.endTick();
    }

    /// One pass of whoever prepares.
    fn step(self: *Fixture) !void {
        while (try self.terrain.generation.processOne(self.io)) {}
        try self.terrain.poll();
        for (std.enums.values(Preparing.Produce)) |stage| _ = try self.preparing.produce(stage);
        _ = try self.preparing.prepare();
    }

    fn lend(self: *Fixture) void {
        while (self.lent < Preparing.lent_max) : (self.lent += 1) self.preparing.lend(self.service.reserveFrames(Preparing.blockBytes(self.preparing.deps.blocks)).?);
    }

    /// The slots the tick takes, their frames let go of.
    fn collect(self: *Fixture) []const u32 {
        var sealed: [Preparing.lent_max]*sessions.parcel.Block = undefined;
        const taken = self.preparing.take(&self.landed, &sealed, self.answers, &self.answered);
        self.service.letGoOf(taken.sealed);
        self.lent -= taken.sealed.len;
        self.lend();
        return taken.landed;
    }

    /// Takes them for nobody any more. How many hold a column.
    fn take(self: *Fixture) usize {
        var ready: usize = 0;
        for (self.collect()) |slot| {
            ready += @intFromBool(self.preparing.frames[slot].state == .ready);
            self.preparing.wanted[slot].store(false, .release);
        }
        return ready;
    }

    fn settle(self: *Fixture) !void {
        for (0..4096) |_| {
            try self.tick();
            try self.step();
            _ = self.take();
            if (self.preparing.idle()) return;
        }
        return error.NeverSettled;
    }

    /// Asks for a column if a slot is free.
    fn ask(self: *Fixture, x: i32, z: i32) void {
        for (self.preparing.wanted[0..slots], 0..) |*wanted, slot| {
            if (wanted.load(.acquire)) continue;
            wanted.store(true, .release);
            return self.preparing.tell(&.{.{ .slot = @intCast(slot), .world = self.world, .x = x, .z = z, .player = 0, .lit = true }});
        }
    }

    fn blocks(self: *Fixture) drift.Blocks {
        return .{ .memory = null, .store = self.reader };
    }

    fn check(self: *Fixture) !?drift.Wrong {
        return self.drift.check(&self.preparing.floods.geometry, self.blocks(), .of(&self.preparing));
    }

    fn expectRight(self: *Fixture) !void {
        try std.testing.expectEqual(@as(?drift.Wrong, null), try self.check());
    }

    /// Everything, the answer the tick holds included, once nothing is on its way.
    fn expectSettled(self: *Fixture) !void {
        try self.settle();
        const flooded = self.drift.flooded;
        try self.expectRight();
        try std.testing.expect(self.answers[0].whole);
        try std.testing.expectEqual(@as(?drift.Wrong, null), try self.drift.answer(&self.answers[0], 0, sections, self.blocks()));
        try std.testing.expectEqual(flooded + 2, self.drift.flooded);
        try std.testing.expectEqual(@as(usize, 0), self.drift.unread);
    }

    /// A column's frame as it is stored, made first if need be.
    fn frame(self: *Fixture, allocator: std.mem.Allocator, x: i32, z: i32) ![]const u8 {
        self.ask(x, z);
        try self.settle();
        try self.lighting.readFrames(&.{.{ .world = self.world, .x = x, .z = z, .dimension = self.dimensions.get(self.world).?.dimension }});
        return switch (self.lighting.frameRead(0)) {
            .ready => |view| allocator.dupe(u8, view.bytes),
            else => error.NoFrame,
        };
    }
};

test "what is prepared is of the blocks as they are, through edits, moves, floods of edits and restarts" {
    const palette = [_]u16{ stone, 0, @intCast(game_data.registry.block_glass_default_state), stone };
    // Fixed seeds, so the test fails the same way every run or never.
    for (0..4) |seed| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var home = true;
        fixture.look(8, 72, 8, true);
        try fixture.expectSettled();
        var overflowed: usize = 0;
        for (0..160) |at| {
            const burst = at == 80;
            switch (if (burst) 10 else random.uintLessThan(u8, 16)) {
                0...5 => for (0..1 + random.uintLessThan(usize, 4)) |_| {
                    try fixture.set(random.intRangeLessThan(i32, -32, 48), random.intRangeLessThan(i32, 48, 90), random.intRangeLessThan(i32, -32, 48), palette[random.uintLessThan(usize, palette.len)]);
                },
                // Away, far enough that the columns are forgotten, and back.
                6 => {
                    home = !home;
                    fixture.look(if (home) 8 else 408, 72, 8, false);
                },
                7 => if (home) fixture.look(random.intRangeLessThan(i32, -8, 24), random.intRangeLessThan(i32, 70, 100), random.intRangeLessThan(i32, -8, 24), false),
                8, 9 => fixture.ask(random.intRangeLessThan(i32, -2, 3), random.intRangeLessThan(i32, -2, 3)),
                // More sections than the change list has room for, 1024 in its four pages.
                10 => if (burst or random.uintLessThan(u8, 4) == 0) {
                    for (0..12 * 12) |column| for (0..sections) |section| {
                        const x = @as(i32, @intCast(column % 12)) * 16 - 96;
                        const z = @as(i32, @intCast(column / 12)) * 16 - 96;
                        const across = x + random.uintLessThan(u4, 15);
                        const last = random.uintLessThan(usize, 2);
                        // One of the two is another state than it was.
                        for ([_]u16{ palette[last ^ 1], palette[last] }) |state| try fixture.set(across, @as(i32, @intCast(section)) * 16 + 3, z + 5, state);
                    };
                    overflowed += @intFromBool(fixture.preparing.exchange.changes.overflow);
                },
                11, 12 => {
                    try fixture.tick();
                    _ = fixture.take();
                },
                else => try fixture.step(),
            }
            if (random.uintLessThan(u8, 8) == 0) try fixture.expectRight();
        }
        try fixture.expectSettled();
        try std.testing.expect(overflowed > 0);
        try fixture.restart();
        fixture.look(8, 72, 8, true);
        try fixture.expectSettled();
        try std.testing.expect(fixture.drift.compared > 100);
    }
}

test "one change nobody was told of is found, in the shapes and in what is seen" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.look(8, 88, 8, true);
    try fixture.expectSettled();
    // A head walled in, as nobody hears.
    fixture.lose = true;
    for ([_][3]i32{ .{ 7, 88, 8 }, .{ 9, 88, 8 }, .{ 8, 87, 8 }, .{ 8, 89, 8 }, .{ 8, 88, 7 }, .{ 8, 88, 9 } }) |at| try fixture.set(at[0], at[1], at[2], stone);
    fixture.lose = false;
    try fixture.settle();
    const geometry = &fixture.preparing.floods.geometry;
    const shape = (try fixture.drift.shapes(geometry, fixture.blocks(), .{})) orelse return error.NotFound;
    try std.testing.expectEqual(@as(usize, 5), shape.shape.section);
    try std.testing.expect((try fixture.drift.masks(geometry, fixture.blocks(), .{})) != null);
    try std.testing.expect((try fixture.drift.answer(&fixture.answers[0], 0, sections, fixture.blocks())) != null);
    // Told of any block of it, the whole section is learned again.
    try fixture.set(8, 95, 8, stone);
    try fixture.expectSettled();
}

test "a frame repaired of the blocks edited since is the one stored after, and one short of an edit is not" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    fixture.look(8, 72, 8, true);
    var readers: [2]chunks.Light.Workspace = .{ try .init(allocator), try .init(allocator) };
    var repairing: repair.Repair = try .init(allocator, fixture.lighting.sectionBaking());
    defer repairing.deinit();
    const landed = try fixture.frame(allocator, 0, 0);
    // One in the column, one in the column beside that shows a block of it, and a light.
    try fixture.set(5, 40, 5, 0);
    try fixture.set(16, 35, 5, 0);
    try fixture.set(8, 80, 8, @intCast(game_data.registry.block_glowstone_default_state));
    const after = try fixture.frame(allocator, 0, 0);
    try std.testing.expect(try frame_check.difference(landed, after, &readers) != null);

    var held: repair.Blocks = .{};
    const packer = try allocator.create(chunks.section_tables.Packer);
    packer.* = .{};
    for ([_][2]i32{ .{ 0, 0 }, .{ -1, 0 }, .{ 1, 0 }, .{ 0, -1 }, .{ 0, 1 } }, 0..) |at, column| for (0..sections) |section| {
        const lease = try fixture.reader.acquire(.{ .world = fixture.world, .x = at[0], .y = @intCast(section), .z = at[1] });
        defer lease.release();
        var states: [4096]u16 = undefined;
        for (0..256) |row| states[row * 16 ..][0..16].* = lease.view().row(@intCast(row));
        const cells = packer.pack(&states, try allocator.create(chunks.section_tables.Packed.Space)).blocks;
        if (column == 0) held.column[section] = cells else held.beside[column - 1][section] = cells;
    };
    var changed: repair.Changed = .{ .blocks = 1 << 2 | 1 << 5 };
    const light = try allocator.create(memory_light.Sections);
    const before = try readers[0].decode(landed);
    const now = try readers[1].decode(after);
    for (0..2) |layer| for (0..sections + 2) |section| {
        const levels = try allocator.create([chunks.Light.layer_bytes]u8);
        var old: [chunks.Light.layer_bytes]u8 = undefined;
        try now.layer(layer, section).write(levels);
        try before.layer(layer, section).write(&old);
        light.light[layer][section] = switch (now.layer(layer, section)) {
            .uniform => |level| .{ .uniform = level },
            else => .{ .dense = levels },
        };
        if (!std.mem.eql(u8, &old, levels)) changed.light[layer] |= @as(u32, 1) << @intCast(section);
    };
    try std.testing.expect(changed.light[0] != 0);
    try std.testing.expectEqual(@as(?frame_check.Part, null), try frame_check.difference(try repairing.make(landed, changed, &held, light), after, &readers));

    // Each section it is not told of is named.
    var short = changed;
    short.blocks = 1 << 5;
    try std.testing.expectEqual(@as(?frame_check.Part, .{ .blocks = 2 }), try frame_check.difference(try repairing.make(landed, short, &held, light), after, &readers));
    short = changed;
    short.light[0] &= short.light[0] - 1;
    const wrong = (try frame_check.difference(try repairing.make(landed, short, &held, light), after, &readers)).?;
    try std.testing.expectEqual(@as(usize, @ctz(changed.light[0])), wrong.light.section);
}

test "a frame there is is handed over before the next tick, though batches before it found none" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.look(8, 72, 8, true);
    fixture.ask(0, 0);
    try fixture.settle();
    // Nothing makes their frames meanwhile, and each pass only follows one that did something, as
    // nobody else rings. The first pass was told of all of it, so the second is what is tried.
    for (0..2 * Lighting.delivery_batch_max) |index| fixture.ask(1000 + @as(i32, @intCast(index)), 1000);
    fixture.ask(0, 0);
    var passes: usize = 0;
    while (try fixture.preparing.prepare()) passes += 1;
    try std.testing.expect(passes >= 3);
    try std.testing.expectEqual(@as(usize, 1), fixture.take());
}

/// A tick's side of a fixture as `Streaming` has it, for a player who holds nothing back.
const Player = struct {
    const radius = 5;

    fixture: *Fixture,
    choosing: Choosing,
    asks: [slots]preparing.Ask = undefined,
    /// Frames that landed while it wanted them.
    came: usize = 0,

    fn init(fixture: *Fixture) !Player {
        const allocator = fixture.arena.allocator();
        return .{ .fixture = fixture, .choosing = try .init(allocator, .{ .players = 1, .radius = radius, .tile_side = 4, .rate = .unlimited }, try Preparing.initAnswers(allocator, 1, radius), fixture.preparing.wanted) };
    }

    fn stand(self: *Player, x: i32, z: i32) void {
        const place: Place = .{ .world = self.fixture.world, .center = .{ .x = x, .z = z }, .radius = radius, .count = sections, .eye = .{ x, 5, z }, .point = .{ x * 16, 80, z * 16 }, .hides = false };
        self.choosing.placed(0, place, self.choosing.targets[0] == null, 0);
        self.fixture.preparing.look(&.{0}, &.{.{ .world = place.world, .point = place.point, .center = place.center, .radius = radius, .there = true, .hides = false }}, &.{false});
    }

    fn tick(self: *Player) !void {
        const choosing = &self.choosing;
        const prepared = &self.fixture.preparing;
        for (self.fixture.collect()) |slot| {
            const ready = prepared.frames[slot].state == .ready;
            self.came += @intFromBool(ready and prepared.wanted[slot].load(.monotonic));
            choosing.land(slot, ready);
        }
        const sender = &choosing.senders[0];
        sender.pace(sender.acknowledged +% sender.waiting, 64, .unlimited);
        const list = choosing.list(slots);
        for (list) |choice| choosing.wentOut(choice, .{ .visible = 0xff, .disclosed = 0xff, .biomes = 0xff, .truthful = 0, .painted = 0 });
        if (list.len != 0) sender.sent(@intCast(list.len));
        choosing.recycle();
        choosing.follow();
        choosing.recycle();
        choosing.ask(true, prepared.takesMore(choosing.given_up));
        for (choosing.asks[0..choosing.ask_count], self.asks[0..choosing.ask_count]) |slot, *ask| {
            const column = choosing.slots[slot].column;
            ask.* = .{ .slot = slot, .world = column.world, .x = column.x, .z = column.z, .player = 0, .lit = false };
        }
        prepared.tell(self.asks[0..choosing.ask_count]);
        choosing.ask_count = 0;
        try self.fixture.tick();
    }

    /// Slots of columns nobody wants.
    fn idle(self: *const Player) usize {
        return self.choosing.slots_used - self.choosing.slots_free_count - self.choosing.in_flight[0];
    }

    fn settle(self: *Player) !void {
        for (0..512) |_| {
            try self.tick();
            try self.fixture.step();
            if (self.choosing.settled(0)) return;
        }
        return error.NeverSettled;
    }
};

test "a player who goes elsewhere has what it wants there at the pace frames are read, however slow" {
    const read_max = Lighting.delivery_batch_max;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var player: Player = try .init(&fixture);
    for ([_]i32{ 0, 100 }) |x| {
        player.stand(x, 0);
        try player.settle();
    }
    // Their frames are kept from here on. It goes away long before all it wants is read, as a pass
    // comes every few ticks alone.
    for (0..12) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        player.stand(if (round % 2 == 0) 0 else 100, 0);
        for (0..4) |_| try player.tick();
        player.came = 0;
        _ = try fixture.preparing.prepare();
        // It stands there as they land.
        try player.tick();
        try std.testing.expectEqual(read_max, player.came);
    }
    // Land nobody made: the tiles of what it left are not made, and hold nothing up.
    for (0..12) |round| {
        errdefer std.debug.print("new land, round {d}, {d} slots of nobody\n", .{ round, player.idle() });
        player.stand(if (round % 2 == 0) 200 else 300, 0);
        for (0..4) |_| try player.tick();
        try fixture.step();
        try player.tick();
        try std.testing.expect(player.idle() <= 2 * read_max);
    }
    try player.settle();
    try std.testing.expectEqual(0, player.idle());
}

test "a frame of handed light is had before the next tick, and asked for again if none is made of it" {
    // None is made of light that went stale meanwhile.
    for ([_]bool{ false, true }) |stale| {
        errdefer std.debug.print("stale {}\n", .{stale});
        var fixture: @import("memory_light_test.zig").Fixture = undefined;
        try fixture.init(1 << 15);
        defer fixture.deinit();
        const allocator = fixture.arena.allocator();
        const io = fixture.database.io;
        const deps = fixture.service.deps;
        deps.blocks.seal();
        const glowstone: u16 = @intCast(game_data.registry.block_glowstone_default_state);
        var sink: Sink = .{};
        var catalog = try protocols.Default.init(allocator);
        const service = try sessions.Service.init(allocator, io, .{ .context = &sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = 1, .page_bytes = 128 * 1024, .protocols = &catalog.values });
        defer service.deinit();
        var prepared: Preparing = try .init(allocator, io, .{ .chunk_sections = 24, .occlusion = false }, .{ .metrics = &fixture.registry, .chunks = fixture.terrain, .sessions = service, .worlds = deps.worlds, .lighting = fixture.service, .blocks = deps.blocks }, 1, 1, view_radius);
        try prepared.settle(allocator);

        // Edited, then left with the column beside it in memory still: its light is handed, and its
        // frame is behind. Those further off are made at once, so no frame of theirs rings later.
        fixture.place(0, 0);
        try fixture.settle();
        try fixture.blocks.set(0, &.{.{ .position = .{ .x = 8, .y = 20, .z = 8 }, .state = glowstone }}, .{});
        try fixture.tick();
        fixture.place(4, 0);
        try fixture.settle();
        fixture.baking = false;

        // Asked for after the first tick, its light is ready as the second ends, and the edit beside
        // it is of the third. It lights nothing past its column, as the tick would ask for a tile to
        // solve that. From there each pass only follows one that did something, as nobody else
        // rings.
        const block = service.reserveFrames(Preparing.blockBytes(deps.blocks)).?;
        defer service.letGoOf(&.{block});
        prepared.lend(block);
        prepared.wanted[0].store(true, .release);
        prepared.tell(&.{.{ .slot = 0, .world = 0, .x = 0, .z = 0, .player = 0, .lit = true }});
        for (0..3) |ticks| {
            if (stale and ticks == 2) try fixture.blocks.set(0, &.{.{ .position = .{ .x = 24, .y = 17, .z = 8 }, .state = stone }}, .{});
            try fixture.tick();
            prepared.endTick();
            _ = try prepared.prepare();
            try std.testing.expect(fixture.service.frameAwaited(0, 0, 0));
        }
        for (0..if (stale) 2 else 1) |gap| {
            // Memory rings as it answers, so a pass may come before the tick's end is told of here.
            if (gap == 1) try fixture.tick();
            for (0..256) |_| {
                var progressed = try fixture.terrain.generation.processBatch(io) != 0;
                progressed = try fixture.terrain.pass() or progressed;
                for (std.enums.values(Preparing.Produce)) |stage| progressed = try prepared.produce(stage) or progressed;
                progressed = try prepared.prepare() or progressed;
                if (!progressed) break;
            } else return error.NeverQuiet;
            // With none made of it, memory is asked again, and answers as the tick ends.
            const waits = stale and gap == 0;
            try std.testing.expectEqual(@as(usize, @intFromBool(waits)), prepared.parked_count);
            try std.testing.expectEqual(waits, fixture.service.frameAwaited(0, 0, 0));
        }
        try std.testing.expectEqual(@as(usize, 1), prepared.exchange.landed_count);
    }
}

test "one change nobody was told of is found where only the all air mark is off, and a leftover palette entry is not one" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const glass: u16 = @intCast(game_data.registry.block_glass_default_state);
    fixture.look(8, 72, 8, true);
    try fixture.set(3, 90, 3, glass);
    try fixture.expectSettled();
    // Told that it went, the section is learned from a palette that names glass still.
    try fixture.set(3, 90, 3, 0);
    try fixture.expectSettled();
    try std.testing.expect(fixture.drift.loose > 0);
    try fixture.set(3, 90, 3, glass);
    try fixture.expectSettled();
    fixture.lose = true;
    try fixture.set(3, 90, 3, 0);
    fixture.lose = false;
    try fixture.settle();
    const wrong = (try fixture.drift.shapes(&fixture.preparing.floods.geometry, fixture.blocks(), .{})) orelse return error.NotFound;
    try std.testing.expectEqual(@as(usize, 5), wrong.shape.section);
    try std.testing.expect(wrong.shape.what == .air and wrong.shape.held == false);
}
