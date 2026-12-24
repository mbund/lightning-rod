//! Whether what floods go by is still what the blocks are. The geometry learns a column once and is
//! told of every change after, so one message lost leaves it wrong for as long as it holds the column.
//! For tests and fuzzers: nothing a server runs calls this.

const std = @import("std");
const chunks = @import("chunks");
const WorldBlocks = @import("world_blocks").WorldBlocks;
const chunk_horizon = @import("occlusion").chunk_horizon;
const section_disclosure = @import("occlusion").section_disclosure;
const section_visibility_world = @import("occlusion").section_visibility_world;
const section_views = @import("lighting").section_views;
const Change = @import("floods.zig").Change;
const preparing_module = @import("preparing.zig");

const assert = std.debug.assert;
const World = section_visibility_world.World;
const Column = section_visibility_world.Column;
const Source = section_visibility_world.Source;
const Preparing = preparing_module.Preparing;
const Answer = preparing_module.Answer;
const View = section_views.Section.View;

/// The blocks as they are now: the simulation's where it holds the column, else the store's.
pub const Blocks = struct {
    /// None where nothing is simulated.
    memory: ?*const WorldBlocks,
    /// Not in use by anyone else meanwhile.
    store: chunks.Chunks.Client,

    /// A section, laid out in `scratch` unless it is of one state. None if the store has yet to
    /// generate it.
    fn read(self: Blocks, section: chunks.Section, scratch: *[4096]u16) !?View {
        if (self.memory) |memory| if (memory.place(section.world, section.x, section.y, section.z)) |place| {
            const view = memory.view(place);
            for (0..256) |row| scratch[row * 16 ..][0..16].* = view.row(@intCast(row));
            return .{ .dense = scratch };
        };
        var leases: [1]chunks.Lease = undefined;
        var ready: [1]bool = undefined;
        try self.store.prepareMany(&.{.{ .sections = &.{section}, .leases = &leases, .priority = .{} }}, &ready);
        if (!ready[0]) return null;
        defer leases[0].release();
        const view = leases[0].view();
        if (view == .uniform) return .{ .uniform = view.uniform };
        for (0..256) |row| scratch[row * 16 ..][0..16].* = view.row(@intCast(row));
        return .{ .dense = scratch };
    }
};

/// What the geometry was told of and has yet to take: it may be wrong there.
pub const Pending = struct {
    set: ?*const Change.Set = null,
    all: bool = false,

    /// While no tick and no step runs.
    pub fn of(preparing: *const Preparing) Pending {
        const changes = &preparing.exchange.changes;
        return if (changes.any) .{ .set = &changes.sets[changes.writing], .all = changes.overflow } else .{};
    }

    fn has(self: Pending, section: chunks.Section) bool {
        return self.all or (if (self.set) |set| set.get(Change.key(section)) != null else false);
    }

    fn none(self: Pending) bool {
        return !self.all and self.set == null;
    }
};

/// The first thing found wrong.
pub const Wrong = union(enum) {
    shape: struct { column: Column, section: usize, what: enum { paths, open, closed, air, stone, cells }, held: ?bool = null },
    mask: struct { column: chunk_horizon.Position, held: u32, fresh: u32 },
};

pub const Drift = struct {
    /// One column learned fresh, a section at a time.
    one: World,
    /// A whole view learned fresh.
    whole: World,
    scratch: *[4096]u16,
    /// Sections compared, and those whose blocks could not be read, so a caller can tell that a
    /// check looked at something.
    compared: usize = 0,
    unread: usize = 0,
    /// Marks off for the palette's sake.
    loose: usize = 0,
    /// Views flooded again.
    flooded: usize = 0,

    /// For geometry made like this one.
    pub fn init(allocator: std.mem.Allocator, geometry: *const World) !Drift {
        const side: usize = @intCast(2 * geometry.radius + 1);
        return .{
            .one = try .init(allocator, .{ .properties = geometry.properties, .columns = 1, .views = 1, .radius = 0, .mixed_sections = section_views.maximum_sections }),
            .whole = try .init(allocator, .{ .properties = geometry.properties, .columns = side * side, .views = 1, .radius = geometry.radius }),
            .scratch = try allocator.create([4096]u16),
        };
    }

    /// All of it: every column held, and every view that stands.
    pub fn check(self: *Drift, geometry: *const World, blocks: Blocks, pending: Pending) !?Wrong {
        return try self.shapes(geometry, blocks, pending) orelse try self.masks(geometry, blocks, pending);
    }

    /// Every section the geometry knows is as its blocks make it.
    pub fn shapes(self: *Drift, geometry: *const World, blocks: Blocks, pending: Pending) !?Wrong {
        for (geometry.tiles) |*tile| {
            const at = tile.column orelse continue;
            const held: Held = .{ .count = tile.count, .topology = &tile.topology, .topology_known = tile.topology_known, .known = tile.known, .open = tile.open, .closed = tile.closed, .air = tile.air, .stone = tile.stone, .loose = tile.loose };
            var cells: [section_views.maximum_sections]?*const [64]u64 = @splat(null);
            for (tile.sections[0..tile.count], cells[0..tile.count]) |entry, *solid| {
                if (entry < geometry.mixed.len) solid.* = &geometry.mixed[entry].data.solid;
            }
            if (try self.column(at, held, &cells, blocks, pending)) |wrong| return wrong;
        }
        // What is kept of columns once their tiles went, which a column that comes back begins from.
        const none: [section_views.maximum_sections]?*const [64]u64 = @splat(null);
        for (geometry.summaries.keys(), geometry.summaries.values()) |at, slot| {
            const value = &geometry.summary_values[slot];
            const held: Held = .{ .count = value.count, .topology = &value.topology, .topology_known = value.topology_known, .known = value.open | value.closed, .open = value.open, .closed = value.closed, .air = value.air, .stone = value.stone, .loose = value.loose };
            if (try self.column(at, held, &none, blocks, pending)) |wrong| return wrong;
        }
        return null;
    }

    const Held = struct { count: usize, topology: *const section_disclosure.Column, topology_known: u32, known: u32, open: u32, closed: u32, air: u32, stone: u32, loose: u32 };

    fn column(self: *Drift, at: Column, held: Held, cells: *const [section_views.maximum_sections]?*const [64]u64, blocks: Blocks, pending: Pending) !?Wrong {
        self.one.invalidate();
        var bits = held.known | held.topology_known;
        while (bits != 0) : (bits &= bits - 1) {
            const offset = @ctz(bits);
            const bit = @as(u32, 1) << @intCast(offset);
            const section: chunks.Section = .{ .world = at.world, .x = at.x, .y = at.minimum + @as(i32, offset), .z = at.z };
            if (pending.has(section)) continue;
            const view = try blocks.read(section, self.scratch) orelse {
                self.unread += 1;
                continue;
            };
            self.one.learnSection(at, held.count, offset, view);
            const fresh = &self.one.tiles[0];
            assert(fresh.known & bit != 0);
            self.compared += 1;
            if (held.topology_known & bit != 0 and !std.meta.eql(held.topology.get(offset), fresh.topology.get(offset)))
                return .{ .shape = .{ .column = at, .section = offset, .what = .paths } };
            if (held.known & bit == 0) continue;
            inline for (.{ "open", "closed", "air", "stone" }) |name| {
                if ((@field(held, name) ^ @field(fresh, name)) & bit != 0) {
                    // Paths, open, closed, and a mark that is on are strict whatever they were learned
                    // from. One that is off is strict only where the section itself was learned, from
                    // a palette with every entry in use: an edit leaves in it what no cell is of any
                    // more, and the marks go by it. A frame's metadata and the stored classification
                    // may be of such a palette, so there a mark may be off. The geometry noted which.
                    const mark = comptime (std.mem.eql(u8, name, "air") or std.mem.eql(u8, name, "stone"));
                    if (mark and @field(held, name) & bit == 0 and held.loose & bit != 0) {
                        self.loose += 1;
                    } else return .{ .shape = .{ .column = at, .section = offset, .what = @field(@FieldType(@FieldType(Wrong, "shape"), "what"), name), .held = @field(held, name) & bit != 0 } };
                }
            }
            // Sources begin from the cells themselves.
            const solid = cells[offset] orelse continue;
            if (!std.mem.eql(u64, solid, &self.one.mixed[fresh.sections[offset]].data.solid)) return .{ .shape = .{ .column = at, .section = offset, .what = .cells } };
        }
        return null;
    }

    /// Every view that stands is what a flood from the same place decides over fresh shapes. Nothing
    /// is said while a change is on its way, as it may decide any of them anew.
    pub fn masks(self: *Drift, geometry: *const World, blocks: Blocks, pending: Pending) !?Wrong {
        if (!pending.none()) return null;
        for (geometry.views) |*view| {
            if (!view.ready) continue;
            const key = view.key.?;
            const fresh = try self.flood(&view.origin, key.minimum, key.count, key.radius, blocks) orelse continue;
            for (view.masks[0..fresh.len], fresh, 0..) |held, mask, index| {
                if (held != mask) return .{ .mask = .{ .column = position(key.radius, .{ .x = key.section.x, .z = key.section.z }, index), .held = held, .fresh = mask } };
            }
        }
        return null;
    }

    /// The same of what a player was last answered, once nothing is on its way.
    pub fn answer(self: *Drift, given: *const Answer, minimum: i32, count: usize, blocks: Blocks) !?Wrong {
        if (given.radius < 0 or !given.whole) return null;
        const fresh = try self.flood(&given.source, minimum, count, given.radius, blocks) orelse return null;
        for (given.masks[0..fresh.len], fresh, 0..) |held, mask, index| {
            if (given.decided.isSet(index) and held != mask) return .{ .mask = .{ .column = position(given.radius, given.center, index), .held = held, .fresh = mask } };
        }
        return null;
    }

    fn position(radius: i32, center: chunk_horizon.Position, index: usize) chunk_horizon.Position {
        const side: usize = @intCast(2 * radius + 1);
        return .{ .x = center.x - radius + @as(i32, @intCast(index % side)), .z = center.z - radius + @as(i32, @intCast(index / side)) };
    }

    /// The masks of a flood from where `from` is, over shapes made of the blocks as they are. None if
    /// it needs one that is not generated.
    fn flood(self: *Drift, from: *const Source, minimum: i32, count: usize, radius: i32, blocks: Blocks) !?[]const u32 {
        const world = &self.whole;
        world.invalidate();
        const section = from.section;
        var required: [27]chunks.Section = undefined;
        for (World.sourceRequirements(section.world, minimum, count, from.point, &required)) |beside| {
            const view = try blocks.read(beside, self.scratch) orelse {
                self.unread += 1;
                return null;
            };
            world.learnSection(.{ .world = beside.world, .x = beside.x, .z = beside.z, .minimum = minimum }, count, @intCast(beside.y - minimum), view);
        }
        var origin: Source = undefined;
        world.begin(0, world.narrowSource(section.world, minimum, count, from.point, from.precision, &origin).?, minimum, count, radius);
        while (!world.ready(0)) {
            for (world.advance().requests) |wanted| for (0..count) |offset| {
                const view = try blocks.read(.{ .world = wanted.world, .x = wanted.x, .y = minimum + @as(i32, @intCast(offset)), .z = wanted.z }, self.scratch) orelse {
                    self.unread += 1;
                    world.setAside();
                    return null;
                };
                world.learnSection(.{ .world = wanted.world, .x = wanted.x, .z = wanted.z, .minimum = minimum }, count, offset, view);
            };
        }
        self.flooded += 1;
        const side: usize = @intCast(2 * radius + 1);
        return world.views[0].masks[0 .. side * side];
    }
};
