const std = @import("std");
const records = @import("records");
const zstandard = @import("zstandard");
const encoding = @import("encoding.zig");
const patch = @import("patch.zig");
const Store = @import("store.zig").Store;

pub const Merger = struct {
    pub const State = enum { free, preparing, ready, publishing };
    pub const Slot = struct {
        state: State = .free,
        key: [16]u8 = undefined,
        invalidated: bool = false,
        length: usize = 0,
        /// The sections whose overlays the merged base takes in, a bit each: their rows go as it
        /// is published, and no other.
        overlaid: u64 = 0,
    };
    slots: []Slot,
    frames: []u8,
    stride: usize,
    raw: []u8,
    sections: []u8,
    codec: zstandard.Compressor,
    active: std.atomic.Value(bool) = .init(false),
    keys: [64][16]u8 = undefined,
    requests: [64]records.Get = undefined,
    lengths: [64]?usize = undefined,
    generations: [64]u64 = undefined,

    pub fn init(allocator: std.mem.Allocator, maximum: usize, section_count: usize, capacity: usize) !*Merger {
        const self = try allocator.create(Merger);
        errdefer allocator.destroy(self);
        std.debug.assert(capacity > 0 and capacity <= 192);
        const slots = try allocator.alloc(Slot, capacity);
        errdefer allocator.free(slots);
        @memset(slots, .{});
        const stride = zstandard.bound(maximum);
        const frames = try allocator.alloc(u8, slots.len * stride);
        errdefer allocator.free(frames);
        const raw = try allocator.alloc(u8, maximum);
        errdefer allocator.free(raw);
        const sections = try allocator.alloc(u8, section_count * (patch.maximum + 1));
        errdefer allocator.free(sections);
        self.* = .{ .slots = slots, .frames = frames, .stride = stride, .raw = raw, .sections = sections, .codec = try zstandard.Compressor.init(allocator, maximum) };
        return self;
    }

    /// The store mutex protects slot ownership and invalidation across I/O waits.
    pub fn invalidate(self: *Merger, keys: []const []const u8) void {
        for (self.slots) |*slot| {
            if (slot.state != .preparing and slot.state != .ready) continue;
            for (keys) |key| if (std.mem.eql(u8, &slot.key, key)) {
                slot.invalidated = true;
                break;
            };
        }
    }

    /// Prepares one group its writer marked due: its sections read with their overlays and
    /// compressed whole as its new base, for `publishPrepared`. Whether it prepared one.
    pub fn prepare(self: *Merger, store: *Store) !bool {
        const already_active = self.active.swap(true, .acq_rel);
        std.debug.assert(!already_active);
        defer {
            const was_active = self.active.swap(false, .release);
            std.debug.assert(was_active);
        }
        const slot_index = claim: {
            store.mutex.lockUncancelable(store.io);
            defer store.mutex.unlock(store.io);
            if (store.writing) return false;
            for (self.slots) |*slot| if (slot.state == .ready and slot.invalidated) {
                slot.state = .free;
            };
            const free = for (self.slots, 0..) |slot, index| {
                if (slot.state == .free) break index;
            } else return false;
            const due = for (store.layouts, 0..) |*layout, index| {
                if (!layout.due) continue;
                const entry = &store.bases.entries[index];
                // Its load is gone, and its mark with it.
                if (!entry.indexed or entry.generation != layout.generation) {
                    layout.due = false;
                    continue;
                }
                const taken = for (self.slots) |slot| {
                    if (slot.state != .free and std.mem.eql(u8, &slot.key, &layout.key)) break true;
                } else false;
                if (!taken) break layout;
            } else return false;
            self.slots[free] = .{ .state = .preparing, .key = due.key };
            break :claim free;
        };
        const slot = &self.slots[slot_index];
        var ready = false;
        defer if (!ready) {
            store.mutex.lockUncancelable(store.io);
            std.debug.assert(slot.state == .preparing);
            slot.state = .free;
            store.mutex.unlock(store.io);
        };
        store.sectionKeys(&slot.key, self.keys[0..store.section_count]);
        for (self.keys[0..store.section_count], self.requests[0..store.section_count], 0..) |*key, *request, index| request.* = .{
            .key = key,
            .destination = self.sections[index * (patch.maximum + 1) ..][0..encoding.maximum_decoded_bytes],
        };
        var snapshot: Store.Snapshot = .{ .generations = self.generations[0..store.section_count] };
        try store.readSnapshot(self.requests[0..store.section_count], self.lengths[0..store.section_count], &snapshot);
        // A write since it was claimed: it is claimed again, as it is still due.
        store.mutex.lockUncancelable(store.io);
        const invalidated = slot.invalidated;
        store.mutex.unlock(store.io);
        if (invalidated) return true;
        const generation = self.generations[0];
        for (self.generations[0..store.section_count]) |value| if (value != generation) return error.Corrupt;
        if (generation == std.math.maxInt(u64)) return error.NoSpace;
        std.mem.writeInt(u64, self.raw[0..8], generation + 1, .little);
        var offset = store.header_bytes;
        for (self.lengths[0..store.section_count], 0..) |length, index| {
            const size = length orelse 0;
            std.mem.writeInt(u16, self.raw[8 + index * 2 ..][0..2], @intCast(size), .little);
            @memcpy(self.raw[offset..][0..size], self.sections[index * (patch.maximum + 1) ..][0..size]);
            offset += size;
        }
        std.debug.assert(offset <= self.raw.len);
        const frame = self.frames[slot_index * self.stride ..][0..self.stride];
        const encoded = if (offset == store.header_bytes) frame[0..0] else try self.codec.encode(self.raw[0..offset], frame);
        store.mutex.lockUncancelable(store.io);
        defer store.mutex.unlock(store.io);
        std.debug.assert(slot.state == .preparing);
        if (slot.invalidated) return true;
        slot.length = encoded.len;
        slot.overlaid = snapshot.overlaid;
        slot.state = .ready;
        store.prepared.add(1);
        ready = true;
        return true;
    }
};
