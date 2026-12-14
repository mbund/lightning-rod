const std = @import("std");

pub const Cost = struct {
    operations: usize = 0,
    bytes: usize = 0,
};

pub const Limits = struct {
    guaranteed: Cost,
    burst: Cost,

    pub fn maximum(self: Limits, owners: usize) error{Overflow}!Cost {
        return .{
            .operations = try std.math.add(usize, try std.math.mul(usize, owners, self.guaranteed.operations), self.burst.operations),
            .bytes = try std.math.add(usize, try std.math.mul(usize, owners, self.guaranteed.bytes), self.burst.bytes),
        };
    }

    pub fn validate(self: Limits, owners: usize, largest: Cost) !void {
        _ = try self.maximum(owners);
        const one = try self.maximum(1);
        if (self.guaranteed.operations == 0 or (largest.bytes != 0 and self.guaranteed.bytes == 0) or largest.operations > one.operations or largest.bytes > one.bytes) return error.InvalidWorkLimits;
    }
};

pub const Allowance = struct {
    guaranteed: *Cost,
    burst: *Cost,

    pub fn take(self: Allowance, cost: Cost) bool {
        std.debug.assert(cost.operations != 0);
        if (cost.operations -| self.guaranteed.operations > self.burst.operations or cost.bytes -| self.guaranteed.bytes > self.burst.bytes) return false;
        const operations = @min(cost.operations, self.guaranteed.operations);
        const bytes = @min(cost.bytes, self.guaranteed.bytes);
        self.guaranteed.operations -= operations;
        self.guaranteed.bytes -= bytes;
        self.burst.operations -= cost.operations - operations;
        self.burst.bytes -= cost.bytes - bytes;
        return true;
    }
};
