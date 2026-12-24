const std = @import("std");
const lightning_rod = @import("lightning_rod");
const storage = @import("storage");
const reload = @import("reload");
const host = @import("host");
const sessions = @import("sessions");
const vanilla = @import("vanilla");
pub const Startup = host.Startup;

pub fn Server(comptime Plugins: type, comptime Endpoint: type, comptime SessionPlugins: type, comptime Router: type) type {
    const Network = sessions.Network(Endpoint, SessionPlugins, Router);
    const Process = host.Process(Plugins, Network);
    return struct {
        pub const Options = Process.Options;

        /// Serves until stopped. A damaged world file, a disk too full to write one, a tick past the
        /// WAL's budget, or a row of it failing a check stops the server with its error, which exits
        /// the process non-zero, and a line naming the file for the operator to restore, free space
        /// for, give more pages, or keep as it is.
        pub fn run(memory: *lightning_rod.Memory, process_init: std.process.Init, options: Options, environment: anytype) !void {
            // Each thread counts what it sleeps on, so that a tick that stood still says what it
            // waited for.
            var counting: storage.system.waits.Counting = undefined;
            counting.init(process_init.io);
            var init = process_init;
            init.io = counting.io();
            var damage: storage.Damage = .{};
            // The tick under way when serving failed, none while the world opened.
            var tick: ?u64 = null;
            serve(memory, init, options, environment, &damage, &tick) catch |err| {
                nameRow(&damage, options, err);
                if (damage.name()) |file| {
                    const directory = std.fs.path.dirname(options.storage_path) orelse ".";
                    if (damage.full) {
                        std.log.err("event=disk_full_stopped file={s}/{s} error={t}: the disk had no room for the world file, the server stopped and wrote nothing more, free space and start it again", .{ directory, file, err });
                        return err;
                    }
                    if (damage.wal) {
                        std.log.err("event=wal_full_stopped file={s}/{s} error={t}: a tick wrote more pages than the world's WAL may hold, the server stopped and wrote nothing more, give the WAL more pages and start it again", .{ directory, file, err });
                        return err;
                    }
                    if (damage.row) {
                        var tick_buffer: [24]u8 = undefined;
                        const when = if (tick) |at| std.fmt.bufPrint(&tick_buffer, "{d}", .{at}) catch unreachable else "open";
                        std.log.err("event=row_check_failed_stopped file={s}/{s} tick={s} error={t}: a row read from the world file failed a check of its contents, which damage to the file or a bug in the server can cause, the server stopped and wrote nothing more, do not delete or replace the file, keep it and this log as they are so the cause can be found", .{ directory, file, when, err });
                        return err;
                    }
                    std.log.err("event=storage_corrupt_stopped file={s}/{s} error={t}: the world file is damaged, the server stopped and wrote nothing over it, restore it from a backup", .{ directory, file, err });
                }
                return err;
            };
        }

        /// A row a reader found failing a check names no file of its own, where a checksum that
        /// failed would have: rows are the world store's, so the world file is named, and nothing
        /// more is written over it.
        fn nameRow(damage: *storage.Damage, options: Options, err: anyerror) void {
            if (err != error.Corrupt or damage.name() != null) return;
            std.debug.assert(storage.Damage.rowFailed(damage, std.fs.path.basename(options.storage_path)) == error.Corrupt);
        }

        fn serve(memory: *lightning_rod.Memory, init: std.process.Init, options: Options, environment: anytype, damage: *storage.Damage, tick: *?u64) !void {
            var with_damage = options;
            with_damage.damage = damage;
            const process = try Process.init(memory, init, with_damage, environment);
            defer process.deinit();
            serveProcess(memory, init, options, process) catch |failed| {
                const err = process.keeper.causeOf(failed);
                // Named before the process stops, so that it writes nothing more.
                tick.* = process.simulation.completed_tick + 1;
                nameRow(damage, options, err);
                return err;
            };
            // The clean stop, which a disk filling as it stops fails, the file named, and nothing
            // more is written.
            process.stop() catch |failed| {
                const err = process.keeper.causeOf(failed);
                nameRow(damage, options, err);
                return err;
            };
        }

        fn serveProcess(memory: *lightning_rod.Memory, init: std.process.Init, options: Options, process: *Process) !void {
            const simulation = process.simulation;
            try vanilla.definition_provider.configureProtocols(vanilla.definition_provider.from(@TypeOf(simulation.*), simulation), Endpoint.Protocols, memory.allocator("content_protocols"), options.network.protocols);
            const request = &process.reloading.request;
            const parts = process.parts;
            try parts.start();
            try process.ready();
            var schedule: host.timing.Schedule = .init(std.Io.Clock.now(.awake, init.io).nanoseconds);
            const thread_times = host.timing.ThreadTimes.open();
            defer if (thread_times) |fd| {
                _ = std.os.linux.close(fd);
            };
            while (!process.interrupted.requested()) {
                {
                    const keeper_waits = process.keeper.threadWaits();
                    const watch = if (thread_times) |fd| host.timing.ThreadTimes.Watch.begin(fd, keeper_waits) else null;
                    const started = std.Io.Clock.now(.awake, init.io).nanoseconds;
                    defer if (watch) |watching| watching.end(thread_times.?, keeper_waits, simulation.completed_tick, @intCast(std.Io.Clock.now(.awake, init.io).nanoseconds - started));
                    const tick = simulation.server_tick.start();
                    defer tick.end();
                    simulation.tick(.now(init.io)) catch |err| {
                        if (!host.boundReached(err)) {
                            std.log.err("event=tick_failed tick={d} reason={t}", .{ simulation.completed_tick + 1, err });
                            return err;
                        }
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
                    try process.replace(image);
                    request.result = .rolled_back;
                    request.elapsed_ms = host.elapsedMs(init.io, request.started_ns);
                    schedule.restart(std.Io.Clock.now(.awake, init.io).nanoseconds);
                    continue;
                }
                try simulation.poll();
                if (process.exporter) |*value| try value.poll(init.io);
                const moment = std.Io.Clock.now(.awake, init.io).nanoseconds;
                // A sprint starts the next tick at once, after every part had its turn, as vanilla's does
                // between its ticks.
                if (simulation.sprinting()) schedule.restart(moment);
                const start = if (simulation.sprinting()) moment else schedule.next(moment).start;
                if (!process.interrupted.requested()) try parts.until(start);
            }
            // A clean stop: every part comes to rest, then the simulation's stop commit takes what
            // terrain wrote meanwhile, the keeper last, as the process stops it. Not after damage, when
            // nothing more is written.
            if (!process.damaged()) try parts.leave(host.timing.shutdownDeadline(init.io));
        }
    };
}
