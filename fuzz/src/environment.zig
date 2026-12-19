//! What each fuzz input runs in: a deterministic Io, whose time and randomness come from the
//! input's seed, and whose disk is simulated, the input's alone, with the faults the seed draws.
const std = @import("std");
const system = @import("system");

pub const Environment = struct {
    deterministic: system.DeterministicIo,
    faults: system.DiskFaults,

    pub fn init(seed: u64, steps: u64) !Environment {
        @disableInstrumentation();
        const faults = system.model.faultsOf(seed, steps);
        return .{ .deterministic = try .init(std.testing.allocator, .{ .seed = seed, .faults = faults }), .faults = faults };
    }

    pub fn deinit(self: *Environment) void {
        @disableInstrumentation();
        self.deterministic.deinit();
    }

    /// What a model runs in, a path of its own on the disk.
    pub fn model(self: *Environment, comptime name: []const u8) system.model.Environment {
        @disableInstrumentation();
        return .{ .io = self.deterministic.io(), .disk = self.deterministic.disk, .faults = self.faults, .path = name ++ "/world" };
    }
};
