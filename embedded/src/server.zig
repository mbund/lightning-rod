const std = @import("std");
const builtin = @import("builtin");
const lightning_rod = @import("lightning_rod");
const reload = @import("reload");
const host = @import("host");
const sessions = @import("sessions");
const vanilla = @import("vanilla");
const BlockSynchronization = @import("terrain").block_sync.BlockSynchronization;
const Chunks = @import("chunks").Chunks;
const Generation = @import("terrain").generation.Generation;
const Streaming = @import("terrain").streaming.Streaming;
const Terrain = @import("terrain").terrain.Terrain;
pub const Startup = host.Startup;

pub fn Server(comptime Plugins: type, comptime Endpoint: type, comptime SessionPlugins: type, comptime Router: type) type {
    if (!builtin.single_threaded) @compileError("the embedded profile requires a single-threaded application");
    const Network = sessions.Embedded(Endpoint, SessionPlugins, Router);
    const Process = host.Process(Plugins, Network);
    return struct {
        pub const Options = Process.Options;

        pub fn run(memory: *lightning_rod.Memory, init: std.process.Init, options: Options, environment: anytype) !void {
            const process = try Process.init(memory, init, options, environment);
            defer process.deinit();
            try serve(memory, init, options, process);
            // The clean stop, once the network and terrain stopped, which a disk filling as it
            // stops fails: the store names the file, and the error ends the process non-zero.
            try process.stop();
        }

        fn serve(memory: *lightning_rod.Memory, init: std.process.Init, options: Options, process: *Process) !void {
            const simulation = process.simulation;
            const network = process.network;
            try vanilla.definition_provider.configureProtocols(vanilla.definition_provider.from(@TypeOf(simulation.*), simulation), Endpoint.Protocols, memory.allocator("content_protocols"), options.network.protocols);
            const request = &process.reloading.request;
            const generation = try Generation.init(memory.allocator("generation"), init.io, simulation.get(Chunks).generation, 0);
            defer generation.deinit();
            try generation.start();
            defer generation.stop();
            var terrain: Terrain = .{ .chunks = simulation.get(Chunks), .streaming = simulation.get(Streaming), .blocks = simulation.get(BlockSynchronization), .io = init.io };
            terrain.start();
            defer terrain.stop();
            try network.start();
            defer network.stop();
            try process.ready();
            var schedule: host.timing.Schedule = .init(std.Io.Clock.now(.awake, init.io).nanoseconds);
            while (!process.interrupted.requested()) {
                try network.poll();
                try terrain.poll();
                {
                    const tick = simulation.server_tick.start();
                    defer tick.end();
                    simulation.tick(.now(init.io)) catch |err| {
                        if (!host.boundReached(err)) return err;
                        // A bound passed during the tick: it is lost, and the store keeps the last
                        // checkpoint.
                        std.log.err("event=stopped reason={s} committed_tick={d}", .{ @errorName(err), simulation.completed_tick });
                        break;
                    };
                }
                // A bound nearly reached: the server stops now, checkpointing this tick on the way out.
                if (simulation.stopReason()) |reason| {
                    std.log.err("event=stopping reason={s} tick={d}", .{ @errorName(reason), simulation.completed_tick });
                    break;
                }
                if (process.reload_requested.swap(false, .acq_rel) and !request.pending and request.enabled) try request.stage(reload.signal_token);
                if (request.pending) {
                    const image = process.reloading.prepare(init.io) catch |err| {
                        request.result = .rejected;
                        request.elapsed_ms = host.elapsedMs(init.io, request.started_ns);
                        std.log.err("event=reload_rejected reason={s}", .{@errorName(err)});
                        continue;
                    };
                    defer image.close(init.io);
                    const until = host.timing.shutdownDeadline(init.io);
                    const quiesce = process.reload_quiesce.start();
                    try network.core.prepareReload(init.io, image.compatibility());
                    try network.pause(until);
                    terrain.stop();
                    quiesce.end();
                    try process.save(until);
                    process.executeReload(image) catch |err| std.log.err("event=reload_fallback reason={s}", .{@errorName(err)});
                    terrain.start();
                    try network.resumeReload();
                    if (process.exporter) |*value| try value.restart(init.io);
                    request.result = .rolled_back;
                    request.elapsed_ms = host.elapsedMs(init.io, request.started_ns);
                    schedule.restart(std.Io.Clock.now(.awake, init.io).nanoseconds);
                    continue;
                }
                _ = try process.store.pollMaintenance(process.store.maintenanceBudget());
                try simulation.poll();
                if (process.exporter) |*value| try value.poll(init.io);
                const moment = std.Io.Clock.now(.awake, init.io).nanoseconds;
                // A sprint starts the next tick at once, after terrain had one turn, as it has no
                // gap before the next tick to work in.
                if (simulation.sprinting()) {
                    if (terrain.chunks.ready().isSet()) {
                        terrain.chunks.ready().reset();
                        try terrain.poll();
                        try network.poll();
                    }
                    schedule.restart(moment);
                    continue;
                }
                const start = schedule.next(moment).start;
                while (terrain.chunks.ready().isSet() and std.Io.Clock.now(.awake, init.io).nanoseconds < start) {
                    terrain.chunks.ready().reset();
                    try terrain.poll();
                    try network.poll();
                }
                if (!process.interrupted.requested()) try std.Io.Timeout.sleep(.{ .deadline = .{ .clock = .awake, .raw = .{ .nanoseconds = start } } }, init.io);
            }
        }
    };
}
