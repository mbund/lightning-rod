//! Entities follow the domains. Those of every column loaded are in memory: a column coming in has
//! them read from the store, and one leaving has them written there. Those of the columns in view
//! are in the tick order, and take their turns where columns are simulated. Columns change only as
//! the domains move, before any entity ticks.

const std = @import("std");
const entities = @import("entities");
const domains_module = @import("domains.zig");

const Domains = domains_module.Domains;

pub const EntityColumns = struct {
    pub const id = "lightning_rod:entity_columns";
    pub const Configuration = struct {};
    pub const Dependencies = struct { domains: *Domains, entities: *entities.Entities };

    deps: Dependencies,
    /// Columns made in the space as of the last look for entities outside the loaded domain.
    columns_seen: u64 = 0,
    /// A run of changed columns, as columnsChanged hands them on.
    run: [256]entities.Column = undefined,

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*EntityColumns {
        const self = try allocator.create(EntityColumns);
        self.* = .{ .deps = deps };
        deps.entities.places.reaching = .{ .context = deps.domains, .function = reach };
        return self;
    }

    fn reach(context: *anyopaque, column: entities.Column) entities.Reach {
        const domains: *const Domains = @ptrCast(@alignCast(context));
        if (!domains.view.reached(column, .ordered)) return .out;
        return if (domains.ticks(column)) .simulated else .ordered;
    }

    pub fn tick(self: *EntityColumns) !void {
        const view = &self.deps.domains.view;
        const places = &self.deps.entities.places;
        for (self.deps.domains.stopped(.entities)) |change| {
            // Sleepers whose paths cross it wake where they are, to stand still there.
            const column = change.column;
            const low: [3]f64 = .{ @floatFromInt(column.x * 16), -2.0e7, @floatFromInt(column.z * 16) };
            try self.deps.entities.sleeping.wakeBoxes(column.world, .{ .low = low, .high = .{ low[0] + 16, 2.0e7, low[2] + 16 } }, 0, .all);
            try places.simulateColumns(&.{column}, false);
        }
        for (view.stopped(.ordered)) |change| try places.orderColumns(&.{change.column}, false);
        try self.columnsChanged(view.stopped(.loaded), false);
        // Whatever kinds a column holds, its entities join together, once all are there.
        places.arriving = true;
        try self.columnsChanged(view.started(.loaded), true);
        places.arriving = false;
        for (view.started(.ordered)) |change| try places.orderColumns(&.{change.column}, true);
        for (self.deps.domains.started(.entities)) |change| try places.simulateColumns(&.{change.column}, true);
        try self.sweep();
    }

    /// The columns of `changes`, a run at a time, to every kind at once: each kind reads a run's
    /// columns from the store together.
    fn columnsChanged(self: *EntityColumns, changes: []const Domains.View.Change, entered: bool) !void {
        const columns = &self.run;
        var start: usize = 0;
        while (start < changes.len) {
            const some = changes[start..@min(changes.len, start + columns.len)];
            start += some.len;
            for (some, columns[0..some.len]) |change, *column| column.* = change.column;
            if (entered) try self.deps.entities.columnsChanged(columns[0..some.len], &.{}) else try self.deps.entities.columnsChanged(&.{}, columns[0..some.len]);
        }
    }

    /// Entities came into columns outside the loaded domain, as one made or moved where no player
    /// keeps the chunk: they go to the store as their column would, since vanilla keeps no
    /// entities of chunks not loaded. Looked for only when some column gained its first entity.
    fn sweep(self: *EntityColumns) !void {
        const space = &self.deps.entities.places.space;
        if (space.columns_made == self.columns_seen) return;
        self.columns_seen = space.columns_made;
        // A run at a time, as each leaving changes the space, until none is left.
        while (true) {
            var strays: [64]entities.Column = undefined;
            var count: usize = 0;
            for (0..space.columnCount()) |at| {
                const held = space.columnAt(at);
                // Only what is stored goes to the store: players as subjects stay where they are.
                if (held.count == 0 or !space.holdsStored(held)) continue;
                const column = held.column;
                if (self.deps.domains.loads(column)) continue;
                if (count == strays.len) break;
                strays[count] = column;
                count += 1;
            }
            if (count == 0) return;
            std.sort.pdq(entities.Column, strays[0..count], {}, columnBefore);
            const before = space.count();
            try self.deps.entities.columnsChanged(&.{}, strays[0..count]);
            // What no kind takes to the store stays; the rest went.
            if (space.count() == before or count < strays.len) return;
        }
    }

    fn columnBefore(_: void, a: entities.Column, b: entities.Column) bool {
        if (a.world != b.world) return a.world < b.world;
        if (a.x != b.x) return a.x < b.x;
        return a.z < b.z;
    }
};
