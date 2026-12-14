const std = @import("std");

pub const Listener = struct {
    server: ?std.Io.net.Server,

    pub fn init(io: std.Io, address: []const u8) !Listener {
        const requested = try std.Io.net.IpAddress.parseLiteral(address);
        return .{ .server = try requested.listen(io, .{}) };
    }

    pub fn deinit(self: *Listener, io: std.Io) void {
        if (self.server) |*server| server.deinit(io);
        self.server = null;
    }

    /// The runner serializes child creation. Only this child inherits the reservation.
    pub fn spawn(self: *Listener, io: std.Io, options: std.process.SpawnOptions) !std.process.Child {
        std.debug.assert(options.progress_node.index == .none);
        const fd = self.server.?.socket.handle;
        const result = std.os.linux.fcntl(fd, std.os.linux.F.SETFD, @as(usize, 0));
        if (std.os.linux.errno(result) != .SUCCESS) return error.InvalidListener;
        defer {
            const restored = std.os.linux.fcntl(fd, std.os.linux.F.SETFD, @as(usize, std.os.linux.FD_CLOEXEC));
            std.debug.assert(std.os.linux.errno(restored) == .SUCCESS);
        }
        return std.process.spawn(io, options);
    }
};
