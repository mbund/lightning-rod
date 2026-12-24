//! Columns brought into memory for the tick. It asks for them, the terrain thread reads or generates
//! their sections and copies them out whole, and the tick takes them at its turn. What is taken is
//! the column as it stood some time after it was asked for: an edit in between may or may not be in
//! it, so whoever asked and edits meanwhile asks again.

const std = @import("std");
const chunks = @import("chunks.zig");
const classification = @import("classification.zig");
const encoding = @import("encoding.zig");
const sections_module = @import("sections.zig");
const Packed = sections_module.Packed;
const Reserved = @import("storage").system.Reserved;

const assert = std.debug.assert;

pub const Column = classification.Column;
pub const sections_max = 32;
/// Whose generation it is: no player, so none that moves away cancels it.
const generation_owner = std.math.maxInt(usize);

/// A column asked for, and how far it is from whoever wants it, which says what is generated first.
pub const Request = struct { column: Column, distance: u32 = 0 };

pub const Loaded = struct {
    column: Column,
    sections: []const Packed,
    /// By section, its biome cells by (y * 4 + z) * 4 + x, none for one kept without them.
    biomes: []const ?[encoding.biome_cells]u16,
    slot: u8,
    /// Where it came in the order columns were asked for, the first one asked being 1.
    order: u64,
    /// Its blocks and biomes hashed, where the loader is asked to, else zero: what a replay checks
    /// it took the same column as the tick it replays.
    version: u64,
};

const Slot = struct {
    const State = enum { free, asked, ready, taken };

    state: State = .free,
    /// Slots are answered in the order their columns were asked for.
    order: u64 = 0,
    column: Column = undefined,
    distance: u32 = 0,
    sections: [sections_max]Packed = undefined,
    biomes: [sections_max]?[encoding.biome_cells]u16 = undefined,
    version: u64 = 0,
    spaces: *[sections_max]Packed.Space,
};

pub const Loader = struct {
    client: chunks.Chunks.Client,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    slots: []Slot,
    asked: u64 = 0,
    failure: ?anyerror = null,
    /// Whether each column is hashed as the terrain thread prepares it. Startup only.
    versions: bool = false,
    /// The terrain thread's, for one section at a time.
    states: [sections_module.cells]u16 = undefined,
    packer: sections_module.Packer = .{},

    /// Startup only. Columns on their way at once, `room`, each have room for all their sections, packed
    /// as the tick keeps them.
    pub fn init(allocator: std.mem.Allocator, owner: *chunks.Chunks, room: usize) !*Loader {
        if (room == 0 or room > std.math.maxInt(u8)) return error.InvalidConfiguration;
        const self = try allocator.create(Loader);
        self.* = .{ .client = try owner.client(.{ .name = "column loads", .sections = sections_max }), .io = owner.io, .slots = try allocator.alloc(Slot, room) };
        // Each section is packed into its space before it is read, so the spaces are reserved room.
        const spaces = try Reserved([sections_max]Packed.Space).places(allocator, room);
        for (self.slots, spaces) |*slot, *space| slot.* = .{ .spaces = space };
        assert(owner.column_loader == null);
        owner.column_loader = self;
        return self;
    }

    /// Asks for columns, in order, and gives how many there was room for.
    pub fn request(self: *Loader, requests: []const Request) usize {
        var count: usize = 0;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.slots) |*slot| {
                if (count == requests.len) break;
                if (slot.state != .free) continue;
                const asked = requests[count];
                assert(asked.column.count > 0 and asked.column.count <= sections_max);
                self.asked += 1;
                slot.state = .asked;
                slot.order = self.asked;
                slot.column = asked.column;
                slot.distance = asked.distance;
                count += 1;
            }
        }
        if (count > 0) self.client.chunks.ready().set(self.io);
        return count;
    }

    /// A column that arrived, the one asked for first, its bytes borrowed until `release`.
    pub fn take(self: *Loader) !?Loaded {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.failure) |err| return err;
        return self.takeAt(self.first(.ready) orelse return null);
    }

    /// The column that was asked for at `order`, once it arrived: as a replay takes what the tick it
    /// replays took.
    pub fn takeOrder(self: *Loader, order: u64) !?Loaded {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.failure) |err| return err;
        for (self.slots, 0..) |slot, at| if (slot.order == order and slot.state != .free) {
            if (slot.state != .ready) return null;
            return self.takeAt(at);
        };
        return error.ReplayDiverged;
    }

    fn takeAt(self: *Loader, at: usize) Loaded {
        const slot = &self.slots[at];
        slot.state = .taken;
        return .{ .column = slot.column, .sections = slot.sections[0..slot.column.count], .biomes = slot.biomes[0..slot.column.count], .slot = @intCast(at), .order = slot.order, .version = slot.version };
    }

    pub fn release(self: *Loader, loaded: Loaded) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        assert(self.slots[loaded.slot].state == .taken);
        self.slots[loaded.slot].state = .free;
    }

    fn first(self: *const Loader, state: Slot.State) ?usize {
        return self.firstAfter(state, 0);
    }

    /// The slot in `state` asked for first after `order`.
    fn firstAfter(self: *const Loader, state: Slot.State, order: u64) ?usize {
        var found: ?usize = null;
        for (self.slots, 0..) |*slot, at| if (slot.state == state and slot.order > order) {
            if (found == null or slot.order < self.slots[found.?].order) found = at;
        };
        return found;
    }

    /// Terrain thread. Prepares every column asked for whose sections are there, in the order they
    /// were asked for, and says whether any is ready. One whose sections are not there yet, as they
    /// are generated or read, is passed and looked at again next pass, so it never holds back those
    /// behind it. One column at a time, as what its client may hold is one column's sections.
    pub fn poll(self: *Loader) bool {
        var progressed = false;
        var after: u64 = 0;
        while (true) {
            const at = next: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.failure != null) return progressed;
                break :next self.firstAfter(.asked, after) orelse return progressed;
            };
            const slot = &self.slots[at];
            after = slot.order;
            const done = self.prepare(slot) catch |err| {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.failure = err;
                return progressed;
            };
            if (!done) continue;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            slot.state = .ready;
            progressed = true;
        }
    }

    fn prepare(self: *Loader, slot: *Slot) !bool {
        const column = slot.column;
        var sections: [sections_max]chunks.Section = undefined;
        var leases: [sections_max]chunks.Lease = undefined;
        const count = column.count;
        for (sections[0..count], 0..) |*section, offset| section.* = .{ .world = column.world, .x = column.x, .z = column.z, .y = column.minimum + @as(i32, @intCast(offset)) };
        var complete: [1]bool = .{false};
        try self.client.prepareMany(&.{.{ .sections = sections[0..count], .leases = leases[0..count], .priority = .{ .urgency = if (slot.distance == 0) .occupied else .streaming, .distance = slot.distance, .player = generation_owner } }}, &complete);
        if (!complete[0]) return false;
        defer self.client.chunks.releaseMany(leases[0..count]);
        for (leases[0..count], slot.sections[0..count], slot.biomes[0..count], slot.spaces[0..count]) |lease, *section, *biomes, *space| {
            section.* = self.pack(lease.view(), space);
            biomes.* = if (lease.biomes()) |found| cells: {
                var cells: [encoding.biome_cells]u16 = undefined;
                for (&cells, 0..) |*cell, at| cell.* = found.get(@intCast(at));
                break :cells cells;
            } else null;
        }
        slot.version = if (self.versions) hash(leases[0..count], slot.biomes[0..count]) else 0;
        return true;
    }

    /// A column's states and biomes, however its sections are stored.
    fn hash(leases: []const chunks.Lease, biomes: []const ?[encoding.biome_cells]u16) u64 {
        var hasher = std.hash.Wyhash.init(0);
        for (leases, biomes) |lease, cells| {
            const view = lease.view();
            for (0..sections_module.cells / 16) |row| {
                const states = view.row(@intCast(row));
                hasher.update(std.mem.asBytes(&states));
            }
            if (cells) |found| hasher.update(std.mem.asBytes(&found)) else hasher.update(&.{0});
        }
        return hasher.final();
    }

    /// A stored section as the tick keeps it. A stored palette of up to 256 states is the table's
    /// own, its ranks read from the bit planes as they are. Anything else is packed from its states.
    pub fn pack(self: *Loader, view: chunks.View, space: *Packed.Space) Packed {
        switch (view) {
            .uniform => |state| return .{ .blocks = .{ .uniform = state } },
            .palette => |stored| {
                const count = stored.paletteCount();
                if (count == 1) return .{ .blocks = .{ .uniform = stored.state(0) } };
                if (count <= 16) {
                    space.four.palette = @splat(0);
                    for (space.four.palette[0..count], 0..) |*state, rank| state.* = stored.state(rank);
                    for (0..sections_module.cells / 64) |group| space.four.words[group * 4 ..][0..4].* = stored.nibbles(@intCast(group));
                    return .{ .blocks = .{ .four = &space.four }, .palette = @intCast(count) };
                }
                if (count <= 256) {
                    space.eight.palette = @splat(0);
                    for (space.eight.palette[0..count], 0..) |*state, rank| state.* = stored.state(rank);
                    for (0..sections_module.cells / 32) |group| {
                        const ranks = stored.ranks(@intCast(group));
                        for (space.eight.bytes[group * 32 ..][0..32], ranks) |*byte, rank| byte.* = @intCast(rank);
                    }
                    return .{ .blocks = .{ .eight = &space.eight }, .palette = @intCast(count) };
                }
            },
            .dense => {},
        }
        for (0..sections_module.cells / 16) |row| self.states[row * 16 ..][0..16].* = view.row(@intCast(row));
        return self.packer.pack(&self.states, space);
    }
};
