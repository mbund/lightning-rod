//! Packets for one audience, encoded once for each protocol in it. Everyone who is there is sent
//! everything, in the order it was written. Small packets for all of a protocol's are packed into one
//! of the log's, so that a connection is given them together.

const std = @import("std");
const bit_sets = @import("system").bit_sets;
const service = @import("service.zig");
const framing = @import("framing.zig");
const network = @import("networking");

const assert = std.debug.assert;

pub const Broadcast = struct {
    /// Receipts belong to this batch and remain valid until its next begin.
    pub const Receipt = struct { owner: *const Broadcast, generation: u64, first: usize, count: usize };

    /// What a write was for a protocol.
    const Entry = struct { protocol: usize, excluded: ?usize, unsupported: bool = false };

    /// A packet being packed for all of a protocol's.
    const Open = struct { packet: ?service.Service.Packet = null, length: usize = 0, pieces: u16 = 0, bound: usize = 0 };

    /// Room in a buffer small packets are packed into, one after another.
    pub const pack_bytes = 1024;

    allocator: std.mem.Allocator,
    owner: *service.Service,
    entries: []Entry,
    count: usize = 0,
    results: bit_sets.Matrix,
    /// The audience, by protocol and then as it was given, and where each protocol's begin.
    handles: []network.Handle,
    starts: []usize,
    /// By connection, its generation in the audience, 0 outside it.
    generations: []u32,
    chosen: []network.Handle,
    open: []Open,
    recipients: usize = 0,
    generation: u64 = 0,
    active: bool = false,
    /// Whether every packet written since `begin` went to every recipient.
    whole: bool = false,

    pub fn init(allocator: std.mem.Allocator, owner: *service.Service, maximum_packets: usize) !Broadcast {
        assert(maximum_packets > 0);
        const connections = owner.config.connections;
        const protocols = owner.config.protocols.len;
        const entries = try allocator.alloc(Entry, maximum_packets);
        errdefer allocator.free(entries);
        const handles = try allocator.alloc(network.Handle, connections);
        errdefer allocator.free(handles);
        const chosen = try allocator.alloc(network.Handle, connections);
        errdefer allocator.free(chosen);
        const starts = try allocator.alloc(usize, protocols + 1);
        errdefer allocator.free(starts);
        @memset(starts, 0);
        const generations = try allocator.alloc(u32, connections);
        errdefer allocator.free(generations);
        @memset(generations, 0);
        const open = try allocator.alloc(Open, protocols);
        errdefer allocator.free(open);
        @memset(open, .{});
        return .{ .allocator = allocator, .owner = owner, .entries = entries, .results = try .init(allocator, 2, connections), .handles = handles, .starts = starts, .generations = generations, .chosen = chosen, .open = open };
    }

    pub fn deinit(self: *Broadcast) void {
        assert(!self.active);
        self.results.deinit(self.allocator);
        self.allocator.free(self.open);
        self.allocator.free(self.generations);
        self.allocator.free(self.starts);
        self.allocator.free(self.chosen);
        self.allocator.free(self.handles);
        self.allocator.free(self.entries);
        self.* = undefined;
    }

    /// Captures connection generations. Each batch has exactly one producer.
    pub fn begin(self: *Broadcast, targets: []const service.Service.Target) !void {
        assert(!self.active and targets.len <= self.handles.len);
        for (self.handles[0..self.recipients]) |handle| self.generations[handle.index] = 0;
        self.recipients = 0;
        self.generation += 1;
        self.count = 0;
        self.whole = true;
        for (self.owner.config.protocols, 0..) |protocol, index| {
            self.starts[index] = self.recipients;
            for (targets) |target| {
                if (target.protocol != protocol.number) continue;
                assert(target.handle.generation != 0 and self.generations[target.handle.index] == 0);
                self.generations[target.handle.index] = @intCast(target.handle.generation);
                self.handles[self.recipients] = target.handle;
                self.recipients += 1;
            }
        }
        self.starts[self.owner.config.protocols.len] = self.recipients;
        if (self.recipients != targets.len) return error.UnsupportedProtocol;
        self.active = true;
    }

    fn members(self: *const Broadcast, protocol: usize) []const network.Handle {
        return self.handles[self.starts[protocol]..self.starts[protocol + 1]];
    }

    /// What is being packed goes to nobody. What was sent was sent.
    pub fn cancel(self: *Broadcast) void {
        assert(self.active);
        for (self.open) |*open| {
            if (open.packet) |*packet| packet.cancel();
            open.* = .{};
        }
        self.active = false;
    }

    pub fn finish(self: *Broadcast) void {
        assert(self.active);
        self.commit();
        self.cancel();
    }

    pub fn write(self: *Broadcast, comptime implementations: anytype, comptime Encoder: type, excluded: ?network.Handle, required: ?Receipt, arguments: anytype, maximum_bytes: usize) !Receipt {
        return self.writeGroup(implementations, Encoder, excluded, required, arguments, &.{maximum_bytes});
    }

    /// What writing a group fills before it reads, kept apart so filling it is not paid for.
    const GroupScratch = struct {
        packets: [service.Service.batch_max]service.Service.Packet,
        buffers: [service.Service.batch_max][]u8,
        lengths: [service.Service.batch_max]usize,
    };

    pub fn writeGroup(self: *Broadcast, comptime implementations: anytype, comptime Encoder: type, excluded: ?network.Handle, required: ?Receipt, arguments: anytype, capacities: []const usize) !Receipt {
        // Its scratch is written before it is read.
        @setRuntimeSafety(false);
        var scratch: GroupScratch = undefined;
        return self.writeGroupWith(&scratch, implementations, Encoder, excluded, required, arguments, capacities);
    }

    fn writeGroupWith(self: *Broadcast, scratch: *GroupScratch, comptime implementations: anytype, comptime Encoder: type, excluded: ?network.Handle, required: ?Receipt, arguments: anytype, capacities: []const usize) !Receipt {
        assert(self.active);
        assert(capacities.len > 0 and capacities.len <= service.Service.batch_max);
        if (excluded) |handle| assert(self.generations[handle.index] == handle.generation);
        if (required) |receipt| assert(receipt.owner == self and receipt.generation == self.generation and receipt.first + receipt.count <= self.count);
        const first = self.count;
        const needed = if (excluded == null and required == null) self.packable(capacities) else null;
        inline for (implementations) |Version| {
            const selected = for (self.owner.config.protocols, 0..) |protocol, index| {
                if (protocol.number == Version.protocol_number) break index;
            } else null;
            if (selected) |protocol| if (self.members(protocol).len != 0) {
                if (self.count == self.entries.len) return error.BroadcastFull;
                const entry = &self.entries[self.count];
                entry.* = .{ .protocol = protocol, .excluded = if (excluded) |handle| handle.index else null };
                self.count += 1;
                // Without what it needs first, this is nobody's either.
                if (required) |receipt| for (self.entries[receipt.first..][0..receipt.count]) |before| {
                    if (before.protocol == protocol and before.unsupported) entry.unsupported = true;
                };
                if (!entry.unsupported) {
                    const supported = if (needed) |bytes| try self.pack(scratch, Version, Encoder, protocol, arguments, capacities, bytes) else try self.writeOut(scratch, Version, Encoder, protocol, excluded, arguments, capacities);
                    entry.unsupported = !supported;
                }
                if (entry.unsupported or excluded != null) self.whole = false;
            };
        }
        return .{ .owner = self, .generation = self.generation, .first = first, .count = self.count - first };
    }

    /// Packets of their own, for a protocol's, after whatever was packed for them. Whether the version
    /// encodes them.
    fn writeOut(self: *Broadcast, scratch: *GroupScratch, comptime Version: type, comptime Encoder: type, protocol: usize, excluded: ?network.Handle, arguments: anytype, capacities: []const usize) !bool {
        try self.close(protocol);
        const packets = scratch.packets[0..capacities.len];
        const reserved = try self.owner.reserveGroup(capacities, packets);
        defer for (packets[0..reserved]) |*packet| packet.cancel();
        if (reserved != capacities.len) return error.Backpressured;
        const buffers = scratch.buffers[0..capacities.len];
        const lengths = scratch.lengths[0..capacities.len];
        for (packets, buffers) |packet, *buffer| buffer.* = packet.bytes;
        Encoder.writeGroup(Version, buffers, lengths, arguments) catch |err| {
            if (err == error.UnsupportedEncoding) return false;
            return err;
        };
        self.owner.publication.lockUncancelable(self.owner.io);
        defer self.owner.publication.unlock(self.owner.io);
        const to = self.choose(protocol, excluded);
        if (to.len == 0) return true;
        for (buffers, lengths) |buffer, length| {
            assert(length > 0 and length <= buffer.len);
            try self.owner.append(to, .{ .protocol = Version.protocol_number, .charge = @intCast(self.owner.creditCharge(length)) }, buffer[0..length]);
        }
        return true;
    }

    /// A protocol's recipients who are still there, but one.
    fn choose(self: *Broadcast, protocol: usize, excluded: ?network.Handle) []const network.Handle {
        var count: usize = 0;
        for (self.members(protocol)) |handle| {
            if (excluded) |one| if (one.index == handle.index) continue;
            if (!self.owner.reaches(handle)) continue;
            self.chosen[count] = handle;
            count += 1;
        }
        return self.chosen[0..count];
    }

    /// Room a write of packets of `capacities` takes packed, each after its header, or null when
    /// it does not pack: one that may compress, a protocol whose frame could outgrow the header, or
    /// more than a buffer holds.
    fn packable(self: *const Broadcast, capacities: []const usize) ?usize {
        if (self.owner.config.page_bytes < pack_bytes) return null;
        var needed: usize = 0;
        for (capacities) |capacity| {
            if (self.owner.config.compression_threshold) |threshold| if (capacity >= threshold) return null;
            _ = self.owner.pieceBound(capacity) orelse return null;
            needed += framing.headroom + capacity;
        }
        return if (needed <= pack_bytes) needed else null;
    }

    /// Writes packets for a protocol as pieces of the buffer open for it, or of a new one when that is
    /// full. Whether the version encodes them.
    fn pack(self: *Broadcast, scratch: *GroupScratch, comptime Version: type, comptime Encoder: type, protocol: usize, arguments: anytype, capacities: []const usize, needed: usize) !bool {
        const open = &self.open[protocol];
        if (open.packet) |packet| if (packet.bytes.len - open.length < needed or open.pieces + capacities.len > std.math.maxInt(u16)) try self.close(protocol);
        if (open.packet == null) {
            var packets: [1]service.Service.Packet = undefined;
            if (try self.owner.reserveGroup(&.{pack_bytes}, &packets) == 0) return error.Backpressured;
            open.* = .{ .packet = packets[0] };
        }
        // Each packet written a header past the last, as far apart as it may grow, then each
        // moved down against the one before. A header never reaches the packet it is for.
        const bytes = open.packet.?.bytes;
        const buffers = scratch.buffers[0..capacities.len];
        const lengths = scratch.lengths[0..capacities.len];
        var at = open.length;
        for (capacities, buffers) |capacity, *buffer| {
            buffer.* = bytes[at + framing.headroom ..][0..capacity];
            at += framing.headroom + capacity;
        }
        Encoder.writeGroup(Version, buffers, lengths, arguments) catch |err| {
            if (err == error.UnsupportedEncoding) return false;
            return err;
        };
        var written = open.length;
        var from = open.length;
        for (capacities, lengths) |capacity, length| {
            assert(length > 0 and length <= capacity);
            framing.writePieceLength(bytes[written..][0..framing.headroom], length);
            std.mem.copyForwards(u8, bytes[written + framing.headroom ..][0..length], bytes[from + framing.headroom ..][0..length]);
            written += framing.headroom + length;
            from += framing.headroom + capacity;
            open.bound += self.owner.pieceBound(length).?;
        }
        open.length = written;
        open.pieces += @intCast(capacities.len);
        return true;
    }

    /// Sends what was packed for a protocol.
    fn close(self: *Broadcast, protocol: usize) !void {
        const open = &self.open[protocol];
        var packet = open.packet orelse return;
        defer {
            packet.cancel();
            open.* = .{};
        }
        if (open.pieces == 0) return;
        self.owner.publication.lockUncancelable(self.owner.io);
        defer self.owner.publication.unlock(self.owner.io);
        const to = self.choose(protocol, null);
        if (to.len == 0) return;
        try self.owner.append(to, .{ .protocol = self.owner.config.protocols[protocol].number, .pieces = open.pieces, .charge = @intCast(self.owner.piecesCharge(open.bound)) }, packet.bytes[0..open.length]);
    }

    /// Connection indices address captured generations until the next begin.
    pub fn handleAt(self: *const Broadcast, index: usize) network.Handle {
        assert(self.generations[index] != 0);
        return .{ .index = @intCast(index), .generation = self.generations[index] };
    }

    /// Whom a write went to. The view expires at the next accepted query or deinit.
    pub fn accepted(self: *Broadcast, receipt: Receipt) bit_sets.Set {
        return self.gather(receipt, 0, false);
    }

    /// Whose protocol could not be told of it. The view expires at the next unsupported query or deinit.
    pub fn unsupported(self: *Broadcast, receipt: Receipt) bit_sets.Set {
        return self.gather(receipt, 1, true);
    }

    fn gather(self: *Broadcast, receipt: Receipt, index: usize, wanted: bool) bit_sets.Set {
        assert(receipt.owner == self and receipt.generation == self.generation and receipt.first + receipt.count <= self.count);
        const result = self.results.row(index);
        result.clear();
        for (self.entries[receipt.first..][0..receipt.count]) |entry| {
            if (entry.unsupported != wanted) continue;
            for (self.members(entry.protocol)) |handle| if (entry.excluded != @as(usize, handle.index)) result.insert(handle.index);
        }
        return result.view();
    }

    /// What was packed goes out. Anything else went as it was written.
    pub fn commit(self: *Broadcast) void {
        assert(self.active);
        for (0..self.open.len) |protocol| self.close(protocol) catch |err| {
            if (err != error.Closed) std.log.err("event=broadcast_lost reason={t}", .{err});
            self.whole = false;
        };
    }

    /// Whether every packet since `begin` reached every recipient. When it did, no packet's
    /// `accepted` needs asking: each is everyone.
    pub fn wentWhole(self: *const Broadcast) bool {
        return self.whole;
    }
};
