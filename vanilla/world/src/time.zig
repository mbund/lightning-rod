const records = @import("records");
const std = @import("std");
const lightning_rod = @import("lightning_rod");

/// Vanilla's dimensions share the simulation clock. This is not wall-clock time.
pub const Time = struct {
    pub const id = "minecraft:time";
    pub const Configuration = struct { day_time: i64 = 0, daylight_cycle: bool = true };
    pub const Dependencies = struct { storage: lightning_rod.storage.Space, record_workspaces: *records.Workspaces, inputs: *lightning_rod.Inputs, digests: *lightning_rod.Digests };
    const Encoded = [18]u8;
    const version = 2;

    game_time: i64 = 0,
    day_time: i64,
    daylight_cycle: bool,
    revision: u64 = 0,
    /// What its row is written through, and the tick each write is as of, from the server's start on.
    resources: *records.Resources = undefined,
    inputs: *const lightning_rod.Inputs = undefined,
    /// Its row as last written: none yet while the version byte is zero.
    saved: Encoded = @splat(0),

    pub fn init(allocator: std.mem.Allocator, configuration: Configuration, deps: Dependencies) !*Time {
        const self = try allocate(allocator, configuration);
        self.resources = deps.record_workspaces.resources;
        self.inputs = deps.inputs;
        if (try records.Value.init(deps.storage, deps.record_workspaces.resources).read(&self.saved)) |length| {
            const bytes = &self.saved;
            if (length != bytes.len or bytes[0] != version or bytes[17] > 1) return error.CorruptClock;
            const tick: i64 = @bitCast(deps.inputs.tick);
            self.daylight_cycle = bytes[17] != 0;
            self.game_time = std.mem.readInt(i64, bytes[1..9], .little) +% tick;
            self.day_time = std.mem.readInt(i64, bytes[9..17], .little) +% if (self.daylight_cycle) tick else 0;
        }
        try deps.digests.register(.init(Time, self, id, digest));
        return self;
    }

    pub fn allocate(allocator: std.mem.Allocator, configuration: Configuration) !*Time {
        const self = try allocator.create(Time);
        self.* = .{ .day_time = configuration.day_time, .daylight_cycle = configuration.daylight_cycle };
        return self;
    }

    pub fn set(self: *Time, day_time: i64) void {
        self.day_time = day_time;
        self.revision +%= 1;
    }

    pub fn setDaylightCycle(self: *Time, enabled: bool) void {
        self.daylight_cycle = enabled;
        self.revision +%= 1;
    }

    pub fn checkpoint(self: *Time, space: lightning_rod.storage.Space) !void {
        try self.write(space, self.inputs.tick);
    }

    /// Its row as of `tick`, written only when it changed: the clocks are kept as offsets from the
    /// simulation's tick, which they advance with, so only setting them changes it.
    pub fn write(self: *Time, space: lightning_rod.storage.Space, tick: u64) !void {
        const bytes = self.encode(tick);
        if (std.mem.eql(u8, &bytes, &self.saved)) return;
        try records.Value.init(space, self.resources).write(&bytes);
        self.saved = bytes;
    }

    fn encode(self: *const Time, tick: u64) Encoded {
        const at: i64 = @bitCast(tick);
        var bytes: Encoded = undefined;
        bytes[0] = version;
        std.mem.writeInt(i64, bytes[1..9], self.game_time -% at, .little);
        std.mem.writeInt(i64, bytes[9..17], self.day_time -% if (self.daylight_cycle) at else 0, .little);
        bytes[17] = @intFromBool(self.daylight_cycle);
        return bytes;
    }

    /// The clocks themselves, whatever the tick.
    pub fn digest(self: *Time) !u64 {
        return std.hash.Wyhash.hash(0, &self.encode(0));
    }
};
