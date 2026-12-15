const records = @import("records");
const e2e = @import("e2e");
const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const Players = @import("players").players.Players;
const Reload = @import("reload").Reload;
const sessions = @import("sessions");

pub fn main(init: std.process.Init) !void {
    const plugins = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.replace(e2e.profile.plugins(), .{
            lightning_rod.plugin.configured(Players, .{ .quick_moves_put_back = false, .maximum = 2, .render_distance = 2 }),
        }),
        lightning_rod.plugin.configured(Probe, .{}),
    });
    try e2e.profile.run(init, plugins, .{ .plaintext = true, .reload_executable = "/proc/self/exe" });
}

const Probe = struct {
    pub const id = "e2e:environment";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        time: *vanilla.Time,
        weather: *vanilla.Weather,
        environment: *vanilla.Environment,
        players: *Players,
        worlds: *vanilla.VanillaWorlds,
        control: *e2e.Control,
        reload: *Reload,
        storage: lightning_rod.storage.Space,
        record_workspaces: *records.Workspaces,
    };

    const Snapshot = extern struct {
        game_time: i64,
        day_time: i64,
        rain: f32,
        thunder: f32,
        clear_ticks: i32,
        rain_ticks: i32,
        thunder_ticks: i32,
        raining: u8,
        thundering: u8,
        daylight_cycle: u8,
        weather_cycle: u8,
    };

    deps: Dependencies,
    previous_age: i64,
    expiry: enum { idle, first, expires, duration } = .idle,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Probe {
        const self = try allocator.create(Probe);
        self.* = .{ .deps = deps, .previous_age = deps.time.game_time };
        var bytes: [@sizeOf(Snapshot)]u8 = undefined;
        if (try records.Value.init(deps.storage, deps.record_workspaces.resources).read(&bytes)) |length| {
            if (length != bytes.len or !std.meta.eql(self.snapshot(), std.mem.bytesToValue(Snapshot, &bytes))) return error.EnvironmentReloadMismatch;
            std.log.info("event=environment_restored age={d} day={d} rain={d} thunder={d}", .{ deps.time.game_time, deps.time.day_time, deps.weather.rain_level, deps.weather.thunder_level });
        }
        deps.control.on(self, onMessage);
        return self;
    }

    fn onMessage(self: *Probe, handle: sessions.Handle, message: []const u8) !e2e.Control.Result {
        const time = self.deps.time;
        const weather = self.deps.weather;
        if (std.mem.eql(u8, message, "environment freeze")) {
            time.set(6000);
            time.setDaylightCycle(false);
            weather.set(.thunder, 12000);
            weather.weather_cycle = false;
        } else if (std.mem.eql(u8, message, "environment clear")) {
            time.set(18000);
            weather.weather_cycle = true;
            weather.set(.clear, 12000);
        } else if (std.mem.eql(u8, message, "environment expiry")) {
            weather.clear_ticks = 0;
            weather.rain_ticks = 2;
            weather.thunder_ticks = 2;
            weather.raining = false;
            weather.thundering = false;
            self.expiry = .first;
        } else if (std.mem.eql(u8, message, "environment resume")) {
            time.set(0);
            time.setDaylightCycle(true);
            weather.set(.clear, 12000);
        } else if (std.mem.eql(u8, message, "environment reload")) {
            try self.deps.reload.stage("environment");
        } else if (std.mem.eql(u8, message, "environment nether") or std.mem.eql(u8, message, "environment overworld")) {
            const player = &self.deps.players.records[handle.index];
            const destination = if (std.mem.endsWith(u8, message, " nether")) self.deps.worlds.nether else self.deps.worlds.overworld;
            try self.deps.players.teleport(player, destination, .{ .x = 2.5, .y = 65, .z = 0.5 }, .{ .yaw = 0, .pitch = 0 });
        } else return .unhandled;
        return .handled;
    }

    pub fn tick(self: *Probe) !void {
        const time = self.deps.time;
        const weather = self.deps.weather;
        if (time.game_time != self.previous_age + 1) return error.EnvironmentTickOrder;
        self.previous_age = time.game_time;
        switch (self.expiry) {
            .idle => {},
            .first => {
                if (weather.rain_ticks != 1 or weather.raining) return error.WeatherExpiryEarly;
                self.expiry = .expires;
            },
            .expires => {
                if (weather.rain_ticks != 0 or !weather.raining or !weather.thundering or weather.rain_level != 0.01) return error.WeatherExpiryLate;
                self.expiry = .duration;
            },
            .duration => {
                if (weather.rain_ticks < 12000 or weather.rain_ticks > 24000 or weather.thunder_ticks < 3600 or weather.thunder_ticks > 15600) return error.WeatherDuration;
                std.log.info("event=weather_expiry_verified rain_ticks={d} thunder_ticks={d}", .{ weather.rain_ticks, weather.thunder_ticks });
                self.expiry = .idle;
            },
        }
    }

    pub fn checkpoint(self: *Probe, space: lightning_rod.storage.Space) !void {
        const value = self.snapshot();
        try records.Value.init(space, self.deps.record_workspaces.resources).write(std.mem.asBytes(&value));
    }

    fn snapshot(self: *const Probe) Snapshot {
        const time = self.deps.time;
        const weather = self.deps.weather;
        return .{
            .game_time = time.game_time,
            .day_time = time.day_time,
            .rain = weather.rain_level,
            .thunder = weather.thunder_level,
            .clear_ticks = weather.clear_ticks,
            .rain_ticks = weather.rain_ticks,
            .thunder_ticks = weather.thunder_ticks,
            .raining = @intFromBool(weather.raining),
            .thundering = @intFromBool(weather.thundering),
            .daylight_cycle = @intFromBool(time.daylight_cycle),
            .weather_cycle = @intFromBool(weather.weather_cycle),
        };
    }
};
