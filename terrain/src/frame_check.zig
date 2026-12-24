//! Whether two frames are of the same blocks and light, byte for byte. A frame repaired on its way
//! must be the one made whole of the blocks as they are. Only the revisions and the metadata may
//! differ: they say what the store holds, which a frame repaired from memory does not know.
//! For tests and fuzzers.

const std = @import("std");
const chunks = @import("chunks");

const Light = chunks.Light;
const fields_bytes = Light.header_bytes - Light.prefix_bytes;

/// The first part of a frame another has otherwise.
pub const Part = union(enum) {
    header,
    biomes,
    /// By section.
    blocks: usize,
    heightmap,
    light: struct { layer: usize, section: usize },
    /// Every part is alike, and the bytes that hold them are not.
    layout,
};

/// What differs first between two frames, if anything does.
pub fn difference(first: []const u8, second: []const u8, readers: *[2]Light.Workspace) !?Part {
    const a = try readers[0].decode(first);
    const b = try readers[1].decode(second);
    // The rules, the height, the flags. Then the coverage and what follows the revisions but for the
    // bound, which is of the blocks.
    if (!std.mem.eql(u8, first[0..42], second[0..42])) return .header;
    const fields = [2][]const u8{ first[metadataEnd(&a)..][0..fields_bytes], second[metadataEnd(&b)..][0..fields_bytes] };
    if (!std.mem.eql(u8, fields[0][0..4], fields[1][0..4])) return .header;
    if (!std.mem.eql(u8, fields[0][76..112], fields[1][76..112])) return .biomes;
    if (!std.mem.eql(u8, first[metadataEnd(&a) + fields_bytes .. a.terrain_offset], second[metadataEnd(&b) + fields_bytes .. b.terrain_offset])) return .biomes;
    for (0..a.header.count) |section| {
        const bit = @as(u32, 1) << @intCast(section);
        if ((a.header.uniform ^ b.header.uniform) & bit != 0 or a.header.states[section] != b.header.states[section]) return .{ .blocks = section };
        const held = a.terrain[section] orelse {
            if (b.terrain[section] != null) return .{ .blocks = section };
            continue;
        };
        const other = b.terrain[section] orelse return .{ .blocks = section };
        if (!std.mem.eql(u8, held.bytes, other.bytes)) return .{ .blocks = section };
    }
    if ((a.heightmap == null) != (b.heightmap == null)) return .heightmap;
    if (a.heightmap) |held| {
        const other = b.heightmap.?;
        if (held.sections != other.sections or held.packet.checksum != other.packet.checksum or !std.mem.eql(u8, held.packet.bytes, other.packet.bytes)) return .heightmap;
    }
    for (0..2) |layer| for (0..@as(usize, a.header.count) + 2) |section| {
        const held = a.layer(layer, section);
        const other = b.layer(layer, section);
        const same = switch (held) {
            .uniform => |level| other == .uniform and other.uniform == level,
            .dense => unreachable, // A frame read holds none.
            .encoded => |encoded| other == .encoded and encoded.fragment.checksum == other.encoded.fragment.checksum and std.mem.eql(u8, encoded.fragment.bytes, other.encoded.fragment.bytes),
        };
        if (!same) return .{ .light = .{ .layer = layer, .section = section } };
    };
    // The bound a packet is sized by, and whatever else no part above holds.
    if (!std.mem.eql(u8, fields[0][112..], fields[1][112..]) or !std.mem.eql(u8, first[a.terrain_offset..], second[b.terrain_offset..])) return .layout;
    return null;
}

fn metadataEnd(view: *const Light.View) usize {
    return Light.prefix_bytes + if (view.metadata) |metadata| 32 + metadata.bytes.len else @as(usize, 0);
}
