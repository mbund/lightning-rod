//! A server as the bench and the fuzzer run one: its store in a directory, its sessions, its
//! simulation and the threads beside it, and the tick each of them advances it by.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Chunks = @import("chunks").Chunks;
const Inventories = @import("inventories").Inventories;
const Players = @import("players").players.Players;
const Visibility = @import("replication").visibility.Visibility;
const sessions = @import("sessions");
const network = @import("networking");
const protocols = @import("protocols");
const tps = @import("tps");
const game_data = @import("game_data");
const entities = @import("entities");
const Streaming = @import("terrain").streaming.Streaming;
const Terrain = @import("terrain").terrain.Terrain;
const GenerationWorker = @import("chunks").GenerationWorker;
const loop = lightning_rod.system.loop;
const Tape = @import("tape.zig").Tape;

/// With --stream, the terrain work a server does beside the simulation, done on the same thread
/// after each tick, so players' streams open and entities reach them, the same every run. Stepped,
/// its steps are the caller's to take between ticks.
pub var streamed: ?*Terrain = null;
pub var stepping = false;
/// The fuzz runner's: the run whose ticks record their inputs, and the run that replays them.
pub var recording: ?*Tape = null;
pub var replaying: ?*Tape = null;

/// Whether each tick holds tracking to the rule, as `--check-tracking` asks.
pub var checking_tracking = false;

/// Each player's stream of packets so far, hashed, when digests are asked: what clients receive,
/// however replication groups its sends.
pub var wire_streams: []u64 = &.{};
/// Bytes every client got over the measured ticks, every packet's, for runs to be held to.
pub var measured_bytes: u64 = 0;
/// What of the tick time so far was terrain's pass, which a server runs beside the tick.
pub var terrain_time: u64 = 0;
pub var measuring = false;
/// Where server opens and releases are counted and timed, for whoever reports them.
pub var starts: ?*Starts = null;

/// Server opens and releases, counted and timed by a real clock: a server's own may be simulated.
pub const Starts = struct {
    io: std.Io,
    opens: Timed = .{},
    releases: Timed = .{},
    /// Tiles terrain solved in the starts after a crash or a stop, and the most in one. Counts, the
    /// same in every run of a seed.
    tile_solves: u64 = 0,
    tile_solves_most: u64 = 0,
    /// Of those, solves for nothing: none of the tile's frames kept, or no block of it changed
    /// since its frames were.
    tile_wasted: u64 = 0,
    restarts: u64 = 0,

    pub const Timed = struct {
        count: u64 = 0,
        nanoseconds: u64 = 0,

        fn add(self: *Timed, since: i96, until: i96) void {
            std.debug.assert(until >= since);
            self.count += 1;
            self.nanoseconds += @intCast(until - since);
        }

        pub fn meanMilliseconds(self: Timed) f64 {
            if (self.count == 0) return 0;
            return @as(f64, @floatFromInt(self.nanoseconds)) / @as(f64, @floatFromInt(self.count)) / std.time.ns_per_ms;
        }
    };

    fn now(self: *const Starts) i96 {
        return std.Io.Clock.now(.awake, self.io).nanoseconds;
    }
};

/// Where the longest waits of a run are measured, tick by tick, for whoever reports them.
pub var waits: ?*Waits = null;

/// The longest waits of a run in ticks, measured and not checked: a column a player's view takes,
/// from when it came into the view until it was sent, and a column the tick holds, from when it
/// came until it was lit. Each tick looks at every column of each view and every column held.
pub const Waits = struct {
    allocator: std.mem.Allocator,
    /// The server whose columns are followed: a crash or a replay starts them again.
    simulation: ?*Simulation = null,
    ticks: u64 = 0,
    delivery_most: u64 = 0,
    unlit_most: u64 = 0,
    /// By player, then by column of the view's square, wrapped.
    views: []Since = &.{},
    side: usize = 0,
    /// By row of the tick's columns.
    rows: []Since = &.{},

    const Since = struct { world: u32 = 0, x: i32 = 0, z: i32 = 0, since: u64 = 0, seen: u64 = 0 };

    pub fn deinit(self: *Waits) void {
        self.allocator.free(self.views);
        self.allocator.free(self.rows);
    }

    fn observe(self: *Waits, simulation: *Simulation, terrain: *Terrain) !void {
        const streaming = terrain.streaming;
        const memory = streaming.deps.lighting.memory orelse return;
        const blocks = simulation.get(vanilla.WorldBlocks);
        if (self.simulation != simulation) {
            self.simulation = simulation;
            const radius: usize = @intCast(streaming.deps.players.config.render_distance);
            self.side = 2 * radius + 1;
            self.allocator.free(self.views);
            self.views = &.{};
            self.views = try self.allocator.alloc(Since, streaming.views.len * self.side * self.side);
            @memset(self.views, .{});
            self.allocator.free(self.rows);
            self.rows = &.{};
            self.rows = try self.allocator.alloc(Since, memory.light.counts.len);
            @memset(self.rows, .{});
        }
        self.ticks += 1;
        var rows = blocks.deps.domains.simulation.iterator(.readable);
        while (rows.next()) |change| {
            const unlit = !blocks.thereRow(change.row) or !memory.light.isLit(change.row);
            self.unlit_most = @max(self.unlit_most, self.waited(&self.rows[change.row], change.column.world, change.column.x, change.column.z, unlit));
        }
        const radius: i32 = @intCast(self.side / 2);
        for (streaming.views, 0..) |view, index| {
            if (view.handle == null) continue;
            var z = view.center.z - radius;
            while (z <= view.center.z + radius) : (z += 1) {
                var x = view.center.x - radius;
                while (x <= view.center.x + radius) : (x += 1) {
                    const sent = streaming.sentInView(index, .{ .x = x, .z = z }) orelse continue;
                    const wrap: i32 = @intCast(self.side);
                    const place = (index * self.side + @as(usize, @intCast(@mod(z, wrap)))) * self.side + @as(usize, @intCast(@mod(x, wrap)));
                    self.delivery_most = @max(self.delivery_most, self.waited(&self.views[place], view.world, x, z, !sent));
                }
            }
        }
    }

    /// Ticks a column has waited, counting this one, if it still waits, else none. A column not
    /// seen at the last tick starts again.
    fn waited(self: *const Waits, entry: *Since, world: u32, x: i32, z: i32, waiting: bool) u64 {
        const same = entry.seen + 1 == self.ticks and entry.world == world and entry.x == x and entry.z == z;
        entry.* = .{ .world = world, .x = x, .z = z, .seen = self.ticks, .since = if (!waiting) 0 else if (same and entry.since != 0) entry.since else self.ticks };
        return if (waiting) self.ticks - entry.since + 1 else 0;
    }
};

/// boss_bar in 1.21.8, the release the check builds: other releases hash it too.
const boss_bar_id: ?u8 = if (protocols.implementations[0].protocol_number == 772) 9 else null;

pub const Mode = enum { idle, moving, one_moving, spread, hidden, boundary };
pub const Protocol = protocols.implementations[0].Protocol;
pub const Sink = struct {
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
    pub fn poll(_: *Sink, _: std.Io, _: []network.Event) !usize {
        unreachable;
    }
};

const Policy = struct {
    pub const id = "benchmark:visibility";
    pub const Configuration = struct {};
    pub const Dependencies = struct { visibility: *Visibility };
    layer: Visibility.Layer,
    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Policy {
        const self = try allocator.create(Policy);
        self.* = .{ .layer = try deps.visibility.createLayer() };
        return self;
    }
};
const defaults = lightning_rod.plugin.compose(.{ vanilla.plugins(), lightning_rod.plugin.configured(tps.Tps, .{}), lightning_rod.plugin.configured(Policy, .{}) });
pub const Simulation = lightning_rod.Simulation(@TypeOf(defaults));

/// What a server is opened with: the bench's options a server reads, the rest being its scenes'.
pub const Setup = struct {
    /// Players the server has room for, and is sized by, those it places among them.
    slots: usize = 32,
    /// Columns players keep in view, and simulate, each way.
    view_distance: i32 = 8,
    simulation_distance: i32 = 8,
    instrumentation: bool = true,
    /// Timers only a close look wants, each plugin's tick among them.
    detailed_timers: bool = false,
    /// Players in survival, whom monsters attack, rather than creative.
    survival: bool = false,
    herd: bool = true,
    /// Block edits mobs hold for their paths. Past them they answer early.
    mob_edits: u32 = 16384,
    /// After every measured tick, the kernel drops what it caches of the world's files.
    drop_page_cache: bool = false,
    vanilla_item_sync: bool = false,
    /// Streams chunks to the players after each tick, as the terrain thread does.
    stream: bool = false,
    /// The keeper holds each row handed over to what its table stores.
    audit: bool = false,
    digest: bool = false,
    /// One thread and buffered reads, as a simulated disk needs: the keeper and maintenance stepped
    /// by the caller between ticks, and terrain and its generation too, on the tick's thread.
    /// Otherwise storage runs through io_uring, as servers run.
    stepped: bool = false,
    /// The store's budgets in place of its own: small, a short run commits its pages and replaces
    /// its WAL many times.
    budgets: ?struct { maximum_wal_pages: u32, checkpoint_bytes: u64 } = null,
    /// Where the store names a file it found damaged, opening or later.
    damage: ?*lightning_rod.storage.Damage = null,
    /// The simulated disk the server runs on, if any: what it submits completes on it as the
    /// disk's latency draws.
    simulated: ?*lightning_rod.storage.system.SimulatedDisk = null,
    /// Pages the store caches, and the bytes of the keeper's ring.
    cache_pages: usize = (lightning_rod.storage.Resources.Configuration{}).cache_pages,
    ring_bytes: usize = (lightning_rod.records.Keeper.Configuration{}).ring_bytes,
    /// Which of the keeper and maintenance take turns between a stepped server's ticks.
    turns: Turns = .both,
    /// The entities' memory besides what players take, in place of the default.
    entity_memory: ?usize = null,
    /// The memory of the blocks and light the tick reads, in place of what every player apart takes.
    block_memory: ?usize = null,
};

/// Which of the threads beside the tick take turns between ticks. One left out still runs whenever
/// it is waited on.
pub const Turns = enum { both, keeper, maintenance };

/// A server as the bench runs one: its store in a directory, its sessions, its simulation and the
/// threads beside it. Opened again on the same directory after a crash, it restarts from the
/// store's last checkpoint, as a server that stopped does.
pub const Server = struct {
    io: std.Io,
    memory: lightning_rod.Memory,
    backing: std.mem.Allocator,
    store: lightning_rod.storage.Store,
    /// The store's resources, on a simulated disk: they carry it to the store's batches.
    resources: ?*lightning_rod.storage.Resources = null,
    turns: Turns = .both,
    /// What the store counts of what it writes, and the log that keeps rows between commits if there is one.
    store_metrics: lightning_rod.metrics.Registry,
    keeper: *lightning_rod.records.Keeper,
    /// The page cache belongs to the file, so descriptors of our own can drop it.
    cached_files: [2]?std.Io.File = .{ null, null },
    sink: Sink = .{},
    catalog: protocols.Default,
    service: *sessions.Service,
    simulation: *Simulation,
    /// The parts beside the tick, on threads of their own unless the server is stepped.
    apart: Apart = .{},
    terrain: Terrain = undefined,
    /// The terrain step a stepped server takes next.
    terrain_next: usize = 0,
    /// The keeper's commits as the simulation closed: none follows until the keeper stops.
    closed_commits: ?u64 = null,
    /// Where the store names a file it found damaged or the disk had no room for, if the scene
    /// gave none of its own.
    halted: lightning_rod.storage.Damage = .{},
    damage: *lightning_rod.storage.Damage = undefined,
    handles: []sessions.Handle,
    buffers: [2][][64]u8,
    payloads: [2][][1][]const u8,
    /// Whether it was started from what a crash or a stop left.
    start: Start = .fresh,

    pub const Start = enum { fresh, restart };

    /// The disk's part, and generation for what terrain reads ahead of the tick, which steps terrain
    /// itself. A server has terrain and its network apart as well.
    const Apart = struct {
        disk: lightning_rod.records.Disk = undefined,
        worker: GenerationWorker = undefined,
        parts: [2]loop.Part = undefined,
        loops: loop.Loops = .{ .io = undefined, .parts = &.{} },

        fn start(self: *Apart, server: *Server) !void {
            self.disk = .{ .keeper = server.keeper };
            self.worker = .{ .queue = server.simulation.get(Chunks).generation };
            self.parts = .{ self.worker.part(0), self.disk.part() };
            self.loops = .{ .io = server.io, .parts = &self.parts };
            try self.disk.start(true);
            try self.loops.start();
        }

        /// From then on whoever waits for the keeper steps it.
        fn stop(self: *Apart) void {
            self.loops.rest(null) catch {};
        }
    };

    /// Startup, in place: fresh, the players are placed as the scene has them, and restarted, the
    /// checkpoint has them.
    pub fn open(self: *Server, allocator: std.mem.Allocator, io: std.Io, options: Setup, count: usize, mode: Mode, path: []const u8, start: Start, fuzzed: bool) !void {
        const opening = if (starts) |timing| timing.now() else 0;
        self.start = start;
        self.io = io;
        self.memory = lightning_rod.Memory.init(allocator, io);
        errdefer self.memory.deinit();
        self.cached_files = .{ null, null };
        self.turns = options.turns;
        self.sink = .{};
        self.apart = .{};
        self.halted = .{};
        self.damage = options.damage orelse &self.halted;
        const backing = self.memory.allocator("tick-bench");
        self.backing = backing;
        self.store_metrics = try .init(backing, io, .{ .capacity = 64 });
        var store_options: lightning_rod.storage.Store.Options = .{ .path = path, .io_mode = if (options.stepped) .standard else .uring, .metrics = &self.store_metrics, .damage = self.damage };
        if (options.budgets) |budgets| {
            store_options.maximum_wal_pages = budgets.maximum_wal_pages;
            store_options.checkpoint_bytes = budgets.checkpoint_bytes;
        }
        self.resources = if (options.simulated) |disk| try lightning_rod.storage.Resources.init(backing, io, .{ .readers = store_options.readers, .io_mode = store_options.io_mode, .simulated = disk, .cache_pages = options.cache_pages }) else null;
        errdefer if (self.resources) |resources| resources.deinit();
        store_options.resources = self.resources;
        self.store = try lightning_rod.storage.Store.init(backing, io, store_options);
        errdefer self.store.deinit();
        // Rows go through the log, committed every tick, as a server keeps them.
        self.keeper = try lightning_rod.records.Keeper.open(backing, io, &self.store, .{ .metrics = &self.store_metrics, .audit = options.audit, .ring_bytes = options.ring_bytes });
        errdefer self.keeper.close();
        errdefer for (self.cached_files) |file| if (file) |open_file| open_file.close(io);
        if (options.drop_page_cache) for (&self.cached_files, [_][]const u8{ "", ".wal" }) |*file, suffix| {
            const name = try std.fmt.allocPrint(backing, "{s}{s}", .{ path, suffix });
            file.* = try std.Io.Dir.cwd().openFile(io, name, .{});
        };
        self.catalog = try protocols.Default.init(backing);
        errdefer self.catalog.deinit(backing);
        const selected = &self.catalog.values;
        const maximum = @max(options.slots, count);
        self.service = try sessions.Service.init(backing, io, .{ .context = &self.sink, .vtable = network.Transport.adapter(Sink) }, .{ .connections = maximum, .protocols = selected });
        errdefer self.service.deinit();
        // Players apart each keep 441 rows, a flat column 7.4 KiB of blocks and their lists and 2.5
        // KiB of light as measured on columns fuzz seed 4, beside the pages the pool keeps free to
        // ask for the next column and those the light handed for reads keeps.
        const page_bytes = @import("chunks").section_tables.Pages.page_bytes;
        const row_pages = std.math.divCeil(usize, maximum * 441 * (7_578 + 2_560), page_bytes) catch unreachable;
        const block_memory = (vanilla.WorldBlocks.poolPages(row_pages) + vanilla.WorldBlocks.light_kept_pages) * page_bytes;
        const plugins = lightning_rod.plugin.compose(.{
            lightning_rod.plugin.replace(vanilla.plugins(), .{
                lightning_rod.plugin.configured(Players, .{ .maximum = maximum, .render_distance = options.view_distance, .simulation_distance = options.simulation_distance }),
                lightning_rod.plugin.configured(Chunks, Chunks.Configuration.forPlayers(maximum, 1)),
                lightning_rod.plugin.configured(vanilla.WorldBlocks, vanilla.WorldBlocks.Configuration{ .memory = options.block_memory orelse block_memory, .blocks_of = game_data.registry.block_state_to_block }),
                lightning_rod.plugin.configured(vanilla.Entities, entityConfiguration(maximum, options.entity_memory)),
                lightning_rod.plugin.configured(vanilla.Mobs, .{ .edits = options.mob_edits, .herd = options.herd }),
                lightning_rod.plugin.configured(vanilla.EntitySyncs, .{ .trace_sends = options.digest }),
                lightning_rod.plugin.configured(vanilla.ItemTick, .{ .vanilla_sync = options.vanilla_item_sync }),
                lightning_rod.plugin.configured(Inventories, .{ .format = vanilla.item_data.format }),
                lightning_rod.plugin.configured(sessions.World, .{ .endpoint = self.service }),
                lightning_rod.plugin.configured(vanilla.RecipeBook, .{ .packet_bytes = self.service.config.page_bytes }),
            }),
            lightning_rod.plugin.configured(tps.Tps, .{}),
            lightning_rod.plugin.configured(Policy, .{}),
        });
        self.simulation = try Simulation.init(backing, io, &self.store, .{ .boundary = lightning_rod.Boundary.init(sessions.Service, self.service, sessions.Service.beginRecorded, sessions.Service.endAndFlush), .temporary_bytes = 256 * 1024, .metrics = .{ .capacity = 512, .enabled = options.instrumentation, .detailed_timers = options.detailed_timers }, .verify = entities.verify, .keep_inputs = fuzzed });
        errdefer self.simulation.deinit(backing);
        errdefer self.simulation.abandon(deadline(io)) catch {};
        try self.simulation.initialize(plugins, .{ .metrics = &self.simulation.metrics });
        const simulation = self.simulation;
        const players = simulation.get(Players);
        const player_states = simulation.get(vanilla.PlayerStates);
        const spawn_world = try players.spawnWorld();
        self.handles = try backing.alloc(sessions.Handle, count);
        self.buffers = .{ try backing.alloc([64]u8, count), try backing.alloc([64]u8, count) };
        self.payloads = .{ try backing.alloc([1][]const u8, count), try backing.alloc([1][]const u8, count) };
        for (players.records[0..count], 0..) |*player, index| {
            self.handles[index] = .{ .index = @intCast(index), .generation = 1 };
            if (start == .fresh) {
                player.* = .{ .handle = self.handles[index], .uuid = index + 1, .name_len = 1, .protocol = selected[0].number, .world = spawn_world, .stage = .ready, .loaded = true, .on_ground = true, .position = .{ .x = if (mode == .spread) @as(f64, @floatFromInt(index * 512)) + 8 else 8, .y = 65, .z = 8 } };
                player.name[0] = 'p';
                // Placed here, not by its sessions, but with its rows and announced as they do.
                const arriving = &players.deps.record_workspaces.players;
                try arriving.now(player.uuid);
                try players.announce(&.{.{ .joined = .{ .handle = self.handles[index], .protocol = player.protocol, .uuid = player.uuid, .name = player.name, .name_len = player.name_len } }});
                arriving.release();
                player_states.records[index] = .{ .uuid = player.uuid, .gamemode = if (options.survival) .survival else .creative };
            }
            for (0..2) |phase| {
                const packet = try Protocol.play.toServer.write(&self.buffers[phase][index]).move_player_pos_rot();
                const x = try packet.x(player.position.x + @as(f64, @floatFromInt(phase)) * 0.125);
                const y = try x.y(player.position.y);
                const z = try y.z(player.position.z);
                const yaw = try z.yRot(@as(f32, @floatFromInt(phase)) * 5);
                const pitch = try yaw.xRot(0);
                self.payloads[phase][index][0] = (try pitch.value(.{ .onGround = true, .horizontalCollision = false })).finish();
            }
        }
        if (start == .fresh) try players.rebuildIndexes();
        const visibility = simulation.get(Visibility);
        const layer = simulation.get(Policy).layer;
        if (mode == .hidden) try layer.updateMany(&.{.{ .subjects = self.handles[0..count], .channels = &.{visibility.player_entity}, .excluded = true }});
        if (options.stepped) try self.keeper.start() else try self.apart.start(self);
        self.memory.seal();
        self.terrain = .{ .chunks = simulation.get(Chunks), .streaming = simulation.get(Streaming), .io = io };
        if (options.stream) {
            self.terrain.start();
            streamed = &self.terrain;
            stepping = options.stepped;
            self.terrain_next = 0;
            // Its threads run only when stepped: a wait takes their turns.
            if (options.stepped) simulation.inputs.stepper = .init(Server, self, stepRound);
        }
        if (starts) |timing| timing.opens.add(opening, timing.now());
    }

    /// A round of the turns of a stepped server's threads beside the tick, as its waits take them:
    /// terrain's steps from where the last left off, then a keeper turn. Whether any made progress.
    fn stepRound(self: *Server) anyerror!bool {
        if (streamed != &self.terrain) return false;
        const steps = comptime std.enums.values(Terrain.Step);
        var progressed = false;
        for (0..steps.len) |_| {
            progressed = try self.terrain.step(steps[self.terrain_next]) or progressed;
            self.terrain_next = (self.terrain_next + 1) % steps.len;
        }
        return self.keeper.step(1) or progressed;
    }

    /// As it stops, after its last tick: terrain makes the light the tick had in memory into frames,
    /// so a start after it solves none. What terrain writes meanwhile the stop's commit takes.
    pub fn leaveLight(self: *Server) !void {
        if (streamed == &self.terrain) try self.terrain.leave();
    }

    /// The simulation's stop commit, which goes through the keeper, terrain stopped before it.
    pub fn closeSimulation(self: *Server) !void {
        std.debug.assert(streamed != &self.terrain);
        try self.simulation.close(deadline(self.io));
        self.closed_commits = self.keeper.commits.load(.acquire);
    }

    /// Terrain, which reads through the keeper, then generation. Crashed, the keeper leaves the
    /// files as a crash would, committing nothing more. Stopping, the keeper is stepped by
    /// whoever waits for it until `stopKeeper`.
    pub fn stopThreads(self: *Server, crashed: bool) void {
        if (streamed == &self.terrain) {
            streamed = null;
            self.terrain.stop();
        }
        self.apart.stop();
        if (crashed) self.keeper.abandon();
    }

    /// The keeper last, after the simulation's stop commit went through it and nothing after it
    /// did. The store's last commit is then the keeper's, and recovery to an earlier one finds the
    /// log segment it named was cut.
    pub fn stopKeeper(self: *Server) !void {
        std.debug.assert(self.simulation.state == .closed);
        std.debug.assert(streamed != &self.terrain);
        if (self.keeper.commits.load(.acquire) != self.closed_commits.?) std.debug.panic("a commit after the simulation closed", .{});
        if (self.keeper.uncommitted()) std.debug.panic("rows after the simulation closed", .{});
        self.keeper.stop();
        try self.keeper.check();
    }

    /// A stop that failed failed of a full disk or a full WAL, which halts it as in a tick, to be
    /// let go as a crash would leave it. Any other failure to stop is a bug.
    pub fn haltedStopping(self: *const Server, err: anyerror) void {
        if (!self.damage.full and !self.damage.wal) std.debug.panic("fuzz shutdown failed: {t}", .{err});
    }

    /// What failed a step: once the disk was full, or a tick's pages passed the WAL's budget, the
    /// errors of a failed write are that bound, the error the write gave and the latch the store
    /// and the keeper fail every call after it with. Any other error is the run's own, whenever it
    /// came: a check that fails after the disk filled fails the run.
    pub fn failure(self: *const Server, result: anyerror!void) anyerror!void {
        result catch |err| {
            const bound = self.haltingBound() orelse return err;
            return switch (err) {
                error.DiskFull, error.WalFull, error.NoSpace, error.FailedTransaction, error.IoFailure => bound,
                else => err,
            };
        };
    }

    /// The bound that halts the server at its next poll, if a write reached one: as damage does,
    /// so nothing is owed after it.
    pub fn haltingBound(self: *const Server) ?anyerror {
        if (self.damage.full) return error.DiskFull;
        if (self.damage.wal) return error.WalFull;
        return null;
    }

    /// Stops after a bound ended its run, as a server does: terrain makes frames of the
    /// light in memory, the stop's commit goes through the keeper, and the keeper settles it. A
    /// full disk or a full WAL halts as damage does, writing nothing more: the server is let go as a
    /// crash would leave it. So is one whose stop failed. Whether it stopped cleanly.
    pub fn stopAtBound(self: *Server, reason: anyerror) bool {
        if (reason == error.DiskFull or reason == error.WalFull) return self.letGo();
        const clean = clean: {
            if (streamed == &self.terrain) self.terrain.leave() catch break :clean false;
            self.stopThreads(false);
            self.simulation.close(deadline(self.io)) catch break :clean false;
            self.keeper.stop();
            self.keeper.check() catch break :clean false;
            break :clean true;
        };
        if (!clean) return self.letGo();
        self.release();
        return true;
    }

    /// Lets go of a server whose disk failed under it, as a crash would, whatever failed with it:
    /// nothing more is written that could be. Not clean.
    pub fn letGo(self: *Server) bool {
        self.stopThreads(true);
        if (self.simulation.state != .closed) self.simulation.abandon(deadline(self.io)) catch {};
        self.release();
        return false;
    }

    pub fn release(self: *Server) void {
        const releasing = if (starts) |timing| timing.now() else 0;
        defer if (starts) |timing| timing.releases.add(releasing, timing.now());
        if (starts) |timing| if (self.start == .restart) {
            const solved = self.terrain.streaming.deps.lighting.tiles_solved;
            timing.tile_solves += solved;
            timing.tile_solves_most = @max(timing.tile_solves_most, solved);
            timing.tile_wasted += self.terrain.streaming.deps.lighting.tiles_wasted;
            timing.restarts += 1;
        };
        self.simulation.deinit(self.backing);
        self.service.deinit();
        self.catalog.deinit(self.backing);
        for (self.cached_files) |file| if (file) |open_file| open_file.close(self.io);
        self.keeper.close();
        self.store.deinit();
        if (self.resources) |resources| resources.deinit();
        self.memory.deinit();
    }

    /// Stops as a server does, checkpointing on the way out. A disk that fills as it stops, or a
    /// WAL its stop outgrows, halts it as in a tick: the file is named, which tells it stopped so,
    /// and the server is let go as a crash would leave it. Any other failure to stop is a bug.
    pub fn close(self: *Server) void {
        self.stop() catch |err| {
            self.haltedStopping(err);
            _ = self.letGo();
            return;
        };
        self.release();
    }

    /// The clean stop of `close`: the light in memory made into frames, the simulation's stop
    /// commit, then the keeper, the last to write.
    fn stop(self: *Server) !void {
        if (streamed == &self.terrain) try self.terrain.leave();
        self.stopThreads(false);
        try self.simulation.close(deadline(self.io));
        self.closed_commits = self.keeper.commits.load(.acquire);
        if (self.keeper.uncommitted()) std.debug.panic("rows after the simulation closed", .{});
        self.keeper.stop();
        try self.keeper.check();
    }

    /// Stops as a crash would: nothing more is committed, and what the store holds past its last
    /// commit of its pages is in the log alone.
    pub fn crash(self: *Server) void {
        self.stopThreads(true);
        self.simulation.abandon(deadline(self.io)) catch @panic("benchmark crash failed");
        self.release();
    }
};

pub fn deadline(io: std.Io) std.Io.Clock.Timestamp {
    return .{ .clock = .awake, .raw = .{ .nanoseconds = std.Io.Clock.now(.awake, io).nanoseconds + 5 * std.time.ns_per_s } };
}

/// A packet's id, its first varint: 255 for one too short to have it.
pub fn packetId(bytes: []const u8) u8 {
    var at: usize = 0;
    const id = varint(bytes, &at) orelse return 255;
    return @intCast(@min(id, 255));
}

fn varint(bytes: []const u8, at: *usize) ?u32 {
    var value: u32 = 0;
    var shift: u5 = 0;
    while (at.* < bytes.len) {
        const byte = bytes[at.*];
        at.* += 1;
        value |= @as(u32, byte & 0x7f) << shift;
        if (byte & 0x80 == 0) return value;
        if (shift == 28) return null;
        shift += 7;
    }
    return null;
}

pub fn wireDigest() u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.sliceAsBytes(wire_streams));
    return hasher.final();
}

pub fn advance(simulation: *Simulation, service: *sessions.Service, handles: []const sessions.Handle, payloads: []const [1][]const u8, mode: Mode, packets: *u64, recipients: *u64, tick_time: *u64) !void {
    for (handles) |handle| {
        service.credit[handle.index].store(@as(u64, handle.generation) << 32 | sessions.Service.active, .release);
        // A replayed tick takes its input from the record, nothing from the connections.
        if (replaying == null and mode != .idle and mode != .boundary and (mode != .one_moving or handle.index == 0)) {
            service.releases[handle.index].store(0, .release);
            if (!service.push(.{ .input = .{ .handle = handle, .protocol = protocols.implementations[0].protocol_number, .packets = .{ .packets = &payloads[handle.index] } } })) return error.BenchmarkInputFull;
        }
    }
    return tickOnce(simulation, service, handles, mode, packets, recipients, tick_time);
}

/// A tick, its inputs pushed: run live and recorded, or replayed from the record, then what it sent
/// taken by its clients.
pub fn tickOnce(simulation: *Simulation, service: *sessions.Service, handles: []const sessions.Handle, mode: Mode, packets: *u64, recipients: *u64, tick_time: *u64) !void {
    // A tick that failed took its input as one that ran did: the connections have it back.
    errdefer for (handles) |handle| {
        _ = service.releases[handle.index].swap(0, .acq_rel);
    };
    // As a server does: a bound nearly reached stops it before the next tick.
    if (simulation.stopReason()) |reason| return reason;
    const tick_started = std.Io.Clock.now(.awake, simulation.io).nanoseconds;
    const timer = simulation.server_tick.start();
    if (mode == .boundary) {
        service.beginTick();
        service.endTick(true);
        service.flush();
    } else if (replaying) |source| {
        try simulation.replay(try source.nextInputs());
    } else {
        const result = simulation.tick(.{ .milliseconds = 0 });
        // One that failed as well: it took players and packets held over from the ticks before, which
        // only its record has for a replay.
        if (recording) |target| try target.keepInputs(simulation.inputs.record());
        try result;
    }
    if (checking_tracking) try simulation.get(vanilla.Tracking).check();
    const terrain_started = std.Io.Clock.now(.awake, simulation.io).nanoseconds;
    if (streamed) |terrain| if (!stepping) try terrain.pass();
    terrain_time += @intCast(std.Io.Clock.now(.awake, simulation.io).nanoseconds - terrain_started);
    timer.end();
    tick_time.* += @intCast(std.Io.Clock.now(.awake, simulation.io).nanoseconds - tick_started);
    if (waits) |measured| if (streamed) |terrain| try measured.observe(simulation, terrain);
    var batch = service.outputBatch();
    while (batch.next()) |packet| {
        // Its clients take each batch of chunks as it comes.
        if (streamed) |terrain| terrain.streaming.clientsTook(packet);
        // Packet by packet, as each recipient's client gets them, however they were packed.
        var pieces = sessions.Pieces.ofBytes(packet.bytes, packet.meta.pieces);
        while (pieces.next()) |bytes| {
            packets.* += 1;
            if (measuring) measured_bytes += bytes.len * packet.recipients.len;
            recipients.* += packet.recipients.len;
            if (wire_streams.len != 0) {
                // The bench's boss bar shows its tick times, which no two runs share.
                if (packetId(bytes) == boss_bar_id) continue;
                var each = packet.recipients.iterator();
                while (each.next()) |handle| wire_streams[handle.index] = std.hash.Wyhash.hash(wire_streams[handle.index], bytes);
            }
        }
    }
    for (handles) |handle| _ = service.releases[handle.index].swap(0, .acq_rel);
}

/// Entities sized for the players, with their own memory in place of the default if given.
fn entityConfiguration(players: usize, memory: ?usize) vanilla.Entities.Configuration {
    var configuration = vanilla.Entities.Configuration.forPlayers(players);
    if (memory) |bytes| configuration.memory = bytes + configuration.player_memory;
    return configuration;
}
