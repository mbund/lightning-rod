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

const parcel = sessions.parcel;
const Reserved = lightning_rod.system.Reserved;

pub const Stitcher = struct {
    encoding: *chunk_encoding.Workspace,
    packets: *packets.Packets,
    frames: chunks.Light.Workspace,
    /// The frame last read, shared by the chunks made of it one after another.
    last: ?struct { span: parcel.Span, view: chunks.Light.View } = null,
    /// Where what lies over several pages is gathered.
    frame_bytes: []u8,
    entity_bytes: []u8,

    pub fn init(allocator: std.mem.Allocator, frontend: *packets.Packets, page_bytes: usize, protocols: []const sessions.Protocol, blocks: *const BlockProperties) !Stitcher {
        return .{
            .encoding = try .init(allocator, page_bytes, protocols, blocks),
            .packets = frontend,
            .frames = try .init(allocator),
            .frame_bytes = try Reserved(u8).places(allocator, chunks.Light.maximum_bytes),
            .entity_bytes = try Reserved(u8).places(allocator, chunk_encoding.BlockEntityData.bytes_max),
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

    fn stitch(context: *anyopaque, _: *const parcel.Blocks, frames: *const parcel.Blocks, chunk: *const parcel.Chunk, output: []u8) anyerror!parcel.Stitched {
        const self: *Stitcher = @ptrCast(@alignCast(context));
        if (self.last == null or !std.meta.eql(self.last.?.span, chunk.frame)) {
            self.last = null;
            const read = try self.frames.decode(frames.whole(chunk.frame, self.frame_bytes));
            self.last = .{ .span = chunk.frame, .view = read };
        }
        const view = &self.last.?.view;
        const count: usize = view.header.count;
        const neighbors: chunk_encoding.BiomeNeighborhood = .{ .source = .{ .baked = view }, .count = count, .disclosed = chunk.biome_neighbors };
        var sent = lighting.Lighting.frameData(view);
        sent.disclosure = chunk.light.disclosure;
        sent.selection = chunk.light.selection;
        sent.retained = chunk.light.retained;
        sent.implied = chunk.light.implied;
        const prepared = try self.encoding.prepareDelivery(.{
            .world = chunk.world,
            .x = chunk.x,
            .z = chunk.z,
            .sections = .{ .baked = .{ .view = view } },
            .biome = chunk.biome,
            .minimum_section = view.header.minimum,
            .workspace = self.encoding,
            .light = sent,
            .disclosure = chunk.disclosure,
            .biome_disclosure = chunk.biome_disclosure,
            .biome_neighbors = if (chunk.whole_biomes) null else &neighbors,
            .frontier = chunk.frontier,
            .entities = if (chunk.entities.length == 0) &.{} else frames.whole(chunk.entities, self.entity_bytes),
        });
        if (prepared.maximumSize() > output.len) return error.ColumnExceedsPacket;
        return prepared.writePacket(self.packets, chunk.protocol, output, try self.packets.definition(chunk.protocol));
    }
};
