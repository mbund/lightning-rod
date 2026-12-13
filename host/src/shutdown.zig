const std = @import("std");

pub const Shutdown = struct {
    io: std.Io,
    event: std.Io.Event = .unset,
    pub fn requested(self: *const Shutdown) bool {
        return self.event.isSet();
    }
    pub fn request(self: *Shutdown) void {
        self.event.set(self.io);
    }
};
