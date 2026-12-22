const std = @import("std");
const nbt = @import("nbt");
const tests = @import("test.zig");
pub const section_bytes = 8193;

const maximum_chunk_bytes = 8 * 1024 * 1024;
pub const Property = struct { name: []const u8, value: []const u8 };

pub fn stateKey(allocator: std.mem.Allocator, name: []const u8, properties: []Property) ![]const u8 {
    // A handful, and the order a stable sort gives, without its buffer.
    std.sort.insertion(Property, properties, {}, struct {
        fn less(_: void, a: Property, b: Property) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    var key: std.Io.Writer.Allocating = .init(allocator);
    errdefer key.deinit();
    try key.writer.writeAll(name);
    try key.writer.writeByte(0);
    for (properties) |property| {
        try key.writer.writeAll(property.name);
        try key.writer.writeByte('=');
        try key.writer.writeAll(property.value);
        try key.writer.writeByte(0);
    }
    return key.toOwnedSlice();
}

/// Blocks later releases renamed, by the name the game data knows them by.
const renames = [_][2][]const u8{
    // 1.21.9 named chains after their metal when copper ones came.
    .{ "minecraft:iron_chain", "minecraft:chain" },
};

fn renamed(name: []const u8) []const u8 {
    for (renames) |pair| if (std.mem.eql(u8, name, pair[0])) return pair[1];
    return name;
}

pub fn paletteKey(allocator: std.mem.Allocator, doc: nbt.Document, entry: nbt.Node) ![]const u8 {
    // Since 26.3 a block's default state is saved as its name alone, which the registry knows
    // its default state by: a string in a palette of only such states, and in a list mixed with
    // compounds, a compound holding it under the empty name, as lists of mixed tags are saved
    // since 1.21.5.
    var none: [0]Property = .{};
    if (entry.tag == .string) return stateKey(allocator, renamed(try entry.string()), &none);
    _ = try entry.expectTag(.compound);
    if (entry.childNamed(doc.nodes, "")) |wrapped| {
        if (entry.child_count != 1) return error.InvalidBlockName;
        return stateKey(allocator, renamed(try wrapped.string()), &none);
    }
    const legacy_name = entry.childNamed(doc.nodes, "Name");
    const modern_name = entry.childNamed(doc.nodes, "id");
    if (legacy_name != null and modern_name != null) return error.AmbiguousBlockName;
    const name_field = if (modern_name) |value| value else legacy_name orelse return error.MissingBlockName;
    const name = renamed(try name_field.string());
    const legacy_properties = entry.childNamed(doc.nodes, "Properties");
    const modern_properties = entry.childNamed(doc.nodes, "properties");
    if (legacy_properties != null and modern_properties != null) return error.AmbiguousBlockProperties;
    var properties: [64]Property = undefined;
    var count: usize = 0;
    const properties_field = if (modern_properties != null) modern_properties else legacy_properties;
    if (properties_field) |object| {
        _ = try object.expectTag(.compound);
        var fields = object.childIterator(doc.nodes);
        while (fields.next()) |property| {
            if (count == properties.len) return error.TooManyProperties;
            properties[count] = .{ .name = property.name, .value = try property.string() };
            count += 1;
        }
    }
    return stateKey(allocator, name, properties[0..count]);
}

pub const Registry = struct {
    states: std.StringHashMap(u16),
    hash: [64]u8,
    /// Where states of blocks the game data does not know are counted as they are read as air,
    /// or null to refuse them. A later release's blocks are, in a world saved by it.
    unknown: ?*std.atomic.Value(u64) = null,

    /// The states by their names, in id order, and each block's default state, which its name
    /// alone names too.
    pub fn init(allocator: std.mem.Allocator, names: []const []const u8, default_states: []const u16) !Registry {
        if (names.len > 65536) return error.StateIdTooLarge;
        var result: Registry = .{ .states = std.StringHashMap(u16).init(allocator), .hash = @splat(0) };
        errdefer result.deinit();
        var digest = std.crypto.hash.sha2.Sha256.init(.{});
        for (names, 0..) |name, id| {
            digest.update(name);
            digest.update(&.{0});
            const start = std.mem.indexOfScalar(u8, name, '[') orelse name.len;
            var properties: [64]Property = undefined;
            var count: usize = 0;
            if (start != name.len) {
                if (!std.mem.endsWith(u8, name, "]")) return error.InvalidBlockState;
                var fields = std.mem.splitScalar(u8, name[start + 1 .. name.len - 1], ',');
                while (fields.next()) |field| {
                    if (count == properties.len) return error.TooManyProperties;
                    const equal = std.mem.indexOfScalar(u8, field, '=') orelse return error.InvalidBlockState;
                    properties[count] = .{ .name = field[0..equal], .value = field[equal + 1 ..] };
                    count += 1;
                }
            }
            const key = try stateKey(allocator, name[0..start], properties[0..count]);
            errdefer allocator.free(key);
            const entry = try result.states.getOrPut(key);
            if (entry.found_existing) return error.DuplicateState;
            entry.value_ptr.* = @intCast(id);
        }
        var none: [0]Property = .{};
        for (default_states) |id| {
            if (id >= names.len) return error.InvalidBlockState;
            const name = names[id];
            const key = try stateKey(allocator, name[0 .. std.mem.indexOfScalar(u8, name, '[') orelse name.len], &none);
            const entry = result.states.getOrPut(key) catch |err| {
                allocator.free(key);
                return err;
            };
            // A block without properties has its one state by that name already.
            if (entry.found_existing) {
                allocator.free(key);
                if (entry.value_ptr.* != id) return error.DuplicateState;
                continue;
            }
            entry.value_ptr.* = id;
        }
        var hash: [32]u8 = undefined;
        digest.final(&hash);
        result.hash = std.fmt.bytesToHex(hash, .lower);
        return result;
    }

    pub fn deinit(self: *Registry) void {
        var keys = self.states.keyIterator();
        while (keys.next()) |key| self.states.allocator.free(key.*);
        self.states.deinit();
        self.* = undefined;
    }
};

pub const Reader = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    region: []const u8,
    nodes: []nbt.Node,
    bytes: []u8,
    version: ?i32,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, world: []const u8, version: i32) !Reader {
        var region = try std.fs.path.join(allocator, &.{ world, "dimensions/minecraft/overworld/region" });
        defer allocator.free(region);
        std.Io.Dir.cwd().access(io, region, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                const fallback = try std.fs.path.join(allocator, &.{ world, "region" });
                allocator.free(region);
                region = fallback;
            },
            else => return err,
        };
        return initRegion(allocator, io, region, version);
    }

    pub fn initRegion(allocator: std.mem.Allocator, io: std.Io, region: []const u8, version: ?i32) !Reader {
        const path = try allocator.dupe(u8, region);
        errdefer allocator.free(path);
        const nodes = try allocator.alloc(nbt.Node, 131072);
        errdefer allocator.free(nodes);
        const bytes = try allocator.alloc(u8, maximum_chunk_bytes);
        return .{ .allocator = allocator, .io = io, .region = path, .nodes = nodes, .bytes = bytes, .version = version };
    }

    pub fn deinit(self: *Reader) void {
        self.allocator.free(self.region);
        self.allocator.free(self.nodes);
        self.allocator.free(self.bytes);
        self.* = undefined;
    }

    pub fn read(self: *Reader, x: i32, z: i32) !nbt.Document {
        var name: [1024]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "{s}/r.{d}.{d}.mca", .{ self.region, @divFloor(x, 32), @divFloor(z, 32) });
        const file = try std.Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);
        var location_bytes: [4]u8 = undefined;
        const index: u64 = @intCast(@mod(x, 32) + @mod(z, 32) * 32);
        if (try file.readPositionalAll(self.io, &location_bytes, index * 4) != 4) return error.TruncatedRegion;
        const location = std.mem.readInt(u32, &location_bytes, .big);
        if (location == 0) return error.ChunkNotGenerated;
        const offset = @as(u64, location >> 8) * 4096;
        if (offset < 8192 or location & 255 == 0) return error.InvalidRegionLocation;
        var header: [5]u8 = undefined;
        if (try file.readPositionalAll(self.io, &header, offset) != 5) return error.TruncatedRegion;
        const size = std.mem.readInt(u32, header[0..4], .big);
        var compressed: []u8 = undefined;
        if (header[4] & 128 != 0) {
            const external = try std.fmt.bufPrint(&name, "{s}/c.{d}.{d}.mcc", .{ self.region, x, z });
            compressed = try readFile(self.allocator, self.io, external, maximum_chunk_bytes);
        } else {
            if (size < 1 or size > (location & 255) * 4096 -| 4) return error.InvalidRegionLength;
            if (offset + 4 + size > (try file.stat(self.io)).size) return error.TruncatedRegion;
            compressed = try self.allocator.alloc(u8, size - 1);
            errdefer self.allocator.free(compressed);
            if (try file.readPositionalAll(self.io, compressed, offset + 5) != compressed.len) return error.TruncatedRegion;
        }
        defer self.allocator.free(compressed);
        var input: std.Io.Reader = .fixed(compressed);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var output: std.Io.Writer = .fixed(self.bytes);
        const kind = header[4] & 127;
        if (kind == 3) {
            try output.writeAll(compressed);
        } else {
            if (kind != 1 and kind != 2) return error.UnsupportedRegionCompression;
            var inflater = std.compress.flate.Decompress.init(&input, if (kind == 1) .gzip else .zlib, &window);
            _ = try inflater.reader.streamRemaining(&output);
            if (kind == 2 and std.hash.Adler32.hash(output.buffered()) != inflater.container_metadata.zlib.adler) return error.RegionChecksum;
            if (kind == 1 and (std.hash.Crc32.hash(output.buffered()) != inflater.container_metadata.gzip.crc or output.buffered().len != inflater.container_metadata.gzip.count)) return error.RegionChecksum;
            if (input.seek != compressed.len) return error.TrailingCompressedData;
        }
        var frames: [64]nbt.Frame = undefined;
        const doc = try nbt.scan_named(output.buffered(), self.nodes, &frames);
        if (doc.rest.len != 0) return error.TrailingNbt;
        return doc;
    }

    pub fn loadFile(self: *Reader, path: []const u8) !nbt.Document {
        const compressed = try readFile(self.allocator, self.io, path, maximum_chunk_bytes);
        defer self.allocator.free(compressed);
        var input: std.Io.Reader = .fixed(compressed);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var output: std.Io.Writer = .fixed(self.bytes);
        var inflater = std.compress.flate.Decompress.init(&input, .gzip, &window);
        _ = try inflater.reader.streamRemaining(&output);
        if (std.hash.Crc32.hash(output.buffered()) != inflater.container_metadata.gzip.crc or output.buffered().len != inflater.container_metadata.gzip.count) return error.RegionChecksum;
        if (input.seek != compressed.len) return error.TrailingCompressedData;
        var frames: [64]nbt.Frame = undefined;
        const doc = try nbt.scan_named(output.buffered(), self.nodes, &frames);
        if (doc.rest.len != 0) return error.TrailingNbt;
        return doc;
    }

    pub fn load(self: *Reader, x: i32, z: i32) !nbt.Document {
        const doc = try self.read(x, z);
        if (try (doc.childNamed("xPos") orelse return error.MissingCoordinates).int() != x or try (doc.childNamed("zPos") orelse return error.MissingCoordinates).int() != z) return error.WrongCoordinates;
        const version = try (doc.childNamed("DataVersion") orelse return error.MissingVersion).int();
        if (self.version) |expected| if (version != expected) return error.WrongWorldVersion;
        const status = try (doc.childNamed("Status") orelse return error.MissingStatus).string();
        if (!std.mem.eql(u8, status, "minecraft:full") and !std.mem.eql(u8, status, "full")) return error.ChunkNotGenerated;
        return doc;
    }
};

pub fn section(allocator: std.mem.Allocator, registry: *const Registry, doc: nbt.Document, node: ?nbt.Node, output: *[section_bytes]u8) ![]const u8 {
    const air = registry.states.get("minecraft:air\x00") orelse return error.MissingAir;
    const block_states = if (node) |value| value.childNamed(doc.nodes, "block_states") else null;
    if (block_states == null) {
        output[0] = 0;
        std.mem.writeInt(u16, output[1..3], air, .little);
        return output[0..3];
    }
    const palette_node = block_states.?.childNamed(doc.nodes, "palette") orelse return error.MissingPalette;
    if (palette_node.child_count == 0 or palette_node.child_count > 4096) return error.InvalidPalette;
    var palette: [4096]u16 = undefined;
    var iterator = palette_node.childIterator(doc.nodes);
    var count: usize = 0;
    while (iterator.next()) |entry| {
        const key = try paletteKey(allocator, doc, entry);
        defer allocator.free(key);
        palette[count] = registry.states.get(key) orelse unknown: {
            const counter = registry.unknown orelse {
                std.log.err("unknown block state {s}", .{std.mem.sliceTo(key, 0)});
                return error.UnknownBlockState;
            };
            std.log.warn("skipping unknown block state {s}", .{std.mem.sliceTo(key, 0)});
            _ = counter.fetchAdd(1, .monotonic);
            break :unknown air;
        };
        count += 1;
    }
    if (count == 1) {
        output[0] = 0;
        std.mem.writeInt(u16, output[1..3], palette[0], .little);
        return output[0..3];
    }
    const data = try (block_states.?.childNamed(doc.nodes, "data") orelse return error.MissingBlockData).longArray();
    const bits: u6 = @intCast(@max(4, std.math.log2_int_ceil(usize, count)));
    const per_long = 64 / @as(usize, bits);
    if (data.len() != std.math.divCeil(usize, 4096, per_long) catch unreachable) return error.InvalidBlockData;
    const mask = (@as(u64, 1) << bits) - 1;
    output[0] = 1;
    var uniform = true;
    for (0..4096) |at| {
        const word: u64 = @bitCast(data.get(at / per_long));
        const index = (word >> @as(u6, @intCast(at % per_long * bits))) & mask;
        if (index >= count) return error.InvalidPaletteIndex;
        const state = palette[index];
        uniform = uniform and state == palette[0];
        std.mem.writeInt(u16, output[1 + at * 2 ..][0..2], state, .little);
    }
    if (uniform) {
        output[0] = 0;
        return output[0..3];
    }
    return output;
}

pub fn biomes(doc: nbt.Document, node: ?nbt.Node, names: []const []const u8, output: *[64]u16) !bool {
    const source = if (node) |section_node| section_node.childNamed(doc.nodes, "biomes") else null;
    const value = source orelse return false;
    const palette_node = value.childNamed(doc.nodes, "palette") orelse return error.MissingBiomePalette;
    _ = try palette_node.expectTag(.list);
    if (palette_node.child_count == 0 or palette_node.child_count > 64) return error.InvalidBiomePalette;
    var palette: [64]u16 = undefined;
    var count: usize = 0;
    var iterator = palette_node.childIterator(doc.nodes);
    while (iterator.next()) |entry| {
        const name = try entry.string();
        palette[count] = for (names, 0..) |known, index| {
            if (std.mem.eql(u8, name, known)) break std.math.cast(u16, index) orelse return error.BiomeIdTooLarge;
        } else return error.UnknownBiome;
        count += 1;
    }
    if (count == 1) {
        @memset(output, palette[0]);
        return true;
    }
    const data = try (value.childNamed(doc.nodes, "data") orelse return error.MissingBiomeData).longArray();
    const bits: u6 = @intCast(std.math.log2_int_ceil(usize, count));
    const per_word = 64 / @as(usize, bits);
    if (data.len() != (64 + per_word - 1) / per_word) return error.InvalidBiomeData;
    const mask = (@as(u64, 1) << bits) - 1;
    for (output, 0..) |*biome, index| {
        const word: u64 = @bitCast(data.get(index / per_word));
        const rank = (word >> @as(u6, @intCast(index % per_word * bits))) & mask;
        if (rank >= count) return error.InvalidBiomeIndex;
        biome.* = palette[rank];
    }
    return true;
}

fn readFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, limit: usize) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size > limit) return error.FileTooLarge;
    const bytes = try allocator.alloc(u8, @intCast(size));
    errdefer allocator.free(bytes);
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.TruncatedFile;
    return bytes;
}

test {
    _ = tests;
}
