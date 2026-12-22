//! Block changes as vanilla sends them, on the tick: ChunkHolder.broadcastChanges at step 8 sends what
//! changed since the last time, a section's together and read as it is then, to every player who holds
//! the section. One block goes as a block update, more as a section update. A player sees what the
//! packets of its own step 0 changed in the same tick, and its predictions are acknowledged after.
//!
//! It sends at its turn, which follows the packets players sent, and again as the tick ends, while
//! every column changed is still in memory: what that sends is what vanilla's next step 8 would. A
//! section hidden from a player is not sent: its column is sent again once the player may see it.
//! Edits to columns not in memory are told by block synchronization, from the store.

const std = @import("std");
const chunks = @import("chunks");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const wire_1_21_5 = @import("wire_1_21_5");
const world_blocks_module = @import("world_blocks");
const Players = @import("players").players.Players;
const Streaming = @import("streaming.zig").Streaming;
const block_sync = @import("block_sync.zig");
const block_entity_data = @import("block_entity_data.zig");

const assert = std.debug.assert;
const WorldBlocks = world_blocks_module.WorldBlocks;

pub const BlockChanges = struct {
    pub const id = "lightning_rod:block_changes";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        world_blocks: *WorldBlocks,
        streaming: *Streaming,
        players: *Players,
        sessions: *sessions.Service,
        packets: *packets.Packets,
    };

    const Acknowledgment = struct { generation: u32 = 0, life: u32 = 0, sequence: i32 = -1 };

    deps: Dependencies,
    cursor: world_blocks_module.Cursor,
    pending: Pending,
    /// Records sent, and section updates among the packets, each packet once whoever it went to.
    blocks: u64 = 0,
    sections: u64 = 0,
    acknowledgments: []Acknowledgment,
    targets: []sessions.Service.Target,
    delivered: []sessions.Service.Delivery,
    /// Who of the targets uses one release, for block entity data whose type each numbers its own way.
    release_targets: []sessions.Service.Target,
    data: ?block_entity_data.Reader,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*BlockChanges {
        const self = try allocator.create(BlockChanges);
        const slots = deps.players.records.len;
        self.* = .{
            .deps = deps,
            .cursor = deps.world_blocks.changes.now(),
            .pending = .{ .changed = try allocator.create([Pending.sections_max]Pending.Changed) },
            .acknowledgments = try allocator.alloc(Acknowledgment, slots),
            .targets = try allocator.alloc(sessions.Service.Target, slots),
            .delivered = try allocator.alloc(sessions.Service.Delivery, slots),
            .release_targets = try allocator.alloc(sessions.Service.Target, slots),
            .data = try .init(allocator, deps.world_blocks.deps.blocks),
        };
        @memset(self.acknowledgments, .{});
        return self;
    }

    /// After the packets players sent: what they changed goes in this tick, as vanilla's step 8,
    /// and goes out now rather than after the tick, as vanilla sends it while handling them.
    pub fn tick(self: *BlockChanges) !void {
        try self.send();
        self.deps.sessions.publishEarly();
    }

    /// The tick's end: what changed since, then the acknowledgements, as vanilla's step 15 sends them.
    pub fn finish(self: *BlockChanges) !void {
        try self.send();
        for (self.deps.players.activeSlots()) |slot| {
            const wanted = &self.acknowledgments[slot];
            if (wanted.sequence < 0) continue;
            defer wanted.sequence = -1;
            const player = self.deps.players.records[slot];
            const handle = player.handle orelse continue;
            if (handle.generation != wanted.generation or player.life != wanted.life) continue;
            self.deps.packets.sendPacket(writeAcknowledgment, player.protocol, handle, .{wanted.sequence}, 16) catch |err| switch (err) {
                error.Closed => continue,
                else => return err,
            };
        }
    }

    /// A player's predictions up to `sequence` are settled, once the tick's changes are sent.
    pub fn acknowledge(self: *BlockChanges, player: *const Players.Player, sequence: i32) void {
        if (sequence < 0) return;
        const handle = player.handle orelse return;
        const wanted = &self.acknowledgments[handle.index];
        if (wanted.generation != handle.generation or wanted.life != player.life) wanted.* = .{ .generation = handle.generation, .life = player.life };
        wanted.sequence = @max(wanted.sequence, sequence);
    }

    /// A block a client may have predicted wrongly is sent as it is, changed or not.
    pub fn correct(self: *BlockChanges, world: u32, position: chunks.Position) !void {
        try self.mark(chunks.sectionAt(world, position), chunks.localIndex(position));
    }

    pub const Now = struct { player: *const Players.Player, position: chunks.Position };

    /// ServerPlayer.openTextEdit's ClientboundBlockUpdatePacket: each player is sent a block of
    /// their world as it is, now, ahead of what opens on it.
    pub fn sendNow(self: *BlockChanges, sends: []const Now) !void {
        for (sends) |send_now| {
            const handle = send_now.player.handle orelse continue;
            const state = (try self.deps.world_blocks.read(1, send_now.player.world, .{send_now.position}))[0];
            self.deps.packets.sendPacket(writeBlock, send_now.player.protocol, handle, .{ send_now.position, state }, 32) catch |err| switch (err) {
                error.Closed => continue,
                else => return err,
            };
        }
    }

    fn mark(self: *BlockChanges, section: chunks.Section, cell: u12) !void {
        const changed = try self.entry(section);
        changed.mask[cell / 64] |= @as(u64, 1) << @intCast(cell % 64);
    }

    /// The section's entry, after sending all there are if there is no room for it.
    fn entry(self: *BlockChanges, section: chunks.Section) !*Pending.Changed {
        if (self.pending.entry(section)) |found| return found;
        try self.flush();
        return self.pending.entry(section).?;
    }

    /// Everything changed since the last time, and what it exposes, to those who see it.
    pub fn send(self: *BlockChanges) !void {
        while (true) {
            const changes = self.deps.world_blocks.changes.next(&self.cursor);
            if (changes.len == 0) break;
            for (changes) |change| {
                // A set that does not update clients is sent by nothing here.
                if (!change.clients) continue;
                const position = change.position();
                const section = chunks.sectionAt(change.world, position);
                try self.mark(section, chunks.localIndex(position));
                // A block opened may show its neighbours, which clients hold as hull filler: their
                // true states go too.
                var mask: [64]u64 = @splat(0);
                var others: [6]block_sync.Exposed = undefined;
                block_sync.exposure(section, &.{.{ .index = chunks.localIndex(position), .state = change.new }}, &mask, &others);
                try self.addMask(section, &mask);
                for (&others) |*other| if (other.used) try self.addMask(other.section, &other.mask);
            }
        }
        try self.flush();
    }

    fn addMask(self: *BlockChanges, section: chunks.Section, mask: *const [64]u64) !void {
        const changed = try self.entry(section);
        for (&changed.mask, mask) |*into, bits| into.* |= bits;
    }

    fn flush(self: *BlockChanges) !void {
        const changed = self.pending.take();
        if (changed.len == 0) return;
        const visibility = self.deps.streaming.snapshotVisibility();
        for (changed) |*entry_changed| {
            const section = entry_changed.section;
            const mask = &entry_changed.mask;
            var count: usize = 0;
            var first: u12 = 0;
            for (mask, 0..) |bits, index| {
                if (count == 0 and bits != 0) first = @intCast(index * 64 + @ctz(bits));
                count += @popCount(bits);
            }
            assert(count > 0);
            // Only what is in memory is read here: the rest is told from the store.
            const place = self.deps.world_blocks.place(section.world, section.x, section.y, section.z) orelse continue;
            const view = self.deps.world_blocks.view(place);
            var target_count: usize = 0;
            for (self.deps.players.activeSlots()) |slot| {
                const player = &self.deps.players.records[slot];
                const handle = player.handle orelse continue;
                if (!visibility.sectionVisible(slot, player, section)) continue;
                self.targets[target_count] = .{ .handle = handle, .protocol = player.protocol };
                target_count += 1;
            }
            if (target_count == 0) continue;
            const targets = self.targets[0..target_count];
            const delivered = self.delivered[0..target_count];
            self.blocks += count;
            if (count == 1) {
                const position: chunks.Position = .{ .x = section.x * 16 + @as(i32, first % 16), .y = section.y * 16 + @as(i32, first / 256), .z = section.z * 16 + @as(i32, first / 16 % 16) };
                try self.deps.packets.fanout(writeBlock, targets, .{ position, view.get(first) }, 32, delivered);
            } else {
                self.sections += 1;
                try self.deps.packets.fanout(writeSection, targets, .{ section, view, mask }, 16 + 4096 * 4, delivered);
            }
            try self.sendData(section, view, mask, targets);
        }
    }

    /// After a section's update, what clients are sent of the block entities among the blocks sent,
    /// each its own packet, in their order: ChunkHolder.broadcastBlockEntityIfNeeded.
    fn sendData(self: *BlockChanges, section: chunks.Section, view: world_blocks_module.world_blocks.View, mask: *const [64]u64, targets: []const sessions.Service.Target) !void {
        const data = if (self.data) |*reader| reader else return;
        data.begin(section.world);
        for (mask, 0..) |word, index| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const cell: u12 = @intCast(index * 64 + @ctz(bits));
                const state = view.get(cell);
                if (!data.carries(state)) continue;
                data.add(.{ .x = section.x * 16 + @as(i32, cell % 16), .y = section.y * 16 + @as(i32, cell / 256), .z = section.z * 16 + @as(i32, cell / 16 % 16) }, state);
                if (data.full()) try self.drainData(data, targets);
            }
        }
        try self.drainData(data, targets);
    }

    fn drainData(self: *BlockChanges, data: *block_entity_data.Reader, targets: []const sessions.Service.Target) !void {
        while (try data.next(self.deps.world_blocks.deps.chunks)) |found| try self.sendOneData(found, targets);
    }

    /// One block entity's data to every target, a release's targets together: each numbers the
    /// block entity types its own way.
    fn sendOneData(self: *BlockChanges, data_entry: block_entity_data.Reader.Entry, targets: []const sessions.Service.Target) !void {
        for (targets, 0..) |target, index| {
            const first = for (targets[0..index]) |earlier| {
                if (earlier.protocol == target.protocol) break false;
            } else true;
            if (!first) continue;
            var count: usize = 0;
            for (targets[index..]) |other| if (other.protocol == target.protocol) {
                self.release_targets[count] = other;
                count += 1;
            };
            const definition = try self.deps.packets.definition(target.protocol);
            // A release with no such type, as 26.2 has none for beds, keeps no block entity there.
            const kind = definition.registryId("minecraft:block_entity_type", data_entry.name) catch continue;
            try self.deps.packets.fanout(writeData, self.release_targets[0..count], .{ data_entry.position, kind, data_entry.tag }, 32 + data_entry.tag.len, self.delivered[0..count]);
        }
    }

    fn writeData(packet: wire_1_21_5.play.toClient.packet_block_entity_data.Writer, _: packets.Registry, position: chunks.Position, kind: i32, tag: []const u8) ![]u8 {
        return (try (try (try packet.pos(.{ .x = position.x, .y = @intCast(position.y), .z = position.z })).type(kind)).tag(tag)).finish();
    }

    fn writeBlock(packet: wire_1_21_5.play.toClient.packet_block_update.Writer, registry: packets.Registry, position: chunks.Position, state: u16) ![]u8 {
        const mapped = registry.blockState(@intCast(state)) catch return error.UnsupportedBlock;
        return (try (try packet.pos(.{ .x = position.x, .y = @intCast(position.y), .z = position.z })).blockState(@intCast(mapped))).finish();
    }

    fn writeSection(packet: wire_1_21_5.play.toClient.packet_section_blocks_update.Writer, registry: packets.Registry, section: chunks.Section, view: world_blocks_module.world_blocks.View, mask: *const [64]u64) ![]u8 {
        var count: u32 = 0;
        for (mask) |bits| count += @popCount(bits);
        const positioned = try packet.sectionPos(.{ .x = @intCast(section.x), .z = @intCast(section.z), .y = @intCast(section.y) });
        var records = try positioned.positions(count);
        for (mask, 0..) |word, index| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const at: u12 = @intCast(index * 64 + @ctz(bits));
                const local: u12 = ((at & 15) << 8) | (((at >> 4) & 15) << 4) | (at >> 8);
                const mapped = registry.blockState(@intCast(view.get(at))) catch return error.UnsupportedBlock;
                const record = (@as(u64, @intCast(mapped)) << 12) | local;
                if (record > std.math.maxInt(i32)) return error.UnsupportedBlock;
                records = try records.element(@intCast(record));
            }
        }
        return (try records.finish()).finish();
    }

    fn writeAcknowledgment(packet: wire_1_21_5.play.toClient.packet_block_changed_ack.Writer, sequence: i32) ![]u8 {
        return (try packet.sequence(sequence)).finish();
    }
};

/// Sections changed and which of their blocks, as vanilla keeps them per chunk holder, in order by
/// column and then height.
const Pending = struct {
    /// A tick's changed sections are mostly fewer: more are sent in turns.
    const sections_max = 256;
    const Changed = struct { section: chunks.Section, mask: [64]u64 };

    changed: *[sections_max]Changed,
    count: usize = 0,
    /// The entry used last, which the next change is mostly in.
    last: usize = 0,

    /// The section's entry, made empty where it goes in order, or null when there is no room.
    fn entry(self: *Pending, section: chunks.Section) ?*Changed {
        if (self.last < self.count and std.meta.eql(self.changed[self.last].section, section)) return &self.changed[self.last];
        const at = std.sort.lowerBound(Changed, self.changed[0..self.count], section, order);
        if (at < self.count and std.meta.eql(self.changed[at].section, section)) {
            self.last = at;
            return &self.changed[at];
        }
        if (self.count == sections_max) return null;
        std.mem.copyBackwards(Changed, self.changed[at + 1 .. self.count + 1], self.changed[at..self.count]);
        self.changed[at] = .{ .section = section, .mask = @splat(0) };
        self.count += 1;
        self.last = at;
        return &self.changed[at];
    }

    /// Every entry, in order, valid until the next is made.
    fn take(self: *Pending) []Changed {
        defer {
            self.count = 0;
            self.last = 0;
        }
        return self.changed[0..self.count];
    }

    fn order(section: chunks.Section, changed: Changed) std.math.Order {
        const other = changed.section;
        return std.math.order(section.world, other.world).differ() orelse std.math.order(section.x, other.x).differ() orelse
            std.math.order(section.z, other.z).differ() orelse std.math.order(section.y, other.y);
    }
};

test "changed sections are kept once each, in order, their blocks together, until there is no room" {
    var storage: [Pending.sections_max]Pending.Changed = undefined;
    var pending: Pending = .{ .changed = &storage };
    // Fixed seeds, so the test fails the same way every run or never.
    for ([_]u64{ 1, 2, 3, 4 }) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        // A model: every block marked, by section.
        var model: [4 * 4 * 4][64]u64 = @splat(@splat(0));
        for (0..5000) |_| {
            const x = random.intRangeAtMost(i32, -2, 1);
            const y = random.intRangeAtMost(i32, -2, 1);
            const z = random.intRangeAtMost(i32, -2, 1);
            const cell = random.int(u12);
            const changed = pending.entry(.{ .world = 0, .x = x, .y = y, .z = z }).?;
            changed.mask[cell / 64] |= @as(u64, 1) << @intCast(cell % 64);
            const index: usize = @intCast((x + 2) * 16 + (z + 2) * 4 + (y + 2));
            model[index][cell / 64] |= @as(u64, 1) << @intCast(cell % 64);
        }
        const taken = pending.take();
        try std.testing.expectEqual(@as(usize, 64), taken.len);
        for (taken, 0..) |changed, index| {
            if (index > 0) try std.testing.expectEqual(std.math.Order.lt, Pending.order(taken[index - 1].section, changed));
            const at: usize = @intCast((changed.section.x + 2) * 16 + (changed.section.z + 2) * 4 + (changed.section.y + 2));
            try std.testing.expectEqualSlices(u64, &model[at], &changed.mask);
        }
        try std.testing.expectEqual(@as(usize, 0), pending.take().len);
    }
    // Full, a section already there is still found, and a new one has no room.
    for (0..Pending.sections_max) |index| _ = pending.entry(.{ .world = 1, .x = @intCast(index), .y = 0, .z = 0 }).?;
    try std.testing.expect(pending.entry(.{ .world = 1, .x = 7, .y = 0, .z = 0 }) != null);
    try std.testing.expect(pending.entry(.{ .world = 1, .x = -1, .y = 0, .z = 0 }) == null);
    try std.testing.expectEqual(@as(usize, Pending.sections_max), pending.take().len);
}
