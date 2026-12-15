const std = @import("std");
const plugin = @import("plugin.zig");
const TickRate = @import("tick_rate.zig").TickRate;
const runtime = @import("plugin_runtime.zig");
const PluginAllocator = @import("plugin_allocator.zig").PluginAllocator;
const metrics = @import("metrics");
const lifecycle = @import("plugin_lifecycle.zig");
const storage = @import("storage");
const Checkpoint = @import("checkpoint.zig").Checkpoint;
const Digests = @import("digests.zig").Digests;
const Generators = @import("generators.zig").Generators;
const Inputs = @import("inputs.zig").Inputs;
const builtin = @import("builtin");

const assert = std.debug.assert;

/// Where the generators plugins keep are saved.
const generators_space = "lightning_rod:generators";

/// Ticks between commits, an owner's setting: what a crash may lose. Nothing waits for one to be
/// durable but a graceful stop and a reload. One commits every tick, at what plugins write in it
/// (measured at 32 players: 0.35 ms a commit). Dirty cache evictions may write between commits.
pub const Autosave = struct {
    ticks: ?u32 = 20,
};

/// What a tick lies between, outside the plugins: whoever sends takes the tick's input as it begins,
/// recording it or replaying it from the tick's record, and sends what it made as it ends, whether
/// it was done or failed.
pub const Boundary = struct {
    context: *anyopaque,
    begin: *const fn (*anyopaque, *Inputs) void,
    end: *const fn (*anyopaque, bool) void,

    pub fn init(comptime Context: type, context: *Context, comptime begin: fn (*Context, *Inputs) void, comptime end: fn (*Context, bool) void) Boundary {
        const Adapter = struct {
            fn beginning(raw: *anyopaque, inputs: *Inputs) void {
                begin(@ptrCast(@alignCast(raw)), inputs);
            }
            fn ending(raw: *anyopaque, completed: bool) void {
                end(@ptrCast(@alignCast(raw)), completed);
            }
        };
        return .{ .context = context, .begin = Adapter.beginning, .end = Adapter.ending };
    }
};

/// The wall clock as a tick began, which the host reads once and gives the tick: the only reading
/// of it gameplay makes, as vanilla's dates are.
pub const WallTime = struct {
    milliseconds: i64,

    /// The host's wall clock as a tick begins, which only hosts read.
    pub fn now(io: std.Io) WallTime {
        return .{ .milliseconds = std.Io.Clock.real.now(io).toMilliseconds() };
    }
};

pub const Configuration = struct {
    autosave: Autosave = .{},
    /// Whether every checkpoint is held to the state's digest, which it must leave as it was. On in
    /// Debug, and wherever still paths are verified.
    verify: bool = builtin.mode == .debug,
    boundary: ?Boundary = null,
    /// The caller commits scoped simulations together after staging every checkpoint.
    scope: ?*storage.Scope = null,
    memory_bytes: usize = std.math.maxInt(usize),
    temporary_bytes: usize = 16 * 1024,
    /// Borrowed scratch must outlive this simulation and remain exclusive during ticks and lifecycle hooks.
    scratch: ?[]u8 = null,
    /// Plugin metric capacity excludes the framework instruments counted from the composition.
    metrics: metrics.Registry.Configuration = .{ .capacity = 512 },
};

pub fn Simulation(comptime Selections: type) type {
    const count = plugin.selectedCount(Selections);
    const closing_tokens = plugin.closeTokenCount(Selections);
    return struct {
        const Self = @This();

        pub const State = enum { created, reserved, ready, ticking, failed, closing, closed };

        io: std.Io,
        state: State = .created,
        owned_scratch: ?[]align(64) u8,
        instances: plugin.Instances(Selections) = .{},
        permanent: PluginAllocator,
        temporary: std.heap.FixedBufferAllocator,
        metrics: metrics.Registry,
        plugin_metrics: [count]runtime.Instruments = undefined,
        server_tick: metrics.Timer = .{},
        server_work: metrics.Timer = .{},
        server_tick_cpu: metrics.Timer = .{},
        server_work_cpu: metrics.Timer = .{},
        tick_duration: metrics.Timer = .{},
        checkpoint_duration: metrics.Timer = .{},
        /// What each tick records of its inputs, and the pages each checkpoint writes.
        input_bytes: metrics.Counter = .{},
        checkpoint_bytes: metrics.Counter = .{},
        checkpoint_cpu: metrics.Timer = .{},
        submit_duration: metrics.Timer = .{},
        close_hooks: metrics.Timer = .{},
        close_wait: metrics.Timer = .{},
        storage: *storage.Store,
        scope: ?*storage.Scope,
        transaction: storage.Transaction,
        completed_tick: u64,
        saved_tick: u64,
        autosave: Autosave,
        boundary: ?Boundary,
        save_requested: Checkpoint = .{},
        closing: lifecycle.Closing = undefined,
        closing_slots: [closing_tokens]std.atomic.Value(bool) = undefined,
        plugin_bytes: [count]u64 = @splat(0),
        /// What plugins hash their state into, and the generators they draw from: both reach
        /// them through the environment, as the tick's wall time does.
        digests: *Digests,
        generators: *Generators,
        /// What reaches the tick from outside, recorded as each tick runs or replayed from records.
        inputs: *Inputs,
        wall_time: WallTime = .{ .milliseconds = 0 },
        verify: bool,

        pub fn init(allocator: std.mem.Allocator, io: std.Io, store: *storage.Store, configuration: Configuration) !*Self {
            if (configuration.autosave.ticks == 0) return error.InvalidAutosaveConfiguration;
            if (configuration.scratch == null and configuration.temporary_bytes > configuration.memory_bytes) return error.InvalidMemoryConfiguration;

            const owned_scratch_bytes = if (configuration.scratch == null) configuration.temporary_bytes else 0;
            if (configuration.memory_bytes < @sizeOf(Self) or owned_scratch_bytes > configuration.memory_bytes - @sizeOf(Self)) return error.OutOfMemory;
            const own_instruments = comptime blk: {
                var total: usize = 0;
                for (@typeInfo(Self).@"struct".field_types) |field| if (field == metrics.Timer or field == metrics.Counter or field == metrics.Gauge) {
                    total += 1;
                };
                break :blk total;
            };
            var metrics_configuration = configuration.metrics;
            metrics_configuration.capacity = try std.math.add(usize, configuration.metrics.capacity, own_instruments + count * @typeInfo(runtime.Instruments).@"struct".field_names.len);
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            const owned_scratch = if (configuration.scratch == null) try allocator.alignedAlloc(u8, .@"64", owned_scratch_bytes) else null;
            errdefer if (owned_scratch) |bytes| allocator.free(bytes);
            if (configuration.scope) |scope| assert(scope.space.store == store);
            const transaction = if (configuration.scope) |scope| scope.transaction() else store.transaction();
            errdefer transaction.fail();
            const digests = try allocator.create(Digests);
            errdefer allocator.destroy(digests);
            digests.* = .{};
            const generators = try allocator.create(Generators);
            errdefer allocator.destroy(generators);
            generators.* = .{};
            const inputs = try allocator.create(Inputs);
            errdefer allocator.destroy(inputs);
            inputs.* = .{ .verify = configuration.verify };
            try digests.register(.init(Generators, generators, "generators", Generators.digest));
            self.* = .{
                .digests = digests,
                .generators = generators,
                .inputs = inputs,
                .verify = configuration.verify,
                .io = io,
                .owned_scratch = owned_scratch,
                .permanent = PluginAllocator.init(allocator, configuration.memory_bytes - @sizeOf(Self) - owned_scratch_bytes),
                .temporary = std.heap.FixedBufferAllocator.init(configuration.scratch orelse owned_scratch.?),
                .metrics = try metrics.Registry.init(allocator, io, metrics_configuration),
                .storage = store,
                .scope = configuration.scope,
                .transaction = transaction,
                .completed_tick = if (configuration.scope) |scope| scope.tick else store.lastTick(),
                .saved_tick = if (configuration.scope) |scope| scope.tick else store.lastTick(),
                .autosave = configuration.autosave,
                .boundary = configuration.boundary,
            };
            errdefer self.metrics.deinit();
            errdefer self.permanent.deinit();
            try self.permanent.trackPlugins(&self.plugin_bytes);
            self.server_tick = try self.metrics.timer(.{ .name = "server.tick", .description = "Complete tick including session input and output publication" });
            self.server_work = try self.metrics.timer(.{ .name = "server.work", .description = "Between-tick storage progress and output publication" });
            self.server_tick_cpu = try self.metrics.timer(.{ .name = "server.tick.cpu", .description = "Gameplay tick on the owning thread", .clock = .thread_cpu });
            self.server_work_cpu = try self.metrics.timer(.{ .name = "server.work.cpu", .description = "Between-tick storage progress on the owning thread", .clock = .thread_cpu });
            self.tick_duration = try self.metrics.timer(.{ .name = "simulation.tick", .description = "Gameplay tick and storage submission" });
            self.checkpoint_duration = try self.metrics.timer(.{ .name = "simulation.checkpoint", .description = "Stage plugin state for submission" });
            self.input_bytes = try self.metrics.counter(.{ .name = "simulation.input_bytes", .description = "Each tick's record of what reached it from outside", .unit = .bytes });
            self.checkpoint_bytes = try self.metrics.counter(.{ .name = "simulation.checkpoint_bytes", .description = "Pages the plugins wrote at checkpoints", .unit = .bytes });
            self.checkpoint_cpu = try self.metrics.timer(.{ .name = "simulation.checkpoint.cpu", .description = "Plugin checkpoint work on the owning thread", .clock = .thread_cpu });
            self.submit_duration = try self.metrics.timer(.{ .name = "simulation.submit", .description = "Submit a complete simulation snapshot to storage" });
            self.close_hooks = try self.metrics.timer(.{ .name = "simulation.close.hooks", .description = "Invoke plugin close hooks" });
            self.close_wait = try self.metrics.timer(.{ .name = "simulation.close.wait", .description = "Wait for plugin close tokens" });
            assert(self.state == .created);
            return self;
        }

        pub fn initialize(self: *Self, selections: Selections, environment: anytype) !void {
            errdefer {
                self.state = .failed;
                self.transaction.fail();
            }
            try self.construct(false, selections, environment);
            self.state = .ready;
        }

        /// Construct configured capacity without restoring saved state.
        pub fn reserve(self: *Self, selections: Selections, environment: anytype) !void {
            try self.construct(true, selections, environment);
            self.state = .reserved;
        }

        fn construct(self: *Self, comptime reserve_only: bool, selections: Selections, environment: anytype) !void {
            assert(self.state == .created);
            errdefer self.state = .failed;
            const transaction = self.transaction;
            errdefer transaction.fail();
            // Saved generators first, so each plugin keeps its own where it was.
            if (!reserve_only) try self.generators.load(try transaction.openSpace(generators_space));
            try runtime.initialize(reserve_only, &self.instances, selections, &self.permanent, &self.metrics, &self.plugin_metrics, self.io, transaction, plugin.environment(.{
                .checkpoint = &self.save_requested,
                .persistence = self.storage,
                .digests = self.digests,
                .generators = self.generators,
                .inputs = self.inputs,
                .wall_time = @as(*const WallTime, &self.wall_time),
            }, environment));
            // Every plugin reserved what a tick of it records.
            try self.inputs.allocate(self.permanent.allocator(), self.io);
            self.metrics.seal();
            self.permanent.seal();
        }

        /// Runs a tick, which reads the wall clock as `wall` says and nowhere else, and records what
        /// reached it from outside: `inputs.record()` until the next tick ends.
        pub fn tick(self: *Self, wall: WallTime) !void {
            assert(self.state == .ready);
            self.inputs.begin(self.completed_tick + 1, wall.milliseconds);
            try self.run();
        }

        /// Runs the next tick again from its record, as a tick run live recorded it: it takes what
        /// the record names and nothing else, and checkpoints as it did.
        pub fn replay(self: *Self, record: []const u8) !void {
            assert(self.state == .ready);
            try self.inputs.load(record);
            if (self.inputs.tick != self.completed_tick + 1) return error.ReplayOutOfOrder;
            try self.run();
        }

        fn run(self: *Self) !void {
            self.wall_time = .{ .milliseconds = self.inputs.wall };
            const transaction = self.transaction;
            self.metrics.sequence.store(self.completed_tick + 1, .release);
            const duration = self.tick_duration.start();
            defer duration.end();
            // The thread's own time, which a busy machine cannot stretch, judges the tick budget.
            const cpu = self.server_tick_cpu.start();
            defer cpu.end();
            self.state = .ticking;
            errdefer {
                self.transaction.fail();
                self.state = .failed;
            }
            const next_tick = try std.math.add(u64, self.completed_tick, 1);

            self.temporary.reset();
            if (self.boundary) |boundary| boundary.begin(boundary.context, self.inputs);
            var tick_finished = false;
            defer if (!tick_finished) if (self.boundary) |boundary| boundary.end(boundary.context, false);
            try runtime.tick(&self.instances, &self.temporary, &self.plugin_metrics, self.io, transaction);
            try transaction.progress();
            // Sooner as the store asks, as its WAL fills, so no write finds it full. A checkpoint
            // changes what later ticks do, so a replay checkpoints where the record says.
            const scheduled = if (self.autosave.ticks) |interval| next_tick - self.saved_tick >= interval or self.storage.commitWanted() else false;
            const checkpointing = if (self.inputs.replaying()) self.inputs.checkpoint else self.save_requested.requested or scheduled;
            self.completed_tick = next_tick;
            try self.inputs.finish(checkpointing);
            if (!self.inputs.replaying()) self.input_bytes.add(self.inputs.bytes_len);
            self.save_requested.requested = checkpointing;
            if (checkpointing and self.scope == null) try self.checkpoint(next_tick, true);
            if (self.boundary) |boundary| boundary.end(boundary.context, true);
            tick_finished = true;
            self.temporary.reset();
            self.state = .ready;
            assert((if (self.scope) |scope| scope.tick else self.storage.lastTick()) == self.saved_tick);
            assert(self.saved_tick <= self.completed_tick);
        }

        /// One hash of all the state plugins hash, which two runs given the same inputs agree on.
        pub fn digest(self: *const Self) !u64 {
            return self.digests.digest();
        }

        pub fn get(self: *const Self, comptime Plugin: type) *Plugin {
            assert(self.state != .closed);
            return self.instances.get(Plugin);
        }

        /// Why the host should stop after this tick, if a plugin asks: it stops as for a signal,
        /// checkpointing on the way out.
        pub fn stopReason(self: *Self) ?anyerror {
            assert(self.state == .ready);
            return runtime.stopReason(&self.instances);
        }

        /// Whether the host should start the next tick at once, for a sprint the tick rate plugin
        /// runs. Without that plugin selected, never.
        pub fn sprinting(self: *const Self) bool {
            if (comptime plugin.indexOfId(Selections, TickRate.id) == null) return false;
            return self.get(TickRate).sprinting();
        }

        pub fn poll(self: *Self) !void {
            assert(self.state == .ready);
            const work = self.server_work.start();
            defer work.end();
            const cpu = self.server_work_cpu.start();
            defer cpu.end();
            errdefer {
                self.transaction.fail();
                self.state = .failed;
            }
            try self.transaction.progress();
        }

        /// A checkpoint at the end of the next tick, which its record keeps.
        pub fn requestCheckpoint(self: *Self) void {
            self.save_requested.request();
        }

        pub fn checkpointNow(self: *Self) !void {
            assert(self.state == .ready);
            assert(self.scope == null);
            errdefer {
                self.transaction.fail();
                self.state = .failed;
            }
            try self.checkpoint(self.completed_tick, true);
            // Between ticks, as if the last one had ended with it.
            self.inputs.checkpointed();
        }

        pub fn save(self: *Self, deadline: std.Io.Clock.Timestamp) !void {
            try self.checkpointNow();
            try self.storage.waitDurableUntil(self.storage.lastCommit(), deadline);
        }

        pub fn stageCheckpoint(self: *Self) !void {
            assert(self.state == .ready);
            assert(self.scope != null);
            errdefer {
                self.transaction.fail();
                self.state = .failed;
            }
            try self.serialize(self.completed_tick);
        }

        fn serialize(self: *Self, completed: u64) !void {
            const transaction = self.transaction;
            const duration = self.checkpoint_duration.start();
            defer duration.end();
            const cpu = self.checkpoint_cpu.start();
            defer cpu.end();
            // A checkpoint only writes: the state is as it was.
            var before: Digests.Snapshot = undefined;
            const pages_before = self.storage.page_write_bytes.value();
            if (self.verify) try self.digests.take(&before);
            try runtime.checkpoint(&self.instances, &self.temporary, &self.plugin_metrics, self.io, transaction);
            try self.generators.checkpoint(try transaction.openSpace(generators_space));
            self.checkpoint_bytes.add(self.storage.page_write_bytes.value() - pages_before);
            if (self.verify) if (try self.digests.differing(&before)) |part| std.debug.panic("a checkpoint changed the simulation's {s}", .{part});
            if (self.scope) |scope| try scope.setTick(completed);
            self.saved_tick = completed;
            self.save_requested.requested = false;
        }

        fn checkpoint(self: *Self, completed: u64, sync: bool) !void {
            assert(self.scope == null);
            try self.serialize(completed);
            {
                const duration = self.submit_duration.start();
                defer duration.end();
                const commit = try self.storage.commit(completed);
                if (sync) try self.storage.submitSync(commit);
            }
        }

        pub fn close(self: *Self, deadline: std.Io.Clock.Timestamp) !void {
            assert(self.scope == null);
            try self.finish(deadline, true);
        }

        pub fn unload(self: *Self, deadline: std.Io.Clock.Timestamp) !void {
            try self.finish(deadline, false);
        }

        /// Stops as a crash would, writing nothing more: what the store holds is the last
        /// checkpoint, which a simulation started on it again resumes from.
        pub fn abandon(self: *Self, deadline: std.Io.Clock.Timestamp) !void {
            assert(self.scope == null);
            if (self.state == .ready or self.state == .created) {
                self.transaction.fail();
                self.state = .failed;
            }
            try self.finish(deadline, false);
        }

        fn finish(self: *Self, deadline: std.Io.Clock.Timestamp, durable: bool) !void {
            assert(self.state != .ticking);
            assert(self.state != .closed);

            if (self.state != .closing) {
                if (self.state == .created or self.state == .ready) {
                    errdefer self.state = .failed;
                    if (self.state == .created) self.transaction.fail();
                    if (self.state == .ready and (self.completed_tick > self.saved_tick or self.storage.hasWrites())) {
                        if (self.scope != null) try self.serialize(self.completed_tick) else try self.checkpoint(self.completed_tick, durable);
                    }
                }
                self.state = .closing;
                self.closing = lifecycle.Closing.init(self.io, deadline, &self.closing_slots);
                const hooks_started = self.close_hooks.start();
                runtime.close(&self.instances, self.io, &self.closing);
                hooks_started.end();
            }

            self.closing.deadline = deadline;
            const wait_started = self.close_wait.start();
            try self.closing.wait();
            wait_started.end();
            if (durable) try self.storage.waitDurableUntil(self.storage.lastCommit(), deadline);
            self.state = .closed;
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            assert(self.state == .closed);
            self.metrics.deinit();
            self.permanent.deinit();
            if (self.owned_scratch) |bytes| allocator.free(bytes);
            allocator.destroy(self.digests);
            allocator.destroy(self.generators);
            allocator.destroy(self.inputs);
            allocator.destroy(self);
        }
    };
}
