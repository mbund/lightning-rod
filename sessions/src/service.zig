const std = @import("std");
const system = @import("system");
const Bell = system.loop.Bell;
const network = @import("networking");
const engine = @import("engine.zig");
const framing = @import("framing.zig");
const parcel = @import("parcel.zig");
const staging_module = @import("staging.zig");
const protocol_api = @import("protocol.zig");
const metrics = @import("metrics");
const broadcast = @import("broadcast.zig");
const output_log = @import("output_log.zig");
const PlayerProfile = @import("profiles.zig").PlayerProfile;
const Inputs = @import("lightning_rod").Inputs;
const Arrivals = @import("lightning_rod").records.Arrivals;

const assert = std.debug.assert;

pub const Instrumentation = struct {
    reserve_failures: metrics.Counter = .{},
    input_packets: metrics.Counter = .{},
    input_bytes: metrics.Counter = .{},
    input_deferred: metrics.Counter = .{},
    input_pending: metrics.Gauge = .{},

    pub fn init(registry: ?*metrics.Registry, namespace: []const u8) !Instrumentation {
        const owner = registry orelse return .{};
        return .{
            .reserve_failures = try owner.counter(.{ .namespace = namespace, .name = "reserve_failures", .description = "Output reservations denied" }),
            .input_packets = try owner.counter(.{ .namespace = namespace, .name = "input_packets", .description = "Packets admitted to simulation ticks" }),
            .input_bytes = try owner.counter(.{ .namespace = namespace, .name = "input_bytes", .description = "Packet bytes admitted to simulation ticks", .unit = .bytes }),
            .input_deferred = try owner.counter(.{ .namespace = namespace, .name = "input_deferred", .description = "Input loans deferred by per-tick work limits" }),
            .input_pending = try owner.gauge(.{ .namespace = namespace, .name = "input_pending", .description = "Input loans retained for later ticks" }),
        };
    }
};

/// The most a packet holds decoded, as vanilla's clients take it (CompressionDecoder's
/// MAXIMUM_UNCOMPRESSED_LENGTH). A packet past a page, as a chest of large items is, is written in
/// a tick lane's room for one such, and goes into the log over several pages.
pub const packet_bytes_max = 8 * 1024 * 1024;

pub const Configuration = struct {
    connections: usize = 32,
    page_bytes: usize = 384 * 1024,
    /// Where packets are written before they go into the log, every endpoint of a core sharing
    /// one. Without it, an endpoint has its own: a tick lane of `tick_pages` pages and a
    /// background lane of a batch of them.
    staging: ?*staging_module.Staging = null,
    tick_pages: usize = 8,
    /// Memory the output log draws on, its own unless worlds share one: what one tick may add, and
    /// a largest packet for each connection to be behind by, as `output_log.memoryBytes` derives.
    output_memory: ?*output_log.Memory = null,
    max_input_bytes: usize = 512 * 1024 - 3,
    input_work: system.work.Limits = Service.default_input_work,
    protocols: []const engine.Protocol,
    metrics: ?*metrics.Registry = null,
    /// The threshold the worker compresses output at, which decides how a prepared packet goes
    /// out: as stored when compressed, otherwise decoded.
    compression_threshold: ?usize = null,
};

pub const Event = union(enum) {
    joined: struct {
        handle: network.Handle,
        protocol: i32,
        uuid: u128,
        name: [16]u8,
        name_len: u8,
        cause: enum { login, transfer, reload } = .login,
        ready: bool = true,
    },
    input: struct {
        handle: network.Handle,
        protocol: i32,
        packets: protocol_api.Packets,
    },
    left: network.Handle,
    ready: network.Handle,
};

pub const Service = struct {
    pub const Broadcast = broadcast.Broadcast;
    pub const batch_max = 32;
    pub const Move = struct {
        next_staged: ?usize = null,
        state: std.atomic.Value(enum(u8) { idle, staged, committed }) = .init(.idle),
        destination: *Service = undefined,
        slot: usize = 0,
        generation: u32 = 0,
        boundary: output_log.Position = 0,
    };

    pub const Owner = struct { marker: u8 = 0 };

    pub const Readiness = struct {
        output: *std.atomic.Value(usize),
        transfers: *std.atomic.Value(usize),
        inputs: *std.atomic.Value(usize),
        // Only the network owner writes progress.
        progress: *usize,
        mask: usize,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    transport: network.Transport,
    config: Configuration,
    staging: *staging_module.Staging,
    owned_staging: ?*staging_module.Staging,
    events: []Event,
    /// What is sent, in order, until every connection it is for has it.
    log: output_log.OutputLog,
    /// How the connections are split among threads that send, and what makes each its chunks' packets.
    shares: parcel.Shares,
    stitchers: [parcel.Shares.count_max]?parcel.Stitcher = @splat(null),
    /// What is left of the parcel whoever takes packets by hand stands in, and whom a packet of it is for.
    taking: ?struct { records: parcel.Records, audience: []const u64 } = null,
    take_audience: []u64,
    /// Whom the parcel being made is for, a bit each, and the slots of one record. Under `publication`.
    parcel_for: []u64,
    parcel_slots: []u16,
    /// Slots whose player went to another world or life this tick: what was prepared for them
    /// before is not sent, and nothing more until the tick ends. Held under `publication`.
    forgotten: []bool,
    log_arena: std.heap.ArenaAllocator,
    owned_memory: ?*output_log.Memory,

    /// Recipients as the log keeps them, gathered before they are appended.
    log_recipients: []output_log.Handle,
    cut_off: []output_log.Handle,
    taken: output_log.Position = 0,
    take_scratch: []u8 = &.{},
    /// By player slot, what the player's login and client settings said: their skin and cape,
    /// and the skin layers shown. The worker writes a slot before the event that tells the game
    /// the player joined or is ready, so the game reads it after that event.
    profiles: []PlayerProfile,
    /// The recipients a group of packets is published to, gathered before it is.
    group_recipients: []network.Handle,
    batch: []Event,
    /// Reads the rows of players on their way in, set as the game starts. A player's events wait
    /// until its rows are here, so the game hears of it with all that is saved of it.
    arrivals: ?*Arrivals = null,
    /// Those that wait, by slot, and their slots in the order they came, a ring.
    joining: []Joining,
    joining_order: []u32,
    joining_first: usize = 0,
    joining_count: usize = 0,
    /// How many of them, from the first, were asked for.
    joining_asked: usize = 0,
    /// The asks answered by who joined or left while it waited, and those a replayed tick makes as
    /// it ends, borrowed from its record.
    joining_taken: u64 = 0,
    replayed_asks: []align(1) const u128 = &.{},
    input_events: []const Event = &.{},
    tick_active: bool = false,
    /// The tick under way published what it wrote up to the block changes' turn.
    published_early: bool = false,
    /// The tick under way takes its events from a record, not from the connections.
    replayed: bool = false,
    /// A tick's packets are published and the next has not begun, held under `publication`: what
    /// the background publishes now is made from the tick that ended, so it goes straight out
    /// after it, as a tick's end would splice it, instead of waiting for the next tick to end.
    between_ticks: bool = false,
    published_since_flush: std.atomic.Value(usize) = .init(0),
    publication: std.Io.Mutex = .init,
    /// Which tick's state background work is made from: it rises as each tick ends.
    epoch: std.atomic.Value(u64) = .init(0),
    background_retry: std.atomic.Value(bool) = .init(false),
    /// Columns no packet could hold.
    oversized: std.atomic.Value(u64) = .init(0),

    event_read: std.atomic.Value(usize) = .init(0),
    event_write: std.atomic.Value(usize) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    credit: []std.atomic.Value(u64),
    disconnects: []std.atomic.Value(u32),
    output_notifications: [16]?*Bell = @splat(null),
    output_notification_mutex: std.Io.Mutex = .init,
    releases: []std.atomic.Value(u32),
    departed: []std.atomic.Value(u32),
    routes: []?network.Handle,
    occupied: []std.atomic.Value(bool),
    /// Slots the game still owes their departed player's goodbyes for: kept from new players
    /// until the game lets them go. Only the game's thread touches these two.
    held: []bool,
    /// Slots whose player left while held, freed once let go.
    vacated: []bool,
    /// Whom the game has been told joined and not yet that they left, by slot.
    heard: []?network.Handle,
    moves: []Move,
    staged_move: ?usize = null,
    owner: ?*const Owner = null,
    readiness: ?Readiness = null,
    committed_moves: []std.atomic.Value(usize),
    activity: []std.atomic.Value(usize),
    instruments: Instrumentation,
    pending_inputs: []PendingInput,
    /// Each connection's batch of input waiting for a tick, which may still grow by the input the
    /// connection receives meanwhile: its length, with `open_input` set, until the tick takes it.
    /// Input arriving before a tick then runs in that tick, rather than waiting for the batch
    /// ahead of it to come back.
    open_inputs: []std.atomic.Value(u64),
    input_head: ?usize = null,
    input_tail: ?usize = null,
    pending_input_count: usize = 0,

    pub const active: u64 = 1 << 31;
    pub const default_input_work: system.work.Limits = .{
        .guaranteed = .{ .operations = 8, .bytes = 8 * 1024 },
        .burst = .{ .operations = 128, .bytes = 512 * 1024 },
    };

    const PendingInput = struct {
        handle: ?network.Handle = null,
        protocol: i32 = 0,
        original: protocol_api.Packets = .{ .packets = &.{} },
        remaining: protocol_api.Packets = .{ .packets = &.{} },
        allowance: system.work.Cost = .{},
        selected: usize = 0,
        previous: ?usize = null,
        next: ?usize = null,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, transport: network.Transport, config: Configuration) !*Service {
        if (config.page_bytes == 0 or config.protocols.len == 0 or config.connections == 0)
            return error.InvalidConfiguration;
        if (config.max_input_bytes == 0) return error.InvalidConfiguration;
        try config.input_work.validate(config.connections, .{ .operations = 1, .bytes = config.max_input_bytes });

        const instrumentation = try Instrumentation.init(config.metrics, "session.producer");
        const self = try allocator.create(Service);
        errdefer allocator.destroy(self);
        const owned_staging: ?*staging_module.Staging = if (config.staging == null) owned: {
            const made = try allocator.create(staging_module.Staging);
            errdefer allocator.destroy(made);
            made.* = try .init(allocator, .{ .lanes = &.{
                .{ .bytes = config.tick_pages * config.page_bytes + packet_bytes_max, .role = .tick },
                .{ .bytes = batch_max * config.page_bytes + packet_bytes_max, .role = .background },
            } });
            break :owned made;
        } else null;
        errdefer if (owned_staging) |made| {
            made.deinit(allocator);
            allocator.destroy(made);
        };
        const events = try allocator.alloc(Event, try std.math.ceilPowerOfTwo(usize, config.connections * 3));
        errdefer allocator.free(events);
        const profiles = try allocator.alloc(PlayerProfile, config.connections);
        errdefer allocator.free(profiles);
        @memset(profiles, .{});
        const group_recipients = try allocator.alloc(network.Handle, config.connections);
        errdefer allocator.free(group_recipients);
        const batch = try allocator.alloc(Event, try std.math.add(usize, events.len, config.connections * 3));
        errdefer allocator.free(batch);
        const joining = try allocator.alloc(Joining, config.connections);
        errdefer allocator.free(joining);
        @memset(joining, .{});
        const joining_order = try allocator.alloc(u32, config.connections);
        errdefer allocator.free(joining_order);
        const pending_inputs = try allocator.alloc(PendingInput, config.connections);
        errdefer allocator.free(pending_inputs);
        @memset(pending_inputs, .{});
        const open_inputs = try allocator.alloc(std.atomic.Value(u64), config.connections);
        errdefer allocator.free(open_inputs);
        for (open_inputs) |*value| value.* = .init(0);
        const credit = try allocator.alloc(std.atomic.Value(u64), config.connections);
        errdefer allocator.free(credit);

        for (credit) |*value| value.* = .init(0);
        const log_recipients = try allocator.alloc(output_log.Handle, config.connections);
        errdefer allocator.free(log_recipients);
        const cut_off = try allocator.alloc(output_log.Handle, config.connections);
        errdefer allocator.free(cut_off);
        var log_arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer log_arena.deinit();
        const owned_memory: ?*output_log.Memory = if (config.output_memory == null) owned: {
            const memory = try log_arena.allocator().create(output_log.Memory);
            memory.* = try .init(log_arena.allocator(), output_log.memoryBytes(config.connections, packet_bytes_max, parcelBytes(config.connections, config.page_bytes), 1));
            break :owned memory;
        } else null;
        var log = try output_log.OutputLog.init(log_arena.allocator(), config.connections, config.output_memory orelse owned_memory.?, packet_bytes_max);
        log.parcel_reserve = parcel.Blocks.pagesFor(parcelBytes(config.connections, config.page_bytes));
        // Until a worker reads it.
        log.hand = 0;
        const take_audience = try log_arena.allocator().alloc(u64, output_log.audienceWords(config.connections));
        const parcel_for = try log_arena.allocator().alloc(u64, take_audience.len);
        @memset(parcel_for, 0);
        const parcel_slots = try log_arena.allocator().alloc(u16, config.connections);
        const forgotten = try log_arena.allocator().alloc(bool, config.connections);
        @memset(forgotten, false);
        // Whoever takes packets in a test may have counted what is allocated.
        const take_scratch: []u8 = if (@import("builtin").is_test) try log_arena.allocator().alloc(u8, packet_bytes_max) else &.{};
        const disconnects = try allocator.alloc(std.atomic.Value(u32), config.connections);
        errdefer allocator.free(disconnects);

        for (disconnects) |*value| value.* = .init(0);
        const releases = try allocator.alloc(std.atomic.Value(u32), config.connections);
        errdefer allocator.free(releases);

        for (releases) |*value| value.* = .init(0);
        const departed = try allocator.alloc(std.atomic.Value(u32), config.connections);
        errdefer allocator.free(departed);

        for (departed) |*value| value.* = .init(0);
        const routes = try allocator.alloc(?network.Handle, config.connections);
        errdefer allocator.free(routes);
        @memset(routes, null);
        const occupied = try allocator.alloc(std.atomic.Value(bool), config.connections);
        errdefer allocator.free(occupied);

        for (occupied) |*value| value.* = .init(false);
        const held = try allocator.alloc(bool, config.connections);
        errdefer allocator.free(held);
        @memset(held, false);
        const vacated = try allocator.alloc(bool, config.connections);
        errdefer allocator.free(vacated);
        @memset(vacated, false);
        const heard = try allocator.alloc(?network.Handle, config.connections);
        errdefer allocator.free(heard);
        @memset(heard, null);
        const moves = try allocator.alloc(Move, config.connections);
        errdefer allocator.free(moves);

        for (moves) |*move| move.* = .{};
        const committed_moves = try allocator.alloc(std.atomic.Value(usize), std.math.divCeil(usize, moves.len, @bitSizeOf(usize)) catch unreachable);
        errdefer allocator.free(committed_moves);
        for (committed_moves) |*word| word.* = .init(0);
        const activity = try allocator.alloc(std.atomic.Value(usize), committed_moves.len);
        errdefer allocator.free(activity);
        for (activity) |*word| word.* = .init(0);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .transport = transport,
            .config = config,
            .staging = config.staging orelse owned_staging.?,
            .owned_staging = owned_staging,
            .events = events,
            .log = log,
            .shares = .{ .slots = config.connections },
            .take_audience = take_audience,
            .parcel_for = parcel_for,
            .parcel_slots = parcel_slots,
            .forgotten = forgotten,
            .log_arena = log_arena,
            .owned_memory = owned_memory,
            .log_recipients = log_recipients,
            .cut_off = cut_off,
            .profiles = profiles,
            .group_recipients = group_recipients,
            .batch = batch,
            .joining = joining,
            .joining_order = joining_order,
            .pending_inputs = pending_inputs,
            .open_inputs = open_inputs,
            .credit = credit,
            .disconnects = disconnects,
            .releases = releases,
            .departed = departed,
            .routes = routes,
            .occupied = occupied,
            .held = held,
            .vacated = vacated,
            .heard = heard,
            .moves = moves,
            .committed_moves = committed_moves,
            .activity = activity,
            .take_scratch = take_scratch,
            .instruments = instrumentation,
        };
        return self;
    }

    pub fn deinit(self: *Service) void {
        assert(self.pending_input_count == 0 and self.input_head == null and self.input_tail == null);
        for (self.output_notifications) |event| assert(event == null);
        assert(!self.tick_active and self.staged_move == null);
        assert(self.owner == null and self.readiness == null);

        // A slot may still be draining, or its player's departure unheard by a game that stopped:
        // with every connection gone, as the routes say, nothing holds it.
        for (self.moves) |*move| assert(move.state.load(.acquire) == .idle);

        for (self.routes) |route| assert(route == null);

        for (self.releases) |*value| assert(value.load(.acquire) == 0);
        if (self.owned_staging) |made| {
            made.deinit(self.allocator);
            self.allocator.destroy(made);
        }
        self.allocator.free(self.activity);
        self.allocator.free(self.committed_moves);
        self.allocator.free(self.moves);
        self.allocator.free(self.occupied);
        self.allocator.free(self.held);
        self.allocator.free(self.vacated);
        self.allocator.free(self.heard);
        self.allocator.free(self.routes);
        self.allocator.free(self.releases);
        self.allocator.free(self.departed);
        self.allocator.free(self.credit);
        self.allocator.free(self.log_recipients);
        self.allocator.free(self.cut_off);
        self.log_arena.deinit();
        self.allocator.free(self.disconnects);
        self.allocator.free(self.events);
        self.allocator.free(self.profiles);
        self.allocator.free(self.group_recipients);
        self.allocator.free(self.batch);
        self.allocator.free(self.joining);
        self.allocator.free(self.joining_order);
        self.allocator.free(self.pending_inputs);
        self.allocator.free(self.open_inputs);
        self.allocator.destroy(self);
    }

    pub const SendError = error{ InvalidPacketSize, Closed, OutputExhausted };
    /// Work in the background is for the tick it began in: past it, what it made goes nowhere.
    pub const BackgroundError = SendError || error{Stale};

    /// The most one parcel takes: a batch of columns or packets of a page each, with one packet past
    /// that, for everyone, and for each connection the start and end of its batch.
    pub fn parcelBytes(connections: usize, page_bytes: usize) usize {
        return parcel.Writer.bytesFor(.{ .chunks = batch_max, .packets = batch_max + 2 * connections, .recipients = (batch_max + 2) * connections, .bytes = batch_max * page_bytes + packet_bytes_max }, connections, 1);
    }

    pub fn memoryBytes(self: *const Service) usize {
        return @sizeOf(Service) + (if (self.owned_staging) |made| made.memoryBytes() else 0) +
            (self.events.len + self.batch.len) * @sizeOf(Event) + self.pending_inputs.len * @sizeOf(PendingInput) +
            self.group_recipients.len * @sizeOf(network.Handle) + (if (self.owned_memory) |memory| memory.pool.memory.len else 0) +
            self.credit.len * @sizeOf(std.atomic.Value(u64)) + (self.disconnects.len + self.releases.len + self.departed.len) * @sizeOf(std.atomic.Value(u32)) +
            (self.routes.len + self.heard.len) * @sizeOf(?network.Handle) + self.occupied.len * @sizeOf(std.atomic.Value(bool)) + self.moves.len * @sizeOf(Move) + (self.committed_moves.len + self.activity.len) * @sizeOf(std.atomic.Value(usize)) +
            self.profiles.len * @sizeOf(PlayerProfile);
    }

    /// What a player's login and client settings said, from the event that announced them on.
    /// A slot past what the service holds, as a test's service may be, says nothing.
    pub fn profile(self: *const Service, handle: network.Handle) *const PlayerProfile {
        if (handle.index >= self.profiles.len) return &no_profile;
        return &self.profiles[handle.index];
    }

    const no_profile: PlayerProfile = .{};

    pub fn hasConnections(self: *const Service) bool {
        for (self.occupied) |*slot| if (slot.load(.acquire)) return true;
        return false;
    }

    /// Reserves the destination now, publishes only after a successful tick.
    /// This moves the connection, not plugin data: Simulations have independent
    /// storage. Shared player data must have a shared owner supplied by the app.
    pub fn transfer(self: *Service, handle: network.Handle, destination: *Service) error{ Closed, Busy, Backpressured, InvalidDestination }!void {
        assert(self.tick_active);
        if (destination == self or self.owner == null or self.owner != destination.owner) return error.InvalidDestination;

        for (self.config.protocols) |protocol| {
            var supported = false;

            for (destination.config.protocols) |candidate| supported = supported or candidate.number == protocol.number;
            if (!supported) return error.InvalidDestination;
        }

        if (handle.index >= self.credit.len or destination.stopping.load(.acquire)) return error.Closed;

        const credit = self.credit[handle.index].load(.acquire);
        if (credit >> 32 != handle.generation or credit & active == 0) return error.Closed;

        const move = &self.moves[handle.index];
        if (move.state.load(.acquire) != .idle) return error.Busy;

        for (destination.occupied, 0..) |*occupied, index| {
            if (occupied.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) continue;
            move.destination = destination;
            move.slot = @intCast(index);
            move.generation = handle.generation;
            assert(move.next_staged == null);
            move.next_staged = self.staged_move;
            self.staged_move = handle.index;
            move.state.store(.staged, .release);
            return;
        }

        return error.Backpressured;
    }

    pub fn disconnect(self: *Service, handle: network.Handle) void {
        if (handle.index >= self.credit.len) return;

        var credit = self.credit[handle.index].load(.acquire);

        while (credit >> 32 == handle.generation and credit & active != 0) {
            credit = self.credit[handle.index].cmpxchgWeak(credit, credit & ~active, .acq_rel, .acquire) orelse {
                self.disconnects[handle.index].store(handle.generation, .release);
                self.markActivity(handle.index);
                self.transport.notify(self.io);
                return;
            };
        }
    }

    pub const Target = struct {
        handle: network.Handle,
        protocol: i32,
    };

    pub const Delivery = enum { queued, closed, unsupported };

    pub const Packet = struct {
        owner: *Service,
        /// What it took of its lane, given back as it goes.
        taken: []u8,
        role: staging_module.Staging.Role,
        bytes: []u8,
        epoch: ?u64 = null,

        pub fn limit(self: *Packet, maximum: usize) void {
            assert(self.taken.len != 0);
            assert(maximum > 0 and maximum <= self.bytes.len);
            self.bytes = self.bytes[0..maximum];
        }

        pub fn cancel(self: *Packet) void {
            if (self.taken.len != 0) self.owner.staging.give(self.role, self.taken);
            self.taken = &.{};
            self.bytes = &.{};
        }

        /// Consumes the packet on success AND failure. Recipients must be unique.
        pub fn publish(self: *Packet, length: usize, recipients: []const network.Handle) BackgroundError!void {
            defer self.cancel();
            assert(self.taken.len != 0 and self.bytes.ptr == self.taken.ptr);
            assert(length > 0);
            assert(length <= self.bytes.len);
            assert(recipients.len > 0);
            assert(recipients.len <= self.owner.config.connections);

            self.owner.publication.lockUncancelable(self.owner.io);
            defer self.owner.publication.unlock(self.owner.io);
            if (self.owner.isStale(self)) return error.Stale;
            for (recipients) |handle| if (!self.owner.reaches(handle)) return error.Closed;
            if (self.role == .tick) return self.owner.append(recipients, .{}, self.bytes[0..length]);
            var writer = self.owner.takeParcel(.{ .packets = 1, .recipients = self.owner.config.connections, .bytes = length }) orelse return error.Stale;
            if (self.owner.addPacket(&writer, self.bytes[0..length], recipients) != 0) self.owner.sendParcel(&writer, &.{}) else self.owner.log.blocks.letGo(writer.block);
        }

        /// Consumes the packet. Compacts recipients to exactly those admitted.
        pub fn publishReady(self: *Packet, length: usize, recipients: []network.Handle) []const network.Handle {
            defer self.cancel();
            assert(length > 0);
            assert(length <= self.bytes.len);
            var count: usize = 0;

            for (recipients) |handle| {
                if (!self.owner.reaches(handle)) continue;
                recipients[count] = handle;
                count += 1;
            }

            if (count == 0) return recipients[0..0];
            self.publish(length, recipients[0..count]) catch return recipients[0..0];
            return recipients[0..count];
        }
    };

    pub fn reserve(self: *Service, length: usize) SendError!Packet {
        if (self.stopping.load(.acquire)) return error.Closed;
        if (length == 0 or length > packet_bytes_max) return error.InvalidPacketSize;

        return self.stage(.tick, length);
    }

    pub fn reserveMany(self: *Service, length: usize, packets: []Packet) SendError!usize {
        assert(packets.len <= batch_max);
        if (self.stopping.load(.acquire)) return error.Closed;
        if (length == 0 or length > self.config.page_bytes) return error.InvalidPacketSize;
        for (packets) |*packet| packet.* = self.stage(.tick, length);
        return packets.len;
    }

    /// `length` bytes of the calling thread's lane: a tick's sends, or work in the background.
    fn stage(self: *Service, role: staging_module.Staging.Role, length: usize) Packet {
        const bytes = self.staging.take(role, length);
        return .{ .owner = self, .taken = bytes, .role = role, .bytes = bytes };
    }

    /// Whether shutdown began, after which every reservation fails as closed.
    pub fn stopped(self: *const Service) bool {
        return self.stopping.load(.acquire);
    }

    pub fn reserveBatch(self: *Service, lengths: []const usize, packets: []Packet) SendError!usize {
        assert(lengths.len == packets.len and packets.len <= batch_max);
        if (self.stopping.load(.acquire)) return error.Closed;
        var large: usize = 0;
        for (lengths) |length| {
            if (length == 0 or length > packet_bytes_max) return error.InvalidPacketSize;
            large += @intFromBool(length > self.config.page_bytes);
        }
        // A background lane holds a batch of a page each and one larger.
        assert(large <= 1);
        for (lengths, packets) |length, *packet| packet.* = self.stage(.background, length);
        return packets.len;
    }

    pub const Publication = struct { packet: *Packet, length: usize, recipients: []network.Handle };
    pub const GroupPacket = struct { packet: *Packet, length: usize };

    pub const GroupPublication = struct {
        packets: []const GroupPacket,
        protocol: i32,
        targets: []const Target,
        delivered: []Delivery,
    };

    /// Consumes every packet.
    pub fn publishGroups(self: *Service, groups: []const GroupPublication) void {
        defer for (groups) |group| for (group.packets) |entry| entry.packet.cancel();
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        for (groups) |group| {
            const packets = group.packets;
            assert(packets.len > 0 and packets.len <= batch_max);
            assert(group.targets.len <= self.config.connections and group.targets.len == group.delivered.len);
            if (self.isStale(packets[0].packet)) continue;
            var count: usize = 0;
            for (group.targets, group.delivered) |target, *result| {
                if (target.protocol != group.protocol) continue;
                result.* = if (self.reaches(target.handle)) .queued else .closed;
                if (result.* == .closed) continue;
                self.group_recipients[count] = target.handle;
                count += 1;
            }
            if (count == 0) continue;
            for (packets) |entry| {
                assert(entry.packet.owner == self and entry.length > 0 and entry.length <= entry.packet.bytes.len);
                self.append(self.group_recipients[0..count], .{ .protocol = group.protocol }, entry.packet.bytes[0..entry.length]) catch |err| {
                    self.exhausted(err);
                    break;
                };
            }
        }
    }

    /// Whether background work is past the tick it was made for.
    fn isStale(self: *const Service, packet: *const Packet) bool {
        const epoch = packet.epoch orelse return false;
        return self.epoch.load(.acquire) != epoch;
    }

    /// Whether a connection is there to be sent anything.
    pub fn reaches(self: *const Service, handle: network.Handle) bool {
        if (handle.index >= self.credit.len) return false;
        const value = self.credit[handle.index].load(.acquire);
        return value >> 32 == handle.generation and value & active != 0 and self.moves[handle.index].state.load(.acquire) != .committed;
    }

    /// Puts a packet in the log for connections there, each once, holding `publication`.
    pub fn append(self: *Service, recipients: []const network.Handle, meta: output_log.Meta, bytes: []const u8) SendError!void {
        if (self.stopping.load(.acquire)) return error.Closed;
        const kept = self.log_recipients[0..recipients.len];
        for (recipients, kept) |handle, *entry| entry.* = .{ .index = @intCast(handle.index), .generation = @intCast(handle.generation) };
        if (kept.len == 0) return;
        self.log.append(kept, meta, bytes) catch {
            // The tick added more than the memory holds while others are behind. Whoever it was for
            // goes, named, rather than playing on without it.
            for (recipients) |handle| {
                std.log.warn("event=session_output_exhausted connection={d}:{d} bytes={d}", .{ handle.index, handle.generation, self.log.memory.pool.pageCount() * output_log.Pages.page_bytes });
                self.disconnect(handle);
            }
            return;
        };
        _ = self.published_since_flush.fetchAdd(1, .release);
    }

    /// The tick. A player went to another world or life: what the background prepared for their
    /// slot before is not sent, and what it prepares until the tick ends is not either.
    pub fn forgetBackground(self: *Service, index: usize) void {
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        self.forgotten[index] = true;
        self.log.forget(@intCast(index));
    }

    /// The tick's end: what the background prepared follows what the tick sent.
    fn splice(self: *Service) void {
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        if (self.log.enterParcels()) _ = self.published_since_flush.fetchAdd(1, .release);
        @memset(self.forgotten, false);
        _ = self.epoch.fetchAdd(1, .release);
    }

    /// One tick sent more than there is memory for, with everyone behind cut off already.
    fn exhausted(self: *Service, err: SendError) void {
        if (err == error.OutputExhausted) std.log.err("event=output_exhausted bytes={d}", .{self.log.memory.pool.pageCount() * output_log.Pages.page_bytes});
    }

    /// The network thread. A connection is sent what is appended from now on.
    pub fn openOutput(self: *Service, handle: network.Handle) void {
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        self.log.open(.{ .index = @intCast(handle.index), .generation = @intCast(handle.generation) });
    }

    /// The network thread. A connection gone is given nothing more.
    pub fn closeOutput(self: *Service, handle: network.Handle) void {
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        const entry: output_log.Handle = .{ .index = @intCast(handle.index), .generation = @intCast(handle.generation) };
        if (!self.log.isOpen(entry)) return;
        self.log.letGo(entry);
        self.log.close(entry);
    }

    /// Whether everything published was given to every connection it is for.
    pub fn outputDrained(self: *Service) bool {
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        return self.log.drained();
    }

    pub fn cancelPackets(_: *Service, packets: []Packet) void {
        // Last first, so a lane gives each back as it goes.
        var at = packets.len;
        while (at > 0) {
            at -= 1;
            packets[at].cancel();
        }
    }

    pub fn publishManyReady(self: *Service, publications: []const Publication, accepted: []usize) void {
        assert(publications.len <= batch_max);
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        self.publishLocked(publications, accepted);
    }

    /// Room for a parcel of so many chunks, packets and bytes, holding `publication`. None while it
    /// is full: whoever asked tries again once the tick under way ends.
    fn takeParcel(self: *Service, content: parcel.Writer.Content) ?parcel.Writer {
        const block = self.log.takeBlock(parcel.Writer.bytesFor(content, self.config.connections, self.shares.count)) orelse {
            self.background_retry.store(true, .release);
            return null;
        };
        return .{ .blocks = &self.log.blocks, .block = block, .shares = self.shares };
    }

    /// A packet in a parcel, for whoever is not forgotten, and how many those are.
    fn addPacket(self: *Service, writer: *parcel.Writer, bytes: []const u8, recipients: []const network.Handle) usize {
        const slots = self.parcel_slots[0..recipients.len];
        var count: usize = 0;
        for (recipients) |handle| {
            if (self.forgotten[handle.index]) continue;
            slots[count] = @intCast(handle.index);
            count += 1;
            self.parcel_for[handle.index / 64] |= @as(u64, 1) << @intCast(handle.index % 64);
        }
        if (count != 0) writer.packet(bytes, slots[0..count]);
        return count;
    }

    /// A parcel done, for everyone a record of it is for, holding `publication`. It goes out now when
    /// no tick is between it and the tick it was made from, else as the tick under way ends.
    fn sendParcel(self: *Service, writer: *parcel.Writer, names: []const *parcel.Block) void {
        self.log.addParcel(writer, names, self.parcel_for);
        self.log.blocks.letGo(writer.block);
        @memset(self.parcel_for, 0);
        self.sendParcels();
    }

    fn sendParcels(self: *Service) void {
        if (!self.between_ticks or !self.log.enterParcels()) return;
        _ = self.published_since_flush.fetchAdd(1, .release);
        self.flushLocked();
    }

    /// Any thread that chooses chunks. Room for a parcel, or none, as `takeParcel`, filled with
    /// nothing held. Then it is published, or given back.
    pub fn reserveParcel(self: *Service, content: parcel.Writer.Content) ?parcel.Writer {
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        if (self.stopping.load(.acquire)) return null;
        return self.takeParcel(content);
    }

    /// The most bytes a parcel, or frames taken at once, may ask for.
    pub fn parcelRoom(self: *const Service) usize {
        return self.log.parcel_reserve * output_log.Pages.page_bytes;
    }

    /// Room for frames, which parcels of this tick or later ones name until it is let go of.
    pub fn reserveFrames(self: *Service, bytes: usize) ?*parcel.Block {
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        if (self.stopping.load(.acquire)) return null;
        return self.log.takeBlock(bytes) orelse {
            self.background_retry.store(true, .release);
            return null;
        };
    }

    pub fn letGoOf(self: *Service, blocks: []const *parcel.Block) void {
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        for (blocks) |block| self.log.blocks.letGo(block);
    }

    /// Sends a parcel, naming the blocks its chunks lie in, to whom its records are for. `made_for`
    /// is the tick a thread beside the tick's made it from: past it the parcel goes nowhere, and
    /// nothing of it was sent. The tick's own has none.
    pub fn publishParcel(self: *Service, writer: *parcel.Writer, names: []const *parcel.Block, recipients: []const network.Handle, made_for: ?u64) bool {
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        const stale = if (made_for) |epoch| self.epoch.load(.acquire) != epoch else false;
        var count: usize = 0;
        if (!stale) for (recipients) |handle| {
            if (self.forgotten[handle.index] or !self.reaches(handle)) continue;
            self.parcel_for[handle.index / 64] |= @as(u64, 1) << @intCast(handle.index % 64);
            count += 1;
        };
        if (count != 0) self.sendParcel(writer, names) else self.log.blocks.letGo(writer.block);
        return !stale;
    }

    /// Packets made beside the tick, in one parcel. All go or, with no room, none.
    fn publishBackground(self: *Service, publications: []const Publication, accepted: []usize) void {
        var total: usize = 0;
        var recipients_total: usize = 0;
        for (publications) |publication| {
            total += publication.length;
            recipients_total += publication.recipients.len;
        }
        var writer = self.takeParcel(.{ .packets = publications.len, .recipients = recipients_total, .bytes = total }) orelse return;
        var anyone = false;
        for (publications, accepted) |publication, *admitted| {
            assert(publication.packet.role == .background);
            if (self.isStale(publication.packet)) continue;
            const recipients = self.keepReached(publication.recipients);
            if (recipients == 0) continue;
            anyone = self.addPacket(&writer, publication.packet.bytes[0..publication.length], publication.recipients[0..recipients]) != 0 or anyone;
            admitted.* = recipients;
        }
        if (anyone) self.sendParcel(&writer, &.{}) else self.log.blocks.letGo(writer.block);
    }

    /// Compacts recipients to those there, and how many they are.
    fn keepReached(self: *const Service, recipients: []network.Handle) usize {
        var count: usize = 0;
        for (recipients) |handle| {
            if (!self.reaches(handle)) continue;
            recipients[count] = handle;
            count += 1;
        }
        return count;
    }

    fn publishLocked(self: *Service, publications: []const Publication, accepted: []usize) void {
        assert(publications.len == accepted.len);
        @memset(accepted, 0);
        defer for (publications) |publication| publication.packet.cancel();
        if (publications.len != 0 and publications[0].packet.role == .background) return self.publishBackground(publications, accepted);
        for (publications, accepted) |publication, *admitted| {
            const packet = publication.packet;
            assert(packet.owner == self and publication.length > 0 and publication.length <= packet.bytes.len);
            if (self.isStale(packet)) continue;
            const recipients = self.keepReached(publication.recipients);
            if (recipients == 0) continue;
            self.append(publication.recipients[0..recipients], .{}, packet.bytes[0..publication.length]) catch |err| {
                self.exhausted(err);
                continue;
            };
            admitted.* = recipients;
        }
    }

    pub fn backgroundEpoch(self: *const Service) u64 {
        return self.epoch.load(.acquire);
    }

    pub fn reserveBackground(self: *Service, length: usize, epoch: u64) BackgroundError!Packet {
        if (self.epoch.load(.acquire) != epoch) return error.Stale;
        if (self.stopping.load(.acquire)) return error.Closed;
        if (length == 0 or length > self.config.page_bytes) return error.InvalidPacketSize;
        var packet = self.stage(.background, length);
        packet.epoch = epoch;
        return packet;
    }

    /// A group of packets a tick sends, written together.
    pub fn reserveGroup(self: *Service, lengths: []const usize, packets: []Packet) SendError!usize {
        assert(lengths.len == packets.len and packets.len <= batch_max);
        if (self.stopping.load(.acquire)) return error.Closed;
        for (lengths) |length| if (length == 0 or length > self.config.page_bytes) return error.InvalidPacketSize;
        for (lengths, packets) |length, *packet| packet.* = self.stage(.tick, length);
        return packets.len;
    }

    pub fn send(self: *Service, comptime implementations: anytype, comptime Encoder: type, protocol: i32, recipient: network.Handle, arguments: anytype, maximum_bytes: usize) !void {
        try self.checkRecipients(&.{recipient});
        inline for (implementations) |Version| {
            if (protocol == Version.protocol_number) {
                var capacity = maximum_bytes;
                while (true) {
                    var packet = try self.reserve(capacity);
                    defer packet.cancel();
                    const bytes = Encoder.write(Version, packet.bytes, arguments) catch |err| {
                        // More than its sender thought it could be: written again with room for the most.
                        if (err != error.EndOfStream or capacity == packet_bytes_max) return err;
                        capacity = packet_bytes_max;
                        continue;
                    };
                    assert(bytes.ptr == packet.bytes.ptr);
                    assert(bytes.len <= packet.bytes.len);
                    return packet.publish(bytes.len, &.{recipient});
                }
            }
        }
        return error.UnsupportedProtocol;
    }

    fn checkRecipients(self: *Service, recipients: []const network.Handle) !void {
        for (recipients) |handle| if (!self.reaches(handle)) return error.Closed;
    }

    /// The encoder may run twice if the small reservation fills.
    pub fn sendRetrying(self: *Service, comptime implementations: anytype, comptime Encoder: type, protocol: i32, recipient: network.Handle, arguments: anytype, maximum_bytes: usize) !void {
        try self.checkRecipients(&.{recipient});
        inline for (implementations) |Version| {
            if (protocol == Version.protocol_number) {
                var capacity: usize = @min(maximum_bytes, 4096);
                while (true) {
                    var packet = try self.reserve(capacity);
                    defer packet.cancel();
                    const bytes = Encoder.write(Version, packet.bytes, arguments) catch |err| {
                        if (err != error.EndOfStream or capacity == maximum_bytes) return err;
                        capacity = maximum_bytes;
                        continue;
                    };
                    assert(bytes.ptr == packet.bytes.ptr);
                    assert(bytes.len <= packet.bytes.len);
                    return packet.publish(bytes.len, &.{recipient});
                }
            }
        }
        return error.UnsupportedProtocol;
    }

    /// Admit recipients independently. Groups with no eligible recipients never invoke the encoder.
    /// Encode each protocol group directly into owned output storage before publishing it.
    /// A version a fanout encodes for, and its protocol number.
    const FanoutProtocol = struct { version: usize, number: i32 };

    /// What a fanout fills before it reads, kept apart so filling it is not paid for.
    fn FanoutScratch(comptime versions: usize) type {
        return struct {
            protocols: [versions]FanoutProtocol,
            sizes: [batch_max]usize,
            packets: [batch_max]Packet,
            publications: [batch_max]GroupPublication,
            members: [batch_max]GroupPacket,
            buffers: [batch_max][]u8,
            lengths: [batch_max]usize,
        };
    }

    pub fn fanout(self: *Service, comptime implementations: anytype, comptime Encoder: type, targets: []const Target, arguments: anytype, capacities: []const usize, delivered: []Delivery) !void {
        // Release builds keep safety, which fills undefined memory: its scratch is written before
        // it is read, and filling it cost more than the rest. Safety stays on for the work.
        @setRuntimeSafety(false);
        var scratch: FanoutScratch(implementations.len) = undefined;
        return self.fanoutWith(&scratch, implementations, Encoder, targets, arguments, capacities, delivered);
    }

    fn fanoutWith(self: *Service, scratch: anytype, comptime implementations: anytype, comptime Encoder: type, targets: []const Target, arguments: anytype, capacities: []const usize, delivered: []Delivery) !void {
        assert(targets.len == delivered.len and targets.len <= self.config.connections);
        assert(capacities.len > 0 and capacities.len <= batch_max);
        @memset(delivered, .closed);
        for (capacities) |capacity| if (capacity == 0 or capacity > self.config.page_bytes) return error.InvalidPacketSize;
        for (targets) |target| {
            var supported = false;
            inline for (implementations) |Version| supported = supported or Version.protocol_number == target.protocol;
            if (!supported) return error.UnsupportedProtocol;
        }
        var wanted: [implementations.len]bool = @splat(false);
        for (targets, delivered) |target, *result| {
            self.checkRecipients(&.{target.handle}) catch |err| switch (err) {
                error.Closed => {
                    result.* = .closed;
                    continue;
                },
            };
            inline for (implementations, 0..) |Version, version| {
                if (target.protocol == Version.protocol_number) wanted[version] = true;
            }
        }
        const protocols = &scratch.protocols;
        var protocol_count: usize = 0;
        inline for (implementations, 0..) |Version, version| {
            if (wanted[version]) {
                protocols[protocol_count] = .{ .version = version, .number = Version.protocol_number };
                protocol_count += 1;
            }
        }
        var begin: usize = 0;
        while (begin < protocol_count) {
            const count = @min(batch_max / capacities.len, protocol_count - begin);
            const sizes = &scratch.sizes;
            for (0..count) |index| @memcpy(sizes[index * capacities.len ..][0..capacities.len], capacities);
            const packets = &scratch.packets;
            const reserved = try self.reserveGroup(sizes[0 .. count * capacities.len], packets[0 .. count * capacities.len]);
            defer self.cancelPackets(packets[0..reserved]);
            const complete = reserved / capacities.len;
            if (complete == 0) return;
            const publications = &scratch.publications;
            const members = &scratch.members;
            var ready: usize = 0;
            for (protocols[begin..][0..complete], 0..) |protocol, index| {
                const first = index * capacities.len;
                const selected = packets[first..][0..capacities.len];
                const buffers = &scratch.buffers;
                const lengths = &scratch.lengths;
                for (selected, buffers[0..selected.len]) |packet, *buffer| buffer.* = packet.bytes;
                var encoded = true;
                inline for (implementations, 0..) |Version, version| if (protocol.version == version) {
                    Encoder.writeGroup(Version, buffers[0..selected.len], lengths[0..selected.len], arguments) catch |err| {
                        if (err != error.UnsupportedEncoding) return err;
                        encoded = false;
                    };
                };
                if (!encoded) {
                    for (targets, delivered) |target, *result| if (target.protocol == protocol.number) {
                        result.* = .unsupported;
                    };
                    continue;
                }
                const entries = members[first..][0..selected.len];
                for (selected, lengths[0..selected.len], entries) |*packet, length, *entry| entry.* = .{ .packet = packet, .length = length };
                publications[ready] = .{ .packets = entries, .protocol = protocol.number, .targets = targets, .delivered = delivered };
                ready += 1;
            }
            self.publishGroups(publications[0..ready]);
            begin += complete;
        }
    }

    pub fn canSend(self: *Service, handle: network.Handle, length: usize) bool {
        return length <= self.config.page_bytes and self.reaches(handle);
    }

    /// The most a piece of `length` bytes takes on the wire framed without compressing, or null
    /// where a frame could outgrow the headroom before the piece, which it is framed into.
    pub fn pieceBound(self: *const Service, length: usize) ?usize {
        var maximum: usize = 0;
        for (self.config.protocols) |protocol| {
            const overhead = protocol.frame_bound.plain_overhead orelse return null;
            if (overhead > framing.headroom) return null;
            maximum = @max(maximum, protocol.frame_bound.plain(length));
        }
        return maximum;
    }

    /// The most a packet of `length` bytes can take on the wire, compressed or not.
    pub fn framedBound(self: *const Service, length: usize) usize {
        return frameBound(self.config.protocols, length);
    }

    /// The event must remain valid until unsubscribeOutput returns.
    pub fn subscribeOutput(self: *Service, event: *Bell) !void {
        self.output_notification_mutex.lockUncancelable(self.io);
        defer self.output_notification_mutex.unlock(self.io);
        for (self.output_notifications) |previous| if (previous == event) return error.DuplicateOutputSubscription;
        for (&self.output_notifications) |*slot| if (slot.* == null) {
            slot.* = event;
            return;
        };
        return error.OutputSubscriptionCapacity;
    }

    pub fn unsubscribeOutput(self: *Service, event: *Bell) void {
        self.output_notification_mutex.lockUncancelable(self.io);
        defer self.output_notification_mutex.unlock(self.io);
        for (&self.output_notifications) |*slot| if (slot.* == event) {
            slot.* = null;
            return;
        };
        unreachable;
    }

    pub fn notifyOutput(self: *Service, io: std.Io) void {
        self.output_notification_mutex.lockUncancelable(self.io);
        defer self.output_notification_mutex.unlock(self.io);
        for (self.output_notifications) |event| if (event) |target| target.set(io);
    }

    /// Background work made from a tick that has ended since is done again, from the next. Work
    /// made for the state of the tick ending now is done again once it has ended.
    pub fn retryBackground(self: *Service, epoch: u64) void {
        const current = self.epoch.load(.acquire);
        if (epoch == current) return;
        if (epoch < current) return self.notifyOutput(self.io);
        // The exchange orders this against the splice's.
        _ = self.background_retry.swap(true, .acq_rel);
        if (self.epoch.load(.acquire) >= epoch and self.background_retry.swap(false, .acq_rel)) self.notifyOutput(self.io);
    }

    /// The tick's, after it ends: what it sent may be read.
    pub fn flush(self: *Service) void {
        if (self.tick_active) return;
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        self.flushLocked();
        self.between_ticks = true;
        // With no worker whoever takes the packets lets go of them.
        if (self.owner == null) return;
        // What everyone was given goes, and whoever is too far behind for the next tick's room.
        const count = self.log.finishTick(self.cut_off);
        for (self.cut_off[0..count]) |handle| {
            std.log.warn("event=session_too_far_behind connection={d}:{d}", .{ handle.index, handle.generation });
            self.disconnect(.{ .index = @intCast(handle.index), .generation = @intCast(handle.generation) });
        }
    }

    /// The tick, at the block changes' turn: what it wrote so far may be read before it ends, as
    /// vanilla sends what answers the players' packets as it handles them, ahead of the tick.
    /// Once a tick, there and nowhere else. The tick's end publishes the rest. A tick that fails
    /// after was seen in part, and the server stops on it as it would have.
    pub fn publishEarly(self: *Service) void {
        // Run without a boundary, as unit tests are, whoever takes the packets publishes them.
        if (!self.tick_active) return;
        assert(!self.published_early);
        self.published_early = true;
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        self.flushLocked();
    }

    pub fn flushLocked(self: *Service) void {
        if (self.published_since_flush.swap(0, .acq_rel) == 0) return;
        self.log.publish();
        if (self.readiness) |ready| _ = ready.output.fetchOr(ready.mask, .release);
        self.transport.notify(self.io);
    }

    /// A packet taken with no worker: its bytes hold until the next is taken.
    pub const Taken = struct {
        bytes: []const u8,
        recipients: TakenRecipients,
        meta: output_log.Meta,
    };

    /// Whom a taken packet is for: its audience, each with the generation its slot has now.
    pub const TakenRecipients = struct {
        audience: []const u64,
        credit: []const std.atomic.Value(u64),
        len: usize,

        fn handle(self: TakenRecipients, index: u32) network.Handle {
            return .{ .index = @intCast(index), .generation = @intCast(self.credit[index].load(.acquire) >> 32) };
        }

        pub fn first(self: TakenRecipients) ?network.Handle {
            var slots: output_log.Entry.Slots = .{ .audience = self.audience, .bits = self.audience[0] };
            return self.handle(slots.next() orelse return null);
        }

        pub fn iterator(self: TakenRecipients) Iterator {
            return .{ .recipients = self, .slots = .{ .audience = self.audience, .bits = self.audience[0] } };
        }

        pub const Iterator = struct {
            recipients: TakenRecipients,
            slots: output_log.Entry.Slots,

            pub fn next(self: *Iterator) ?network.Handle {
                return self.recipients.handle(self.slots.next() orelse return null);
            }
        };
    };

    /// Everything sent so far, as `take` gives it.
    pub const OutputBatch = struct {
        service: *Service,

        pub fn next(self: *OutputBatch) ?Taken {
            return self.service.take();
        }
    };

    pub fn outputBatch(self: *Service) OutputBatch {
        return .{ .service = self };
    }

    fn popCount(audience: []const u64) usize {
        var count: usize = 0;
        for (audience) |word| count += @popCount(word);
        return count;
    }

    /// The next packet sent, published or not, in order, for whoever runs without a worker, as tests
    /// and benches do. Everyone it is for counts as having been given it.
    pub fn take(self: *Service) ?Taken {
        self.publication.lockUncancelable(self.io);
        defer self.publication.unlock(self.io);
        assert(self.owner == null);
        if (self.take_scratch.len < packet_bytes_max) self.take_scratch = self.log_arena.allocator().alloc(u8, packet_bytes_max) catch unreachable;
        while (true) {
            if (self.taking) |*taking| {
                while (taking.records.next()) |record| {
                    @memset(self.take_audience, 0);
                    for (record.recipients) |slot| self.take_audience[slot / 64] |= @as(u64, 1) << @intCast(slot % 64);
                    for (self.take_audience, taking.audience) |*word, those| word.* &= those;
                    const len = popCount(self.take_audience);
                    if (len == 0) continue;
                    const recipients: TakenRecipients = .{ .audience = self.take_audience, .credit = self.credit, .len = len };
                    switch (record.item) {
                        .packet => |span| return .{ .bytes = self.log.blocks.whole(span, self.take_scratch), .recipients = recipients, .meta = .{} },
                        .chunk => |chunk| {
                            const stitcher = self.stitchers[0].?;
                            const stitched = stitcher.calls.stitch(stitcher.context, &self.log.blocks, chunk, self.take_scratch) catch |err| {
                                self.refuseChunk(chunk, record.recipients, taking.audience, err);
                                continue;
                            };
                            return .{ .bytes = stitched.bytes, .recipients = recipients, .meta = .{ .protocol = chunk.protocol, .decoded = stitched.decoded } };
                        },
                    }
                }
                self.taking = null;
            }
            // Taken between ticks, what was chosen beside the tick is sent as if one had ended.
            if (!self.tick_active) _ = self.log.enterParcels();
            self.log.publish();
            self.log.hand = self.taken;
            const entry = self.log.next(&self.taken) orelse {
                self.log.hand = self.taken;
                self.log.dropBefore(self.taken);
                return null;
            };
            if (entry.kind == .parcel) {
                assert(self.shares.count == 1);
                if (self.stitchers[0]) |stitcher| stitcher.calls.begin(stitcher.context);
                self.taking = .{ .records = self.log.recordsOf(entry, 0), .audience = entry.audience };
                continue;
            }
            return .{ .bytes = entry.bytes.whole(self.take_scratch), .recipients = .{ .audience = entry.audience, .credit = self.credit, .len = popCount(entry.audience) }, .meta = entry.meta };
        }
    }

    /// The network. A column a client cannot be sent: past the most it takes, it cannot play here.
    pub fn refuseChunk(self: *Service, chunk: *const parcel.Chunk, recipients: []const u16, audience: []const u64, err: anyerror) void {
        if (err == error.ColumnExceedsPacket) {
            _ = self.oversized.fetchAdd(1, .monotonic);
            std.log.warn("event=column_exceeds_packet world={d} x={d} z={d} maximum={d}", .{ chunk.world, chunk.x, chunk.z, packet_bytes_max });
        } else std.log.warn("event=column_unstitched world={d} x={d} z={d} reason={t}", .{ chunk.world, chunk.x, chunk.z, err });
        for (recipients) |slot| if (audience[slot / 64] >> @intCast(slot % 64) & 1 != 0) self.disconnect(.{ .index = slot, .generation = @intCast(self.credit[slot].load(.acquire) >> 32) });
    }

    pub fn next(self: *Service) ?Event {
        const read = self.event_read.load(.monotonic);
        const write = self.event_write.load(.acquire);
        if (read == write) return null;

        const event = self.events[read % self.events.len];
        self.event_read.store(read +% 1, .release);
        if (write -% read == self.events.len) self.transport.notify(self.io);
        return event;
    }

    pub fn release(self: *Service, handle: network.Handle) void {
        self.releaseInput(handle);
        self.transport.notify(self.io);
    }

    fn markActivity(self: *Service, index: usize) void {
        assert(index < self.releases.len);
        _ = self.activity[index / @bitSizeOf(usize)].fetchOr(@as(usize, 1) << @intCast(index % @bitSizeOf(usize)), .release);
        if (self.readiness) |ready| _ = ready.inputs.fetchOr(ready.mask, .release);
    }

    fn releaseInput(self: *Service, handle: network.Handle) void {
        assert(handle.index < self.releases.len);
        const previous = self.releases[handle.index].cmpxchgStrong(0, handle.generation, .release, .monotonic);
        assert(previous == null);
        self.markActivity(handle.index);
    }

    /// All plugins may inspect this immutable batch until endTick. Packet
    /// payloads remain borrowed from Sessions, not copied into Simulation.
    pub fn beginTick(self: *Service) void {
        assert(!self.tick_active and self.staged_move == null);
        self.tick_active = true;
        {
            self.publication.lockUncancelable(self.io);
            defer self.publication.unlock(self.io);
            self.between_ticks = false;
        }
        var count = self.takeJoined();

        var events: usize = 0;
        while (events < self.events.len) : (events += 1) {
            const event = self.next() orelse break;
            if (event == .input and self.moves[event.input.handle.index].state.load(.acquire) == .committed) {
                _ = self.sealInput(event.input);
                self.release(event.input.handle);
                continue;
            }
            if (event == .input) {
                const input = event.input;
                const pending = &self.pending_inputs[input.handle.index];
                assert(pending.handle == null and !input.packets.empty());
                // From here the tick reads the batch, so it grows no more.
                const packets = self.sealInput(input);
                pending.* = .{ .handle = input.handle, .protocol = input.protocol, .original = packets, .remaining = packets };
                self.appendInput(input.handle.index);
                continue;
            }
            if (self.holdJoining(event)) continue;
            self.batch[count] = event;
            count += 1;
        }

        var cursor = self.input_head;
        var admitted: system.work.Cost = .{};
        while (cursor) |index| {
            const pending = &self.pending_inputs[index];
            cursor = pending.next;
            pending.original = pending.remaining;
            pending.selected = 0;
            pending.allowance = self.config.input_work.guaranteed;
            var burst: system.work.Cost = .{};
            self.selectInput(index, &burst, &admitted);
        }
        var burst = self.config.input_work.burst;
        cursor = self.input_head;
        const waiting = self.pending_input_count;
        for (0..waiting) |_| {
            const index = cursor.?;
            const pending = &self.pending_inputs[index];
            cursor = pending.next;
            const selected = pending.selected;
            self.selectInput(index, &burst, &admitted);
            if (pending.selected != selected and index != self.input_tail) {
                self.unlinkInput(index);
                self.appendInput(index);
            }
        }
        cursor = self.input_head;
        var deferred: usize = 0;
        while (cursor) |index| {
            const pending = &self.pending_inputs[index];
            cursor = pending.next;
            deferred += @intFromBool(!pending.remaining.empty());
            if (pending.selected == 0) continue;
            assert(count < self.batch.len);
            self.batch[count] = .{ .input = .{ .handle = pending.handle.?, .protocol = pending.protocol, .packets = pending.original.before(pending.remaining) } };
            count += 1;
        }

        self.input_events = self.batch[0..count];
        const maximum = self.config.input_work.maximum(self.pending_inputs.len) catch unreachable;
        assert(admitted.operations <= maximum.operations and admitted.bytes <= maximum.bytes);
        self.instruments.input_packets.add(admitted.operations);
        self.instruments.input_bytes.add(admitted.bytes);
        self.instruments.input_deferred.add(deferred);
        self.instruments.input_pending.set(deferred);
    }

    /// A player that waits for its rows, and what came of it meanwhile.
    const Joining = struct { event: ?Event = null, number: u64 = 0, ready: bool = false, left: bool = false };

    /// Those whose rows are here join, in the order they came: how many events that is. Whoever left
    /// before never joins, as in vanilla, and its slot is free: the game writes nothing of it, so if
    /// it is back already, what was read for it then is still the last written.
    fn takeJoined(self: *Service) usize {
        var count: usize = 0;
        while (self.joining_asked > 0) {
            const joining = &self.joining[self.joining_order[self.joining_first]];
            if (!self.arrivals.?.arrived(joining.number)) break;
            const waited = joining.*;
            self.joining_taken = waited.number + 1;
            const handle = waited.event.?.joined.handle;
            joining.* = .{};
            self.joining_first = (self.joining_first + 1) % self.joining_order.len;
            self.joining_count -= 1;
            self.joining_asked -= 1;
            if (waited.left) {
                self.departed[handle.index].store(handle.generation, .release);
                self.vacate(handle.index, false);
                self.transport.notify(self.io);
                continue;
            }
            self.batch[count] = waited.event.?;
            count += 1;
            if (waited.ready) {
                self.batch[count] = .{ .ready = handle };
                count += 1;
            }
        }
        return count;
    }

    /// Whether an event waits with its player.
    fn holdJoining(self: *Service, event: Event) bool {
        if (self.arrivals == null) return false;
        switch (event) {
            .joined => |joined| {
                const joining = &self.joining[joined.handle.index];
                assert(joining.event == null and self.joining_count < self.joining_order.len);
                joining.* = .{ .event = event };
                self.joining_order[(self.joining_first + self.joining_count) % self.joining_order.len] = @intCast(joined.handle.index);
                self.joining_count += 1;
                return true;
            },
            .ready, .left => |handle| {
                const joining = &self.joining[handle.index];
                if (joining.event == null) return false;
                assert(std.meta.eql(joining.event.?.joined.handle, handle));
                if (event == .ready) joining.ready = true else joining.left = true;
                return true;
            },
            .input => unreachable,
        }
    }

    /// Players who come over from the server this one replaces were in its world a tick ago, and are
    /// in this one's from the first tick on: their rows are read as it starts, where it may wait for
    /// them. Before a keeper or the sessions run.
    pub fn resumePlayers(self: *Service) !void {
        const arrivals = self.arrivals orelse return;
        assert(self.joining_first == 0 and self.joining_count == 0);
        while (self.next()) |event| {
            assert(event.joined.cause == .reload);
            const holds = self.holdJoining(event);
            assert(holds);
        }
        const uuids = try self.allocator.alloc(u128, self.joining_count);
        defer self.allocator.free(uuids);
        for (uuids, self.joining_order[0..uuids.len], 0..) |*uuid, index, number| {
            const joining = &self.joining[index];
            joining.number = number;
            uuid.* = joining.event.?.joined.uuid;
        }
        try arrivals.askAtStart(uuids);
        self.joining_asked = uuids.len;
    }

    /// As a tick ends, all it wrote handed over: a player who left in it and comes back finds it.
    fn askJoining(self: *Service) void {
        if (self.joining_asked == self.joining_count) return;
        while (self.joining_asked < self.joining_count) : (self.joining_asked += 1) {
            const joining = &self.joining[self.joining_order[(self.joining_first + self.joining_asked) % self.joining_order.len]];
            joining.number = self.arrivals.?.ask(joining.event.?.joined.uuid) orelse break;
        }
        // The keeper failed: the server stops of it.
        self.arrivals.?.send() catch {};
    }

    /// A replayed tick asks for whom its record says, in the tick that asked, so the keeper answers in
    /// its place among the rows, and terrain and the keeper take no turns the recorded run did not.
    fn askReplayed(self: *Service) void {
        if (self.replayed_asks.len == 0) return;
        for (self.replayed_asks) |uuid| _ = self.arrivals.?.ask(uuid) orelse break;
        self.replayed_asks = &.{};
        self.arrivals.?.send() catch {};
    }

    /// A tick replayed has the rows of those who join in it before it runs: only a replay whose
    /// keeper lags waits for them.
    fn awaitJoined(self: *Service, inputs: *Inputs, taken: u64) !void {
        if (taken == 0) return;
        const arrivals = self.arrivals orelse return error.CorruptInputs;
        const since = inputs.waitStart();
        while (!arrivals.arrived(taken - 1)) {
            try inputs.wait(since);
            arrivals.take();
        }
    }

    /// The simulation's boundary: a tick run live takes what was admitted and records it, with the
    /// profile the game reads of each player joining or ready. A tick replayed takes the events its
    /// record holds instead, and nothing the connections sent.
    pub fn beginRecorded(self: *Service, inputs: *Inputs) void {
        if (inputs.replaying()) return self.replayInputs(inputs) catch |err| std.debug.panic("a replayed tick's session events are corrupt: {t}", .{err});
        self.beginTick();
        // Kept only where a second run replays it: a server copies nothing.
        inputs.session_len = 0;
        if (!inputs.keep) return;
        var writer: std.Io.Writer = .fixed(inputs.session);
        writer.writeInt(u64, self.joining_taken, .little) catch unreachable;
        writer.writeInt(u32, @intCast(self.joining_count - self.joining_asked), .little) catch unreachable;
        for (self.joining_asked..self.joining_count) |at| writer.writeInt(u128, self.joining[self.joining_order[(self.joining_first + at) % self.joining_order.len]].event.?.joined.uuid, .little) catch unreachable;
        for (self.input_events) |event| self.recordEvent(&writer, event) catch unreachable;
        inputs.session_len = writer.end;
    }

    /// What the session events of a tick take recorded at the most.
    pub fn recordBytes(self: *const Service) usize {
        const admitted = self.config.input_work.maximum(self.pending_inputs.len) catch unreachable;
        // A slot joins at most once a tick, as it frees only as a tick ends, and is ready at most once:
        // two profiles a slot. Each packet is framed again with its length, a varint of at most five
        // bytes.
        return 8 + 4 + 16 * self.joining.len + self.batch.len * event_record_bytes + 2 * self.profiles.len * @sizeOf(PlayerProfile) + admitted.bytes + 5 * admitted.operations;
    }

    const event_record_bytes = 1 + 8 + 4 + 16 + 16 + 3 + 4;

    fn recordEvent(self: *const Service, writer: *std.Io.Writer, event: Event) !void {
        try writer.writeByte(@backingInt(event));
        switch (event) {
            .joined => |joined| {
                try writeHandle(writer, joined.handle);
                try writer.writeInt(i32, joined.protocol, .little);
                try writer.writeInt(u128, joined.uuid, .little);
                try writer.writeAll(&joined.name);
                try writer.writeAll(&.{ joined.name_len, @backingInt(joined.cause), @intFromBool(joined.ready) });
                try writer.writeAll(std.mem.asBytes(&self.profiles[joined.handle.index]));
            },
            .input => |input| {
                try writeHandle(writer, input.handle);
                try writer.writeInt(i32, input.protocol, .little);
                // Framed, as a connection hands them over.
                const length = writer.end;
                try writer.writeInt(u32, 0, .little);
                var packets = input.packets;
                while (packets.next() catch unreachable) |body| {
                    try writer.writeUleb128(body.len);
                    try writer.writeAll(body);
                }
                std.mem.writeInt(u32, writer.buffer[length..][0..4], @intCast(writer.end - length - 4), .little);
            },
            .left => |handle| try writeHandle(writer, handle),
            .ready => |handle| {
                try writeHandle(writer, handle);
                try writer.writeAll(std.mem.asBytes(&self.profiles[handle.index]));
            },
        }
    }

    fn writeHandle(writer: *std.Io.Writer, handle: network.Handle) !void {
        try writer.writeInt(u32, @intCast(handle.index), .little);
        try writer.writeInt(u32, handle.generation, .little);
    }

    fn readHandle(reader: *std.Io.Reader) !network.Handle {
        const index = try reader.takeInt(u32, .little);
        return .{ .index = index, .generation = try reader.takeInt(u32, .little) };
    }

    /// The events a replayed tick's record holds, as the tick reads them: packets borrowed from the
    /// record until the tick ends, and the profiles as they were when recorded.
    fn replayInputs(self: *Service, inputs: *Inputs) !void {
        assert(!self.tick_active and self.staged_move == null);
        self.tick_active = true;
        self.replayed = true;
        {
            self.publication.lockUncancelable(self.io);
            defer self.publication.unlock(self.io);
            self.between_ticks = false;
        }
        var reader: std.Io.Reader = .fixed(inputs.session[0..inputs.session_len]);
        const taken = try reader.takeInt(u64, .little);
        self.replayed_asks = @ptrCast(try reader.take(16 * @as(usize, try reader.takeInt(u32, .little))));
        var count: usize = 0;
        while (reader.seek < reader.end) : (count += 1) {
            if (count == self.batch.len) return error.CorruptInputs;
            const tag = std.enums.fromInt(@typeInfo(Event).@"union".tag_type.?, try reader.takeByte()) orelse return error.CorruptInputs;
            self.batch[count] = switch (tag) {
                .joined => joined: {
                    const handle = try readHandle(&reader);
                    if (handle.index >= self.profiles.len) return error.CorruptInputs;
                    const protocol = try reader.takeInt(i32, .little);
                    const uuid = try reader.takeInt(u128, .little);
                    const name = (try reader.takeArray(16)).*;
                    const flags = try reader.takeArray(3);
                    try reader.readSliceAll(std.mem.asBytes(&self.profiles[handle.index]));
                    break :joined .{ .joined = .{ .handle = handle, .protocol = protocol, .uuid = uuid, .name = name, .name_len = flags[0], .cause = std.enums.fromInt(@FieldType(@FieldType(Event, "joined"), "cause"), flags[1]) orelse return error.CorruptInputs, .ready = flags[2] != 0 } };
                },
                .input => input: {
                    const handle = try readHandle(&reader);
                    const protocol = try reader.takeInt(i32, .little);
                    const length = try reader.takeInt(u32, .little);
                    break :input .{ .input = .{ .handle = handle, .protocol = protocol, .packets = .{ .framed = try reader.take(length) } } };
                },
                .left => .{ .left = try readHandle(&reader) },
                .ready => ready: {
                    const handle = try readHandle(&reader);
                    if (handle.index >= self.profiles.len) return error.CorruptInputs;
                    try reader.readSliceAll(std.mem.asBytes(&self.profiles[handle.index]));
                    break :ready .{ .ready = handle };
                },
            };
        }
        self.input_events = self.batch[0..count];
        try self.awaitJoined(inputs, taken);
    }

    fn appendInput(self: *Service, index: usize) void {
        const pending = &self.pending_inputs[index];
        assert(pending.previous == null and pending.next == null);
        pending.previous = self.input_tail;
        if (self.input_tail) |tail| self.pending_inputs[tail].next = index else self.input_head = index;
        self.input_tail = index;
        self.pending_input_count += 1;
        assert(self.pending_input_count <= self.pending_inputs.len);
    }

    fn unlinkInput(self: *Service, index: usize) void {
        const pending = &self.pending_inputs[index];
        if (pending.previous) |previous| self.pending_inputs[previous].next = pending.next else self.input_head = pending.next;
        if (pending.next) |following| self.pending_inputs[following].previous = pending.previous else self.input_tail = pending.previous;
        pending.previous = null;
        pending.next = null;
        assert(self.pending_input_count > 0);
        self.pending_input_count -= 1;
    }

    fn selectInput(self: *Service, index: usize, burst: *system.work.Cost, admitted: *system.work.Cost) void {
        const pending = &self.pending_inputs[index];
        if (self.joining[index].event != null) return;
        const allowance: system.work.Allowance = .{ .guaranteed = &pending.allowance, .burst = burst };
        while (!pending.remaining.empty()) {
            var rest = pending.remaining;
            const packet = (rest.next() catch unreachable).?;
            assert(packet.len <= self.config.max_input_bytes);
            if (!allowance.take(.{ .operations = 1, .bytes = packet.len })) break;
            pending.remaining = rest;
            pending.selected += 1;
            admitted.operations += 1;
            admitted.bytes += packet.len;
        }
    }

    /// Keeps a slot from new players while the game still owes others the departure of the
    /// player in it, or lets it go. A slot let go after its player left is free again at once.
    pub fn holdSlot(self: *Service, index: usize, hold: bool) void {
        self.held[index] = hold;
        if (!hold and self.vacated[index]) {
            self.vacated[index] = false;
            self.occupied[index].store(false, .release);
        }
    }

    /// A slot's player left and the game heard it: free unless the game still holds it.
    fn vacate(self: *Service, index: usize, held: bool) void {
        if (held) {
            self.vacated[index] = true;
            return;
        }
        self.held[index] = false;
        const occupied = self.occupied[index].swap(false, .release);
        assert(occupied);
    }

    /// The simulation consumer must be quiescent before abandoning its loans.
    pub fn discardInputs(self: *Service) void {
        assert(!self.tick_active);
        var notify = false;
        while (self.input_head) |index| {
            const handle = self.pending_inputs[index].handle.?;
            self.unlinkInput(index);
            self.pending_inputs[index] = .{};
            self.releaseInput(handle);
            notify = true;
        }
        // The game never heard of those that waited.
        while (self.joining_count > 0) : (self.joining_count -= 1) {
            const index = self.joining_order[self.joining_first];
            if (self.joining[index].left) self.vacate(index, false);
            self.joining[index] = .{};
            self.joining_first = (self.joining_first + 1) % self.joining_order.len;
        }
        self.joining_asked = 0;
        while (self.next()) |event| switch (event) {
            .input => {
                _ = self.sealInput(event.input);
                self.releaseInput(event.input.handle);
                notify = true;
            },
            // Nothing is owed for a departure the game never heard of.
            .left => self.vacate(event.left.index, false),
            else => {},
        };
        if (notify) self.transport.notify(self.io);
        self.instruments.input_pending.set(0);
    }

    /// The tick's end, as the simulation's boundary: what it sent may be read.
    pub fn endAndFlush(self: *Service, completed: bool) void {
        self.endTick(completed);
        self.flush();
    }

    pub fn endTick(self: *Service, completed: bool) void {
        assert(self.tick_active);

        var notify = false;
        // A replayed tick's events came from its record: no connection waits on them.
        const live = !self.replayed;
        self.replayed = false;
        if (live) for (self.input_events) |event| if (event == .input) {
            const index = event.input.handle.index;
            const pending = &self.pending_inputs[index];
            assert(std.meta.eql(pending.handle.?, event.input.handle));
            if (pending.remaining.empty() or !completed or self.moves[index].state.load(.acquire) == .staged) {
                self.unlinkInput(index);
                pending.* = .{};
                self.releaseInput(event.input.handle);
                notify = true;
            }
        };

        if (completed and live) for (self.input_events) |event| switch (event) {
            .joined => |joined| self.heard[joined.handle.index] = joined.handle,
            .left => |handle| {
                self.heard[handle.index] = null;
                self.departed[handle.index].store(handle.generation, .release);
                // After a reload that failed, whoever came back may have the slot already.
                if (self.generation(handle.index) == handle.generation) self.vacate(handle.index, self.held[handle.index]);
                notify = true;
            },
            else => {},
        };

        if (live) self.askJoining() else self.askReplayed();
        self.input_events = &.{};
        self.tick_active = false;
        self.published_early = false;

        while (self.staged_move) |index| {
            const move = &self.moves[index];
            assert(move.state.load(.acquire) == .staged);
            self.staged_move = move.next_staged;
            move.next_staged = null;

            if (completed) {
                move.boundary = self.log.position();
                move.state.store(.committed, .release);
                _ = self.committed_moves[index / @bitSizeOf(usize)].fetchOr(@as(usize, 1) << @intCast(index % @bitSizeOf(usize)), .release);
                if (self.readiness) |ready| _ = ready.transfers.fetchOr(ready.mask, .release);
                notify = true;
            } else {
                const held = move.destination.occupied[move.slot].swap(false, .release);
                assert(held);
                move.state.store(.idle, .release);
            }
        }
        var pending_cursor = self.input_head;
        while (pending_cursor) |index| {
            const pending = &self.pending_inputs[index];
            pending_cursor = pending.next;
            const handle = pending.handle.?;
            if (!completed or self.moves[index].state.load(.acquire) == .committed or self.disconnects[index].load(.acquire) == handle.generation) {
                self.unlinkInput(index);
                pending.* = .{};
                self.releaseInput(handle);
                notify = true;
            }
        }
        self.splice();
        if (self.background_retry.swap(false, .acq_rel)) self.notifyOutput(self.io);
        if (notify) self.transport.notify(self.io);
        self.instruments.input_pending.set(self.pending_input_count);
    }

    fn generation(self: *const Service, index: usize) u64 {
        return self.credit[index].load(.acquire) >> 32;
    }

    /// Every connection starts over after a reload that failed, with nothing left of what they sent.
    /// The game hears that all it knows of left, and nothing of those it never heard of.
    pub fn restart(self: *Service) error{ResumeCapacity}!void {
        assert(!self.tick_active);
        assert(self.event_read.load(.acquire) == self.event_write.load(.acquire));
        for (self.routes, self.occupied, self.vacated, self.credit, self.heard) |*route, *occupied, vacated, *credit, heard| {
            route.* = null;
            if (!vacated) occupied.store(false, .release);
            _ = credit.fetchAnd(~active, .acq_rel);
            if (heard) |handle| if (!self.push(.{ .left = handle })) return error.ResumeCapacity;
        }
    }

    /// Once those that came back have their slots: a slot nobody took stays taken until the game
    /// hears that its player left.
    pub fn restarted(self: *Service) void {
        for (self.heard, self.occupied, 0..) |heard, *occupied, index| if (heard) |handle| {
            if (self.generation(index) == handle.generation) occupied.store(true, .release);
        };
    }

    pub fn stop(self: *Service) void {
        self.publication.lockUncancelable(self.io);
        self.stopping.store(true, .release);
        for (self.activity, 0..) |*word, index| {
            const count = @min(@bitSizeOf(usize), self.credit.len - index * @bitSizeOf(usize));
            const mask = @as(usize, std.math.maxInt(usize)) >> @intCast(@bitSizeOf(usize) - count);
            _ = word.fetchOr(mask, .release);
        }
        if (self.readiness) |ready| _ = ready.inputs.fetchOr(ready.mask, .release);
        self.flushLocked();
        self.publication.unlock(self.io);
        self.transport.notify(self.io);
    }

    pub fn push(self: *Service, event: Event) bool {
        const write = self.event_write.load(.monotonic);
        if (write -% self.event_read.load(.acquire) == self.events.len) return false;
        if (event == .input) self.open_inputs[event.input.handle.index].store(open_input | event.input.packets.units(), .release);
        self.events[write % self.events.len] = event;
        self.event_write.store(write +% 1, .release);
        return true;
    }

    const open_input: u64 = 1 << 63;

    /// Grows a connection's batch of input waiting for a tick to `units`, by input placed right
    /// after it, if no tick took the batch yet. The input must be in place before the call.
    pub fn extendInput(self: *Service, index: usize, units: usize) bool {
        var value = self.open_inputs[index].load(.acquire);
        while (value & open_input != 0) {
            assert(units >= value & ~open_input and units < open_input);
            value = self.open_inputs[index].cmpxchgWeak(value, open_input | units, .acq_rel, .acquire) orelse return true;
        }
        return false;
    }

    /// Closes a connection's batch of input to growing, giving how long it grew.
    fn sealInput(self: *Service, input: anytype) protocol_api.Packets {
        const value = self.open_inputs[input.handle.index].swap(0, .acq_rel);
        if (value & open_input == 0) return input.packets;
        return input.packets.grownTo(@intCast(value & ~open_input));
    }
};

fn frameBound(protocols: []const engine.Protocol, length: usize) usize {
    var maximum: usize = 0;
    for (protocols) |protocol| maximum = @max(maximum, protocol.frame_bound.bytes(length));
    return maximum;
}

test "a held slot stays taken after its player leaves until the game lets it go" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const service = try Service.init(arena.allocator(), std.testing.io, undefined, .{ .connections = 2, .page_bytes = 4096, .protocols = &.{.{ .number = 772 }} });
    for (service.occupied) |*occupied| occupied.store(true, .release);
    // A slot nobody holds is free as soon as the departure is heard.
    service.vacate(0, service.held[0]);
    try std.testing.expect(!service.occupied[0].load(.acquire));
    // A held slot waits for the game to let it go.
    service.holdSlot(1, true);
    service.vacate(1, service.held[1]);
    try std.testing.expect(service.occupied[1].load(.acquire));
    service.holdSlot(1, true);
    try std.testing.expect(service.occupied[1].load(.acquire));
    service.holdSlot(1, false);
    try std.testing.expect(!service.occupied[1].load(.acquire));
    try std.testing.expect(!service.held[1] and !service.vacated[1]);
}
