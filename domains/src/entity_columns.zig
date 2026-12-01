//! Entities follow the domains. Those of columns simulated tick, and those of every column loaded
//! are in memory: a column coming in has its entities read from the store before it ticks, and one
//! leaving has them written there after it stops. Columns change only as the domains move, before
//! any entity ticks.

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

    pub fn init(allocator: std.mem.Allocator, _: Configuration, deps: Dependencies) !*EntityColumns {
        const self = try allocator.create(EntityColumns);
        self.* = .{ .deps = deps };
        deps.entities.columns_followed = true;
        // Kinds size their resident columns by the loaded domain, so they start after this does.
        // Kinds already started hold the default: enough, as a test with few players has it, or
        // too few for the columns players load.
        const loaded = deps.domains.view.capacity();
        if (deps.entities.holder_count != 0) {
            if (loaded > deps.entities.resident_columns) return error.EntityColumnsAfterKinds;
        } else deps.entities.resident_columns = loaded;
        return self;
    }

    pub fn tick(self: *EntityColumns) !void {
        const simulation = &self.deps.domains.simulation;
        const view = &self.deps.domains.view;
        const places = &self.deps.entities.places;
        // Ticking no more before they unload, and loaded before they tick.
        for (simulation.stopped(.entities)) |change| try places.changeTicking(&.{}, &.{change.column});
        for (view.stopped(.loaded)) |change| try self.deps.entities.columnsChanged(&.{}, &.{change.column});
        for (view.started(.loaded)) |change| try self.deps.entities.columnsChanged(&.{change.column}, &.{});
        for (simulation.started(.entities)) |change| try places.changeTicking(&.{change.column}, &.{});
        try self.sweep();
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
