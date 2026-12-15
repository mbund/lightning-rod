const std = @import("std");
const storage = @import("storage");
const table = @import("table.zig");

/// What a plugin keeps whole in a space of its own: one row, read as it starts and written when it
/// changed. A row like any other, so a store's keeper takes it with the rest.
pub const Value = struct {
    table: table.Table,

    const key = "value";

    pub fn init(space: storage.Space, resources: *table.Resources) Value {
        return .{ .table = .init(space, resources) };
    }

    pub fn read(self: Value, destination: []u8) storage.Error!?usize {
        return self.table.get(key, destination);
    }

    pub fn write(self: Value, bytes: []const u8) storage.Error!void {
        try self.table.put(key, bytes);
    }
};
