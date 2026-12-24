const metrics = @import("metrics");
const system = @import("system");
const std = @import("std");
const network = @import("networking");
const engine = @import("engine.zig");
const session_protocol = @import("protocol.zig");
const session_protocol_input = @import("input.zig");
const Service = @import("service.zig").Service;
const Event = @import("service.zig").Event;
const framing = @import("framing.zig");
const output_log = @import("output_log.zig");
const parcel = @import("parcel.zig");
const Profiles = @import("profiles.zig").Profiles;
const SingleSimulation = @import("router.zig").SingleSimulation;
pub const Route = @import("router.zig").Route;

const assert = std.debug.assert;

pub const Instrumentation = struct {
    iteration: metrics.Timer = .{},
    compression: metrics.Timer = .{},
    stitching: metrics.Timer = .{},
    fanout: metrics.Timer = .{},
    networking: metrics.Timer = .{},
    encoded_packets: metrics.Counter = .{},
    encoded_bytes: metrics.Counter = .{},
    framed_bytes: metrics.Counter = .{},
    fanout_bytes: metrics.Counter = .{},
    empty_preparations: metrics.Counter = .{},

    pub fn init(registry: ?*metrics.Registry, namespace: []const u8) !Instrumentation {
        const owner = registry orelse return .{};
        return .{
            .iteration = try owner.timer(.{ .namespace = namespace, .name = "iteration", .description = "Session event loop iteration" }),
            .compression = try owner.timer(.{ .namespace = namespace, .name = "compression", .description = "Frame and compress packets" }),
            .stitching = try owner.timer(.{ .namespace = namespace, .name = "stitching", .description = "Make chunk packets from frames" }),
            .fanout = try owner.timer(.{ .namespace = namespace, .name = "fanout", .description = "Read a log and deliver its packets to recipients" }),
            .networking = try owner.timer(.{ .namespace = namespace, .name = "networking", .description = "Drive network engine" }),
            .encoded_packets = try owner.counter(.{ .namespace = namespace, .name = "encoded_packets", .description = "Packets framed" }),
            .encoded_bytes = try owner.counter(.{ .namespace = namespace, .name = "encoded_bytes", .description = "Bytes before framing", .unit = .bytes }),
            .framed_bytes = try owner.counter(.{ .namespace = namespace, .name = "framed_bytes", .description = "Bytes after framing", .unit = .bytes }),
            .fanout_bytes = try owner.counter(.{ .namespace = namespace, .name = "fanout_bytes", .description = "Framed bytes delivered", .unit = .bytes }),
            .empty_preparations = try owner.counter(.{ .namespace = namespace, .name = "empty_preparations", .description = "Batches without packets" }),
        };
    }
};

/// One owner drives the Engine and all endpoints. Each endpoint has exactly one Simulation
/// producer. Different endpoints may run concurrently.
pub fn Worker(comptime Endpoint: type, comptime Hooks: type, comptime Router: type) type {
    if (!@hasDecl(Router, "route")) @compileError("Router must define route(self, profile)");
    return struct {
        const Self = @This();
        pub const Configuration = struct {
            connections: usize = 40,
            max_players: usize = 32,
            settings: engine.Settings = .{},
            protocols: *const Endpoint.Protocols,
            compression_threshold: ?usize = 256,
            /// Profiles the session plugins fill in, handed to the endpoint a player joins.
            profiles: ?*Profiles = null,
            metrics: ?*metrics.Registry = null,
            hooks: *Hooks,
            router: *Router,
            destinations: []const Router.Destination,
        };

        const Engine = engine.Engine(Endpoint, Self);

        /// How much a connection behind was given of the packet its cursor stands at, and in a parcel
        /// the record that packet is, the first at no length.
        const Behind = struct { offset: usize = 0, record: parcel.Span = .{} };
        const Previous = struct {
            endpoint: *Service,
            handle: network.Handle,
        };

        const Binding = struct {
            endpoint: *Service,
            handle: network.Handle,
            native: network.Handle,
            configuring: bool = false,
            previous: ?Previous = null,
        };

        const SelectedRoute = struct {
            connection: network.Handle,
            destination: usize,
        };

        allocator: std.mem.Allocator,
        config: Configuration,
        hooks: *Hooks,
        router: *Router,
        engine: *Engine,
        endpoints: []const *Service,
        owner_token: Service.Owner = .{},
        bindings: []?Binding,
        selected_routes: []?SelectedRoute,
        /// How far each endpoint's log was read for whoever is not behind.
        heads: []output_log.Position,
        /// Connections that read the log by themselves, as their ring had no room when they were to
        /// be given a packet, and what they were given of the one they stand at.
        behind: system.IndexSet,
        partial: []Behind,
        /// Where a packet is framed, and compressed, and the last one framed, for whoever is behind.
        storage: []u8,
        compressed: []u8,
        framed: ?struct { endpoint: usize, at: output_log.Position, record: parcel.Span, bytes: []const u8 } = null,
        /// The parcel the stitcher was last told of.
        begun: ?struct { endpoint: usize, at: output_log.Position } = null,
        /// Which share of the connections it sends to.
        share: usize = 0,
        output_ready: []std.atomic.Value(usize),
        transfers_ready: []std.atomic.Value(usize),
        inputs_ready: []std.atomic.Value(usize),
        progress_ready: []usize,
        stopping: std.atomic.Value(bool) = .init(false),
        reload_state: std.atomic.Value(enum(u8) { running, requested, parked }) = .init(.running),
        quiescing: bool = false,
        started: bool = false,
        reload_removed: [Endpoint.versions.len]bool = @splat(false),
        instruments: Instrumentation,

        pub fn init(allocator: std.mem.Allocator, transport: network.Transport, config: Configuration, endpoints: []const *Service) !*Self {
            if (endpoints.len == 0 or config.connections == 0 or config.max_players == 0 or config.max_players > config.connections)
                return error.InvalidConfiguration;
            if (config.destinations.len != endpoints.len) return error.InvalidConfiguration;
            for (config.destinations, 0..) |destination, index| {
                for (config.destinations[0..index]) |previous| {
                    if (std.meta.eql(destination, previous)) return error.DuplicateDestination;
                }
            }

            var maximum: usize = 0;

            for (endpoints, 0..) |endpoint, i| {
                if (endpoint.owner != null) return error.InvalidConfiguration;
                assert(endpoint.readiness == null);

                for (endpoint.config.protocols) |selected| {
                    var found = false;

                    for (config.protocols.values) |protocol| found = found or protocol.number == selected.number;
                    if (!found) return error.InvalidConfiguration;
                }

                for (endpoints[0..i]) |previous| if (previous == endpoint) return error.InvalidConfiguration;
                maximum = @max(maximum, endpoint.framedBound(@max(endpoint.config.page_bytes, @import("service.zig").packet_bytes_max)));
            }

            const instrumentation = try Instrumentation.init(config.metrics, "session.worker");
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            const destinations = try allocator.dupe(Router.Destination, config.destinations);
            errdefer allocator.free(destinations);
            const bindings = try allocator.alloc(?Binding, config.connections);
            errdefer allocator.free(bindings);
            @memset(bindings, null);
            const selected_routes = try allocator.alloc(?SelectedRoute, config.connections);
            errdefer allocator.free(selected_routes);
            @memset(selected_routes, null);
            const heads = try allocator.alloc(output_log.Position, endpoints.len);
            errdefer allocator.free(heads);
            for (heads, endpoints) |*head, endpoint| head.* = endpoint.log.published.load(.acquire);
            const partial = try allocator.alloc(Behind, config.connections);
            errdefer allocator.free(partial);
            @memset(partial, .{});
            var behind = try system.IndexSet.init(allocator, config.connections);
            errdefer behind.deinit(allocator);
            const storage = try allocator.alloc(u8, maximum + framing.headroom);
            errdefer allocator.free(storage);
            const compressed = try allocator.alloc(u8, maximum + framing.headroom);
            errdefer allocator.free(compressed);
            const words = std.math.divCeil(usize, endpoints.len, @bitSizeOf(usize)) catch unreachable;
            const output_ready = try allocator.alloc(std.atomic.Value(usize), words);
            errdefer allocator.free(output_ready);
            const transfers_ready = try allocator.alloc(std.atomic.Value(usize), words);
            errdefer allocator.free(transfers_ready);
            const inputs_ready = try allocator.alloc(std.atomic.Value(usize), words);
            errdefer allocator.free(inputs_ready);
            for (inputs_ready) |*word| word.* = .init(0);
            const progress_ready = try allocator.alloc(usize, words);
            errdefer allocator.free(progress_ready);
            @memset(progress_ready, 0);
            for (output_ready, transfers_ready) |*output, *transfers| {
                output.* = .init(0);
                transfers.* = .init(0);
            }
            self.* = .{
                .allocator = allocator,
                .config = blk: {
                    var owned = config;
                    owned.destinations = destinations;
                    break :blk owned;
                },
                .hooks = config.hooks,
                .router = config.router,
                .engine = undefined,
                .endpoints = endpoints,
                .bindings = bindings,
                .selected_routes = selected_routes,
                .heads = heads,
                .behind = behind,
                .partial = partial,
                .storage = storage,
                .compressed = compressed,
                .output_ready = output_ready,
                .transfers_ready = transfers_ready,
                .inputs_ready = inputs_ready,
                .progress_ready = progress_ready,
                .instruments = instrumentation,
            };
            self.engine = try Engine.init(allocator, transport, .{
                .connections = config.connections,
                .max_players = config.max_players,
                .settings = config.settings,
                .protocols = config.protocols,
                .compression_threshold = config.compression_threshold,
                .metrics = config.metrics,
                .observer = self,
                .profiles = config.profiles,
            });

            for (endpoints, 0..) |endpoint, index| {
                endpoint.owner = &self.owner_token;
                endpoint.log.hand = output_log.OutputLog.nobody;
                const ready: Service.Readiness = .{
                    .output = &output_ready[index / @bitSizeOf(usize)],
                    .transfers = &transfers_ready[index / @bitSizeOf(usize)],
                    .inputs = &inputs_ready[index / @bitSizeOf(usize)],
                    .progress = &progress_ready[index / @bitSizeOf(usize)],
                    .mask = @as(usize, 1) << @intCast(index % @bitSizeOf(usize)),
                };
                endpoint.readiness = ready;
                for (endpoint.activity) |*word| if (word.load(.acquire) != 0) {
                    _ = ready.inputs.fetchOr(ready.mask, .release);
                    break;
                };
                if (endpoint.log.published.load(.acquire) != heads[index]) _ = ready.output.fetchOr(ready.mask, .release);
                for (endpoint.committed_moves) |*word| if (word.load(.acquire) != 0) {
                    _ = ready.transfers.fetchOr(ready.mask, .release);
                    break;
                };
            }
            return self;
        }

        pub fn deinit(self: *Self) void {
            assert(self.drained());
            for (self.bindings) |binding| assert(binding == null);
            self.engine.deinit();

            for (self.endpoints) |endpoint| {
                endpoint.owner = null;
                endpoint.readiness = null;
            }
            assert(self.behind.count == 0);
            self.allocator.free(self.heads);
            self.allocator.free(self.partial);
            self.behind.deinit(self.allocator);
            self.allocator.free(self.storage);
            self.allocator.free(self.compressed);
            self.allocator.free(self.output_ready);
            self.allocator.free(self.inputs_ready);
            self.allocator.free(self.transfers_ready);
            self.allocator.free(self.progress_ready);
            self.allocator.free(self.selected_routes);
            self.allocator.free(self.bindings);
            self.allocator.free(self.config.destinations);
            self.allocator.destroy(self);
        }

        /// Roll back initialization before any network operation can borrow a
        /// buffer. Transport retains ownership of adopted descriptors.
        pub fn deinitUnstarted(self: *Self) void {
            assert(!self.started);
            for (self.engine.connections, 0..) |*connection, index| if (connection.handle) |handle| {
                assert(!connection.receiving and !connection.sending and !connection.loan.load(.acquire));
                self.closed(handle);
                if (connection.lifecycle) |*lifecycle| Endpoint.clear(lifecycle);
                connection.lifecycle = null;
                self.engine.releaseBuffers(index);
                self.engine.setHandle(index, null);
            };
            assert(self.engine.admitted == 0);
            @memset(self.bindings, null);
            @memset(self.selected_routes, null);
            for (self.endpoints) |endpoint| {
                assert(!endpoint.tick_active);
                self.closeOutputs(endpoint);
                @memset(endpoint.routes, null);
                for (endpoint.occupied) |*occupied| occupied.store(false, .release);
                for (endpoint.releases) |*release| release.store(0, .release);
                endpoint.event_read.store(endpoint.event_write.load(.acquire), .release);
            }
            self.deinit();
        }

        /// Producers, packet work, and kernel operations must be stopped before abandoning loans.
        pub fn abort(self: *Self, _: std.Io) void {
            for (self.endpoints) |endpoint| assert(!endpoint.tick_active);
            self.discardInputs();
            while (self.behind.count != 0) self.forget(self.behind.indices[0]);
            for (self.engine.connections, 0..) |*connection, index| {
                connection.receiving = false;
                connection.sending = false;
                connection.loan.store(false, .release);
                if (connection.handle) |handle| {
                    self.closed(handle);
                    if (connection.lifecycle) |*lifecycle| Endpoint.clear(lifecycle);
                    connection.lifecycle = null;
                    self.engine.releaseBuffers(index);
                    self.engine.setHandle(index, null);
                }
            }
            assert(self.engine.admitted == 0);
            assert(self.behind.count == 0);
            for (self.endpoints) |endpoint| {
                self.closeOutputs(endpoint);
                @memset(endpoint.routes, null);
                for (endpoint.occupied) |*occupied| occupied.store(false, .release);
                for (endpoint.releases) |*release| release.store(0, .release);
                for (endpoint.moves) |*move| move.state.store(.idle, .release);
                for (endpoint.committed_moves) |*word| word.store(0, .release);
                for (endpoint.activity) |*word| word.store(0, .release);
            }
            for (self.output_ready, self.transfers_ready, self.inputs_ready) |*output, *transfers, *inputs| {
                output.store(0, .release);
                transfers.store(0, .release);
                inputs.store(0, .release);
            }
            @memset(self.progress_ready, 0);
            @memset(self.bindings, null);
            @memset(self.selected_routes, null);
            assert(self.drained());
        }

        pub fn stop(self: *Self) void {
            self.stopping.store(true, .release);

            for (self.endpoints) |endpoint| endpoint.stop();
        }

        pub fn requestReload(self: *Self, io: std.Io, removed: [Endpoint.versions.len]bool) void {
            assert(self.engine.networking.inheritance != null);
            assert(self.reload_state.load(.acquire) == .running);
            self.reload_removed = removed;
            assert(self.reload_state.swap(.requested, .acq_rel) == .running);
            self.engine.networking.notify(io);
        }

        /// Called after the service has joined and gameplay output reservations have returned.
        pub fn restart(self: *Self, io: std.Io) !void {
            assert(self.reload_state.load(.acquire) == .parked);

            for (self.endpoints) |endpoint| {
                self.closeOutputs(endpoint);
                try endpoint.restart();
            }

            @memset(self.bindings, null);
            @memset(self.selected_routes, null);
            self.engine.restart(io);
            const native = self.engine.networking.inheritance.?;
            native.pause(io, false);
            self.quiescing = false;
            self.reload_state.store(.running, .release);
        }

        pub fn drained(self: *const Self) bool {
            for (self.endpoints) |endpoint| {
                if (!endpoint.outputDrained()) return false;

                for (endpoint.moves) |*move| if (move.state.load(.acquire) != .idle) return false;
            }

            return self.engine.drained();
        }

        pub fn discardInputs(self: *Self) void {
            for (self.endpoints) |endpoint| endpoint.discardInputs();
        }

        /// Reads what every endpoint sent, frames each packet once and writes it into the ring of each
        /// connection it is for, then encrypts every ring's new bytes side by side and sends them. A
        /// connection whose ring has no room stays where it is in the log, and is given what follows
        /// as its socket takes it.
        fn deliver(self: *Self, io: std.Io) !void {
            for (self.output_ready, 0..) |*word, word_index| {
                var ready = word.swap(0, .acq_rel);
                while (ready != 0) {
                    const index = word_index * @bitSizeOf(usize) + @ctz(ready);
                    ready &= ready - 1;
                    assert(index < self.endpoints.len);
                    self.read(io, index);
                }
            }
            var at: usize = 0;
            while (at < self.behind.count) {
                const index = self.behind.indices[at];
                if (self.catchUp(io, index)) self.behind.remove(index) else at += 1;
            }
            self.engine.sealPlay(io);
        }

        /// What an endpoint sent since, for everyone not behind.
        fn read(self: *Self, io: std.Io, index: usize) void {
            const endpoint = self.endpoints[index];
            const log = &endpoint.log;
            const start = self.heads[index];
            var at = start;
            // Counted once for the walk: an atomic for each recipient waits on every ring write
            // before it, and cost most of the thread at 512 players.
            const fanout = self.instruments.fanout.start();
            defer fanout.end();
            var given: usize = 0;
            defer self.instruments.fanout_bytes.add(given);
            while (log.next(&at)) |entry| {
                if (entry.kind == .parcel) {
                    var records = log.recordsOf(entry, self.share);
                    while (records.next()) |record| {
                        const framed = self.frameRecord(index, entry, record) orelse continue;
                        for (record.recipients) |slot| if (entry.has(slot)) {
                            given += self.give(io, endpoint, slot, entry.at, record.at, framed);
                        };
                    }
                    continue;
                }
                const framed = self.frame(index, entry) orelse continue;
                var slots = entry.slots();
                while (slots.next()) |slot| given += self.give(io, endpoint, slot, entry.at, .{}, framed);
            }
            self.heads[index] = at;
            if (at == start) return;
            for (endpoint.routes, 0..) |route, slot| {
                const native = route orelse continue;
                if (self.behind.contains(native.index)) continue;
                const binding = self.bindings[native.index] orelse continue;
                if (binding.endpoint != endpoint or binding.handle.index != slot) continue;
                const recipient = recipientOf(binding.handle);
                if (log.isOpen(recipient) and log.cursor(recipient) < at) log.advance(recipient, at);
            }
        }

        /// A packet for one connection, unless it is behind or has no room and so falls behind, and
        /// how many bytes it was given.
        fn give(self: *Self, io: std.Io, endpoint: *Service, slot: u32, at: output_log.Position, record: parcel.Span, framed: []const u8) usize {
            const log = &endpoint.log;
            const native = endpoint.routes[slot] orelse return 0;
            const recipient: output_log.Handle = .{ .index = slot, .generation = log.slots[slot].generation };
            // Whoever opened the slot after the packet was written reads from past it.
            if (!log.isOpen(recipient) or log.cursor(recipient) > at or self.behind.contains(native.index)) return 0;
            const room = self.engine.playRoom(native) orelse return 0;
            if (room < framed.len) {
                // It stands here from now on, until its ring took all there is.
                log.advance(recipient, at);
                self.partial[native.index] = .{ .record = record };
                self.behind.insert(native.index);
                return 0;
            }
            self.engine.writePlay(io, native, framed);
            return framed.len;
        }

        fn recipientOf(handle: network.Handle) output_log.Handle {
            return .{ .index = @intCast(handle.index), .generation = @intCast(handle.generation) };
        }

        /// The packet as it goes on the wire: its frame length, and with compression on, its
        /// decoded length, before it, compressed when it reaches the threshold. Where it is framed is
        /// the worker's, good until it frames another.
        fn frame(self: *Self, index: usize, entry: output_log.Entry) ?[]const u8 {
            if (self.framed) |last| if (last.endpoint == index and last.at == entry.at and last.record.length == 0) return last.bytes;
            self.framed = null;
            const number = if (entry.meta.protocol != 0) entry.meta.protocol else self.endpoints[index].config.protocols[0].number;
            const held = entry.bytes.whole(self.storage[framing.headroom..]);
            if (held.ptr != self.storage[framing.headroom..].ptr) @memcpy(self.storage[framing.headroom..][0..held.len], held);
            return self.frameStored(index, entry.at, .{}, held.len, .{ .protocol = number, .decoded = entry.meta.decoded, .pieces = entry.meta.pieces });
        }

        /// The same of a record of a parcel: a packet ready as it lies, or a chunk stitched here.
        fn frameRecord(self: *Self, index: usize, entry: output_log.Entry, record: parcel.Records.Record) ?[]const u8 {
            if (self.framed) |last| if (last.endpoint == index and last.at == entry.at and std.meta.eql(last.record, record.at)) return last.bytes;
            self.framed = null;
            const endpoint = self.endpoints[index];
            const storage = self.storage[framing.headroom..];
            switch (record.item) {
                .packet => |span| {
                    const held = endpoint.log.blocks.whole(span, storage);
                    if (held.ptr != storage.ptr) @memcpy(storage[0..held.len], held);
                    return self.frameStored(index, entry.at, record.at, held.len, .{ .protocol = endpoint.config.protocols[0].number });
                },
                .chunk => |chunk| {
                    const stitcher = endpoint.stitchers[self.share].?;
                    if (self.begun == null or self.begun.?.endpoint != index or self.begun.?.at != entry.at) stitcher.calls.begin(stitcher.context);
                    self.begun = .{ .endpoint = index, .at = entry.at };
                    const stitched = stitched: {
                        const timing = self.instruments.stitching.start();
                        defer timing.end();
                        break :stitched stitcher.calls.stitch(stitcher.context, &endpoint.log.blocks, chunk, storage[0..@import("service.zig").packet_bytes_max]);
                    } catch |err| {
                        endpoint.refuseChunk(chunk, record.recipients, entry.audience, err);
                        return null;
                    };
                    assert(stitched.bytes.ptr == storage.ptr);
                    return self.frameStored(index, entry.at, record.at, stitched.bytes.len, .{ .protocol = chunk.protocol, .decoded = stitched.decoded });
                },
            }
        }

        fn frameStored(self: *Self, index: usize, at: output_log.Position, record: parcel.Span, length: usize, meta: output_log.Meta) ?[]const u8 {
            const number = meta.protocol;
            const compressing = self.instruments.compression.start();
            defer compressing.end();
            const threshold = self.config.compression_threshold;
            const framed = framing: {
                if (meta.pieces != 0) break :framing self.framePieces(length, meta.pieces, number, threshold);
                if (meta.decoded != 0) break :framing Endpoint.preparedFrame(number, &self.engine.workspaces, self.storage, length, meta.decoded, threshold, self.compressed);
                break :framing Endpoint.sharedFrame(number, &self.engine.workspaces, self.storage, length, threshold, self.compressed);
            } catch |err| {
                std.log.warn("event=session_packet_unframed bytes={d} reason={s}", .{ length, @errorName(err) });
                return null;
            };
            self.instruments.encoded_packets.add(1);
            self.instruments.encoded_bytes.add(length);
            self.instruments.framed_bytes.add(framed.len);
            self.framed = .{ .endpoint = index, .at = at, .record = record, .bytes = framed };
            return framed;
        }

        /// Packed pieces as they go on the wire, one frame after another where they are, as
        /// `framing.framePieces` frames them.
        fn framePieces(self: *Self, length: usize, pieces: u16, number: i32, threshold: ?usize) ![]const u8 {
            const Framing = struct {
                worker: *Self,
                number: i32,
                threshold: ?usize,
                fn frame(context: @This(), piece: []u8, piece_length: usize) anyerror![]const u8 {
                    return Endpoint.sharedFrame(context.number, &context.worker.engine.workspaces, piece, piece_length, context.threshold, context.worker.compressed);
                }
            };
            return framing.framePieces(self.storage[framing.headroom..][0..length], pieces, threshold, Framing{ .worker = self, .number = number, .threshold = threshold }, Framing.frame);
        }

        /// Gives a connection that is behind as much as its ring takes. True once it was given
        /// everything read for the rest, or takes no more.
        fn catchUp(self: *Self, io: std.Io, index: usize) bool {
            const binding = self.bindings[index] orelse return true;
            const endpoint = binding.endpoint;
            const recipient = recipientOf(binding.handle);
            const log = &endpoint.log;
            if (!log.isOpen(recipient)) return true;
            const source = for (self.endpoints, 0..) |candidate, at| {
                if (candidate == endpoint) break at;
            } else unreachable;
            const partial = &self.partial[index];
            var given: usize = 0;
            defer self.instruments.fanout_bytes.add(given);
            while (true) {
                const stands = log.cursor(recipient);
                var at = stands;
                // What is for others is passed over, by the page where there is nothing for it.
                const entry = log.nextFor(&at, recipient.index, self.heads[source]) orelse {
                    if (at != stands) log.advance(recipient, at);
                    return true;
                };
                if (!self.giveBehind(io, source, entry, binding.native, recipient.index, partial, &given)) {
                    if (entry.at != stands) log.advance(recipient, entry.at);
                    return false;
                }
                partial.* = .{};
                log.advance(recipient, at);
            }
        }

        /// What an entry holds for a connection behind, from where it was left. False once its ring took
        /// no more, `partial` saying where it stands.
        fn giveBehind(self: *Self, io: std.Io, source: usize, entry: output_log.Entry, native: network.Handle, slot: u32, partial: *Behind, given: *usize) bool {
            if (entry.kind != .parcel) return self.givePart(io, source, entry, null, native, partial, given);
            const log = &self.endpoints[source].log;
            var records = if (partial.record.length != 0) log.blocks.records(partial.record) else log.recordsOf(entry, self.share);
            while (records.next()) |record| {
                if (std.mem.indexOfScalar(u16, record.recipients, @intCast(slot)) == null) continue;
                if (!std.meta.eql(partial.record, record.at)) partial.* = .{ .record = record.at };
                if (!self.givePart(io, source, entry, record, native, partial, given)) return false;
            }
            return true;
        }

        fn givePart(self: *Self, io: std.Io, source: usize, entry: output_log.Entry, record: ?parcel.Records.Record, native: network.Handle, partial: *Behind, given: *usize) bool {
            const room = self.engine.playRoom(native) orelse return true;
            // Framed only once there is room for some of it.
            if (room == 0) return false;
            const framed = (if (record) |found| self.frameRecord(source, entry, found) else self.frame(source, entry)) orelse return true;
            const count = @min(room, framed.len - partial.offset);
            if (count > 0) {
                self.engine.writePlayPart(io, native, framed[partial.offset..][0..count], partial.offset + count == framed.len);
                given.* += count;
                partial.offset += count;
            }
            return partial.offset == framed.len;
        }

        fn forget(self: *Self, index: usize) void {
            self.partial[index] = .{};
            self.behind.remove(index);
        }

        /// Nobody of an endpoint's is given anything more.
        fn closeOutputs(self: *Self, endpoint: *Service) void {
            for (self.bindings) |found| {
                const binding = found orelse continue;
                if (binding.endpoint != endpoint) continue;
                self.forget(binding.native.index);
                endpoint.closeOutput(binding.handle);
            }
        }

        /// One turn of everything the connections have, without waiting. False once it stopped with
        /// every connection closed, or parked them for a reload.
        pub fn advance(self: *Self, io: std.Io) !bool {
            self.started = true;
            {
                const iteration = self.instruments.iteration.start();
                defer iteration.end();
                if (self.stopping.load(.acquire) or self.reload_state.load(.acquire) != .running) self.discardInputs();
                if (self.config.metrics) |registry| _ = registry.sequence.fetchAdd(1, .release);

                if (self.stopping.load(.acquire)) {
                    self.quiescing = false;
                    self.reload_state.store(.running, .release);
                    self.engine.beginShutdown(io);
                }

                if (self.reload_state.load(.acquire) == .requested and !self.quiescing) {
                    const native = self.engine.networking.inheritance.?;
                    self.engine.reloading = true;
                    self.engine.wakeAll();
                    native.pause(io, true);
                    self.quiescing = true;
                    for (self.engine.connections) |connection| {
                        const handle = connection.handle orelse continue;
                        const selected = connection.protocol orelse continue;
                        inline for (Endpoint.versions, 0..) |Version, index| {
                            if (selected.number == Version.protocol_number and self.reload_removed[index]) {
                                std.log.info("event=reload_protocol_removed connection={d}:{d} protocol={d}", .{ handle.index, handle.generation, selected.number });
                                self.engine.disconnect(io, handle);
                            }
                        }
                    }
                }

                for (self.inputs_ready, 0..) |*word, word_index| {
                    var ready = word.swap(0, .acq_rel);
                    while (ready != 0) {
                        const source_index = word_index * @bitSizeOf(usize) + @ctz(ready);
                        ready &= ready - 1;
                        const endpoint = self.endpoints[source_index];
                        for (endpoint.activity, 0..) |*activity, activity_index| {
                            var changed = activity.swap(0, .acq_rel);
                            while (changed != 0) {
                                const index = activity_index * @bitSizeOf(usize) + @ctz(changed);
                                changed &= changed - 1;
                                assert(index < endpoint.routes.len);
                                const native = endpoint.routes[index] orelse continue;
                                const binding = self.bindings[native.index].?;
                                assert(binding.endpoint == endpoint and binding.handle.index == index);
                                const release = endpoint.releases[index].swap(0, .acq_rel);
                                if (release != 0) {
                                    assert(release == binding.handle.generation);
                                    self.engine.releaseInput(io, binding.native);
                                }
                                const disconnect = endpoint.disconnects[index].swap(0, .acq_rel);
                                if (disconnect == binding.handle.generation or endpoint.stopping.load(.acquire)) self.engine.disconnect(io, binding.native);
                            }
                        }
                    }
                }

                for (self.transfers_ready, 0..) |*word, word_index| {
                    var ready = word.swap(0, .acq_rel);
                    while (ready != 0) {
                        const source_index = word_index * @bitSizeOf(usize) + @ctz(ready);
                        ready &= ready - 1;
                        assert(source_index < self.endpoints.len);
                        const source = self.endpoints[source_index];
                        for (source.committed_moves, 0..) |*moves, move_word| {
                            var committed = moves.swap(0, .acq_rel);
                            while (committed != 0) {
                                const index = move_word * @bitSizeOf(usize) + @ctz(committed);
                                assert(index < source.moves.len);
                                const bit = @as(usize, 1) << @intCast(index % @bitSizeOf(usize));
                                committed &= committed - 1;
                                const move = &source.moves[index];
                                assert(move.state.load(.acquire) == .committed);
                                assert(move.next_staged == null);
                                defer if (move.state.load(.acquire) == .committed) {
                                    _ = moves.fetchOr(bit, .release);
                                    _ = word.fetchOr(source.readiness.?.mask, .release);
                                };

                                const target = move.destination;
                                const credit = source.credit[index].load(.acquire);
                                if (credit >> 32 != move.generation or credit & Service.active == 0 or source.stopping.load(.acquire) or target.stopping.load(.acquire)) {
                                    const held = target.occupied[move.slot].swap(false, .release);
                                    assert(held);
                                    move.state.store(.idle, .release);
                                    continue;
                                }

                                const leaving: network.Handle = .{ .index = @intCast(index), .generation = move.generation };
                                if (source.log.cursor(recipientOf(leaving)) < move.boundary) continue;
                                if (source.event_write.load(.monotonic) -% source.event_read.load(.acquire) == source.events.len) continue;

                                const native = source.routes[index].?;
                                const generation = (target.credit[move.slot].load(.acquire) >> 32) + 1;
                                if (generation > std.math.maxInt(u32)) {
                                    const held = target.occupied[move.slot].swap(false, .release);
                                    assert(held);
                                    move.state.store(.idle, .release);
                                    continue;
                                }

                                if (!try self.engine.reconfigure(io, native)) continue;

                                const connection = &self.engine.connections[native.index];
                                const protocol_number = connection.protocol.?.number;

                                for (target.config.protocols) |*protocol| {
                                    if (protocol.number == protocol_number) {
                                        connection.protocol = protocol;
                                        break;
                                    }
                                }

                                const old: network.Handle = .{ .index = @intCast(index), .generation = move.generation };
                                const next: network.Handle = .{ .index = move.slot, .generation = @intCast(generation) };
                                _ = source.credit[index].fetchAnd(~Service.active, .acq_rel);
                                source.closeOutput(old);
                                self.forget(native.index);
                                source.routes[index] = null;
                                target.routes[move.slot] = native;
                                target.credit[move.slot].store(generation << 32, .release);
                                self.bindings[native.index] = .{
                                    .endpoint = target,
                                    .handle = next,
                                    .native = native,
                                    .configuring = true,
                                    .previous = .{ .endpoint = source, .handle = old },
                                };
                                move.state.store(.idle, .release);
                                const announced = source.push(.{ .left = old });
                                assert(announced);
                                // The source frees the slot once its game has told everyone the player left.
                                std.log.info("event=session_transfer connection={d}:{d} source={d}:{d} destination={d}:{d}", .{ native.index, native.generation, old.index, old.generation, next.index, next.generation });
                            }
                        }
                    }
                }

                try self.deliver(io);
                const networking = self.instruments.networking.start();
                defer networking.end();
                self.engine.progress(io);
                try self.engine.receive(io);
                self.engine.progress(io);
                for (self.progress_ready, 0..) |*word, word_index| {
                    var ready = word.*;
                    word.* = 0;
                    while (ready != 0) {
                        const index = word_index * @bitSizeOf(usize) + @ctz(ready);
                        ready &= ready - 1;
                        self.endpoints[index].notifyOutput(io);
                    }
                }

                if (self.quiescing) {
                    try self.engine.spill(io);
                    var empty_output = true;

                    for (self.endpoints) |endpoint| empty_output = empty_output and endpoint.outputDrained();

                    if (empty_output) {
                        const parked = try self.engine.park(io);
                        const native = self.engine.networking.inheritance.?;

                        if (parked and native.ready()) self.reload_state.store(.parked, .release);
                    }
                }
                if (self.stopping.load(.acquire) and self.drained()) return false;
                if (self.reload_state.load(.acquire) == .parked) return false;
            }
            return true;
        }

        /// Gives the endpoint the profile the connection's login and configuration filled in, ahead
        /// of the event that tells the game about the player, which its queue orders after it.
        fn handOverProfile(self: *Self, endpoint: *Service, handle: network.Handle, native: network.Handle) void {
            const profiles = self.config.profiles orelse return;
            endpoint.profiles[handle.index] = profiles.get(native);
        }

        pub fn attached(self: *Self, io: std.Io, profile: engine.Profile) bool {
            if (self.bindings[profile.connection.index]) |*binding| {
                assert(binding.configuring and std.meta.eql(binding.native, profile.connection));
                if (binding.previous == null) {
                    const endpoint = binding.endpoint;
                    self.handOverProfile(endpoint, binding.handle, profile.connection);
                    endpoint.openOutput(binding.handle);
                    endpoint.credit[binding.handle.index].store((@as(u64, binding.handle.generation) << 32) | Service.active, .release);
                    if (!endpoint.push(.{ .ready = binding.handle })) {
                        _ = endpoint.credit[binding.handle.index].fetchAnd(~Service.active, .acq_rel);
                        endpoint.closeOutput(binding.handle);
                        return false;
                    }
                    binding.configuring = false;
                    return true;
                }
                const previous = binding.previous.?;
                if (previous.endpoint.departed[previous.handle.index].load(.acquire) < previous.handle.generation) return false;

                const endpoint = binding.endpoint;
                var event: Event = .{ .joined = .{
                    .handle = binding.handle,
                    .protocol = profile.protocol,
                    .uuid = profile.uuid,
                    .name = undefined,
                    .name_len = @intCast(profile.name.len),
                    .cause = .transfer,
                } };
                @memcpy(event.joined.name[0..profile.name.len], profile.name);
                self.handOverProfile(endpoint, binding.handle, profile.connection);
                endpoint.openOutput(binding.handle);
                endpoint.credit[binding.handle.index].store((@as(u64, binding.handle.generation) << 32) | Service.active, .release);
                if (!endpoint.push(event)) {
                    _ = endpoint.credit[binding.handle.index].fetchAnd(~Service.active, .acq_rel);
                    endpoint.closeOutput(binding.handle);
                    return false;
                }

                binding.configuring = false;
                binding.previous = null;
                return true;
            }

            return self.bind(io, profile, .play);
        }

        pub fn restorePlayers(self: *Self, io: std.Io) !void {
            for (self.engine.connections) |*connection| {
                const handle = connection.handle orelse continue;
                assert(connection.resumed);
                if (connection.closing) continue;
                if (!self.bind(io, .{ .connection = handle, .protocol = connection.protocol.?.number, .uuid = connection.state.uuid, .name = connection.state.name[0..connection.state.name_len] }, .configuring)) return error.ResumeRouteUnavailable;
                connection.attached = true;
            }
        }

        fn bind(self: *Self, io: std.Io, profile: engine.Profile, readiness: enum { configuring, play }) bool {
            assert(self.bindings[profile.connection.index] == null);
            const decision = self.select(profile);
            const selected = switch (decision) {
                .destination => |index| index,
                .pending => return false,
                .reject => {
                    self.engine.disconnect(io, profile.connection);
                    return false;
                },
            };
            if (selected >= self.endpoints.len) {
                self.engine.disconnect(io, profile.connection);
                return false;
            }
            const endpoint = self.endpoints[selected];
            if (endpoint.stopping.load(.acquire)) return false;

            var supported = false;

            for (endpoint.config.protocols) |protocol| supported = supported or protocol.number == profile.protocol;
            if (!supported) {
                self.engine.disconnect(io, profile.connection);
                return false;
            }

            for (endpoint.routes, 0..) |*route, index| {
                if (endpoint.occupied[index].cmpxchgStrong(false, true, .acq_rel, .acquire) != null) continue;
                assert(route.* == null);
                const generation = (endpoint.credit[index].load(.acquire) >> 32) + 1;
                if (generation > std.math.maxInt(u32)) {
                    endpoint.occupied[index].store(false, .release);
                    continue;
                }

                const handle: network.Handle = .{ .index = @intCast(index), .generation = @intCast(generation) };
                var event: Event = .{ .joined = .{
                    .handle = handle,
                    .protocol = profile.protocol,
                    .uuid = profile.uuid,
                    .name = undefined,
                    .name_len = @intCast(profile.name.len),
                    .ready = readiness == .play,
                } };

                if (self.engine.connections[profile.connection.index].resumed) event.joined.cause = .reload;
                @memcpy(event.joined.name[0..profile.name.len], profile.name);
                route.* = profile.connection;
                self.handOverProfile(endpoint, handle, profile.connection);
                self.bindings[profile.connection.index] = .{ .endpoint = endpoint, .handle = handle, .native = profile.connection, .configuring = readiness == .configuring };
                if (readiness == .play) endpoint.openOutput(handle);
                endpoint.credit[index].store((generation << 32) | (if (readiness == .play) Service.active else @as(u64, 0)), .release);
                if (endpoint.push(event)) {
                    std.log.info("event=session_routed endpoint={d} local={d}:{d} connection={d}:{d}", .{ selected, handle.index, handle.generation, profile.connection.index, profile.connection.generation });
                    return true;
                }

                endpoint.credit[index].store(generation << 32, .release);
                endpoint.closeOutput(handle);
                route.* = null;
                endpoint.occupied[index].store(false, .release);
                self.bindings[profile.connection.index] = null;
                return false;
            }

            return false;
        }

        pub fn input(self: *Self, handle: network.Handle, protocol: i32, packets: session_protocol.Packets) engine.Disposition {
            if (self.reload_state.load(.acquire) != .running) return .consumed;

            const binding = self.bindings[handle.index].?;
            assert(std.meta.eql(binding.native, handle));
            if (binding.endpoint.moves[binding.handle.index].state.load(.acquire) == .committed) return .consumed;
            return if (binding.endpoint.push(.{ .input = .{ .handle = binding.handle, .protocol = protocol, .packets = packets } })) .borrowed else .blocked;
        }

        /// Grows the input a connection lent, before a tick takes it, to `packets`: the same input
        /// from the same start with more placed after it. False once a tick took it.
        pub fn extend(self: *Self, handle: network.Handle, packets: session_protocol.Packets) bool {
            if (self.reload_state.load(.acquire) != .running) return false;
            const binding = self.bindings[handle.index] orelse return false;
            assert(std.meta.eql(binding.native, handle));
            if (binding.endpoint.moves[binding.handle.index].state.load(.acquire) == .committed) return false;
            return binding.endpoint.extendInput(binding.handle.index, packets.units());
        }

        pub fn status(self: *Self, protocol: i32, packet: []const u8, output: []u8) !?[]const u8 {
            const request: session_protocol.StatusRequest = .{
                .protocol = protocol,
                .online_players = self.engine.admitted,
                .maximum_players = self.config.max_players,
            };
            return self.hooks.statusPacket(request, packet, output);
        }

        pub fn handshake(self: *Self, packet: []const u8) !session_protocol.Handshake {
            return self.hooks.handshake(packet);
        }

        pub fn sessionInput(self: *Self, comptime phase_kind: session_protocol_input.Phase, profile: session_protocol.Profile, io: std.Io, now: i96, packet: []const u8, output: []u8) !session_protocol_input.Effect(phase_kind) {
            return self.hooks.input(phase_kind, .{ .profile = profile, .io = io, .now = now }, packet, output);
        }

        pub fn play(self: *Self, profile: session_protocol.Profile, event: session_protocol.PlayEvent, output: []u8) !?[]const u8 {
            return self.hooks.play(Endpoint.versions, profile, event, output);
        }

        pub fn select(self: *Self, profile: engine.Profile) Route(usize) {
            if (self.selected_routes[profile.connection.index]) |selected|
                if (std.meta.eql(selected.connection, profile.connection))
                    return .{ .destination = selected.destination };

            const selected = switch (self.router.route(profile)) {
                .destination => |id| blk: {
                    for (self.config.destinations, 0..) |destination, index| {
                        if (std.meta.eql(destination, id)) break :blk index;
                    }
                    return .reject;
                },
                .pending => return .pending,
                .reject => return .reject,
            };
            const endpoint = self.endpoints[selected];
            var supported = false;
            for (endpoint.config.protocols) |protocol| supported = supported or protocol.number == profile.protocol;
            if (!supported) return .reject;
            self.selected_routes[profile.connection.index] = .{ .connection = profile.connection, .destination = selected };
            return .{ .destination = selected };
        }

        pub fn login(self: *Self, io: std.Io, handle: network.Handle, state: *session_protocol.State, number: i32, event: session_protocol.PhaseEvent, output: []u8) !session_protocol.LoginStep {
            const scope: session_protocol.PhaseScope = .{
                .profile = .{ .connection = handle, .protocol = number, .uuid = state.uuid, .name = state.name[0..state.name_len] },
                .destination = null,
                .identity = &state.uuid,
                .io = io,
                .compression_threshold = self.config.compression_threshold,
            };
            inline for (Endpoint.versions) |Version| {
                if (number == Version.protocol_number)
                    return self.hooks.phase(.login, scope, event, output);
            }
            return error.UnsupportedProtocol;
        }

        pub fn configuration(self: *Self, io: std.Io, handle: network.Handle, state: *session_protocol.State, number: i32, event: session_protocol.PhaseEvent, output: []u8) !session_protocol.ConfigurationStep {
            var destination: ?usize = null;
            if (self.bindings[handle.index]) |binding| {
                for (self.endpoints, 0..) |endpoint, index| if (endpoint == binding.endpoint) {
                    destination = index;
                    break;
                };
            } else if (self.selected_routes[handle.index]) |selected| {
                if (std.meta.eql(selected.connection, handle)) destination = selected.destination;
            }
            const scope: session_protocol.PhaseScope = .{
                .profile = .{ .connection = handle, .protocol = number, .uuid = state.uuid, .name = state.name[0..state.name_len] },
                .destination = destination,
                .io = io,
            };
            inline for (Endpoint.versions) |Version| {
                if (number == Version.protocol_number)
                    return self.hooks.phase(.configuration, scope, event, output);
            }
            return error.UnsupportedProtocol;
        }

        pub fn detached(self: *Self, _: std.Io, handle: network.Handle) bool {
            self.forget(handle.index);
            const binding = self.bindings[handle.index].?;
            assert(std.meta.eql(binding.native, handle));
            _ = binding.endpoint.credit[binding.handle.index].fetchAnd(~Service.active, .acq_rel);
            const announced = !binding.configuring or binding.previous == null;
            if (announced and !binding.endpoint.push(.{ .left = binding.handle })) return false;
            binding.endpoint.closeOutput(binding.handle);
            binding.endpoint.routes[binding.handle.index] = null;
            self.bindings[handle.index] = null;
            // A departure the game hears of frees its slot once the game has told everyone; one it
            // never heard of is free now.
            if (!announced) {
                const held = binding.endpoint.occupied[binding.handle.index].swap(false, .release);
                assert(held);
            }
            return true;
        }

        pub fn closed(self: *Self, handle: network.Handle) void {
            if (self.selected_routes[handle.index]) |selected| {
                if (std.meta.eql(selected.connection, handle)) self.selected_routes[handle.index] = null;
            }
            self.hooks.closed(handle);
        }

        pub fn sent(self: *Self, _: std.Io, handle: network.Handle, _: usize) void {
            const binding = self.bindings[handle.index].?;
            assert(std.meta.eql(binding.native, handle));
            const ready = binding.endpoint.readiness.?;
            ready.progress.* |= ready.mask;
        }
    };
}

const TestEndpoint = struct {
    pub const versions = .{};
    pub const Protocols = struct { values: [2]session_protocol.Protocol = .{ .{ .number = 1 }, .{ .number = 2 } } };
    pub const Connection = usize;
    pub const Workspaces = struct { headers: bool = false };
    pub fn initWorkspaces(_: std.mem.Allocator) !Workspaces {
        return .{};
    }
    pub fn deinitWorkspaces(_: *Workspaces) void {}
    pub fn clear(_: *Connection) void {}
    pub fn needsDecoded(_: ?usize) bool {
        return false;
    }
    pub fn compressed(_: *const Connection) bool {
        return false;
    }
    pub fn encrypted(connection: *const Connection) bool {
        return connection.* != std.math.maxInt(usize);
    }
    pub fn send(connection: *Connection, bytes: []u8) void {
        connection.* += bytes.len;
    }
    pub fn receive(_: *Connection, _: []u8) void {
        unreachable;
    }
    pub fn frame(_: ?*const Connection, _: []const u8, _: usize) anyerror!session_protocol.Frame {
        unreachable;
    }
    pub fn decode(_: *Connection, _: *Workspaces, _: []const u8, _: []u8, _: ?usize) anyerror![]const u8 {
        unreachable;
    }
    pub fn control(_: *Connection, _: *Workspaces, _: session_protocol.Packet, _: []u8, _: ?usize) anyerror!session_protocol.Fragments {
        unreachable;
    }
    pub const Stream = struct { connection: *Connection, bytes: []u8 };
    pub fn encryptStreams(streams: []const Stream) void {
        for (streams) |stream| send(stream.connection, stream.bytes);
    }
    pub fn preparedFrame(_: i32, _: *Workspaces, storage: []u8, length: usize, _: usize, _: ?usize, _: []u8) ![]const u8 {
        return storage[framing.headroom..][0..length];
    }
    pub fn sharedFrame(number: i32, workspace: *Workspaces, storage: []u8, length: usize, _: ?usize, _: []u8) ![]const u8 {
        if (workspace.headers) {
            storage[framing.headroom - 2] = @intCast(number);
            storage[framing.headroom - 1] = @intCast(length);
            return storage[framing.headroom - 2 ..][0 .. length + 2];
        }
        return storage[framing.headroom..][0..length];
    }
};
const TestHooks = struct {
    notifications: usize = 0,
    sends: usize = 0,
    events: []const network.Event = &.{},
    pub fn closed(_: *@This(), _: network.Handle) void {}
    pub fn notify(self: *@This(), _: std.Io) void {
        self.notifications += 1;
    }
    pub fn queueReceive(_: *@This(), _: std.Io, _: network.Handle, _: []u8) network.QueueError!void {
        unreachable;
    }
    pub fn queueSend(self: *@This(), _: std.Io, _: network.Handle, _: []const std.posix.iovec_const) network.QueueError!void {
        self.sends += 1;
    }
    pub fn close(_: *@This(), _: std.Io, _: network.Handle, _: network.CloseReason) void {
        unreachable;
    }
    pub fn releaseConnection(_: *@This(), _: std.Io, _: network.Handle) void {
        unreachable;
    }
    pub fn poll(self: *@This(), _: std.Io, events: []network.Event) !usize {
        assert(self.events.len <= events.len);
        const count = self.events.len;
        @memcpy(events[0..count], self.events);
        self.events = &.{};
        return count;
    }
};
/// Everything a service sends, through the worker, into rings that drain at their own pace, against
/// what each connection should have been given.
const OutputTest = struct {
    const Owner = Worker(TestEndpoint, TestHooks, SingleSimulation);
    const connections = 5;
    const ring_bytes = 4096;

    const One = struct {
        pub const protocol_number: i32 = 1;
    };
    const Two = struct {
        pub const protocol_number: i32 = 2;
    };
    const Arguments = struct { mark: u32, lengths: []const usize, refuses: ?i32 = null };
    /// Packets whose bytes say which they are, for whom they were encoded, and where in them.
    const Encoder = struct {
        pub fn write(comptime Version: type, bytes: []u8, arguments: Arguments) ![]u8 {
            for (bytes[0..arguments.lengths[0]], 0..) |*byte, at| byte.* = byteOf(arguments.mark, Version.protocol_number, at);
            return bytes[0..arguments.lengths[0]];
        }
        pub fn writeGroup(comptime Version: type, buffers: []const []u8, lengths: []usize, arguments: Arguments) !void {
            if (arguments.refuses == Version.protocol_number) return error.UnsupportedEncoding;
            for (buffers, lengths, arguments.lengths, 0..) |buffer, *length, wanted, index| {
                for (buffer[0..wanted], 0..) |*byte, at| byte.* = byteOf(arguments.mark + @as(u32, @intCast(index)), Version.protocol_number, at);
                length.* = wanted;
            }
        }
    };

    fn byteOf(mark: u32, protocol: i32, at: usize) u8 {
        return @truncate(mark *% 31 +% @as(u32, @intCast(protocol)) *% 101 +% @as(u32, @intCast(at)) *% 7);
    }

    const Client = struct {
        generation: u32 = 1,
        protocol: i32 = 1,
        open: bool = false,
        /// Takes what is in its ring, or stands still.
        reads: bool = true,
        expected: std.ArrayList(u8) = .empty,
        given: usize = 0,
        /// Sent by another thread, it is given after what the tick sent, as the tick ends.
        background: std.ArrayList(u8) = .empty,
        /// Gone to another world this tick: what another thread made for it before is not given.
        forgotten: bool = false,
    };

    hooks: TestHooks = .{},
    router: SingleSimulation = .{},
    protocols: TestEndpoint.Protocols = .{},
    endpoints: [1]*Service = undefined,
    owner: *Owner = undefined,
    clients: [connections]Client = @splat(.{}),
    events: [1]network.Event = undefined,
    mark: u32 = 0,
    given: usize = 0,
    /// Chunks sent, and how often one was stitched.
    chunks: usize = 0,
    stitched: usize = 0,

    fn init(self: *OutputTest) !void {
        // Small packets pack, as they do for protocols whose frames add so little.
        for (&self.protocols.values) |*protocol| protocol.frame_bound = .{ .plain_overhead = 2 };
        const transport: network.Transport = .{ .context = &self.hooks, .vtable = network.Transport.adapter(TestHooks) };
        self.endpoints[0] = try Service.init(std.testing.allocator, std.testing.io, transport, .{
            .connections = connections,
            .page_bytes = 12_000,
            .protocols = &self.protocols.values,
        });
        errdefer self.endpoints[0].deinit();
        self.endpoints[0].stitchers[0] = .{ .context = self, .calls = &.{ .begin = beginStitching, .stitch = stitch } };
        self.owner = try Owner.init(std.testing.allocator, transport, .{
            .connections = connections,
            .max_players = connections,
            .settings = .{ .buffer_bytes = 16 * 1024, .connection_bytes = 512, .output_bytes = ring_bytes, .max_pending_wire_bytes = 32 * 1024 },
            .compression_threshold = null,
            .protocols = &self.protocols,
            .hooks = &self.hooks,
            .router = &self.router,
            .destinations = &.{0},
        }, &self.endpoints);
    }

    fn deinit(self: *OutputTest) void {
        for (&self.clients, 0..) |*client, index| {
            if (client.open) self.leave(index);
            client.expected.deinit(std.testing.allocator);
            client.background.deinit(std.testing.allocator);
        }
        for (self.owner.engine.connections) |*connection| connection.sending = false;
        self.owner.abort(std.testing.io);
        while (self.endpoints[0].next()) |_| {}
        for (self.endpoints[0].occupied) |*occupied| occupied.store(false, .release);
        self.owner.deinit();
        self.endpoints[0].deinit();
    }

    fn handleAt(self: *const OutputTest, index: usize) network.Handle {
        return .{ .index = @intCast(index), .generation = self.clients[index].generation };
    }

    /// Into play, as the worker binds a connection.
    fn join(self: *OutputTest, index: usize, protocol: i32) void {
        const client = &self.clients[index];
        client.generation += 1;
        client.protocol = protocol;
        client.open = true;
        client.reads = true;
        client.expected.clearRetainingCapacity();
        client.background.clearRetainingCapacity();
        client.given = 0;
        const handle = self.handleAt(index);
        const connection = &self.owner.engine.connections[index];
        self.owner.engine.setHandle(index, handle);
        connection.protocol = &self.protocols.values[@intCast(protocol - 1)];
        connection.lifecycle = 0;
        connection.state.phase = .play;
        connection.output_read = 0;
        connection.output_write = 0;
        connection.output_sealed = 0;
        connection.sending = false;
        const service = self.endpoints[0];
        service.routes[index] = handle;
        service.occupied[index].store(true, .release);
        self.owner.bindings[index] = .{ .endpoint = service, .handle = handle, .native = handle };
        service.openOutput(handle);
        service.credit[index].store(@as(u64, handle.generation) << 32 | Service.active, .release);
    }

    /// Gone, with whatever it was still to be given.
    fn leave(self: *OutputTest, index: usize) void {
        while (self.endpoints[0].next()) |_| {}
        const handle = self.handleAt(index);
        std.debug.assert(self.owner.detached(std.testing.io, handle));
        self.endpoints[0].disconnects[index].store(0, .release);
        const connection = &self.owner.engine.connections[index];
        connection.sending = false;
        self.owner.engine.unsealed.remove(index);
        self.owner.engine.setHandle(index, null);
        connection.lifecycle = null;
        self.clients[index].open = false;
    }

    /// A send in flight completes, and what it took is compared.
    fn taken(self: *OutputTest, index: usize) !void {
        const connection = &self.owner.engine.connections[index];
        if (!connection.sending) return;
        const client = &self.clients[index];
        const ring = self.owner.engine.output[index * ring_bytes ..][0..ring_bytes];
        for (0..connection.sending_bytes) |at| {
            try std.testing.expect(client.given < client.expected.items.len);
            try std.testing.expectEqual(client.expected.items[client.given], ring[(connection.output_read + at) % ring_bytes]);
            client.given += 1;
            self.given += 1;
        }
        self.events[0] = .{ .sent = .{ .handle = self.handleAt(index), .result = .{ .bytes = connection.sending_bytes } } };
        self.hooks.events = &self.events;
        try self.owner.engine.receive(std.testing.io);
        // What lies past the ring's end goes next, as the engine goes on.
        self.owner.engine.sendOutput(std.testing.io, index);
    }

    fn expect(self: *OutputTest, index: usize, mark: u32, length: usize) !void {
        const client = &self.clients[index];
        for (0..length) |at| try client.expected.append(std.testing.allocator, byteOf(mark, client.protocol, at));
    }

    fn nextMark(self: *OutputTest, count: u32) u32 {
        defer self.mark += count;
        return self.mark;
    }

    /// One thing the game sends.
    fn send(self: *OutputTest, random: std.Random, broadcast: *Service.Broadcast) !void {
        const service = self.endpoints[0];
        const versions = .{ One, Two };
        switch (random.uintLessThan(u8, 6)) {
            0, 1 => {
                const index = random.uintLessThan(usize, connections);
                const length = random.intRangeAtMost(usize, 1, if (random.uintLessThan(u8, 8) == 0) 12_000 else 300);
                const mark = self.nextMark(1);
                const sent = service.send(versions, Encoder, self.clients[index].protocol, self.handleAt(index), Arguments{ .mark = mark, .lengths = &.{length} }, 12_000);
                if (self.clients[index].open and service.reaches(self.handleAt(index))) {
                    try sent;
                    try self.expect(index, mark, length);
                } else try std.testing.expectError(error.Closed, sent);
            },
            2, 3 => {
                var targets: [connections]Service.Target = undefined;
                var delivered: [connections]Service.Delivery = undefined;
                var count: usize = 0;
                for (0..connections) |offset| if (random.boolean()) {
                    // In no order of theirs.
                    const index = (offset * 3 + 1) % connections;
                    targets[count] = .{ .handle = self.handleAt(index), .protocol = self.clients[index].protocol };
                    count += 1;
                };
                const refuses: ?i32 = if (random.uintLessThan(u8, 5) == 0) random.intRangeAtMost(i32, 1, 2) else null;
                const lengths = [_]usize{ random.intRangeAtMost(usize, 1, 200), random.intRangeAtMost(usize, 1, 2000) };
                const mark = self.nextMark(2);
                try service.fanout(versions, Encoder, targets[0..count], Arguments{ .mark = mark, .lengths = &lengths, .refuses = refuses }, &.{ 200, 2000 }, delivered[0..count]);
                for (targets[0..count], delivered[0..count]) |target, result| {
                    const index = target.handle.index;
                    if (!self.clients[index].open or !service.reaches(target.handle)) {
                        // A version that cannot say it is told first, gone or not.
                        try std.testing.expect(result == .closed or (refuses == target.protocol and result == .unsupported));
                    } else if (refuses == target.protocol) {
                        try std.testing.expectEqual(Service.Delivery.unsupported, result);
                    } else {
                        try std.testing.expectEqual(Service.Delivery.queued, result);
                        for (lengths, 0..) |length, at| try self.expect(index, mark + @as(u32, @intCast(at)), length);
                    }
                }
            },
            else => {
                var targets: [connections]Service.Target = undefined;
                var count: usize = 0;
                for (0..connections) |index| if (self.clients[index].open and random.uintLessThan(u8, 4) != 0) {
                    targets[count] = .{ .handle = self.handleAt(index), .protocol = self.clients[index].protocol };
                    count += 1;
                };
                try broadcast.begin(targets[0..count]);
                var everyone = true;
                for (0..random.uintLessThan(usize, 40)) |_| {
                    const excluded: ?network.Handle = if (count > 0 and random.uintLessThan(u8, 6) == 0) targets[random.uintLessThan(usize, count)].handle else null;
                    const refuses: ?i32 = if (random.uintLessThan(u8, 8) == 0) random.intRangeAtMost(i32, 1, 2) else null;
                    // Mostly small, so packed, and some that are not.
                    const lengths = [_]usize{ random.intRangeAtMost(usize, 1, 60), if (random.uintLessThan(u8, 10) == 0) random.intRangeAtMost(usize, 1, 3000) else random.intRangeAtMost(usize, 1, 90) };
                    const packets: usize = random.intRangeAtMost(usize, 1, 2);
                    const capacities = [_]usize{ 60, if (lengths[1] > 90) 3000 else 90 };
                    const mark = self.nextMark(2);
                    const receipt = try broadcast.writeGroup(versions, Encoder, excluded, null, Arguments{ .mark = mark, .lengths = lengths[0..packets], .refuses = refuses }, capacities[0..packets]);
                    const accepted = broadcast.accepted(receipt);
                    const unsupported = broadcast.unsupported(receipt);
                    for (targets[0..count]) |target| {
                        const index = target.handle.index;
                        const to = (excluded == null or excluded.?.index != index) and refuses != target.protocol;
                        everyone = everyone and to;
                        try std.testing.expectEqual(to, accepted.contains(index));
                        try std.testing.expectEqual(refuses == target.protocol and (excluded == null or excluded.?.index != index), unsupported.contains(index));
                        if (to and service.reaches(target.handle)) for (lengths[0..packets], 0..) |length, at| try self.expect(index, mark + @as(u32, @intCast(at)), length);
                    }
                }
                broadcast.commit();
                if (everyone) try std.testing.expect(broadcast.wentWhole());
                broadcast.cancel();
            },
        }
    }

    /// The tick ends: what another thread sent follows what the tick did.
    fn endTick(self: *OutputTest) !void {
        self.endpoints[0].endTick(true);
        for (&self.clients) |*client| {
            try client.expected.appendSlice(std.testing.allocator, client.background.items);
            client.background.clearRetainingCapacity();
            client.forgotten = false;
        }
    }

    /// During a tick, a player goes to another world.
    fn forget(self: *OutputTest, index: usize) void {
        self.endpoints[0].forgetBackground(index);
        self.clients[index].forgotten = true;
        self.clients[index].background.clearRetainingCapacity();
    }

    /// What another thread sends, during a tick or between.
    fn sendBackground(self: *OutputTest, random: std.Random) !void {
        const service = self.endpoints[0];
        var packets: [3]Service.Packet = undefined;
        var recipients: [3][connections]network.Handle = undefined;
        var publications: [3]Service.Publication = undefined;
        var accepted: [3]usize = undefined;
        var marks: [3]u32 = undefined;
        const epoch = service.backgroundEpoch();
        for (&packets, &recipients, &publications, &marks, 0..) |*packet, *to, *publication, *mark, at| {
            const length = random.intRangeAtMost(usize, 1, 3000);
            // The last was made for a tick that is over by now.
            if (at == 2) try std.testing.expectError(error.Stale, service.reserveBackground(3000, epoch -% 2));
            packet.* = try service.reserveBackground(3000, epoch);
            if (at == 2) packet.epoch = epoch -% 2;
            mark.* = self.nextMark(1);
            for (packet.bytes[0..length], 0..) |*byte, place| byte.* = byteOf(mark.*, 1, place);
            var count: usize = 0;
            for (0..connections) |index| if (self.clients[index].protocol == 1 and random.boolean()) {
                to[count] = self.handleAt(index);
                count += 1;
            };
            publication.* = .{ .packet = packet, .length = length, .recipients = to[0..count] };
        }
        var wanted: [3][connections]bool = @splat(@splat(false));
        for (publications, &wanted) |publication, *those| for (publication.recipients) |handle| {
            those[handle.index] = self.clients[handle.index].open and service.reaches(handle);
        };
        service.publishManyReady(&publications, &accepted);
        for (publications, marks, wanted, accepted, 0..) |publication, mark, those, count, at| {
            var expected_count: usize = 0;
            // Made for a tick that is over, it goes to nobody.
            if (at < 2) for (those, 0..) |to, index| if (to) {
                expected_count += 1;
                const client = &self.clients[index];
                if (!client.forgotten) for (0..publication.length) |place| try client.background.append(std.testing.allocator, byteOf(mark, client.protocol, place));
            };
            try std.testing.expectEqual(expected_count, count);
        }
        try self.sentBackground();
    }

    /// Chunks from another thread, one for the clients of each version out of one frame, which it
    /// lets go of at once: whoever stands still has them stitched when it reads on.
    fn sendChunks(self: *OutputTest, random: std.Random) !void {
        const service = self.endpoints[0];
        const mark = self.nextMark(1);
        const frame = try std.testing.allocator.alloc(u8, random.intRangeAtMost(usize, 1, 9000));
        defer std.testing.allocator.free(frame);
        for (frame, 0..) |*byte, at| byte.* = byteOf(mark, 0, at);
        const frames = service.reserveFrames(frame.len) orelse return error.NoRoom;
        defer service.letGoOf(&.{frames});
        var writer = service.reserveParcel(.{ .chunks = 2, .recipients = connections, .bytes = 0 }) orelse return error.NoRoom;
        var chunk = std.mem.zeroes(parcel.Chunk);
        chunk.frame = writer.blocks.put(frames, frame);
        var handles: [connections]network.Handle = undefined;
        var slots: [connections]u16 = undefined;
        var count: usize = 0;
        for ([_]i32{ 1, 2 }) |protocol| {
            const first = count;
            for (&self.clients, 0..) |*client, index| if (client.protocol == protocol and random.boolean()) {
                handles[count] = self.handleAt(index);
                slots[count] = @intCast(index);
                count += 1;
                if (client.open and service.reaches(self.handleAt(index)) and !client.forgotten)
                    for (0..frame.len) |at| try client.background.append(std.testing.allocator, byteOf(mark, protocol, at));
            };
            if (count == first) continue;
            chunk.protocol = protocol;
            writer.chunk(&chunk, slots[first..count]);
            self.chunks += 1;
        }
        try std.testing.expect(service.publishParcel(&writer, &.{frames}, handles[0..count], service.backgroundEpoch()));
        try self.sentBackground();
    }

    fn beginStitching(_: *anyopaque) void {}

    /// The frame's bytes as the chunk's version has them.
    fn stitch(context: *anyopaque, blocks: *const parcel.Blocks, chunk: *const parcel.Chunk, output: []u8) anyerror!parcel.Stitched {
        const self: *OutputTest = @ptrCast(@alignCast(context));
        self.stitched += 1;
        const frame = blocks.whole(chunk.frame, output);
        for (output[0..frame.len], frame) |*byte, held| byte.* = held +% byteOf(0, chunk.protocol, 0);
        return .{ .bytes = output[0..frame.len], .decoded = 0 };
    }

    /// Between ticks what another thread sent goes out at once, after the tick it was made from.
    fn sentBackground(self: *OutputTest) !void {
        if (self.endpoints[0].between_ticks) for (&self.clients) |*client| {
            try client.expected.appendSlice(std.testing.allocator, client.background.items);
            client.background.clearRetainingCapacity();
        };
    }
};

test "each connection is given exactly what was sent to it, in order, whatever its pace" {
    for (0..3) |seed| {
        var output: OutputTest = .{};
        try output.init();
        defer output.deinit();
        const service = output.endpoints[0];
        var broadcast = try Service.Broadcast.init(std.testing.allocator, service, 128);
        defer broadcast.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var behind: usize = 0;
        var joined: usize = 0;
        var cut: usize = 0;
        for (0..900) |_| {
            for (&output.clients, 0..) |*client, index| {
                if (!client.open) {
                    if (random.uintLessThan(u8, 5) == 0) {
                        output.join(index, random.intRangeAtMost(i32, 1, 2));
                        joined += 1;
                    }
                } else if (random.uintLessThan(u8, 120) == 0) output.leave(index) else if (random.uintLessThan(u8, 12) == 0) client.reads = !client.reads;
            }
            service.beginTick();
            for (0..random.uintLessThan(usize, 4)) |_| try output.send(random, &broadcast);
            if (random.uintLessThan(u8, 4) == 0) try output.sendBackground(random);
            // What the tick sent so far goes out before it ends, and is read while it goes on.
            if (random.boolean()) {
                service.publishEarly();
                for (0..random.uintLessThan(usize, 3)) |_| {
                    try output.owner.deliver(std.testing.io);
                    for (&output.clients, 0..) |*client, index| if (client.open and client.reads) try output.taken(index);
                }
                for (0..random.uintLessThan(usize, 4)) |_| try output.send(random, &broadcast);
            }
            if (random.uintLessThan(u8, 10) == 0) output.forget(random.uintLessThan(usize, OutputTest.connections));
            if (random.uintLessThan(u8, 4) == 0) try output.sendBackground(random);
            if (random.uintLessThan(u8, 4) == 0) try output.sendChunks(random);
            try output.endTick();
            service.flush();
            if (random.uintLessThan(u8, 3) == 0) try output.sendBackground(random);
            if (random.uintLessThan(u8, 4) == 0) try output.sendChunks(random);
            for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
                try output.owner.deliver(std.testing.io);
                behind = @max(behind, output.owner.behind.count);
                for (&output.clients, 0..) |*client, index| if (client.open and client.reads) try output.taken(index);
            }
            // Whoever stood still too long was cut off, as the game would have: it is closed.
            for (&output.clients, 0..) |*client, index| if (client.open and service.disconnects[index].load(.acquire) != 0) {
                output.leave(index);
                cut += 1;
            };
        }
        // The last tick ends, and with it goes what another thread sent after the one before.
        service.beginTick();
        try output.endTick();
        service.flush();
        // Everyone reads on, and has it all.
        for (0..4000) |_| {
            try output.owner.deliver(std.testing.io);
            for (&output.clients, 0..) |*client, index| if (client.open) try output.taken(index);
        }
        try std.testing.expect(service.outputDrained() and output.owner.behind.count == 0);
        for (&output.clients) |*client| if (client.open) {
            try std.testing.expectEqual(client.expected.items.len, client.given);
        };
        service.flush();
        try std.testing.expect(service.log.memory.pool.pageCount() - service.log.memory.pool.freeCount() <= 1);
        errdefer std.log.err("seed {d}: {d} bytes given, {d} behind at most, {d} joined, {d} cut off, {d} chunks stitched {d} times", .{ seed, output.given, behind, joined, cut, output.chunks, output.stitched });
        try std.testing.expect(output.given > 500_000);
        try std.testing.expect(behind > 1);
        try std.testing.expect(joined > 20 and cut < joined);
        // Some were stitched again, for whoever read on later.
        try std.testing.expect(output.chunks > 100 and output.stitched > output.chunks);
    }
}
