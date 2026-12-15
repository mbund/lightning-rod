const std = @import("std");
const sessions = @import("sessions.zig");
const Inputs = @import("lightning_rod").Inputs;

pub const Routing = struct { endpoints: []const *sessions.Service };

pub const World = struct {
    pub const id = "lightning_rod:session_endpoint";
    pub const Configuration = struct { endpoint: ?*sessions.Service = null };
    pub const Dependencies = struct { inputs: *Inputs };
    pub const Provides = .{*sessions.Service};
    endpoint: *sessions.Service,
    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*World {
        const endpoint = config.endpoint orelse return error.InvalidSessionEndpoint;
        const self = try allocator.create(World);
        self.* = .{ .endpoint = endpoint };
        // Each tick records the session events it admits.
        deps.inputs.reserveSession(endpoint.recordBytes());
        return self;
    }
    pub fn provide(self: *World, comptime Contract: type) Contract {
        if (Contract != *sessions.Service) @compileError("unsupported session endpoint service");
        return self.endpoint;
    }
};
