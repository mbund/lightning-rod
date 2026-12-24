const std = @import("std");
const builtin = @import("builtin");
const lightning_rod = @import("lightning_rod");
const metrics = @import("metrics");
const reload = @import("reload");
const sessions = @import("sessions.zig");
const handoff = @import("handoff.zig");
const framing = @import("framing.zig");
const output_log = @import("output_log.zig");
const Transport = @import("transport_ring.zig").Ring;
const Runtime = @import("plugins.zig").Runtime;
const Next = lightning_rod.system.loop.Next;
const Part = lightning_rod.system.loop.Part;

const Routing = @import("plugin.zig").Routing;
fn EndpointOptions(comptime T: type) type {
    return struct {
        id: T,
        connections: usize = 32,
        page_bytes: usize = 384 * 1024,
        output: ?**sessions.Service = null,
    };
}

pub fn Network(comptime Endpoint: type, comptime Plugins: type, comptime Router: type) type {
    return struct {
        const Self = @This();
        const Hooks = Runtime(Endpoint, Plugins);
        const Worker = sessions.Worker(Endpoint, Hooks, Router);
        pub const EndpointConfiguration = EndpointOptions(Router.Destination);
        pub const id = "lightning_rod:sessions";
        pub const Configuration = struct {
            plugins: Plugins,
            protocols: *Endpoint.Protocols,
            router: Router,
            address: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 25565 } },
            /// Transfers the listening socket to this instance. Resume uses the handoff socket.
            inherited_listener: ?i32 = null,
            max_players: usize = 32,
            pending_connections: usize = 8,
            input_work: lightning_rod.system.work.Limits = sessions.Service.default_input_work,
            compression_threshold: ?usize = 256,
            settings: sessions.Settings = .{},
            endpoints: []const EndpointConfiguration,
            /// Threads that tick a simulation, and that work in the background for one (terrain), each
            /// writing its packets in a lane of its own: one each, but where simulations share
            /// workers.
            tick_threads: usize = 1,
            background_threads: usize = 1,
            /// Pages a tick's sends hold at once: a group of packets of a page each, at the most.
            tick_pages: usize = 8,
            plugin_memory_bytes: usize = 64 * 1024,
            metrics: metrics.Registry.Configuration = .{},
        };
        pub const Options = struct { memory: *lightning_rod.Memory, metrics: *metrics.Registry, handoff: ?*lightning_rod.Resume = null };

        allocator: std.mem.Allocator,
        io: std.Io,
        transport: Transport,
        hooks: *Hooks,
        router: Router,
        worker: *Worker,
        staging: sessions.Staging,
        output_memory: output_log.Memory,
        /// Every connection's profile while login and configuration fill it in.
        profiles: sessions.Profiles,
        /// Wakes a connection for session plugins whose work finishes on another thread.
        wake: sessions.Wake = .{},
        routing: Routing,
        config: Configuration,
        registry: metrics.Registry,
        owned_buffers: metrics.Gauge = .{},
        owned_bytes: usize = 0,
        reload_plan: [Endpoint.versions.len]bool = @splat(false),
        reload_intent: std.atomic.Value(bool) = .init(false),
        /// It was told to come to rest, and what it was doing ends.
        resting: bool = false,
        /// Every connection closed as it stopped, and the plugins with them.
        closed: bool = false,

        pub fn init(io: std.Io, config: Configuration, options: Options) !*Self {
            if (config.max_players == 0 or config.pending_connections == 0 or config.max_players > std.math.maxInt(usize) - config.pending_connections or config.endpoints.len == 0 or config.settings.buffer_bytes < 512) return error.InvalidSessionCapacity;
            const connections = config.max_players + config.pending_connections;
            const owned = options.memory.allocator(id);
            const self = try owned.create(Self);
            errdefer owned.destroy(self);
            self.* = .{ .allocator = owned, .io = io, .transport = undefined, .hooks = undefined, .router = config.router, .worker = undefined, .staging = undefined, .output_memory = undefined, .profiles = undefined, .routing = undefined, .config = config, .registry = try metrics.Registry.init(owned, io, config.metrics) };
            errdefer self.registry.deinit();
            try self.registry.attach(options.metrics);
            var maximum_packet: usize = 0;
            var maximum_recipients: usize = 0;
            for (config.endpoints) |endpoint| {
                maximum_packet = @max(maximum_packet, endpoint.page_bytes);
                maximum_recipients = @max(maximum_recipients, endpoint.connections);
            }
            {
                const lanes = try owned.alloc(@typeInfo(@FieldType(sessions.Staging.Configuration, "lanes")).pointer.child, config.tick_threads + config.background_threads);
                defer owned.free(lanes);
                // A background batch holds a batch of packets of a page each.
                for (lanes, 0..) |*lane, at| lane.* = if (at < config.tick_threads) .{ .bytes = config.tick_pages * maximum_packet + sessions.packet_bytes_max, .role = .tick } else .{ .bytes = sessions.Service.batch_max * maximum_packet + sessions.packet_bytes_max, .role = .background };
                self.staging = try .init(owned, .{ .lanes = lanes });
            }
            errdefer self.staging.deinit(owned);
            // What every endpoint.s output waits in for the clients furthest behind, as
            // `output_log.memoryBytes` derives it from the connections and the longest packet.
            const output_bytes = output_log.memoryBytes(connections, sessions.packet_bytes_max, sessions.Service.parcelBytes(maximum_recipients, maximum_packet), config.endpoints.len);
            self.output_memory = try .init(owned, output_bytes);
            errdefer self.output_memory.pool.deinit(owned);
            self.profiles = try sessions.Profiles.init(owned, connections);
            var inherited: ?i32 = null;
            errdefer if (inherited) |descriptor| {
                const file: std.Io.File = .{ .handle = descriptor, .flags = .{ .nonblocking = false } };
                file.close(io);
            };
            var compression = config.compression_threshold;
            if (options.handoff) |incoming| {
                const header = try handoff.Header.read(incoming.reader);
                try cloexec(header.listener);
                inherited = header.listener;
                compression = header.compression_threshold;
            } else if (config.inherited_listener) |listener| {
                if (listener < 3) return error.InvalidDescriptor;
                try cloexec(listener);
                inherited = listener;
            }
            self.transport = try Transport.init(owned, io, .{ .address = config.address, .connections = connections, .inherited_listener = inherited });
            inherited = null;
            errdefer self.transport.deinit(io);
            const endpoints = try owned.alloc(*sessions.Service, config.endpoints.len);
            errdefer owned.free(endpoints);
            const destinations = try owned.alloc(Router.Destination, config.endpoints.len);
            defer owned.free(destinations);
            for (config.endpoints, destinations) |endpoint, *destination| destination.* = endpoint.id;
            var initialized: usize = 0;
            errdefer for (endpoints[0..initialized]) |endpoint| endpoint.deinit();
            for (config.endpoints, endpoints) |endpoint_config, *endpoint| {
                endpoint.* = try sessions.Service.init(owned, io, self.transport.transport(), .{
                    .connections = endpoint_config.connections,
                    .input_work = config.input_work,
                    .max_input_bytes = config.settings.maxPacket(),
                    .metrics = options.metrics,
                    .protocols = &config.protocols.values,
                    .staging = &self.staging,
                    .output_memory = &self.output_memory,
                    .page_bytes = endpoint_config.page_bytes,
                    .compression_threshold = compression,
                });
                initialized += 1;
            }
            self.routing = .{ .endpoints = endpoints };
            self.hooks = try Hooks.init(owned, io, config.plugins, .{ .sessions = endpoints[0], .endpoints = endpoints, .metrics = &self.registry, .profiles = &self.profiles, .wake = &self.wake }, config.plugin_memory_bytes, connections);
            errdefer self.hooks.deinit(io);
            self.worker = try Worker.init(owned, self.transport.transport(), .{
                .connections = connections,
                .max_players = config.max_players,
                .settings = config.settings,
                .protocols = config.protocols,
                .hooks = self.hooks,
                .router = &self.router,
                .destinations = destinations,
                .compression_threshold = compression,
                .metrics = &self.registry,
                .profiles = &self.profiles,
            }, endpoints);
            errdefer self.worker.deinitUnstarted();
            self.wake = .{ .readiness = &self.worker.engine.readiness, .transport = self.transport.transport(), .io = io };
            if (options.handoff) |incoming| {
                try self.worker.engine.readResume(io, incoming.reader, incoming.file_reader);
                try self.worker.restorePlayers(io);
            }
            const allocated = try options.metrics.gauge(.{ .namespace = id, .name = "owned_buffers", .description = "Preallocated endpoint, engine, and protocol plugin buffers", .unit = .bytes });
            var buffer_bytes = self.hooks.memoryBytes() + self.staging.memoryBytes() + self.output_memory.pool.pageCount() * output_log.Pages.page_bytes + self.profiles.memoryBytes();
            for (endpoints) |endpoint| buffer_bytes += endpoint.memoryBytes();
            const worker = self.worker;
            buffer_bytes += worker.compressed.len + worker.storage.len + worker.heads.len * @sizeOf(@TypeOf(worker.heads[0])) + worker.partial.len * @sizeOf(@TypeOf(worker.partial[0]));
            const engine = worker.engine;
            buffer_bytes += engine.input.len + engine.output.len + engine.decoded_storage.len + engine.decoded.memoryBytes() + engine.input_bursts.memoryBytes() + engine.configurations.memoryBytes() + engine.control_raw.memoryBytes() + engine.scratch.len + engine.control_storage.len;
            buffer_bytes += engine.packet_bursts.memoryBytes() + engine.control_bursts.memoryBytes();
            allocated.set(buffer_bytes);
            self.owned_buffers = allocated;
            self.owned_bytes = buffer_bytes;
            self.registry.seal();
            for (config.endpoints, endpoints) |endpoint_config, endpoint| {
                if (endpoint_config.output) |output| output.* = endpoint;
            }
            return self;
        }
        /// The sessions as a part of a server's loop: sockets, protocols, framing, compression and
        /// encryption, for every connection.
        pub fn part(self: *Self) Part {
            return .init(Self, self, "sessions", &self.transport.bell, .{ .begin = begin, .step = step, .end = end });
        }

        fn begin(self: *Self) !void {
            self.resting = false;
            try self.transport.ring.register_eventfd(self.transport.bell.fd);
        }

        /// At rest the connections close as the server stops, or keep their sockets for a reload
        /// prepared, and what they were doing ends.
        fn step(self: *Self, turn: Part.Turn) !Next {
            if (turn.resting and !self.resting) {
                self.resting = true;
                if (!self.reload_intent.load(.acquire)) self.worker.stop() else if (self.worker.reload_state.load(.acquire) == .running) self.worker.requestReload(self.io, self.reload_plan);
            }
            if (!try self.worker.advance(self.io)) {
                self.closed = self.worker.stopping.load(.acquire);
                if (self.closed) self.hooks.close(self.io);
                return .{ .rested = true };
            }
            // Sends the turn made last go now, as nothing may come before the next.
            try self.transport.submit(self.io);
            const engine = self.worker.engine;
            return .{ .worked = engine.received != 0, .due = engine.poll.deadline orelse Next.never };
        }

        fn end(self: *Self) void {
            self.transport.pause(self.io, true);
            self.transport.ring.unregister_eventfd() catch unreachable;
        }

        /// No loop steps it any more. Connections it did not close, having failed or having rested
        /// for a reload that never came, are cut.
        pub fn deinit(self: *Self) void {
            const io = self.io;
            if (self.worker.started and !self.closed) {
                self.transport.abort();
                self.hooks.close(io);
            }
            if (self.transport.aborted) self.worker.abort(io);
            if (self.worker.started) self.worker.deinit() else self.worker.deinitUnstarted();
            self.hooks.deinit(io);
            // What each lane held at its peak against what it was given, which sizes it.
            for (self.staging.lanes) |lane| std.log.info("event=staging_peak role={t} peak={d} of={d}", .{ lane.role, lane.peak, lane.bytes.len });
            for (self.routing.endpoints) |endpoint| endpoint.deinit();
            self.output_memory.pool.deinit(self.allocator);
            self.staging.deinit(self.allocator);
            self.profiles.deinit(self.allocator);
            self.transport.deinit(io);
            self.allocator.free(self.routing.endpoints);
            self.registry.deinit();
            self.allocator.destroy(self);
        }
        pub fn retainReload(comptime Backend: type) void {
            Backend.retainManifest(Endpoint);
        }
        /// Its connections keep their sockets the next time it rests, for a server that supports what
        /// `image` does.
        pub fn prepareReload(self: *Self, image: reload.Compatibility) !void {
            var removed: [Endpoint.versions.len]bool = undefined;
            inline for (Endpoint.versions, 0..) |Version, index| removed[index] = !image.supports(Version.protocol_number, null);
            self.reload_plan = removed;
            self.reload_intent.store(true, .release);
        }
        pub fn writeReload(self: *Self, io: std.Io, image: reload.Compatibility, writer: *std.Io.Writer, descriptors: []i32) !usize {
            self.worker.discardInputs();
            if (self.worker.reload_state.load(.acquire) != .parked) {
                // Before the first network turn there are no socket loans.
                if (!self.worker.engine.drained()) return error.ReloadNotQuiesced;
                self.transport.pause(io, true);
                self.worker.engine.reloading = true;
                self.worker.reload_state.store(.parked, .release);
            }
            var count: usize = 1;
            if (descriptors.len == 0) return error.ResumeCapacity;
            descriptors[0] = self.transport.listenerDescriptor();
            for (self.worker.engine.connections) |connection| if (connection.handle) |handle| {
                if (connection.protocol) |protocol| if (!image.supports(protocol.number, Endpoint.resumeFormat(&connection.lifecycle.?))) return error.ReloadProtocolUnsupported;
                if (count == descriptors.len) return error.ResumeCapacity;
                descriptors[count] = self.transport.descriptor(handle);
                count += 1;
            };
            const header: handoff.Header = .{ .listener = descriptors[0], .compression_threshold = self.worker.config.compression_threshold };
            try header.write(writer);
            try self.worker.engine.writeResume(writer);
            return count;
        }
        /// The connections go on after a reload that failed, before the loop does.
        pub fn resumeReload(self: *Self) !void {
            const io = self.io;
            self.reload_intent.store(false, .release);
            try self.worker.restart(io);
            try self.worker.restorePlayers(io);
            for (self.routing.endpoints) |endpoint| endpoint.restarted();
        }
    };
}
fn cloexec(fd: i32) !void {
    if (builtin.os.tag != .linux) return;
    const result = std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(usize, std.posix.FD_CLOEXEC));
    if (std.posix.errno(result) != .SUCCESS) return error.InvalidDescriptor;
}
