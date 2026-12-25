const std = @import("std");
const storage = @import("storage");
const records = @import("records");
const sessions = @import("sessions");
const Players = @import("players").players.Players;

/// What each player online has, by slot. Accounts come with their players, so nothing here waits for
/// the store.
pub const Economy = struct {
    pub const id = "economy:accounts";

    pub const Configuration = struct {
        unit: []const u8 = "coin",
        precision: u8 = 2,
        initial_balance: u128 = 0,
    };

    pub const Dependencies = struct { players: *Players, storage: storage.Space, record_workspaces: *records.Workspaces };

    config: Configuration,
    players: *Players,
    table: records.Table,
    rows: records.Arriving,
    balances: []u128,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Economy {
        if (config.unit.len == 0 or config.unit.len > 32 or config.precision > 18) return error.InvalidConfiguration;

        const self = try allocator.create(Economy);
        const table: records.Table = .init(deps.storage, deps.record_workspaces.resources);
        self.* = .{
            .config = config,
            .players = deps.players,
            .table = table,
            .rows = try deps.record_workspaces.players.bring(table, .uuid_big, &.{null}),
            .balances = try allocator.alloc(u128, deps.players.records.len),
        };
        try deps.players.observePresence(Economy, self, presence);
        return self;
    }

    fn presence(self: *Economy, events: []const sessions.Event) !void {
        for (events) |event| if (event == .joined) {
            const index = event.joined.handle.index;
            if (self.rows.row(event.joined.uuid, 0)) |bytes| {
                if (bytes.len != 16) return error.Corrupt;
                self.balances[index] = std.mem.readInt(u128, bytes[0..16], .little);
            } else try self.set(index, self.config.initial_balance);
        };
    }

    pub fn set(self: *Economy, player: usize, balance: u128) !void {
        var key: [16]u8 = undefined;
        var value: [16]u8 = undefined;
        std.mem.writeInt(u128, &key, self.players.records[player].uuid, .big);
        std.mem.writeInt(u128, &value, balance, .little);
        try self.table.put(&key, &value);
        self.balances[player] = balance;
    }

    pub fn transfer(self: *Economy, from: usize, to: usize, amount: u128) !bool {
        if (amount == 0 or from == to or self.balances[from] < amount) return false;
        const after = std.math.add(u128, self.balances[to], amount) catch return false;
        try self.set(from, self.balances[from] - amount);
        try self.set(to, after);
        return true;
    }
};

pub fn parseAmount(text: []const u8, precision: u8) !u128 {
    if (text.len == 0 or precision > 18) return error.InvalidAmount;

    var value: u128 = 0;
    var fractional: ?usize = null;

    for (text) |byte| {
        if (byte == '.' and fractional == null) {
            fractional = 0;
            continue;
        }

        if (byte < '0' or byte > '9') return error.InvalidAmount;
        value = try std.math.add(u128, try std.math.mul(u128, value, 10), byte - '0');

        if (fractional) |count| fractional = count + 1;
    }

    const digits = fractional orelse 0;
    if (digits > precision) return error.InvalidAmount;

    for (digits..precision) |_| value = try std.math.mul(u128, value, 10);
    if (value == 0) return error.InvalidAmount;
    return value;
}

pub fn formatAmount(buffer: []u8, amount: u128, config: Economy.Configuration) ![]const u8 {
    var scale: u128 = 1;

    for (0..config.precision) |_| scale *= 10;
    var writer = std.Io.Writer.fixed(buffer);
    try writer.print("{d}", .{amount / scale});

    if (config.precision != 0) {
        try writer.writeByte('.');
        var digits: [18]u8 = undefined;
        var fraction = amount % scale;
        var index: usize = config.precision;

        while (index != 0) {
            index -= 1;
            digits[index] = @intCast('0' + fraction % 10);
            fraction /= 10;
        }

        try writer.writeAll(digits[0..config.precision]);
    }

    try writer.print(" {s}", .{config.unit});
    return writer.buffered();
}
