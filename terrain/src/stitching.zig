//! Makes the packet of a chunk a parcel holds, for the network: from the column's frame, whose
//! compressed pieces go in as they are, and what the parcel says of who it is for. It reads nothing
//! else, so each share of the connections has one of its own and none waits for another.

const std = @import("std");
const chunks = @import("chunks");
const sessions = @import("sessions");
const packets = @import("minecraft_packets");
const lightning_rod = @import("lightning_rod");
const lighting = @import("lighting.zig");
const chunk_encoding = @import("chunk_encoding.zig");
const BlockProperties = @import("block_properties").BlockProperties;

const assert = std.debug.assert;
const parcel = sessions.parcel;
const Reserved = lightning_rod.system.Reserved;

/// The most true sections of a column take: each its length, and its bytes or the one state it is of.
pub fn truthBytes(sections: usize) usize {
    return sections * (4 + chunks.Prepared.maximum_bytes);
}

pub const Stitcher = struct {
    encoding: *chunk_encoding.Workspace,
    packets: *packets.Packets,
    frames: chunks.Light.Workspace,
    /// The frame last read, shared by the chunks made of it one after another.
    last: ?struct { span: parcel.Span, view: chunks.Light.View } = null,
    view: chunks.Light.View = undefined,
    /// Where what lies over several pages is gathered.
    frame_bytes: []u8,
    truth_bytes: []u8,
    entity_bytes: []u8,

    pub fn init(allocator: std.mem.Allocator, frontend: *packets.Packets, page_bytes: usize, protocols: []const sessions.Protocol, blocks: *const BlockProperties) !Stitcher {
        return .{
            .encoding = try .init(allocator, page_bytes, protocols, blocks),
            .packets = frontend,
            .frames = try .init(allocator),
            .frame_bytes = try Reserved(u8).places(allocator, chunks.Light.maximum_bytes),
            .truth_bytes = try Reserved(u8).places(allocator, truthBytes(chunks.Light.maximum_sections)),
            .entity_bytes = try Reserved(u8).places(allocator, sessions.packet_bytes_max + 4 * (1 + chunks.Light.maximum_sections * 4096)),
        };
    }

    pub fn interface(self: *Stitcher) parcel.Stitcher {
        return .{ .context = self, .calls = &.{ .begin = begin, .stitch = stitch } };
    }

    /// Another parcel: its pages may be those of one that went.
    fn begin(context: *anyopaque) void {
        const self: *Stitcher = @ptrCast(@alignCast(context));
        self.last = null;
    }

    fn stitch(context: *anyopaque, blocks: *const parcel.Blocks, chunk: *const parcel.Chunk, output: []u8) anyerror!parcel.Stitched {
        const self: *Stitcher = @ptrCast(@alignCast(context));
        if (self.last == null or !std.meta.eql(self.last.?.span, chunk.frame)) {
            self.last = null;
            const view = try self.frames.decode(blocks.whole(chunk.frame, self.frame_bytes));
            self.last = .{ .span = chunk.frame, .view = view };
        }
        self.view = self.last.?.view;
        const light = lighting.Lighting.frameData(&self.view);
        if (chunk.truth != 0) try applyTruths(&self.view, chunk.truth, blocks.whole(chunk.truths, self.truth_bytes));
        const count: usize = self.view.header.count;
        const neighbors: chunk_encoding.BiomeNeighborhood = .{ .source = .{ .baked = &self.view }, .count = count, .disclosed = chunk.biome_neighbors };
        var sent = light;
        sent.disclosure = chunk.light.disclosure;
        sent.selection = chunk.light.selection;
        sent.retained = chunk.light.retained;
        sent.implied = chunk.light.implied;
        const prepared = try self.encoding.prepareDelivery(.{
            .world = chunk.world,
            .x = chunk.x,
            .z = chunk.z,
            .sections = .{ .baked = .{ .view = &self.view } },
            .biome = chunk.biome,
            .minimum_section = self.view.header.minimum,
            .workspace = self.encoding,
            .light = sent,
            .disclosure = chunk.disclosure,
            .biome_disclosure = chunk.biome_disclosure,
            .biome_neighbors = if (chunk.whole_biomes) null else &neighbors,
            .frontier = chunk.frontier,
            .entities = if (chunk.entities.length == 0) &.{} else blocks.whole(chunk.entities, self.entity_bytes),
        });
        if (prepared.maximumSize() > output.len) return error.ColumnExceedsPacket;
        return prepared.writePacket(self.packets, chunk.protocol, output, try self.packets.definition(chunk.protocol));
    }
};

/// Puts the sections of `truth` in a frame's place of theirs, from where `writeTruth` wrote them.
pub fn applyTruths(view: *chunks.Light.View, truth: u32, bytes: []const u8) !void {
    var rest = bytes;
    var bits = truth;
    while (bits != 0) : (bits &= bits - 1) {
        const index: u5 = @intCast(@ctz(bits));
        const bit = @as(u32, 1) << index;
        const length = std.mem.readInt(u32, rest[0..4], .little);
        rest = rest[4..];
        if (length == 0) {
            view.header.uniform |= bit;
            view.header.states[index] = std.mem.readInt(u16, rest[0..2], .little);
            view.terrain[index] = null;
            rest = rest[2..];
        } else {
            view.header.uniform &= ~bit;
            view.terrain[index] = try chunks.Prepared.Section.validate(rest[0..length]);
            rest = rest[length..];
        }
    }
    assert(rest.len == 0);
}

/// Writes a true section after those before it, and how much it took.
pub fn writeTruth(output: []u8, section: chunks.Prepared.Baker.Result) usize {
    switch (section) {
        .uniform => |state| {
            std.mem.writeInt(u32, output[0..4], 0, .little);
            std.mem.writeInt(u16, output[4..6], state, .little);
            return 6;
        },
        .section => |bytes| {
            std.mem.writeInt(u32, output[0..4], @intCast(bytes.len), .little);
            // Baked where it goes, past its length, it is there already.
            if (bytes.ptr != output[4..].ptr) @memcpy(output[4..][0..bytes.len], bytes);
            return 4 + bytes.len;
        },
    }
}
