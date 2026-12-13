const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const std = @import("std");
const section_views = @import("lighting").section_views;
const deflate = @import("deflate");
const builtin = @import("builtin");
const chunks = @import("chunks");
const delivery_cache = @import("delivery_cache.zig");
const protocol_set = @import("minecraft_packets").protocols;
const game_data = @import("game_data");
const packets = @import("minecraft_packets");
const sessions = @import("sessions");
const support = @import("protocol_support");
const wire_1_21_5 = @import("wire_1_21_5");
const wire_26_1 = @import("wire_26_1");
const wire_26_3 = @import("wire_26_3");
const lightning_rod = @import("lightning_rod");
const lighting = @import("lighting.zig");
const worlds = @import("worlds");
const assert = std.debug.assert;
const BlockProperties = @import("block_properties").BlockProperties;
const light_engine = @import("lighting");
/// The words of a section without a palette, and the length that may precede them.
const direct_word_bytes = 4096 / 4 * 8 + 3;
const palette_word_bytes = blk: {
    var sizes: [5]u16 = undefined;
    for (&sizes, 4..) |*size, bits| {
        const per_word = 64 / bits;
        size.* = @intCast((4096 + per_word - 1) / per_word * 8);
    }
    break :blk sizes;
};

pub const Workspace = struct {
    const Mapping = struct {
        number: i32,
        biomes: [game_data.registry.biome_names.len]i32 = @splat(-1),
        biome_bits: ?u8 = null,
        /// By block entity type: its wire id, -1 not yet looked up, -2 none in the release.
        block_entities: [256]i32 = @splat(-1),

        fn biome(self: *Mapping, protocol: *const sessions.Protocol, value: u16) !i32 {
            assert(self.number == protocol.number);
            if (value >= self.biomes.len) return error.UnsupportedBiome;
            const cached = &self.biomes[value];
            if (cached.* < 0) cached.* = try protocol.registryId("minecraft:worldgen/biome", game_data.registry.biome_names[value]);
            return cached.*;
        }

        /// The wire type of the block entity a state carries, none where the client's release has no
        /// such type, as 26.2 has none for beds: its client keeps no block entity there.
        fn blockEntity(self: *Mapping, protocol: *const sessions.Protocol, blocks: *const BlockProperties, state: u16) !?i32 {
            assert(self.number == protocol.number);
            const index = blocks.entities[state] orelse return error.UnsupportedBlockEntity;
            const cached = &self.block_entities[index];
            if (cached.* == -1) cached.* = blockEntityType(protocol, blocks.entity_types[index].name) orelse -2;
            return if (cached.* == -2) null else cached.*;
        }
    };

    const BiomeEncoding = struct {
        valid: bool = false,
        protocol: i32 = 0,
        preparation: u64 = 0,
        source: section_views.Biomes = .{ .constant = 0 },
        hash: u64 = 0,
        key: [128]u8 = undefined,
        key_length: u8 = 0,
        bytes: [257]u8 = undefined,
        length: u16 = 0,
    };

    const Summary = struct {
        const State = struct {
            stamp: section_views.Stamp = .{ .generation = std.math.maxInt(u64) },
            palette_len: u16 = 0,
            count: u16 = 0,
            fluid_count: u16 = 0,
            block_entities: u16 = 0,
            direct: bool = false,
        };

        state: State = .{},
        baked: ?*const chunks.Prepared.Section = null,
        heights: [256]u8 = undefined,
        palette: [256]u16 = undefined,
        entities: [64]u64 = undefined,

        fn reset(self: *Summary) void {
            self.state = .{};
            self.baked = null;
        }

        fn paletteState(self: *const Summary, rank: usize) u16 {
            assert(rank < self.state.palette_len);
            return if (self.baked) |section| section.state(rank) else self.palette[rank];
        }

        /// Baked sections store packed heights, so they decode into the caller's buffer.
        fn heightValues(self: *const Summary, buffer: *[256]u8) *const [256]u8 {
            const section = self.baked orelse return &self.heights;
            section.heights.decode(buffer);
            return buffer;
        }
    };

    const Column = struct {
        valid: bool = false,
        stamps: [section_views.maximum_sections]section_views.Stamp = undefined,
        count: usize = 0,
        heights: [256]u16 = undefined,
        heightmap: [chunks.Prepared.Heightmap.maximum_bytes]u8 = undefined,
        heightmap_bytes: usize = 0,
    };

    represented: [section_views.maximum_sections]section_views.Section = undefined,
    terrain: [section_views.maximum_sections]chunks.Prepared.Section = undefined,
    baked: ?*const chunks.Light.View = null,
    baked_generation: u64 = 0,
    word_decoder: deflate.fragments.Decoder,
    fragments: deflate.fragments.Stream = undefined,
    uniform_light: *lighting.Data.Uniforms,
    /// Runs of alike uniform sections, compressed once and reused for every column and player.
    section_runs: SectionRuns = .{},
    direct_words: [8192]u8 = undefined,
    biome_padding: [section_views.maximum_sections][64]u16 = undefined,
    biome_projection: BiomeNeighborhood.Cache = .{},
    projected_biomes: [section_views.maximum_sections]?section_views.Biomes = undefined,
    biome_encodings: [section_views.maximum_sections]BiomeEncoding = @splat(.{}),
    last_biome_encoding: ?usize = null,
    disclosure: u32 = std.math.maxInt(u32),
    concealment: u16 = 0,
    frontier: u32 = 0,
    column: Column = .{},
    summaries: [section_views.maximum_sections]Summary = @splat(.{}),
    cover: Summary = .{},
    summary_builds: u64 = 0,
    preparation: u64 = 0,
    palette_indices: [1 << game_data.registry.block_state_bits]u16 = @splat(std.math.maxInt(u16)),
    properties: []const u8,
    blocks: *const BlockProperties,
    mappings: []Mapping,
    current_mapping: ?*Mapping = null,
    /// What clients are sent of the block entities of the column last prepared.
    data: BlockEntityData = .{},

    pub fn init(allocator: std.mem.Allocator, packet_bytes: usize, protocols: []const sessions.Protocol, blocks: *const BlockProperties) !*Workspace {
        assert(packet_bytes > 0 and packet_bytes < 1 << 21);
        assert(blocks.stateCount() == game_data.registry.block_state_to_block.len);
        const self = try allocator.create(Workspace);
        errdefer allocator.destroy(self);
        const properties = try materialProperties(allocator, blocks);
        const mappings = try allocator.alloc(Mapping, protocols.len);
        for (mappings, protocols) |*entry, protocol| entry.* = .{ .number = protocol.number };
        self.* = .{ .mappings = mappings, .properties = properties, .blocks = blocks, .word_decoder = try deflate.fragments.Decoder.init(allocator, chunks.Prepared.maximum_fragment), .uniform_light = try lighting.Data.Uniforms.init(allocator) };
        return self;
    }

    pub fn initDeliveryCatalog(allocator: std.mem.Allocator, definitions: []const sessions.Protocol) !delivery_cache.Catalog {
        var codecs: [protocol_set.implementations.len]delivery_cache.Codec = undefined;
        inline for (protocol_set.implementations, &codecs) |Version, *codec| codec.* = .{
            .number = Version.protocol_number,
            .fluids = comptime switch (sessions.packet_api.select(Version, write)) {
                0 => false,
                // 26.3 writes its light masks apart, which no cached frame holds.
                1, 2 => true,
                else => @compileError("Chunk delivery layout needs a distinct encoding identity"),
            },
            .registry = packets.Registry.forVersion(Version),
        };
        return delivery_cache.Catalog.init(allocator, definitions, &codecs);
    }

    /// A column's packet, from its frame, which every protocol writes alike.
    pub fn prepareDelivery(self: *Workspace, cache: *delivery_cache.Workspace, chunk: Chunk) !Delivery {
        assert(chunk.sections == .baked);
        self.baked = chunk.sections.baked.view;
        // Baked frames reach one workspace from more than one place, and no number those
        // places keep is unique between them. The preparation that reads a frame is, and
        // it is taken first so that one which fails is never reused.
        assert(self.preparation < std.math.maxInt(u64));
        self.preparation += 1;
        self.baked_generation = self.preparation;
        const sections = self.representation(chunk);
        try self.prepareSections(sections);
        try self.readBlockEntityData(chunk, sections);
        return .{ .packet = .{ .chunk = chunk, .sections = sections, .maximum_size = self.maximumSize(chunk, sections.len), .preparation = self.preparation }, .owner = cache, .generation = cache.generation };
    }

    /// Stores a baked frame, which every protocol encodes from as it stands. A column whose
    /// neighbourhood stores no biomes, as in terrain generated without any, shows the fallback
    /// biome, and cannot be stored without one.
    pub fn storeFrame(self: *Workspace, cache: *delivery_cache.Workspace, column: chunks.Light.Column, frame: *const chunks.Light.View, fallback_biome: ?u16) !void {
        _ = self;
        if (frame.header.count > section_views.maximum_sections) return error.UnsupportedLightingHeight;
        const neighborhood: BiomeNeighborhood = .{ .source = .{ .baked = frame }, .count = frame.header.count, .disclosed = frame.header.biomes };
        _ = neighborhood.first() orelse fallback_biome orelse return error.MissingBiomeData;
        const slot = cache.slotOf(column);
        if (cache.stored[slot]) return;
        cache.commit(slot, chunks.Delivery.Column.write(cache.destination(), column, frame.bytes) catch return deliverySpace(cache));
    }

    fn mapping(self: *Workspace, protocol: *const sessions.Protocol) !*Mapping {
        if (self.current_mapping) |current| if (current.number == protocol.number) return current;
        for (self.mappings) |*entry| if (entry.number == protocol.number) {
            self.current_mapping = entry;
            return entry;
        };
        return error.UnsupportedProtocol;
    }

    pub fn prepare(self: *Workspace, chunk: Chunk) !Prepared {
        assert(chunk.workspace == self);
        if (chunk.sections == .baked) {
            const value = chunk.sections.baked;
            var selected = chunk.disclosure & ~value.view.header.uniform & ((@as(u32, 1) << @intCast(value.view.header.count)) - 1);
            while (selected != 0) : (selected &= selected - 1) assert(value.view.terrain[@ctz(selected)] != null);
        }
        self.baked = if (chunk.sections == .baked) chunk.sections.baked.view else null;
        // Baked frames reach one workspace from more than one place, and no number those
        // places keep is unique between them. The preparation that reads a frame is, and
        // it is taken first so that one which fails is never reused.
        assert(self.preparation < std.math.maxInt(u64));
        self.preparation += 1;
        self.baked_generation = self.preparation;
        const sections = self.representation(chunk);
        assert(chunk.light.count == sections.len + 2);
        try self.prepareSections(sections);
        return .{ .chunk = chunk, .sections = sections, .maximum_size = self.maximumSize(chunk, sections.len), .preparation = self.preparation };
    }

    /// Startup only: the store block entity data is read from as columns are prepared. Without one,
    /// every block entity is sent empty.
    pub fn readDataFrom(self: *Workspace, allocator: std.mem.Allocator, source: *chunks.Chunks) !void {
        assert(self.data.source == null);
        // Sized by what each type sends, which must not grow after.
        assert(self.blocks.sealed);
        if (self.blocks.data_max == 0) return;
        self.data = .{
            .source = source,
            // A column whose data a packet cannot hold cannot be sent at all.
            .bytes = try allocator.alloc(u8, sessions.packet_bytes_max),
            .spans = try allocator.alloc(BlockEntityData.Span, section_views.maximum_sections * 4096),
        };
    }

    /// The column's block entities the packet lists, in its order, each with its state.
    const EntityIterator = struct {
        workspace: *Workspace,
        chunk: Chunk,
        sections: []const section_views.Section,
        remaining: u32,
        index: usize = 0,
        at: usize = 0,

        const Entity = struct { cell: u16, base: i32, state: u16 };

        fn init(workspace: *Workspace, chunk: Chunk, sections: []const section_views.Section) EntityIterator {
            const all: u32 = @truncate((@as(u64, 1) << @intCast(sections.len)) - 1);
            return .{ .workspace = workspace, .chunk = chunk, .sections = sections, .remaining = chunk.disclosure & ~chunk.frontier & all };
        }

        fn next(self: *EntityIterator) ?Entity {
            while (self.remaining != 0) {
                const index = @ctz(self.remaining);
                const summary = self.workspace.summaryAt(index);
                const count: usize = summary.state.block_entities;
                if (self.at < count) {
                    const base = (self.chunk.minimum_section + @as(i32, @intCast(index))) * 16;
                    defer self.at += 1;
                    if (summary.baked) |baked| return .{
                        .cell = std.mem.readInt(u16, baked.entities[self.at * 4 ..][0..2], .little),
                        .state = std.mem.readInt(u16, baked.entities[self.at * 4 + 2 ..][0..2], .little),
                        .base = base,
                    };
                    // A section filled with one state that carries a block entity.
                    return .{ .cell = @intCast(self.at), .state = self.sections[index].view.uniform, .base = base };
                }
                self.remaining &= self.remaining - 1;
                self.at = 0;
            }
            return null;
        }
    };

    /// Reads what clients are sent of the block entities the packet lists, so it writes them as
    /// they were when the column was prepared and reads nothing more as it is written.
    fn readBlockEntityData(self: *Workspace, chunk: Chunk, sections: []const section_views.Section) !void {
        const data = &self.data;
        data.count = 0;
        data.used = 0;
        data.extra = 0;
        data.overflowed = false;
        const source = data.source orelse return;
        var positions: [chunks.Chunks.block_entity_batch_max]chunks.Position = undefined;
        var pending: usize = 0;
        var entities: EntityIterator = .init(self, chunk, sections);
        while (entities.next()) |entity| {
            if (!self.blocks.carriesData(entity.state)) continue;
            positions[pending] = .{ .x = chunk.x * 16 + entity.cell % 16, .y = entity.base + entity.cell / 256, .z = chunk.z * 16 + entity.cell / 16 % 16 };
            pending += 1;
            if (pending == positions.len) {
                try self.readData(source, chunk.world, &positions);
                pending = 0;
            }
        }
        if (pending != 0) try self.readData(source, chunk.world, positions[0..pending]);
    }

    fn readData(self: *Workspace, source: *chunks.Chunks, world: u32, positions: []const chunks.Position) !void {
        const data = &self.data;
        if (data.overflowed) return;
        var values: [chunks.Chunks.block_entity_batch_max]?[]const u8 = undefined;
        var complete: [chunks.Chunks.block_entity_batch_max]bool = undefined;
        var output: records.PackedRead = .{ .bytes = data.bytes[data.used..], .values = values[0..positions.len], .complete = complete[0..positions.len] };
        source.blockEntities(world, positions, &output) catch |err| switch (err) {
            error.BufferTooSmall => {
                data.overflowed = true;
                return;
            },
            else => return err,
        };
        for (values[0..positions.len], complete[0..positions.len]) |value, whole| {
            if (!whole) {
                data.overflowed = true;
                return;
            }
            const bytes = value orelse &.{};
            data.spans[data.count] = .{ .offset = @intCast(if (bytes.len == 0) 0 else bytes.ptr - data.bytes.ptr), .length = @intCast(bytes.len) };
            data.count += 1;
            // In place of the empty compound written for one without.
            data.extra += bytes.len -| empty_compound.len;
        }
        data.used += output.used;
    }

    fn maximumSize(self: *const Workspace, chunk: Chunk, section_count: usize) usize {
        // More than a packet holds: too large to send, as such a column is in vanilla.
        if (self.data.overflowed) return std.math.maxInt(usize);
        var light = chunk.light;
        light.disclosure &= chunk.disclosure;
        var length: usize = 5 + 8 + 2 * (5 + 5 + chunks.Prepared.Heightmap.wordCount(section_count) * 8) + 3 + 5 + light.encodedSize();
        for (0..section_count) |index| {
            const summary = if (self.disclosure & (@as(u32, 1) << @intCast(index)) != 0) self.summaries[index].state else self.cover.state;
            // A direct section holds its states at sixteen bits or fewer, four cells to a
            // word. Twice that kept columns of many distinct states from fitting a page.
            const words: usize = if (summary.direct) direct_word_bytes else palette_word_bytes[@max(4, std.math.log2_int_ceil(usize, @max(summary.palette_len, 2))) - 4];
            length += 4 + 1;
            length += if (summary.palette_len == 1 and !summary.direct) 5 else (if (summary.direct) @as(usize, 0) else 5 + @as(usize, summary.palette_len) * 5) + words;
            length += 1 + 5 + 64 * 4;
            length += @as(usize, summary.block_entities) * (1 + 2 + 5 + 2);
        }
        length += self.data.extra;
        return length;
    }

    fn representation(self: *Workspace, chunk: Chunk) []const section_views.Section {
        const biome_disclosure = chunk.disclosure & chunk.biome_disclosure;
        const input = chunk.sections.metadata(&self.represented, biome_disclosure, self.baked_generation);
        assert(input.len <= self.represented.len);
        const changed = self.disclosure ^ chunk.disclosure;
        const all = (@as(u32, 1) << @intCast(input.len)) - 1;
        for (input, 0..) |section, index| {
            if (chunk.disclosure & (@as(u32, 1) << @intCast(index)) != 0) assert(section.view != .unavailable or (self.baked != null and self.baked.?.terrain[index] != null));
        }
        if (changed & all != 0 or self.frontier != chunk.frontier or (chunk.disclosure & all != all and self.concealment != chunk.concealment)) self.column.valid = false;
        self.frontier = chunk.frontier;
        assert(chunk.frontier & ~chunk.disclosure == 0);
        if (chunk.frontier == 0 and chunk.disclosure & all == all and biome_disclosure & all == all) {
            self.disclosure = chunk.disclosure;
            self.concealment = chunk.concealment;
            return input;
        }

        var biome_sources: u32 = 0;
        if (chunk.biome_neighbors == null) for (input, 0..) |section, index| {
            if (section.biomes != null) biome_sources |= biome_disclosure & (@as(u32, 1) << @intCast(index));
        };
        if (chunk.biome_neighbors) |neighbors| {
            var context = neighbors.*;
            context.cache = &self.biome_projection;
            context.projectMany(all & ~biome_disclosure, self.projected_biomes[0..input.len], self.biome_padding[0..input.len]);
        }
        if (input.ptr != self.represented[0..input.len].ptr) @memcpy(self.represented[0..input.len], input);
        for (self.represented[0..input.len], 0..) |*section, index| {
            const visible = chunk.disclosure & (@as(u32, 1) << @intCast(index)) != 0;
            if (!visible) {
                section.view = .{ .uniform = chunk.concealment };
                section.stamp = .{ .constant = chunk.concealment };
            } else if (chunk.frontier & (@as(u32, 1) << @intCast(index)) != 0) {
                const state = game_data.registry.blockStateId("minecraft:pink_terracotta").?;
                section.view = .{ .uniform = @intCast(state) };
                section.stamp = .{ .constant = @intCast(state) };
            }
            if (biome_disclosure & (@as(u32, 1) << @intCast(index)) == 0) {
                section.biomes = if (chunk.biome_neighbors != null)
                    self.projected_biomes[index]
                else
                    coverBiomes(input, biome_sources, @intCast(index));
            }
        }
        self.disclosure = chunk.disclosure;
        self.concealment = chunk.concealment;
        return self.represented[0..input.len];
    }

    fn prepareSections(self: *Workspace, sections: []const section_views.Section) !void {
        assert(sections.len <= self.summaries.len);
        const all = (@as(u32, 1) << @intCast(sections.len)) - 1;
        const concealed = all & ~self.disclosure;
        var pending = all & self.disclosure;
        if (concealed != 0) pending |= concealed & (0 -% concealed);
        while (pending != 0) : (pending &= pending - 1) {
            const index = @ctz(pending);
            const section = sections[index];
            const summary = self.summaryAt(index);
            if (section.stamp.constant) |state| assert(section.view == .uniform and section.view.uniform == state);
            const baked: ?*const chunks.Prepared.Section = if (self.baked != null and section.view != .uniform and self.baked.?.terrain[index] != null) prepared: {
                self.terrain[index] = self.baked.?.terrain[index].?.view();
                break :prepared &self.terrain[index];
            } else null;
            const stamp: section_views.Stamp = if (baked != null) .{ .generation = self.baked_generation, .index = index, .storage = .baked } else section.stamp;
            if (std.meta.eql(summary.state.stamp, stamp)) {
                if (baked) |value| {
                    assert(summary.baked != null and summary.state.palette_len == value.palette.len / 2);
                    assert(summary.state.count == value.count and summary.state.fluid_count == value.fluids and summary.state.direct == (value.bits == 16));
                }
                continue;
            }
            self.summary_builds += 1;
            summary.reset();
            if (baked) |value| {
                const count = value.palette.len / 2;
                summary.state = .{ .stamp = stamp, .palette_len = @intCast(count), .count = value.count, .fluid_count = value.fluids, .block_entities = @intCast(value.entities.len / 4), .direct = value.bits == 16 };
                summary.baked = value;
                continue;
            }
            assert(section.view != .unavailable);
            const view = section.view;
            var palette_len: u16 = 0;
            defer {
                for (summary.palette[0..palette_len]) |state| self.palette_indices[state] = std.math.maxInt(u16);
            }
            if (view == .uniform) {
                const state = view.uniform;
                if (state >= self.palette_indices.len) return error.InvalidBlockState;
                summary.palette[0] = state;
                palette_len = 1;
                const empty = isAir(state);
                summary.state.count = if (empty) 0 else 4096;
                summary.state.block_entities = if (self.blocks.entityName(state) != null) 4096 else 0;
                @memset(&summary.entities, if (summary.state.block_entities == 0) 0 else std.math.maxInt(u64));
                summary.state.fluid_count = if (game_data.registry.stateContainsFluid(state)) 4096 else 0;
                @memset(&summary.heights, if (empty) 0 else 16);
            } else if (view == .encoded and view.encoded.paletteCount() > 0 and view.encoded.paletteCount() <= summary.palette.len) {
                const packed_view = view.encoded;
                palette_len = @intCast(packed_view.paletteCount());
                var present: u8 = 0;
                for (summary.palette[0..palette_len], 0..) |*state, rank| {
                    state.* = packed_view.state(rank);
                    if (state.* >= self.properties.len) return error.InvalidBlockState;
                    present |= self.properties[state.*];
                }
                const air = try packed_view.classify(self.properties, 1);
                var empty: u16 = 0;
                for (air.selected) |word| empty += @popCount(word);
                summary.state.count = 4096 - empty;
                @memset(&summary.heights, 0);
                var found: [4]u64 = @splat(0);
                var y: usize = 16;
                while (y != 0) {
                    y -= 1;
                    for (0..4) |group| {
                        const occupied = ~air.selected[y * 4 + group];
                        var added = occupied & ~found[group];
                        found[group] |= occupied;
                        while (added != 0) {
                            const cell = @ctz(added);
                            summary.heights[group * 64 + cell] = @intCast(y + 1);
                            added &= added - 1;
                        }
                    }
                }
                inline for (.{ @as(u8, 2), @as(u8, 4) }, .{ "fluid_count", "block_entities" }) |flag, field| {
                    if (present & flag != 0) {
                        const classified = try packed_view.classify(self.properties, flag);
                        var count: u16 = 0;
                        for (classified.selected) |word| count += @popCount(word);
                        @field(summary.state, field) = count;
                        if (flag == 4) summary.entities = classified.selected;
                    }
                }
            } else {
                @memset(&summary.heights, 0);
                @memset(&summary.entities, 0);
                var count: u32 = 0;
                var fluid_count: u32 = 0;
                var block_entities: u32 = 0;
                var direct = false;
                for (0..256) |row| {
                    const states = view.row(@intCast(row));
                    for (states, 0..) |state, x| {
                        if (state >= game_data.registry.block_state_to_block.len) return error.InvalidBlockState;
                        const occupied = !isAir(state);
                        count += @intFromBool(occupied);
                        if (occupied) summary.heights[row % 16 * 16 + x] = @intCast(row / 16 + 1);
                        if (self.properties[state] & 4 != 0) {
                            const cell = row * 16 + x;
                            summary.entities[cell / 64] |= @as(u64, 1) << @intCast(cell % 64);
                            block_entities += 1;
                        }
                        fluid_count += @intFromBool(game_data.registry.stateContainsFluid(state));
                        if (direct or self.palette_indices[state] != std.math.maxInt(u16)) continue;
                        if (palette_len == summary.palette.len) {
                            direct = true;
                            continue;
                        }
                        self.palette_indices[state] = palette_len;
                        summary.palette[palette_len] = state;
                        palette_len += 1;
                    }
                }
                assert(count <= 4096 and fluid_count <= 4096 and block_entities <= 4096);
                summary.state.count = @intCast(count);
                summary.state.fluid_count = @intCast(fluid_count);
                summary.state.block_entities = @intCast(block_entities);
                summary.state.direct = direct;
            }
            summary.state.palette_len = palette_len;
            summary.state.stamp = section.stamp;
        }
    }

    fn prepareColumn(self: *Workspace, sections: []const section_views.Section) *const Column {
        const column = &self.column;
        var matches = column.valid and column.count == sections.len;
        for (sections, 0..) |section, i| {
            const stamp = section.stamp;
            matches = matches and std.meta.eql(column.stamps[i], stamp);
            column.stamps[i] = stamp;
        }
        if (matches) return column;
        column.count = sections.len;
        @memset(&column.heights, 0);
        var section_index = sections.len;
        while (section_index != 0) {
            section_index -= 1;
            const section = sections[section_index];
            const summary = self.summaryAt(section_index);
            if (summary.state.count == 0) continue;
            var buffer: [256]u8 = undefined;
            const values = summary.heightValues(&buffer);
            var unresolved = false;
            for (0..16) |group| {
                const at = group * 16;
                const previous: @Vector(16, u16) = column.heights[at..][0..16].*;
                const missing = previous == @as(@Vector(16, u16), @splat(0));
                const local: @Vector(16, u8) = values[at..][0..16].*;
                const heights = @as(@Vector(16, u16), @intCast(local)) + @as(@Vector(16, u16), @splat(@intCast(section_index * 16)));
                const found = if (section.view == .uniform) missing else missing & (local != @as(@Vector(16, u8), @splat(0)));
                column.heights[at..][0..16].* = @select(u16, found, heights, previous);
                unresolved = unresolved or @reduce(.Or, missing & !found);
            }
            if (!unresolved) break;
        }
        column.heightmap_bytes = chunks.Prepared.Heightmap.pack(sections.len, &column.heights, &column.heightmap).len;
        column.valid = true;
        return column;
    }

    inline fn summaryAt(self: *Workspace, index: usize) *Summary {
        assert(index < self.summaries.len);
        return if (self.disclosure & (@as(u32, 1) << @intCast(index)) != 0) &self.summaries[index] else &self.cover;
    }
};

fn isAir(state: u16) bool {
    return state == game_data.registry.block_air_default_state or state == game_data.registry.block_cave_air_default_state or state == game_data.registry.block_void_air_default_state;
}

fn coverBiomes(sections: []const section_views.Section, sources: u32, index: u5) ?section_views.Biomes {
    assert(index < sections.len and sections.len <= section_views.maximum_sections);
    assert(sources & (@as(u32, 1) << index) == 0);
    if (sources == 0) return null;
    const below = sources & ((@as(u32, 1) << index) - 1);
    const above = sources & ~((@as(u32, 1) << index) - 1);
    const lower: u5 = if (below != 0) @intCast(31 - @clz(below)) else 0;
    const upper: u5 = if (above != 0) @intCast(@ctz(above)) else 0;
    const selected = if (below == 0) upper else if (above == 0 or index - lower <= upper - index) lower else upper;
    assert(sources & (@as(u32, 1) << selected) != 0);
    return sections[selected].biomes.?;
}

pub const BiomeNeighborhood = struct {
    pub const Source = union(enum) {
        loaded: []const ?section_views.Biomes,
        baked: *const chunks.Light.View,

        pub inline fn get(self: Source, count: usize, column: usize, section: usize) ?section_views.Biomes {
            assert(column < 9 and section < count);
            return switch (self) {
                .loaded => |biomes| biomes[column * count + section],
                .baked => |view| if (view.biome(column, section)) |biome| switch (biome) {
                    .uniform => |value| .{ .constant = value },
                    .dense => |bytes| .{ .encoded = .{ .bytes = bytes } },
                    .palette => |values| .{ .palette = values },
                } else null,
            };
        }

        pub fn available(self: Source, count: usize) [9]u32 {
            assert(count > 0 and count <= section_views.maximum_sections);
            if (self == .baked) return self.baked.header.biomes;
            var masks: [9]u32 = @splat(0);
            for (&masks, 0..) |*mask, column| for (0..count) |section| {
                if (self.get(count, column, section) != null) mask.* |= @as(u32, 1) << @intCast(section);
            };
            return masks;
        }
    };

    source: Source,
    count: usize,
    disclosed: [9]u32,
    cache: ?*Cache = null,

    pub const Cache = struct {
        // Reuse geometry across columns. Every application reads the current column's biome values.
        const capacity = section_views.maximum_sections * lighting.Lighting.delivery_batch_max;
        const Entry = struct {
            valid: bool = false,
            disclosed: [9]u32 = undefined,
            count: u8 = 0,
            section: u8 = 0,
            plan: Plan = undefined,
        };
        entries: [capacity]Entry = @splat(.{}),

        fn slot(self: *Cache, sources: *const [9]u32, section: usize) *Entry {
            const hash = std.hash.Wyhash.hash(section, std.mem.asBytes(sources));
            return &self.entries[hash % self.entries.len];
        }
    };

    const Plan = struct {
        columns: [4]@Vector(16, u8),
        rows: [4][9]u8,
        active: [4]u16,
        minimum: i32,
        maximum: i32,
        plane: bool = false,

        fn apply(self: *const Plan, neighborhood: *const BiomeNeighborhood, output: *[64]u16) Projected {
            for (0..if (self.plane) @as(usize, 1) else 4) |y| {
                var values: @Vector(16, u16) = @splat(0);
                var pending = self.active[y];
                while (pending != 0) : (pending &= pending - 1) {
                    const column = @ctz(pending);
                    const absolute = self.rows[y][column];
                    assert(absolute < neighborhood.count * 4);
                    assert(neighborhood.disclosed[column] & (@as(u32, 1) << @intCast(absolute / 4)) != 0);
                    const source = neighborhood.source.get(neighborhood.count, column, absolute / 4).?;
                    const row = source.row(@intCast(absolute % 4));
                    const projected = projectRow(row, column);
                    const chosen = self.columns[y] == @as(@Vector(16, u8), @splat(@intCast(column)));
                    values = @select(u16, chosen, @as(@Vector(16, u16), projected), values);
                }
                output[y * 16 ..][0..16].* = values;
            }
            return .{ .value = if (self.plane) .{ .plane = output[0..16] } else .{ .values = output }, .minimum = self.minimum, .maximum = self.maximum };
        }
    };

    pub fn first(self: *const BiomeNeighborhood) ?u16 {
        assert(self.count > 0 and self.count <= section_views.maximum_sections);
        for (self.disclosed, 0..) |mask, column| {
            if (mask != 0) return self.source.get(self.count, column, @ctz(mask)).?.get(0);
        }
        return null;
    }

    const Projected = struct { value: ?section_views.Biomes, minimum: i32, maximum: i32 };
    const Horizontal = struct { distance: @Vector(16, u8), cells: [16]u4 };
    const horizontal = blk: {
        var result: [9]Horizontal = undefined;
        for (&result, 0..) |*entry, column| {
            var distances: [16]u8 = undefined;
            for (0..16) |cell| {
                const x: i32 = @intCast(cell % 4);
                const z: i32 = @intCast(cell / 4);
                const dx = (@as(i32, @intCast(column % 3)) - 1) * 4;
                const dz = (@as(i32, @intCast(column / 3)) - 1) * 4;
                const source_x = std.math.clamp(x - dx, 0, 3);
                const source_z = std.math.clamp(z - dz, 0, 3);
                const offset_x = dx + source_x - x;
                const offset_z = dz + source_z - z;
                distances[cell] = @intCast(offset_x * offset_x + offset_z * offset_z);
                entry.cells[cell] = @intCast(source_z * 4 + source_x);
            }
            entry.distance = distances;
        }
        break :blk result;
    };

    fn projectRow(row: [16]u16, column: usize) @Vector(16, u16) {
        return switch (column) {
            inline 0...8 => |index| @shuffle(u16, @as(@Vector(16, u16), row), undefined, mask: {
                var cells: [16]i32 = undefined;
                for (&cells, horizontal[index].cells) |*cell, value| cell.* = value;
                break :mask cells;
            }),
            else => unreachable,
        };
    }

    pub fn projectMany(self: *const BiomeNeighborhood, selection: u32, output: []?section_views.Biomes, cells: [][64]u16) void {
        assert(self.count > 0 and self.count <= section_views.maximum_sections);
        assert(output.len == self.count and cells.len == self.count and @as(u64, selection) >> @intCast(self.count) == 0);
        if (selection == 0) return;
        var cached: Projected = .{ .value = null, .minimum = 0, .maximum = -1 };
        var pending = selection;
        while (pending != 0) : (pending &= pending - 1) {
            const index = @ctz(pending);
            const section: i32 = @intCast(index);
            if (section < cached.minimum or section > cached.maximum) cached = self.project(index, &cells[index]);
            assert(section >= cached.minimum and section <= cached.maximum);
            output[index] = cached.value;
        }
    }

    fn uniformProjection(self: *const BiomeNeighborhood, section: usize) ?Projected {
        var common: ?u16 = null;
        var minimum: i32 = 0;
        var maximum: i32 = @intCast(self.count - 1);
        const bit = @as(u32, 1) << @intCast(section);
        for (self.disclosed, 0..) |mask, column| {
            if (mask == 0) continue;
            const below = mask & (bit - 1);
            const above = mask & ~((bit - 1) | bit);
            const lower: usize = if (below != 0) 31 - @clz(below) else 0;
            const upper: usize = if (above != 0) @ctz(above) else 0;
            var bottom_section: usize = undefined;
            var top_section: usize = undefined;
            if (mask & bit != 0) {
                bottom_section = section;
                top_section = section;
                minimum = @max(minimum, @as(i32, @intCast(section)));
                maximum = @min(maximum, @as(i32, @intCast(section)));
            } else if (below == 0) {
                bottom_section = upper;
                top_section = upper;
                maximum = @min(maximum, @as(i32, @intCast(upper)));
            } else if (above == 0) {
                bottom_section = lower;
                top_section = lower;
                minimum = @max(minimum, @as(i32, @intCast(lower)));
            } else {
                const low = (section - lower) * 4;
                const high = (upper - section) * 4;
                bottom_section = if (low - 3 <= high) lower else upper;
                top_section = if (low <= high - 3) lower else upper;
                minimum = @max(minimum, @as(i32, @intCast(lower)));
                maximum = @min(maximum, @as(i32, @intCast(upper)));
                if (bottom_section == top_section) {
                    const sum: i32 = @intCast((lower + upper) * 4);
                    if (bottom_section == lower) maximum = @min(maximum, @divFloor(sum - 3, 8)) else minimum = @max(minimum, @divFloor(sum + 3, 8) + 1);
                }
            }
            // The nearest vertical source changes monotonically across the four biome rows.
            for ([_]usize{ bottom_section, top_section }) |selected| {
                const values = self.source.get(self.count, column, selected).?;
                if (values != .constant) return null;
                if (common) |value| {
                    if (value != values.constant) return null;
                } else common = values.constant;
            }
        }
        assert(minimum <= @as(i32, @intCast(section)) and maximum >= @as(i32, @intCast(section)));
        return if (common) |value| .{ .value = .{ .constant = value }, .minimum = minimum, .maximum = maximum } else null;
    }

    fn project(self: *const BiomeNeighborhood, section: usize, output: *[64]u16) Projected {
        assert(self.count > 0 and self.count <= section_views.maximum_sections and section < self.count);
        if (self.localProjection(section, output)) |value| return value;
        if (self.uniformProjection(section)) |value| return value;
        var nearest: [9]u32 = undefined;
        const source_bit = @as(u32, 1) << @intCast(section);
        if (self.cache != null) for (self.disclosed, &nearest) |mask, *sources_| {
            if (mask & source_bit != 0) {
                sources_.* = source_bit;
                continue;
            }
            const below = mask & (source_bit - 1);
            const above = mask & ~(source_bit - 1);
            sources_.* = if (below == 0) 0 else @as(u32, 1) << @intCast(31 - @clz(below));
            sources_.* |= above & (0 -% above);
        };
        const entry = if (self.cache) |cache| cache.slot(&nearest, section) else null;
        if (entry) |cached| {
            if (cached.valid and cached.count == self.count and cached.section == section and std.mem.eql(u32, &cached.disclosed, &nearest)) return cached.plan.apply(self, output);
        }
        const Candidate = struct { distance: u14, absolute_y: u7, y: u2 };
        var candidates: [9][4]Candidate = undefined;
        const current: i32 = @intCast(section);
        var minimum: i32 = 0;
        var maximum: i32 = @intCast(self.count - 1);
        var active: u16 = 0;
        const bit = @as(u32, 1) << @intCast(section);
        for (self.disclosed, 0..) |mask, column| {
            assert(@as(u64, mask) >> @intCast(self.count) == 0);
            if (mask == 0) continue;
            active |= @as(u16, 1) << @intCast(column);
            const below = mask & (bit - 1);
            const above = mask & ~((bit - 1) | bit);
            const lower: usize = if (below != 0) 31 - @clz(below) else 0;
            const upper: usize = if (above != 0) @ctz(above) else 0;
            for (0..4) |y| {
                const low_distance = (@as(i32, @intCast(section)) - @as(i32, @intCast(lower))) * 4 + @as(i32, @intCast(y)) - 3;
                const high_distance = (@as(i32, @intCast(upper)) - @as(i32, @intCast(section))) * 4 - @as(i32, @intCast(y));
                const selected = if (mask & bit != 0) section else if (below == 0) upper else if (above == 0 or low_distance <= high_distance) lower else upper;
                const source_y = if (selected < section) 3 else if (selected > section) 0 else y;
                const dy = (@as(i32, @intCast(selected)) - @as(i32, @intCast(section))) * 4 + @as(i32, @intCast(source_y)) - @as(i32, @intCast(y));
                assert(mask & (@as(u32, 1) << @intCast(selected)) != 0);
                const absolute_y: i32 = @intCast(selected * 4 + source_y);
                const local_y: i32 = @intCast(y);
                if (selected == section) {
                    minimum = current;
                    maximum = current;
                } else if (selected < section) {
                    minimum = @max(minimum, -@divFloor(-(absolute_y - local_y), 4));
                    if (above != 0) maximum = @min(maximum, @divFloor(@divFloor(absolute_y + @as(i32, @intCast(upper * 4)), 2) - local_y, 4));
                } else {
                    maximum = @min(maximum, @divFloor(absolute_y - local_y, 4));
                    if (below != 0) minimum = @max(minimum, -@divFloor(-(@divFloor(@as(i32, @intCast(lower * 4 + 3)) + absolute_y, 2) + 1 - local_y), 4));
                }
                candidates[column][y] = .{ .y = @intCast(source_y), .absolute_y = @intCast(absolute_y), .distance = @intCast(dy * dy) };
            }
        }
        assert(minimum <= current and maximum >= current);
        if (active == 0) return .{ .value = null, .minimum = minimum, .maximum = maximum };
        const Distance = @Vector(16, i16);
        comptime {
            const span = section_views.maximum_sections * 4 - 1;
            assert(span * span + 2 * 4 * 4 <= std.math.maxInt(i16));
            assert(span * 8 * (section_views.maximum_sections - 1) <= std.math.maxInt(i16));
        }
        const Columns = @Vector(16, u8);
        var pending: u16 = undefined;
        var plan: Plan = .{ .columns = undefined, .rows = undefined, .active = @splat(0), .minimum = 0, .maximum = 0 };
        var first_y: Distance = undefined;
        for ([_]usize{ 0, 3, 1, 2 }) |y| {
            var distance: Distance = @splat(std.math.maxInt(i16));
            var selected: Columns = @splat(0);
            var selected_y: Distance = @splat(0);
            pending = active;
            while (pending != 0) : (pending &= pending - 1) {
                const column = @ctz(pending);
                const squared = @as(Distance, @intCast(horizontal[column].distance)) + @as(Distance, @splat(candidates[column][y].distance));
                const closer = squared < distance;
                distance = @select(i16, closer, squared, distance);
                selected = @select(u8, closer, @as(Columns, @splat(@intCast(column))), selected);
                selected_y = @select(i16, closer, @as(Distance, @splat(candidates[column][y].absolute_y)), selected_y);
            }
            // Squared-distance differences are linear in section height. Preserve every winner and its tie order.
            if (minimum != maximum) {
                pending = active;
                while (pending != 0) : (pending &= pending - 1) {
                    const column = @ctz(pending);
                    const tied = @as(Columns, @splat(@intCast(column))) < selected;
                    const margin = @as(Distance, @intCast(horizontal[column].distance)) + @as(Distance, @splat(candidates[column][y].distance)) - distance - @as(Distance, @intFromBool(tied));
                    assert(@reduce(.And, margin >= @as(Distance, @splat(0))));
                    const delta = @as(Distance, @splat(candidates[column][y].absolute_y)) - selected_y;
                    const upper = (delta > @as(Distance, @splat(0))) & (margin < delta * @as(Distance, @splat(@intCast(8 * (maximum - current)))));
                    const lower = (delta < @as(Distance, @splat(0))) & (margin < -delta * @as(Distance, @splat(@intCast(8 * (current - minimum)))));
                    var violations: u16 = @bitCast(upper | lower);
                    const margins: [16]i16 = margin;
                    const deltas: [16]i16 = delta;
                    while (violations != 0) : (violations &= violations - 1) {
                        const cell = @ctz(violations);
                        const steps: i32 = @intCast(@as(u32, @intCast(margins[cell])) / (8 * @abs(deltas[cell])));
                        if (deltas[cell] > 0) maximum = @min(maximum, current + steps) else minimum = @max(minimum, current - steps);
                    }
                }
            }
            if (y == 0) first_y = selected_y;
            // A source winning at both vertical endpoints wins between them because squared-distance differences are affine.
            if (y == 3 and @reduce(.And, selected == plan.columns[0]) and @reduce(.And, selected_y == first_y)) {
                plan.plane = true;
                break;
            }
            plan.columns[y] = selected;
            var values: @Vector(16, u16) = @splat(0);
            pending = active;
            while (pending != 0) : (pending &= pending - 1) {
                const column = @ctz(pending);
                if (!@reduce(.Or, selected == @as(Columns, @splat(@intCast(column))))) continue;
                plan.active[y] |= @as(u16, 1) << @intCast(column);
                plan.rows[y][column] = candidates[column][y].absolute_y;
                const candidate = candidates[column][y];
                const row = self.source.get(self.count, column, candidate.absolute_y / 4).?.row(candidate.y);
                const projected = projectRow(row, column);
                const chosen = selected == @as(Columns, @splat(@intCast(column)));
                values = @select(u16, chosen, @as(@Vector(16, u16), projected), values);
            }
            output[y * 16 ..][0..16].* = values;
        }
        assert(minimum <= current and maximum >= current);
        plan.minimum = minimum;
        plan.maximum = maximum;
        if (entry) |cached| cached.* = .{ .valid = true, .disclosed = nearest, .count = @intCast(self.count), .section = @intCast(section), .plan = plan };
        return .{ .value = if (plan.plane) .{ .plane = output[0..16] } else .{ .values = output }, .minimum = minimum, .maximum = maximum };
    }

    fn localProjection(self: *const BiomeNeighborhood, section: usize, output: *[64]u16) ?Projected {
        const mask = self.disclosed[4];
        if (mask == 0) return null;
        const bit = @as(u32, 1) << @intCast(section);
        if (mask & bit != 0) return .{ .value = self.source.get(self.count, 4, section).?, .minimum = @intCast(section), .maximum = @intCast(section) };
        const below = mask & (bit - 1);
        const above = mask & ~(bit - 1);
        const lower_bit = if (below == 0) @as(u32, 0) else @as(u32, 1) << @intCast(31 - @clz(below));
        const upper_bit = above & (0 -% above);
        const gap = (if (upper_bit == 0) std.math.maxInt(u32) else upper_bit - 1) & ~(if (lower_bit == 0) @as(u32, 0) else lower_bit | (lower_bit - 1));
        for (self.disclosed) |neighbor| if (neighbor & gap != 0) return null;
        // Neighbors have no closer vertical source and always have positive horizontal distance.
        const lower: usize = if (below == 0) 0 else 31 - @clz(below);
        const upper: usize = if (above == 0) 0 else @ctz(above);
        const bottom = if (below == 0) upper else if (above == 0 or (section - lower) * 4 - 3 <= (upper - section) * 4) lower else upper;
        const top = if (below == 0) upper else if (above == 0 or (section - lower) * 4 <= (upper - section) * 4 - 3) lower else upper;
        var minimum: i32 = if (below == 0) 0 else @intCast(lower + 1);
        var maximum: i32 = if (above == 0) @intCast(self.count - 1) else @intCast(upper - 1);
        if (below != 0 and above != 0) {
            const sum: i32 = @intCast((lower + upper) * 4);
            if (bottom != top) {
                minimum = @intCast(section);
                maximum = @intCast(section);
            } else if (bottom == lower) maximum = @min(maximum, @divFloor(sum - 3, 8)) else minimum = @max(minimum, @divFloor(sum + 3, 8) + 1);
        }
        assert(minimum <= section and maximum >= section);
        const first_biome = self.source.get(self.count, 4, bottom).?;
        if (bottom == top and first_biome == .constant) return .{ .value = first_biome, .minimum = minimum, .maximum = maximum };
        if (bottom == top) {
            output[0..16].* = first_biome.row(if (bottom < section) 3 else 0);
            return .{ .value = .{ .plane = output[0..16] }, .minimum = minimum, .maximum = maximum };
        }
        const last_biome = if (bottom == top) first_biome else self.source.get(self.count, 4, top).?;
        for (0..4) |y| {
            const selected = if (below == 0) upper else if (above == 0 or (section - lower) * 4 + y - 3 <= (upper - section) * 4 - y) lower else upper;
            const source_y: u2 = if (selected < section) 3 else 0;
            output[y * 16 ..][0..16].* = (if (selected == bottom) first_biome else last_biome).row(source_y);
        }
        return .{ .value = .{ .values = output }, .minimum = minimum, .maximum = maximum };
    }
};

pub fn materialProperties(allocator: std.mem.Allocator, blocks: *const BlockProperties) ![]const u8 {
    const properties = try allocator.alloc(u8, game_data.registry.block_state_to_block.len);
    for (properties, 0..) |*value, state| value.* = @as(u8, @intFromBool(isAir(@intCast(state)))) |
        (@as(u8, @intFromBool(game_data.registry.stateContainsFluid(@intCast(state)))) << 1) |
        (@as(u8, @intFromBool(blocks.entityName(@intCast(state)) != null)) << 2);
    return properties;
}

pub const Sections = union(enum) {
    pub const Baked = struct { view: *const chunks.Light.View };
    loaded: []const section_views.Section,
    baked: Baked,

    pub fn count(self: Sections) usize {
        return switch (self) {
            .loaded => |values| values.len,
            .baked => |value| value.view.header.count,
        };
    }

    /// `generation` names the preparation that reads a baked frame.
    fn metadata(self: Sections, output: []section_views.Section, biome_selection: u32, generation: u64) []const section_views.Section {
        if (self == .loaded) return self.loaded;
        const view = self.baked.view;
        assert(output.len >= view.header.count);
        for (output[0..view.header.count], 0..) |*section, index| {
            const uniform = view.header.uniform & (@as(u32, 1) << @intCast(index)) != 0;
            const state = view.header.states[index];
            section.* = if (uniform) .{ .stamp = .{ .constant = state }, .view = .{ .uniform = state } } else .{ .stamp = .{ .generation = generation, .index = index, .storage = .baked }, .view = .unavailable };
            section.biomes = if (biome_selection & (@as(u32, 1) << @intCast(index)) == 0) null else if (view.biome(4, index)) |biome| switch (biome) {
                .uniform => |value| .{ .constant = value },
                .dense => |bytes| .{ .encoded = .{ .bytes = bytes } },
                .palette => |values| .{ .palette = values },
            } else null;
        }
        return output[0..view.header.count];
    }
};

pub const Chunk = struct {
    world: u32 = 0,
    x: i32,
    z: i32,
    sections: Sections,
    biome: i32,
    minimum_section: i32,
    workspace: *Workspace,
    light: lighting.Data,
    disclosure: u32 = std.math.maxInt(u32),
    biome_disclosure: u32 = std.math.maxInt(u32),
    biome_neighbors: ?*const BiomeNeighborhood = null,
    concealment: u16 = 0,
    frontier: u32 = 0,
};

pub const Prepared = struct {
    chunk: Chunk,
    sections: []const section_views.Section,
    maximum_size: usize,
    preparation: u64,
};

/// Source frames and encoding workspaces remain borrowed until this packet is encoded.
pub const Delivery = struct {
    packet: Prepared,
    owner: *delivery_cache.Workspace,
    generation: u64,

    pub fn maximumSize(self: *const Delivery) usize {
        return self.packet.maximum_size;
    }

    pub fn writePacket(self: *const Delivery, frontend: *packets.Packets, protocol: i32, packet: *sessions.Service.Packet, definition: *const sessions.Protocol) ![]u8 {
        const workspace = self.packet.chunk.workspace;
        assert(workspace.preparation == self.packet.preparation and self.owner.active and self.owner.generation == self.generation);
        const compressed = try frontend.writePacket(write_delivery, protocol, packet.bytes, .{ self, definition });
        // Its whole length is charged against the reservation, which must hold it.
        if (workspace.fragments.decoded > packet.bytes.len) return error.PacketTooLarge;
        packet.prepare(workspace.fragments.decoded);
        return compressed;
    }
};

pub const write = .{ writeLegacy, writeFluidCount, writeByteMasks };

fn deliverySpace(cache: *const delivery_cache.Workspace) error{ DeliveryDeferred, DeliveryRecordTooLarge } {
    return if (cache.used == 0) error.DeliveryRecordTooLarge else error.DeliveryDeferred;
}

/// Both heightmaps after their count, from the words a column packed.
fn writeHeightmaps(writer: *std.Io.Writer, sections: usize, words: []const u8) !void {
    var pair: [chunks.Prepared.Heightmap.packet_bytes]u8 = undefined;
    try writer.writeAll(chunks.Prepared.Heightmap.packetPair(sections, words, &pair));
}

fn storedHeightmap(chunk: Chunk) ?chunks.Light.Heightmap {
    if (chunk.frontier != 0 or chunk.sections != .baked) return null;
    const view = chunk.sections.baked.view;
    const heightmap = view.heightmap orelse return null;
    if (heightmap.sections & ~chunk.disclosure != 0) return null;
    const all: u32 = @truncate((@as(u64, 1) << @intCast(view.header.count)) - 1);
    if (!isAir(chunk.concealment) and chunk.disclosure & all != all) return null;
    return heightmap;
}

pub const write_delivery = .{ writeLegacyDelivery, writeFluidDelivery, writeByteMaskDelivery };

fn writeLegacyDelivery(packet: wire_1_21_5.play.toClient.packet_level_chunk_with_light.Writer, registry: packets.Registry, prepared: *const Delivery, protocol: *const sessions.Protocol) ![]u8 {
    return encodeDelivery(packet._cursor, registry, prepared, protocol, false, .longs);
}

fn writeFluidDelivery(packet: wire_26_1.play.toClient.packet_level_chunk_with_light.Writer, registry: packets.Registry, prepared: *const Delivery, protocol: *const sessions.Protocol) ![]u8 {
    return encodeDelivery(packet._cursor, registry, prepared, protocol, true, .longs);
}

/// 26.3 writes the light masks as bytes.
fn writeByteMaskDelivery(packet: wire_26_3.play.toClient.packet_level_chunk_with_light.Writer, registry: packets.Registry, prepared: *const Delivery, protocol: *const sessions.Protocol) ![]u8 {
    return encodeDelivery(packet._cursor, registry, prepared, protocol, true, .bytes);
}

fn encodeDelivery(cursor: support.cursor.State(.write), registry: packets.Registry, delivery: *const Delivery, protocol: *const sessions.Protocol, comptime fluids: bool, comptime masks: lighting.Masks) ![]u8 {
    assert(delivery.owner.active and delivery.owner.generation == delivery.generation);
    const prepared = &delivery.packet;
    const chunk = prepared.chunk;
    const workspace = chunk.workspace;
    assert(workspace.preparation == prepared.preparation);
    const mapping = try workspace.mapping(protocol);
    const prefix = cursor.buffer.len - cursor.rest.len;
    var header: [5]u8 = undefined;
    assert(prefix <= header.len);
    @memcpy(header[0..prefix], cursor.buffer[0..prefix]);
    const stream = &workspace.fragments;
    stream.* = try .begin(cursor.buffer);
    const writer = &stream.writer;
    try writer.writeAll(header[0..prefix]);
    try writer.writeInt(i32, chunk.x, .big);
    try writer.writeInt(i32, chunk.z, .big);
    const heightmap = storedHeightmap(chunk);
    const column = if (heightmap == null) workspace.prepareColumn(prepared.sections) else null;
    try varint(writer, chunks.Prepared.Heightmap.kinds.len);
    if (heightmap) |value| try stream.append(value.packet) else try writeHeightmaps(writer, prepared.sections.len, column.?.heightmap[0..column.?.heightmap_bytes]);
    // The stream is one block under one table, so nothing is patched once written. A counting
    // pass finds the length that goes ahead of the sections.
    var scratch: [256]u8 = undefined;
    var counter = deflate.fragments.Stream.counter(&scratch);
    try writeSections(&counter, registry, prepared, mapping, protocol, fluids);
    const length = counter.count();
    assert(length < 1 << 21);
    const length_bytes: [3]u8 = .{ @as(u8, @truncate(length & 127)) | 128, @as(u8, @truncate(length >> 7 & 127)) | 128, @intCast(length >> 14) };
    try writer.writeAll(&length_bytes);
    const start = stream.count();
    try writeSections(stream, registry, prepared, mapping, protocol, fluids);
    assert(stream.count() - start == length);
    try writeSectionEntities(writer, prepared, protocol, mapping);
    var light = chunk.light;
    light.disclosure &= chunk.disclosure;
    try light.writeFragments(stream, workspace.uniform_light, masks);
    assert(stream.count() <= prepared.maximum_size);
    return stream.finish();
}

/// Section data, into the packet or into a counter of its length.
fn writeSections(stream: *deflate.fragments.Stream, registry: packets.Registry, prepared: *const Prepared, mapping: *Workspace.Mapping, protocol: *const sessions.Protocol, comptime fluids: bool) !void {
    const chunk = prepared.chunk;
    const workspace = chunk.workspace;
    const writer = &stream.writer;
    var index: usize = 0;
    while (index < prepared.sections.len) : (index += 1) {
        const section = prepared.sections[index];
        if (section.view == .uniform) {
            const biome: ?u16 = if (section.biomes) |values| if (values == .constant) values.constant else null else @intCast(chunk.biome);
            if (biome) |value| {
                var end = index + 1;
                while (end < prepared.sections.len) : (end += 1) {
                    const next = prepared.sections[end];
                    const next_biome: ?u16 = if (next.biomes) |values| if (values == .constant) values.constant else null else @intCast(chunk.biome);
                    if (next.view != .uniform or next.view.uniform != section.view.uniform or next_biome == null or next_biome.? != value) break;
                }
                if (end - index > 1) {
                    var bytes: [16]u8 = undefined;
                    var pattern: std.Io.Writer = .fixed(&bytes);
                    try writeUniformBlock(&pattern, registry, section.view.uniform, fluids);
                    try pattern.writeByte(0);
                    try varint(&pattern, try mapping.biome(protocol, value));
                    if (workspace.section_runs.get(&workspace.uniform_light.baker, pattern.buffered(), end - index)) |fragment| {
                        try stream.append(fragment);
                    } else try writer.splatBytesAll(pattern.buffered(), end - index);
                    index = end - 1;
                    continue;
                }
            }
        }
        if (section.view == .uniform) {
            try writeUniformBlock(writer, registry, section.view.uniform, fluids);
        } else try writeBakedSection(stream, registry, workspace, workspace.summaryAt(index), fluids);
        if (section.biomes) |values| {
            try writeBiomes(writer, values, protocol, mapping, workspace);
        } else {
            try writer.writeByte(0);
            try varint(writer, try mapping.biome(protocol, @intCast(chunk.biome)));
        }
    }
}

/// The block entities of the disclosed sections, from their summaries, each with what clients are
/// sent of it as it was read when the column was prepared.
fn writeSectionEntities(writer: *std.Io.Writer, prepared: *const Prepared, protocol: *const sessions.Protocol, mapping: *Workspace.Mapping) !void {
    const chunk = prepared.chunk;
    const workspace = chunk.workspace;
    var count: i32 = 0;
    var counting: Workspace.EntityIterator = .init(workspace, chunk, prepared.sections);
    while (counting.next()) |entity| count += @intFromBool(try mapping.blockEntity(protocol, workspace.blocks, entity.state) != null);
    try varint(writer, count);
    const data = &workspace.data;
    var read: usize = 0;
    var entities: Workspace.EntityIterator = .init(workspace, chunk, prepared.sections);
    while (entities.next()) |entity| {
        var tag: []const u8 = &empty_compound;
        if (data.source != null and workspace.blocks.carriesData(entity.state)) {
            const span = data.spans[read];
            read += 1;
            if (span.length != 0) tag = data.bytes[span.offset..][0..span.length];
        }
        const kind = try mapping.blockEntity(protocol, workspace.blocks, entity.state) orelse continue;
        try writer.writeByte(@intCast(((entity.cell % 16) << 4) | ((entity.cell / 16) % 16)));
        try writer.writeInt(i16, @intCast(entity.base + @as(i32, entity.cell / 256)), .big);
        try varint(writer, kind);
        try writer.writeAll(tag);
    }
    assert(read == data.count);
}

const empty_compound = [_]u8{ 10, 0 };

/// A block entity type's wire id in a client's release, none where the release has no such type.
pub fn blockEntityType(protocol: *const sessions.Protocol, name: []const u8) ?i32 {
    return protocol.registryId("minecraft:block_entity_type", name) catch null;
}

/// What clients are sent of the block entities of the column last prepared, read from the store as
/// it was prepared: for each that carries data, in the order the packet lists them, where its bytes
/// are, none for one without.
const BlockEntityData = struct {
    const Span = struct { offset: u32, length: u32 };

    source: ?*chunks.Chunks = null,
    bytes: []u8 = &.{},
    used: usize = 0,
    spans: []Span = &.{},
    count: usize = 0,
    /// Bytes past the empty compounds they are in place of.
    extra: usize = 0,
    /// More than a packet holds: the column cannot be sent.
    overflowed: bool = false,
};

/// A baked section as every protocol sends it: the header coded as it is written, then the
/// words as the frame holds them. Only a direct section writes words of its own, since they
/// carry the protocol's state numbers.
fn writeBakedSection(stream: *deflate.fragments.Stream, registry: packets.Registry, workspace: *Workspace, summary: *const Workspace.Summary, comptime fluids: bool) !void {
    const writer = &stream.writer;
    const baked = summary.baked.?;
    try writer.writeInt(u16, summary.state.count, .big);
    if (fluids) try writer.writeInt(u16, summary.state.fluid_count, .big);
    if (baked.bits == 16) {
        const bits = registry.block_state_bits;
        try writer.writeByte(bits);
        _ = try workspace.word_decoder.decode(baked.words, &workspace.direct_words);
        const per_word: usize = 64 / bits;
        for (0..(4096 + per_word - 1) / per_word) |word| {
            var value: u64 = 0;
            for (0..per_word) |lane| {
                const cell = word * per_word + lane;
                if (cell >= 4096) break;
                const state = std.mem.readInt(u16, workspace.direct_words[cell * 2 ..][0..2], .big);
                value |= @as(u64, @intCast(try registry.blockState(state))) << @intCast(lane * bits);
            }
            try writer.writeInt(u64, value, .big);
        }
        return;
    }
    try writer.writeByte(baked.bits);
    try varint(writer, @intCast(summary.state.palette_len));
    for (0..summary.state.palette_len) |rank| try varint(writer, try registry.blockState(baked.state(rank)));
    try stream.append(baked.words);
}

fn writeUniformBlock(writer: *std.Io.Writer, registry: packets.Registry, state: u16, comptime fluids: bool) !void {
    try writer.writeInt(u16, if (isAir(state)) 0 else 4096, .big);
    if (fluids) try writer.writeInt(u16, if (game_data.registry.stateContainsFluid(state)) 4096 else 0, .big);
    try writer.writeByte(0);
    try varint(writer, try registry.blockState(state));
}

fn writeLegacy(packet: wire_1_21_5.play.toClient.packet_level_chunk_with_light.Writer, registry: packets.Registry, prepared: *const Prepared, protocol: *const sessions.Protocol) ![]u8 {
    return encode(packet._cursor, registry, prepared, protocol, false, .longs);
}

fn writeFluidCount(packet: wire_26_1.play.toClient.packet_level_chunk_with_light.Writer, registry: packets.Registry, prepared: *const Prepared, protocol: *const sessions.Protocol) ![]u8 {
    return encode(packet._cursor, registry, prepared, protocol, true, .longs);
}

fn writeByteMasks(packet: wire_26_3.play.toClient.packet_level_chunk_with_light.Writer, registry: packets.Registry, prepared: *const Prepared, protocol: *const sessions.Protocol) ![]u8 {
    return encode(packet._cursor, registry, prepared, protocol, true, .bytes);
}

// The schema exposes chunkData as opaque bytes, so section encoding must handle the 26.1 fluid count.
fn encode(cursor: support.cursor.State(.write), registry: packets.Registry, prepared: *const Prepared, protocol: *const sessions.Protocol, comptime write_fluid_count: bool, comptime masks: lighting.Masks) ![]u8 {
    const chunk = prepared.chunk;
    assert(chunk.workspace.preparation == prepared.preparation);
    const x = chunk.x;
    const z = chunk.z;
    const sections = prepared.sections;
    assert(chunk.light.count == sections.len + 2);
    // Retention must describe the final disclosure encoded below.
    assert((chunk.light.retained[0] | chunk.light.retained[1]) == 0 or
        chunk.light.disclosure & ~chunk.disclosure & ((@as(u32, 1) << @intCast(sections.len)) - 1) == 0);
    const biome = chunk.biome;
    if (biome < 0 or biome >= game_data.registry.biome_names.len) return error.UnsupportedBiome;
    const mapping = try chunk.workspace.mapping(protocol);
    const wire_biome = try mapping.biome(protocol, @intCast(biome));
    const output = cursor.buffer;
    var plain: std.Io.Writer = .fixed(output);
    plain.end = output.len - cursor.rest.len;
    const writer = &plain;
    try writer.writeInt(i32, x, .big);
    try writer.writeInt(i32, z, .big);
    const workspace = chunk.workspace;
    const column = workspace.prepareColumn(sections);
    try varint(writer, chunks.Prepared.Heightmap.kinds.len);
    try writeHeightmaps(writer, sections.len, column.heightmap[0..column.heightmap_bytes]);

    const length_offset = writer.end;
    try writer.splatByteAll(0, 3);
    const data_start = writer.end;
    const palette_indices = &workspace.palette_indices;

    var section_cursor: usize = 0;
    while (section_cursor < sections.len) : (section_cursor += 1) {
        const snapshot = &sections[section_cursor];
        const summary = workspace.summaryAt(section_cursor);
        const section: section_views.Section.View = if (summary.baked != null) .unavailable else snapshot.view;
        const count = summary.state.count;
        const fluid_count = summary.state.fluid_count;
        const palette_len: usize = summary.state.palette_len;
        const palette = &summary.palette;
        const direct = summary.state.direct;
        if (section == .uniform) {
            const uniform_biome: ?u16 = if (snapshot.biomes) |values| if (values == .constant) values.constant else null else @intCast(biome);
            if (uniform_biome) |value| {
                var end = section_cursor + 1;
                while (end < sections.len) : (end += 1) {
                    const next = sections[end];
                    if (next.view != .uniform or next.view.uniform != section.uniform) break;
                    const next_biome: ?u16 = if (next.biomes) |values| if (values == .constant) values.constant else null else @intCast(biome);
                    if (next_biome == null or next_biome.? != value) break;
                }
                if (end - section_cursor > 1) {
                    var bytes: [16]u8 = undefined;
                    var uniform: std.Io.Writer = .fixed(&bytes);
                    try uniform.writeInt(u16, count, .big);
                    if (write_fluid_count) try uniform.writeInt(u16, fluid_count, .big);
                    try uniform.writeByte(0);
                    try varint(&uniform, try registry.blockState(section.uniform));
                    try uniform.writeByte(0);
                    try varint(&uniform, try mapping.biome(protocol, value));
                    try writer.splatBytesAll(uniform.buffered(), end - section_cursor);
                    section_cursor = end - 1;
                    continue;
                }
            }
        }
        const indexed = !direct and section != .unavailable and section != .uniform and !(section == .encoded and section.encoded.paletteCount() == palette_len);
        if (indexed) for (palette[0..palette_len], 0..) |state, index| {
            palette_indices[state] = @intCast(index);
        };
        defer if (indexed) {
            for (palette[0..palette_len]) |state| palette_indices[state] = std.math.maxInt(u16);
        };

        try writer.writeInt(u16, count, .big);
        if (write_fluid_count) try writer.writeInt(u16, fluid_count, .big);

        if (palette_len == 1 and !direct) {
            try writer.writeByte(0);
            try varint(writer, try registry.blockState(section.get(0)));
        } else {
            const bits: u8 = if (direct) registry.block_state_bits else @intCast(@max(4, std.math.log2_int_ceil(usize, palette_len)));
            try writer.writeByte(bits);

            if (!direct) {
                try varint(writer, @intCast(palette_len));

                const bytes = try writer.writableSliceGreedy(palette_len * 5);
                var used: usize = 0;
                for (0..palette_len) |rank| {
                    var number: u32 = @bitCast(try registry.blockState(summary.paletteState(rank)));
                    while (number >= 128) : (number >>= 7) {
                        bytes[used] = @as(u8, @truncate(number & 127)) | 128;
                        used += 1;
                    }
                    bytes[used] = @intCast(number);
                    used += 1;
                }
                writer.advance(used);
            }

            if (section == .unavailable) {
                const baked = summary.baked.?.*;
                if (!direct) {
                    assert(bits == baked.bits);
                    const destination = try writer.writableSlice(baked.words.decoded);
                    _ = try workspace.word_decoder.decode(baked.words, destination);
                } else {
                    _ = try workspace.word_decoder.decode(baked.words, &workspace.direct_words);
                    const per_word: usize = 64 / bits;
                    for (0..(4096 + per_word - 1) / per_word) |word| {
                        var value: u64 = 0;
                        for (0..per_word) |lane| {
                            const cell = word * per_word + lane;
                            if (cell >= 4096) break;
                            const state = std.mem.readInt(u16, workspace.direct_words[cell * 2 ..][0..2], .big);
                            value |= @as(u64, @intCast(try registry.blockState(state))) << @intCast(lane * bits);
                        }
                        try writer.writeInt(u64, value, .big);
                    }
                }
            } else if (section == .encoded and !direct and section.encoded.paletteCount() == palette_len) {
                switch (bits) {
                    inline 4, 5, 6, 7, 8 => |width| try writePacked(writer, section.encoded, width),
                    else => unreachable,
                }
            } else if (bits == 4 and !direct) {
                try writePaletted4(writer, section, palette_indices, @intCast(palette_len));
            } else {
                const per_word: usize = 64 / bits;
                for (0..(4096 + per_word - 1) / per_word) |word| {
                    var value: u64 = 0;

                    for (0..per_word) |i| {
                        const index = word * per_word + i;

                        if (index < 4096) {
                            const state = section.get(@intCast(index));
                            const encoded: u32 = if (direct) @intCast(try registry.blockState(state)) else palette_indices[state];
                            assert(direct or encoded < palette_len);
                            value |= @as(u64, encoded) << @intCast(i * bits);
                        }
                    }

                    try writer.writeInt(u64, value, .big);
                }
            }
        }

        if (snapshot.biomes) |values| {
            try writeBiomes(writer, values, protocol, mapping, workspace);
        } else {
            try writer.writeByte(0);
            try varint(writer, wire_biome);
        }
    }

    const length: u32 = @intCast(writer.end - data_start);
    var length_bytes: [3]u8 = undefined;
    length_bytes[0] = @as(u8, @truncate(length & 127)) | 128;
    length_bytes[1] = @as(u8, @truncate((length >> 7) & 127)) | 128;
    length_bytes[2] = @intCast(length >> 14);
    @memcpy(output[length_offset..][0..3], &length_bytes);
    // Only those whose type the client's release has.
    var entities: usize = 0;
    for (sections, 0..) |section, section_index| {
        const summary = workspace.summaryAt(section_index);
        if (summary.state.block_entities == 0) continue;
        if (summary.baked) |baked| {
            for (0..baked.entities.len / 4) |entity| {
                const state = std.mem.readInt(u16, baked.entities[entity * 4 + 2 ..][0..2], .little);
                const name = workspace.blocks.entityName(state) orelse return error.UnsupportedBlockEntity;
                entities += @intFromBool(blockEntityType(protocol, name) != null);
            }
            continue;
        }
        for (summary.entities, 0..) |word, at| {
            var remaining = word;
            while (remaining != 0) {
                const index = at * 64 + @ctz(remaining);
                remaining &= remaining - 1;
                entities += @intFromBool(blockEntityType(protocol, workspace.blocks.entityName(section.view.get(@intCast(index))).?) != null);
            }
        }
    }
    try varint(writer, @intCast(entities));
    for (sections, 0..) |section, section_index| {
        const summary = workspace.summaryAt(section_index);
        if (summary.state.block_entities == 0) continue;
        if (summary.baked) |baked| {
            for (0..baked.entities.len / 4) |entity| {
                const index = std.mem.readInt(u16, baked.entities[entity * 4 ..][0..2], .little);
                const state = std.mem.readInt(u16, baked.entities[entity * 4 + 2 ..][0..2], .little);
                const name = workspace.blocks.entityName(state) orelse return error.UnsupportedBlockEntity;
                const kind = blockEntityType(protocol, name) orelse continue;
                try writer.writeByte(@intCast(((index % 16) << 4) | ((index / 16) % 16)));
                try writer.writeInt(i16, @intCast((chunk.minimum_section + @as(i32, @intCast(section_index))) * 16 + @as(i32, @intCast(index / 256))), .big);
                try varint(writer, kind);
                try writer.writeAll(&.{ 10, 0 });
            }
            continue;
        }
        for (workspace.summaryAt(section_index).entities, 0..) |word, at| {
            var remaining = word;
            while (remaining != 0) {
                const index = at * 64 + @ctz(remaining);
                remaining &= remaining - 1;
                const name = workspace.blocks.entityName(section.view.get(@intCast(index))).?;
                const kind = blockEntityType(protocol, name) orelse continue;
                try writer.writeByte(@intCast(((index % 16) << 4) | ((index / 16) % 16)));
                try writer.writeInt(i16, @intCast((chunk.minimum_section + @as(i32, @intCast(section_index))) * 16 + @as(i32, @intCast(index / 256))), .big);
                try varint(writer, kind);
                try writer.writeAll(&.{ 10, 0 });
            }
        }
    }
    var light = chunk.light;
    light.disclosure &= chunk.disclosure;
    try light.write(writer, masks);
    assert(writer.end <= prepared.maximum_size);
    return output[0..writer.end];
}

fn writePaletted4(writer: *std.Io.Writer, view: section_views.Section.View, palette: *const [1 << game_data.registry.block_state_bits]u16, count: u16) !void {
    assert(count >= 2 and count <= 16);
    const output = try writer.writableSlice(256 * 8);
    for (0..256) |row| {
        const states = view.row(@intCast(row));
        var ranks: @Vector(16, u16) = undefined;
        inline for (0..16) |lane| ranks[lane] = palette[states[lane]];
        assert(@reduce(.Max, ranks) < count);
        var word: u64 = 0;
        inline for (0..16) |lane| word |= @as(u64, ranks[lane]) << (4 * lane);
        std.mem.writeInt(u64, output[row * 8 ..][0..8], word, .big);
    }
}

fn writePacked(writer: *std.Io.Writer, view: chunks.encoding.Packed, comptime bits: u8) !void {
    if (bits == 4) {
        const output = try writer.writableSlice(2048);
        for (0..64) |group| {
            const words: @Vector(4, u64) = view.nibbles(@intCast(group));
            const wire_words = if (builtin.cpu.arch.endian() == .little) @byteSwap(words) else words;
            @memcpy(output[group * 32 ..][0..32], std.mem.asBytes(&wire_words));
        }
        return;
    }
    const per_word: usize = 64 / bits;
    const count = (4096 + per_word - 1) / per_word;
    const output = try writer.writableSlice(count * 8);
    var row: usize = 128;
    var ranks: [32]u16 = undefined;
    for (0..count) |word| {
        var value: u64 = 0;
        inline for (0..per_word) |lane| {
            const index = word * per_word + lane;
            if (index < 4096) {
                if (index / ranks.len != row) {
                    row = index / ranks.len;
                    ranks = view.ranks(@intCast(row));
                }
                value |= @as(u64, ranks[index % ranks.len]) << (lane * bits);
            }
        }
        std.mem.writeInt(u64, output[word * 8 ..][0..8], value, .big);
    }
}

fn varint(writer: *std.Io.Writer, value: i32) !void {
    var number: u32 = @bitCast(value);

    while (number >= 128) : (number >>= 7) try writer.writeByte(@as(u8, @truncate(number & 127)) | 128);
    try writer.writeByte(@intCast(number));
}

/// Block properties for tests, with block entities in chests and furnaces as vanilla
/// content defines them. Encoding reads no light.
fn testBlocks(allocator: std.mem.Allocator) !*BlockProperties {
    const count = game_data.registry.block_state_to_block.len;
    const light = try allocator.alloc(light_engine.Properties, count);
    @memset(light, .{ .opacity = 0, .emission = 0, .faces = @splat(0) });
    const entities = try allocator.alloc(?u8, count);
    const chest = game_data.registry.block_state_to_block[game_data.registry.block_chest_default_state];
    const furnace = game_data.registry.block_state_to_block[game_data.registry.block_furnace_default_state];
    for (entities, 0..) |*entity, state| {
        const block = game_data.registry.block_state_to_block[state];
        entity.* = if (block == chest) 0 else if (block == furnace) 1 else null;
    }
    const blocks = try allocator.create(BlockProperties);
    blocks.* = .init(.{ .states = light, .faces = 1, .occlusion = &.{0} }, entities, try allocator.dupe(BlockProperties.EntityType, &.{ .{ .name = "minecraft:chest" }, .{ .name = "minecraft:furnace" } }));
    return blocks;
}

test "stored bitplanes produce protocol words without changing block states" {
    var raw: [chunks.encoding.maximum_decoded_bytes]u8 = undefined;
    var storage_bytes: [chunks.encoding.maximum_decoded_bytes]u8 = undefined;
    var actual: [8192]u8 = undefined;
    raw[0] = 1;
    inline for (.{ 4, 5, 6, 7, 8 }) |bits| {
        for ([_]usize{ (@as(usize, 1) << (bits - 1)) + 1, @as(usize, 1) << bits }) |count| {
            for (0..4096) |index| std.mem.writeInt(u16, raw[1 + index * 2 ..][0..2], @intCast((index * 31 + index / 19) % count), .little);
            const bytes = try chunks.encoding.encode(raw[0..chunks.encoding.dense_block_bytes], &storage_bytes);
            const view = try chunks.encoding.Packed.init(bytes);
            var writer: std.Io.Writer = .fixed(&actual);
            try writePacked(&writer, view, bits);
            const per_word = 64 / bits;
            for (0..4096) |index| {
                const word = std.mem.readInt(u64, actual[index / per_word * 8 ..][0..8], .big);
                const rank = (word >> @intCast(index % per_word * bits)) & ((@as(u64, 1) << bits) - 1);
                try std.testing.expectEqual(view.get(@intCast(index)), view.state(@intCast(rank)));
            }
        }
    }
}

test "four bit packet words match scalar encoding for every section layout" {
    const dense = try std.testing.allocator.alloc(u16, 4096);
    defer std.testing.allocator.free(dense);
    const strided = try std.testing.allocator.alloc(u16, 16 * section_views.side * section_views.side);
    defer std.testing.allocator.free(strided);
    const palette = try std.testing.allocator.create([1 << game_data.registry.block_state_bits]u16);
    defer std.testing.allocator.destroy(palette);
    @memset(palette, std.math.maxInt(u16));
    var chunk: [8193]u8 = undefined;
    chunk[0] = 1;
    var actual: [2048]u8 = undefined;
    var expected: [2048]u8 = undefined;
    for ([_]u16{ 2, 3, 8, 16 }) |count| {
        for (0..count) |rank| palette[200 + rank * 17] = count - 1 - @as(u16, @intCast(rank));
        for (dense, 0..) |*value, index| {
            value.* = @intCast(200 + ((index * 331 + index / 17) % count) * 17);
            strided[index / 256 * section_views.side * section_views.side + index / 16 % 16 * section_views.side + index % 16] = value.*;
            std.mem.writeInt(u16, chunk[1 + index * 2 ..][0..2], value.*, .little);
        }
        for ([_]section_views.Section.View{ .{ .dense = dense[0..4096] }, .{ .rows = strided }, .{ .chunk = .{ .dense = chunk[1..] } }, .{ .uniform = 200 } }) |view| {
            for (0..256) |word| {
                var encoded: u64 = 0;
                for (0..16) |lane| encoded |= @as(u64, palette[view.get(@intCast(word * 16 + lane))]) << @intCast(lane * 4);
                std.mem.writeInt(u64, expected[word * 8 ..][0..8], encoded, .big);
            }
            var writer: std.Io.Writer = .fixed(&actual);
            try writePaletted4(&writer, view, palette, count);
            try std.testing.expectEqualSlices(u8, &expected, writer.buffered());
        }
    }
}

test "biome padding preserves edges corners and vertical variation against exhaustive cell distances" {
    const count = 3;
    var values: [9][count][64]u16 = undefined;
    var sections: [9 * count]?section_views.Biomes = undefined;
    const fixed_cases = [_][9]u32{
        .{ 0, 0, 0, 7, 0, 7, 0, 0, 0 },
        .{ 7, 0, 0, 0, 0, 0, 0, 0, 0 },
        .{ 0, 0, 0, 0, 5, 0, 0, 0, 0 },
        .{ 1, 0, 4, 0, 0, 0, 0, 2, 0 },
    };
    var cases: [36][9]u32 = undefined;
    @memcpy(cases[0..fixed_cases.len], &fixed_cases);
    var random = std.Random.DefaultPrng.init(0x3141b10);
    for (cases[fixed_cases.len..]) |*masks| {
        for (masks) |*mask| mask.* = random.random().int(u3);
    }
    var projection_cache: BiomeNeighborhood.Cache = .{};
    for (0..3) |mode| {
        for (&values, 0..) |*column, xz| for (column, 0..) |*cells, y| {
            for (cells, 0..) |*cell, index| cell.* = if (mode == 0) @intCast(xz * 1000 + y * 100 + index) else if (mode == 1) 7 else @intCast(xz * 1000 + y * 100);
            sections[xz * count + y] = if (mode == 0) .{ .values = cells } else .{ .constant = cells[0] };
        };
        for (cases) |disclosed| {
            const neighborhood: BiomeNeighborhood = .{ .count = count, .source = .{ .loaded = &sections }, .disclosed = disclosed, .cache = &projection_cache };
            var actual: [count][64]u16 = undefined;
            var projected: [count]?section_views.Biomes = undefined;
            for (0..2) |_| neighborhood.projectMany(7, &projected, &actual);
            for (0..count) |target_section| {
                for (0..64) |target| {
                    const biome = projected[target_section].?.get(@intCast(target));
                    const x: i32 = @intCast(target % 4);
                    const y: i32 = @intCast(target_section * 4 + target / 16);
                    const z: i32 = @intCast(target / 4 % 4);
                    var expected: ?u16 = null;
                    var nearest: i32 = std.math.maxInt(i32);
                    for (disclosed, 0..) |mask, column| for (0..count) |section| {
                        if (mask & (@as(u32, 1) << @intCast(section)) == 0) continue;
                        for (0..64) |source| {
                            const dx = (@as(i32, @intCast(column % 3)) - 1) * 4 + @as(i32, @intCast(source % 4)) - x;
                            const dy = @as(i32, @intCast(section * 4 + source / 16)) - y;
                            const dz = (@as(i32, @intCast(column / 3)) - 1) * 4 + @as(i32, @intCast(source / 4 % 4)) - z;
                            const distance = dx * dx + dy * dy + dz * dz;
                            if (distance >= nearest) continue;
                            nearest = distance;
                            expected = values[column][section][source];
                        }
                    };
                    try std.testing.expectEqual(expected.?, biome);
                }
            }
        }
    }
    const empty: BiomeNeighborhood = .{ .count = count, .source = .{ .loaded = &sections }, .disclosed = @splat(0) };
    var output: [64]u16 = @splat(65535);
    try std.testing.expect(empty.project(1, &output).value == null);
    try std.testing.expect(empty.first() == null);
    for (output) |biome| try std.testing.expectEqual(@as(u16, 65535), biome);
}

test "concealed sections borrow the nearest disclosed biome without exposing hidden biomes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const workspace = try Workspace.init(arena.allocator(), 1 << 20, &.{.{ .number = 0 }}, try testBlocks(arena.allocator()));
    var biomes: [5][64]u16 = undefined;
    var sections: [5]section_views.Section = undefined;
    for (&sections, &biomes, 0..) |*section, *values, index| {
        @memset(values, @intCast(index));
        section.* = .{ .stamp = .{ .generation = index + 1, .constant = 1 }, .view = .{ .uniform = 1 }, .biomes = .{ .values = values } };
    }
    var chunk: Chunk = .{ .x = 0, .z = 0, .minimum_section = -4, .sections = .{ .loaded = &sections }, .biome = 0, .workspace = workspace, .light = undefined, .disclosure = 17 };
    const covered = workspace.representation(chunk);
    try workspace.prepareSections(covered);
    for (covered, 0..) |section, index| {
        const expected: usize = if (index <= 2) 0 else 4;
        try std.testing.expect(section.biomes.?.values == &biomes[expected]);
        try std.testing.expectEqual(@as(u16, if (index == 0 or index == 4) 1 else 0), section.view.get(0));
        try std.testing.expectEqual(@as(u16, if (index == 0 or index == 4) 4096 else 0), workspace.summaryAt(index).state.count);
    }
    chunk.disclosure = 0;
    for (workspace.representation(chunk)) |section| try std.testing.expect(section.biomes == null);
    chunk.disclosure = 31;
    for (workspace.representation(chunk), &biomes) |section, *values| try std.testing.expect(section.biomes.?.values == values);
    chunk.biome_disclosure = 0;
    for (workspace.representation(chunk)) |section| {
        try std.testing.expect(section.biomes == null);
        try std.testing.expectEqual(@as(u16, 1), section.view.get(0));
    }
    chunk.biome_disclosure = 16;
    for (workspace.representation(chunk)) |section| try std.testing.expect(section.biomes.?.values == &biomes[4]);
}

test "all vanilla air variants have empty section counts and heightmaps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const workspace = try Workspace.init(arena.allocator(), 1 << 20, &.{.{ .number = 0 }}, try testBlocks(arena.allocator()));
    var sections: [3]section_views.Section = undefined;
    for (&sections, [_]u16{ @intCast(game_data.registry.block_air_default_state), @intCast(game_data.registry.block_cave_air_default_state), @intCast(game_data.registry.block_void_air_default_state) }, 0..) |*section, state, index| {
        section.* = .{ .stamp = .{ .generation = index + 1 }, .view = .{ .uniform = state } };
    }
    try workspace.prepareSections(&sections);
    for (workspace.summaries[0..sections.len]) |summary| {
        try std.testing.expectEqual(@as(u16, 0), summary.state.count);
        for (summary.heights) |height| try std.testing.expectEqual(@as(u8, 0), height);
    }
    const states = try arena.allocator().alloc(u16, 16 * section_views.side * section_views.side);
    @memset(states, @intCast(game_data.registry.block_void_air_default_state));
    sections[0].view = .{ .rows = states };
    sections[0].stamp.revision += 1;
    try workspace.prepareSections(&sections);
    try std.testing.expectEqual(@as(u16, 0), workspace.summaries[0].state.count);
    states[15 * section_views.side + 15] = @intCast(game_data.registry.block_stone_default_state);
    sections[0].stamp.revision += 1;
    try workspace.prepareSections(&sections);
    try std.testing.expectEqual(@as(u16, 1), workspace.summaries[0].state.count);
    try std.testing.expectEqual(@as(u8, 1), workspace.summaries[0].heights[255]);
}

test "stitched packets decode to their frame through every palette width and wire layout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const baker = try chunks.Prepared.Baker.init(allocator);
    const baked_workspace = try Workspace.init(allocator, 1 << 20, &.{.{ .number = 0 }}, try testBlocks(allocator));
    var column_codec = try chunks.Light.Workspace.init(allocator);
    defer column_codec.deinit();
    const states = try allocator.alloc(i32, game_data.registry.block_state_to_block.len);
    for (states, 0..) |*state, index| state.* = @intCast(index);
    const registry: packets.Registry = .{ .entities = &.{}, .items = &.{}, .blocks = &.{}, .block_states = states, .block_state_bits = game_data.registry.block_state_bits, .sounds = &.{}, .effects = &.{}, .attributes = &.{} };
    const protocol: sessions.Protocol = .{ .number = 0, .registries = &.{
        .{ .name = "minecraft:worldgen/biome", .entries = &.{"minecraft:plains"} },
        .{ .name = "minecraft:block_entity_type", .entries = &.{ "minecraft:chest", "minecraft:furnace" } },
    } };
    var caches: [2]*delivery_cache.Workspace = undefined;
    var catalogs: [2]delivery_cache.Catalog = undefined;
    for (&caches, &catalogs, [_]bool{ false, true }) |*cache, *catalog, fluids| {
        cache.* = try .init(allocator);
        catalog.* = try .init(allocator, &.{protocol}, &.{.{ .number = 0, .fluids = fluids, .registry = registry }});
    }
    const biome: u16 = @intCast(game_data.registry.biomeId("minecraft:plains").?);
    const biomes: [64]u16 = @splat(biome);
    const pink: u16 = @intCast(game_data.registry.blockStateId("minecraft:pink_terracotta").?);
    const frontier_states: [4096]u16 = @splat(pink);
    const wire_output = try allocator.alloc(u8, 1 << 20);
    const inflated_output = try allocator.alloc(u8, wire_output.len);
    const decoded = try allocator.create(Decoded);
    var inflater = try deflate.Decoder.init(allocator);
    defer inflater.deinit();
    for ([_]u16{ 2, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 255, 256, 300 }) |palette| {
        var chests: u32 = 0;
        for (&baker.states, 0..) |*state, cell| {
            state.* = if (cell % 173 == 0) @intCast(game_data.registry.block_chest_default_state) else if (cell % 107 == 0) @intCast(game_data.registry.block_water_default_state) else @intCast(cell % palette);
            chests += @intFromBool(state.* == game_data.registry.block_chest_default_state);
        }
        column_codec.begin(.{ .rules = @splat(3), .minimum = 0, .count = 1, .skylight = false, .coverage = 1, .revisions = @splat(0), .biomes = .{ 0, 0, 0, 0, 1, 0, 0, 0, 0 } });
        column_codec.biome(&biomes);
        const baked = try baker.encode(baked_workspace.properties, column_codec.terrainSection());
        column_codec.commitTerrain(baked.section.len);
        for (0..6) |layer| {
            const plane = column_codec.section();
            for (plane, 0..) |*byte, cell| byte.* = if (layer == 0) 0 else if (layer % 2 == 0) 255 else @truncate(cell * 73 + cell / 17);
            try column_codec.commitSection();
        }
        const view = try column_codec.decode(try column_codec.finish());
        for (caches, &catalogs) |cache, *catalog| {
            _ = try cache.begin(catalog, &.{.{ .column = .{ .world = 0, .x = -17, .z = 33 }, .protocol = 0 }});
            try baked_workspace.storeFrame(cache, .{ .world = 0, .x = -17, .z = 33 }, &view, null);
        }
        inline for (.{ false, true }) |fluids| for ([_]u32{ 0, 1 }) |disclosure| for ([_]u32{ 0, disclosure }) |frontier| {
            const chunk: Chunk = .{ .x = -17, .z = 33, .sections = .{ .baked = .{ .view = &view } }, .biome = biome, .minimum_section = 0, .workspace = baked_workspace, .light = .{ .source = .{ .stored = &view }, .count = 3, .masks = .{ @intCast(view.masks[0]), @intCast(view.masks[1]) }, .coverage = 1 }, .disclosure = disclosure, .biome_disclosure = disclosure, .frontier = frontier };
            const compiled = try baked_workspace.prepareDelivery(caches[@intFromBool(fluids)], chunk);
            try decoded.decode(try inflater.decode(try encodeDelivery(.init(wire_output), registry, &compiled, &protocol, fluids, .longs), inflated_output), 1, fluids, .longs);
            try std.testing.expectEqual([2]i32{ -17, 33 }, [2]i32{ decoded.x, decoded.z });
            // A frontier section is sent as pink terracotta.
            try decoded.expectFrame(&view, if (frontier != 0) &frontier_states else &baker.states, disclosure, 0, registry, null);
            try std.testing.expectEqual(if (disclosure != 0 and frontier == 0) chests else 0, decoded.entities);
            for (decoded.biomes[0]) |value| try std.testing.expectEqual(@as(u32, 0), value);
        };
        for (caches) |cache| try cache.finish(null);
    }
}

test "baked frames from different places keep their own section summaries in one workspace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const baker = try chunks.Prepared.Baker.init(allocator);
    const workspace = try Workspace.init(allocator, 1 << 20, &.{.{ .number = 0 }}, try testBlocks(allocator));
    const states = try allocator.alloc(i32, game_data.registry.block_state_to_block.len);
    for (states, 0..) |*state, index| state.* = @intCast(index);
    const registry: packets.Registry = .{ .entities = &.{}, .items = &.{}, .blocks = &.{}, .block_states = states, .block_state_bits = game_data.registry.block_state_bits, .sounds = &.{}, .effects = &.{}, .attributes = &.{} };
    const protocol: sessions.Protocol = .{ .number = 0, .registries = &.{
        .{ .name = "minecraft:worldgen/biome", .entries = &.{"minecraft:plains"} },
        .{ .name = "minecraft:block_entity_type", .entries = &.{ "minecraft:chest", "minecraft:furnace" } },
    } };
    const biome: u16 = @intCast(game_data.registry.biomeId("minecraft:plains").?);
    const biomes: [64]u16 = @splat(biome);
    var codecs: [2]chunks.Light.Workspace = undefined;
    for (&codecs) |*codec| codec.* = try .init(allocator);
    defer for (&codecs) |*codec| codec.deinit();
    var views: [2]chunks.Light.View = undefined;
    for (&views, &codecs, [_]u16{ 2, 300 }) |*view, *codec, palette| {
        for (&baker.states, 0..) |*state, cell| state.* = @intCast(cell % palette);
        codec.begin(.{ .rules = @splat(3), .minimum = 0, .count = 1, .skylight = false, .coverage = 1, .revisions = @splat(0), .biomes = .{ 0, 0, 0, 0, 1, 0, 0, 0, 0 } });
        codec.biome(&biomes);
        const baked = try baker.encode(workspace.properties, codec.terrainSection());
        codec.commitTerrain(baked.section.len);
        for (0..6) |layer| {
            @memset(codec.section(), if (layer == 0) 0 else 255);
            try codec.commitSection();
        }
        view.* = try codec.decode(try codec.finish());
    }
    const actual = try allocator.alloc(u8, 1 << 20);
    const expected = try allocator.alloc(u8, actual.len);
    // One frame arrives from a cold record and the next with the light of a delivery. What
    // the workspace learned about the first must not stand for the second.
    for (&views) |*view| {
        var chunk: Chunk = .{ .x = -17, .z = 33, .sections = .{ .baked = .{ .view = view } }, .biome = biome, .minimum_section = 0, .workspace = workspace, .light = .{ .source = .{ .stored = view }, .count = 3, .masks = .{ @intCast(view.masks[0]), @intCast(view.masks[1]) }, .coverage = 1 }, .disclosure = 1, .biome_disclosure = 1 };
        const shared = try encode(.init(actual), registry, &(try workspace.prepare(chunk)), &protocol, false, .longs);
        chunk.workspace = try Workspace.init(allocator, 1 << 20, &.{.{ .number = 0 }}, try testBlocks(allocator));
        const alone = try encode(.init(expected), registry, &(try chunk.workspace.prepare(chunk)), &protocol, false, .longs);
        try std.testing.expectEqualSlices(u8, alone, shared);
    }
}

test "uniform section runs preserve biomes counts and every wire layout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const workspace = try Workspace.init(allocator, 1 << 20, &.{.{ .number = 0 }}, try testBlocks(allocator));
    const states = try allocator.alloc(i32, game_data.registry.block_state_to_block.len);
    for (states, 0..) |*state, index| state.* = @intCast(index + 1024);
    const registry: packets.Registry = .{ .entities = &.{}, .items = &.{}, .blocks = &.{}, .block_states = states, .block_state_bits = game_data.registry.block_state_bits, .sounds = &.{}, .effects = &.{}, .attributes = &.{} };
    const protocol: sessions.Protocol = .{ .number = 0, .registries = &.{.{ .name = "minecraft:worldgen/biome", .entries = &.{ "minecraft:plains", "minecraft:desert" } }} };
    const biomes = [_]u16{ @intCast(game_data.registry.biomeId("minecraft:plains").?), @intCast(game_data.registry.biomeId("minecraft:desert").?) };
    const materials = [_]u16{ game_data.registry.block_air_default_state, game_data.registry.block_stone_default_state, game_data.registry.block_water_default_state };
    var column = try chunks.Light.Workspace.init(allocator);
    defer column.deinit();
    const expected_bytes = try allocator.alloc(u8, 1 << 20);
    const actual_bytes = try allocator.alloc(u8, expected_bytes.len);
    var cells: [section_views.maximum_sections][64]u16 = undefined;
    var sections: [section_views.maximum_sections]section_views.Section = undefined;
    for ([_]usize{ 1, 2, 3, 8, section_views.maximum_sections }) |run| {
        var header: chunks.Light.Header = .{ .rules = @splat(0), .minimum = -4, .count = sections.len, .skylight = false, .coverage = (1 << sections.len) - 1, .revisions = @splat(0), .biomes = @splat(0), .uniform = (1 << sections.len) - 1 };
        for (&sections, &cells, 0..) |*section, *values, index| {
            const state = materials[index / run % materials.len];
            values.* = @splat(biomes[index / (run + 1) % biomes.len]);
            section.* = .{ .stamp = .{ .constant = state }, .view = .{ .uniform = state }, .biomes = .{ .values = values } };
            header.states[index] = state;
        }
        column.begin(header);
        var heights: [256]u16 = @splat(0);
        for (sections, 0..) |section, index| {
            _ = column.terrainSection();
            column.commitUniformTerrain(section.view.uniform);
            if (!isAir(section.view.uniform)) @memset(&heights, @intCast((index + 1) * 16));
        }
        try column.heightmap(&heights);
        for (0..2 * (sections.len + 2)) |_| {
            @memset(column.section(), 0);
            try column.commitSection();
        }
        const view = try column.decode(try column.finish());
        var chunk: Chunk = .{ .x = -33, .z = 17, .sections = .{ .baked = .{ .view = &view } }, .biome = biomes[0], .minimum_section = -4, .workspace = workspace, .light = .{ .source = .{ .stored = &view }, .count = sections.len + 2, .masks = .{ 0, 0 }, .coverage = header.coverage } };
        inline for (.{ false, true }) |fluids| for ([_]u16{ 0, game_data.registry.block_stone_default_state }) |cover| for ([_]u32{ header.coverage, 0, 1, 1 << (sections.len - 1), 0x555555 }) |disclosure| {
            chunk.concealment = cover;
            chunk.disclosure = disclosure;
            chunk.biome_disclosure = disclosure;
            for (&sections, &cells) |*section, *values| section.biomes = .{ .values = values };
            const expected = try encode(.init(expected_bytes), registry, &(try workspace.prepare(chunk)), &protocol, fluids, .longs);
            for (&sections, &cells) |*section, *values| section.biomes = .{ .constant = values[0] };
            const actual = try encode(.init(actual_bytes), registry, &(try workspace.prepare(chunk)), &protocol, fluids, .longs);
            try std.testing.expectEqualSlices(u8, expected, actual);
            if (run == sections.len) for (&sections) |*section| {
                section.biomes = null;
            };
        };
    }
}

test "section summaries invalidate on edits and slot reuse and recover after errors" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var metric_registry = try metrics.Registry.init(std.testing.allocator, io, .{ .capacity = 48 });
    defer metric_registry.deinit();
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}/encoding", .{directory.sub_path});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    const transaction = store.transaction();
    defer transaction.fail();
    const terrain = try chunks.Chunks.init(arena.allocator(), io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 4 }, .{ .metrics = &metric_registry, .storage = try transaction.openSpace("chunks"), .record_workspaces = try records.Workspaces.init(arena.allocator(), io, .{}) });
    const workspace = try Workspace.init(arena.allocator(), 1 << 20, &.{.{ .number = 0 }}, try testBlocks(arena.allocator()));
    const position: chunks.Section = .{ .world = 0, .x = 0, .y = 0, .z = 0 };
    const snapshot = try lighting.Workspace.init(arena.allocator(), try terrain.client(.{ .name = "lighting", .sections = @min(192, terrain.unbudgeted()) }), try game_data.lighting.init(arena.allocator()));
    const world_dimension: worlds.Worlds.Dimension = .{ .name = "test:encoding", .minimum_section = 0, .section_count = 1, .skylight = true };
    try prepareSnapshot(snapshot, terrain, world_dimension, 0);
    try workspace.prepareSections(snapshot.sections());
    try std.testing.expectEqual(@as(u16, 0), workspace.summaries[0].state.count);
    try terrain.setBlocks(position, &.{.{ .index = 4095, .state = 1 }});
    try prepareSnapshot(snapshot, terrain, world_dimension, 0);
    try workspace.prepareSections(snapshot.sections());
    try std.testing.expectEqual(@as(u16, 1), workspace.summaries[0].state.count);
    try std.testing.expectEqual(@as(u8, 16), workspace.summaries[0].heights[255]);
    try std.testing.expectEqual(@as(u16, 2), workspace.summaries[0].state.palette_len);
    var states: [258]i32 = undefined;
    for (&states, 0..) |*state, i| state.* = @intCast(i);
    const registry: packets.Registry = .{
        .entities = &.{},
        .items = &.{},
        .blocks = &.{},
        .block_states = &states,
        .block_state_bits = game_data.registry.block_state_bits,
        .sounds = &.{},
        .effects = &.{},
        .attributes = &.{},
    };
    const protocol: sessions.Protocol = .{
        .number = 0,
        .registries = &.{.{ .name = "minecraft:worldgen/biome", .entries = &.{"minecraft:plains"} }},
    };
    var column: Chunk = .{
        .x = 0,
        .z = 0,
        .sections = .{ .loaded = snapshot.sections() },
        .biome = game_data.registry.biomeId("minecraft:plains").?,
        .minimum_section = 0,
        .workspace = workspace,
        .light = snapshot.data(),
    };
    var short: [640]u8 = undefined;
    try std.testing.expectError(error.WriteFailed, encode(.init(&short), registry, &(try column.workspace.prepare(column)), &protocol, true, .longs));
    for (workspace.palette_indices) |index| try std.testing.expectEqual(std.math.maxInt(u16), index);
    var reused: [32 * 1024]u8 = undefined;
    var fresh: [32 * 1024]u8 = undefined;
    inline for (.{ false, true }) |fluid_count| {
        column.workspace = workspace;
        const actual = try encode(.init(&reused), registry, &(try column.workspace.prepare(column)), &protocol, fluid_count, .longs);
        column.workspace = try Workspace.init(arena.allocator(), 1 << 20, &.{.{ .number = 0 }}, try testBlocks(arena.allocator()));
        const expected = try encode(.init(&fresh), registry, &(try column.workspace.prepare(column)), &protocol, fluid_count, .longs);
        try std.testing.expectEqualSlices(u8, expected, actual);
    }
    const revision = workspace.summaries[0].state.stamp;
    try workspace.prepareSections(snapshot.sections());
    try std.testing.expectEqual(revision, workspace.summaries[0].state.stamp);
    var edits: [257]chunks.BlockEdit = undefined;
    for (&edits, 0..) |*edit, i| edit.* = .{ .index = @intCast(i), .state = @intCast(i + 1) };
    try terrain.setBlocks(position, &edits);
    try prepareSnapshot(snapshot, terrain, world_dimension, 0);
    try workspace.prepareSections(snapshot.sections());
    try std.testing.expect(workspace.summaries[0].state.direct);
    try std.testing.expectEqual(@as(u16, 258), workspace.summaries[0].state.count);
    try terrain.setBlocks(position, &.{.{ .index = 4095, .state = std.math.maxInt(u16) }});
    try std.testing.expectError(error.InvalidEdit, prepareSnapshot(snapshot, terrain, world_dimension, 0));
    for (workspace.palette_indices) |index| try std.testing.expectEqual(std.math.maxInt(u16), index);
    try terrain.setBlocks(position, &.{.{ .index = 4095, .state = 0 }});
    try prepareSnapshot(snapshot, terrain, world_dimension, 0);
    try workspace.prepareSections(snapshot.sections());
    try std.testing.expectEqual(@as(u16, 257), workspace.summaries[0].state.count);
    column.sections = .{ .loaded = snapshot.sections() };
    const changed = workspace.prepareColumn(column.sections.loaded);
    try std.testing.expectEqual(@as(u16, 1), changed.heights[255]);
    try std.testing.expectEqual(@as(u16, 2), changed.heights[0]);
    column.minimum_section = -4;
    const dimension = workspace.prepareColumn(column.sections.loaded);
    try std.testing.expectEqual(@as(u16, 2), dimension.heights[0]);

    try prepareSnapshot(snapshot, terrain, world_dimension, 1);
    try workspace.prepareSections(snapshot.sections());
    try std.testing.expectEqual(@as(u16, 0), workspace.summaries[0].state.count);
    try std.testing.expectEqual(@as(u16, 1), workspace.summaries[0].state.palette_len);
    try std.testing.expectEqual(@as(u8, 0), workspace.summaries[0].heights[255]);
    column.sections = .{ .loaded = snapshot.sections() };
    try std.testing.expectEqual(@as(u16, 0), workspace.prepareColumn(column.sections.loaded).heights[0]);

    var concealed_sections = [_]section_views.Section{.{
        .stamp = .{ .generation = 900, .revision = 1 },
        .view = .{ .uniform = @intCast(game_data.registry.block_chest_default_state) },
    }};
    column.sections = .{ .loaded = &concealed_sections };
    column.minimum_section = 0;
    column.workspace = workspace;
    column.disclosure = 0;
    column.concealment = 1;
    const concealed = try encode(.init(&reused), registry, &(try column.workspace.prepare(column)), &protocol, true, .longs);
    var reader = std.Io.Reader.fixed(concealed);
    _ = try reader.take(8);
    try std.testing.expectEqual(@as(u32, 2), try readVarint(&reader));
    for (0..2) |_| {
        _ = try readVarint(&reader);
        try std.testing.expectEqual(@as(u32, 22), try readVarint(&reader));
        _ = try reader.take(22 * 8);
    }
    _ = try readVarint(&reader);
    try std.testing.expectEqual(@as(u16, 4096), try reader.takeInt(u16, .big));
    try std.testing.expectEqual(@as(u16, 0), try reader.takeInt(u16, .big));
    try std.testing.expectEqual(@as(u8, 0), try reader.takeByte());
    try std.testing.expectEqual(@as(u32, 1), try readVarint(&reader));
    try std.testing.expectEqual(@as(u8, 0), try reader.takeByte());
    _ = try readVarint(&reader);
    try std.testing.expectEqual(@as(u32, 0), try readVarint(&reader));
    for (0..2) |_| {
        try std.testing.expectEqual(@as(u32, 1), try readVarint(&reader));
        try std.testing.expectEqual(@as(u64, 0), (try reader.takeInt(u64, .big)) & 2);
    }
    try std.testing.expectEqual(@as(u16, 0), workspace.summaryAt(0).state.block_entities);
    column.disclosure = 1;
    const revealed = workspace.representation(column);
    try workspace.prepareSections(revealed);
    try std.testing.expectEqual(@as(u16, 4096), workspace.summaryAt(0).state.block_entities);
    concealed_sections[0].view = .{ .uniform = 1 };
    concealed_sections[0].stamp.revision += 1;
    column.light.coverage = 0;
    column.light.disclosure = 0;
    _ = try encode(.init(&reused), registry, &(try column.workspace.prepare(column)), &protocol, true, .longs);
}

fn prepareSnapshot(snapshot: *lighting.Workspace, terrain: *chunks.Chunks, dimension: worlds.Worlds.Dimension, x: i32) !void {
    for (0..128) |_| {
        if (try snapshot.prepare(terrain, 0, x, 0, dimension, 0)) return;
        try terrain.poll();
    }
    return error.SnapshotStalled;
}

fn writeBiomes(writer: *std.Io.Writer, values: section_views.Biomes, protocol: *const sessions.Protocol, mapping: *Workspace.Mapping, workspace: *Workspace) !void {
    if (values.uniform()) |first| {
        if (first >= game_data.registry.biome_names.len) return error.UnsupportedBiome;
        const id = try mapping.biome(protocol, first);
        try writer.writeByte(0);
        try varint(writer, id);
        return;
    }
    if (workspace.last_biome_encoding) |slot| {
        const entry = &workspace.biome_encodings[slot];
        if (entry.valid and entry.protocol == protocol.number and entry.preparation == workspace.preparation and std.meta.eql(entry.source, values)) {
            try writer.writeAll(entry.bytes[0..entry.length]);
            return;
        }
    }
    var cells: [64]u16 = undefined;
    const packed_palette: ?chunks.Light.Biome.Palette = if (values == .palette and values.palette.bits() <= 2) values.palette else null;
    const key = if (packed_palette) |palette| palette.bytes else if (values == .plane) std.mem.asBytes(values.plane) else key: {
        for (0..4) |index| cells[index * 16 ..][0..16].* = values.row(@intCast(index));
        break :key std.mem.asBytes(&cells);
    };
    const hash = std.hash.Wyhash.hash(0, key);
    const slot = hash % workspace.biome_encodings.len;
    const cached = &workspace.biome_encodings[slot];
    workspace.last_biome_encoding = slot;
    if (cached.valid and cached.protocol == protocol.number and cached.hash == hash and cached.key_length == key.len and std.mem.eql(u8, cached.key[0..cached.key_length], key)) {
        cached.preparation = workspace.preparation;
        cached.source = values;
        try writer.writeAll(cached.bytes[0..cached.length]);
        return;
    }
    cached.valid = false;
    var encoded: std.Io.Writer = .fixed(&cached.bytes);
    if (packed_palette) |palette| try writePackedBiomes(&encoded, palette, protocol, mapping) else try writeBiomeCells(&encoded, if (values == .plane) values.plane else &cells, protocol, mapping);
    cached.protocol = protocol.number;
    cached.preparation = workspace.preparation;
    cached.source = values;
    cached.hash = hash;
    @memcpy(cached.key[0..key.len], key);
    cached.key_length = @intCast(key.len);
    cached.length = @intCast(encoded.end);
    cached.valid = true;
    try writer.writeAll(cached.bytes[0..cached.length]);
}

fn writePackedBiomes(writer: *std.Io.Writer, palette: chunks.Light.Biome.Palette, protocol: *const sessions.Protocol, mapping: *Workspace.Mapping) !void {
    assert(palette.bits() == 1 or palette.bits() == 2);
    const count = palette.states().len / 2;
    assert(count > 1 and count <= 4 and palette.bits() == std.math.log2_int_ceil(usize, count));
    assert(palette.ranks().len == @as(usize, palette.bits()) * 8);
    if (count == 3) {
        const ranks: @Vector(16, u8) = palette.ranks()[0..16].*;
        assert(@reduce(.Or, ranks & (ranks >> @splat(1)) & @as(@Vector(16, u8), @splat(0x55))) == 0);
    }
    try writer.writeByte(palette.bits());
    try varint(writer, @intCast(count));
    for (0..count) |index| {
        const biome = std.mem.readInt(u16, palette.states()[index * 2 ..][0..2], .little);
        try varint(writer, try mapping.biome(protocol, biome));
    }
    for (0..palette.ranks().len / 8) |index| try writer.writeInt(u64, std.mem.readInt(u64, palette.ranks()[index * 8 ..][0..8], .little), .big);
}

fn writeBiomeCells(writer: *std.Io.Writer, cells: []const u16, protocol: *const sessions.Protocol, mapping: *Workspace.Mapping) !void {
    assert(cells.len == 16 or cells.len == 64);
    var palette: [64]u16 = undefined;
    var indices: [64]u16 = undefined;
    var count: usize = 0;
    var ranks: [game_data.registry.biome_names.len]u8 = @splat(255);
    for (cells, indices[0..cells.len]) |biome, *rank| {
        if (biome >= ranks.len) return error.UnsupportedBiome;
        if (ranks[biome] == 255) {
            ranks[biome] = @intCast(count);
            palette[count] = biome;
            count += 1;
        }
        rank.* = ranks[biome];
    }
    var wire: [64]u32 = undefined;
    for (palette[0..count], wire[0..count]) |biome, *encoded| {
        if (biome >= game_data.registry.biome_names.len) return error.UnsupportedBiome;
        encoded.* = @intCast(try mapping.biome(protocol, biome));
    }
    if (count == 1) {
        try writer.writeByte(0);
        try varint(writer, @intCast(wire[0]));
        return;
    }
    const direct = count > 8;
    const bits: u8 = if (direct) direct: {
        if (mapping.biome_bits) |cached| break :direct cached;
        const registry_count: usize = for (protocol.registries) |registry| {
            if (std.mem.eql(u8, registry.name, "minecraft:worldgen/biome")) break registry.entries.len;
        } else return error.UnsupportedBiome;
        if (registry_count == 0 or registry_count > std.math.maxInt(i32)) return error.UnsupportedBiome;
        const selected: u8 = @intCast(@max(4, std.math.log2_int_ceil(usize, registry_count)));
        mapping.biome_bits = selected;
        break :direct selected;
    } else @intCast(std.math.log2_int_ceil(usize, count));
    try writer.writeByte(bits);
    if (!direct) {
        try varint(writer, @intCast(count));
        for (wire[0..count]) |id| try varint(writer, @intCast(id));
    }
    const per_word = 64 / @as(usize, bits);
    for (0..(64 + per_word - 1) / per_word) |word| {
        var encoded: u64 = 0;
        for (0..per_word) |offset| {
            const index = word * per_word + offset;
            if (index >= 64) break;
            const rank = indices[index & (cells.len - 1)];
            const value: u64 = if (direct) wire[rank] else rank;
            encoded |= value << @intCast(offset * bits);
        }
        try writer.writeInt(u64, encoded, .big);
    }
}

fn readVarint(reader: *std.Io.Reader) !u32 {
    var value: u32 = 0;
    for (0..5) |index| {
        const byte = try reader.takeByte();
        value |= @as(u32, byte & 127) << @intCast(index * 7);
        if (byte & 128 == 0) return value;
    }
    return error.InvalidVarint;
}

/// A chunk packet body as a client reads it, decoded plainly: what stitched packets are held to.
const Decoded = struct {
    x: i32,
    z: i32,
    /// Each section's block and fluid counts, then its block and biome ids.
    counts: [section_views.maximum_sections][2]u16,
    blocks: [section_views.maximum_sections][4096]u32,
    biomes: [section_views.maximum_sections][64]u32,
    entities: u32,
    fluids: bool,
    /// By layer, block then sky: the light sections sent with data, then those sent empty.
    lit: [2]u32,
    empty: [2]u32,
    light: [2][section_views.maximum_sections + 2][2048]u8,

    fn decode(self: *Decoded, body: []const u8, sections: usize, comptime fluids: bool, comptime masks: lighting.Masks) !void {
        var reader: std.Io.Reader = .fixed(body);
        self.fluids = fluids;
        self.x = try reader.takeInt(i32, .big);
        self.z = try reader.takeInt(i32, .big);
        for (0..try readVarint(&reader)) |_| {
            _ = try readVarint(&reader);
            _ = try reader.take(8 * try readVarint(&reader));
        }
        var data: std.Io.Reader = .fixed(try reader.take(try readVarint(&reader)));
        for (0..sections) |section| {
            self.counts[section] = .{ try data.takeInt(u16, .big), if (fluids) try data.takeInt(u16, .big) else 0 };
            try readContainer(&data, &self.blocks[section], 8);
            try readContainer(&data, &self.biomes[section], 3);
        }
        if (data.seek != data.end) return error.TrailingSectionData;
        self.entities = try readVarint(&reader);
        for (0..self.entities) |_| {
            _ = try reader.take(3);
            _ = try readVarint(&reader);
            if (!std.mem.eql(u8, try reader.take(2), &empty_compound)) return error.UnexpectedBlockEntityData;
        }
        // Sky first on the wire.
        for ([_]*u32{ &self.lit[1], &self.lit[0], &self.empty[1], &self.empty[0] }) |mask| mask.* = switch (masks) {
            .longs => if (try readVarint(&reader) != 1) return error.InvalidLightMask else @intCast(try reader.takeInt(u64, .big)),
            .bytes => bytes: {
                var value: [4]u8 = @splat(0);
                const length = try readVarint(&reader);
                if (length > value.len) return error.InvalidLightMask;
                @memcpy(value[0..length], try reader.take(length));
                break :bytes std.mem.readInt(u32, &value, .little);
            },
        };
        for ([_]usize{ 1, 0 }) |layer| {
            if (try readVarint(&reader) != @popCount(self.lit[layer])) return error.InvalidLightCount;
            var bits = self.lit[layer];
            while (bits != 0) : (bits &= bits - 1) {
                if (try readVarint(&reader) != 2048) return error.InvalidLightArray;
                @memcpy(&self.light[layer][@ctz(bits)], try reader.take(2048));
            }
        }
        if (reader.seek != body.len) return error.TrailingPacketData;
    }

    /// A paletted container: one value, a palette up to `indirect` bits, or ids.
    fn readContainer(reader: *std.Io.Reader, output: []u32, indirect: u8) !void {
        const bits = try reader.takeByte();
        if (bits == 0) return @memset(output, try readVarint(reader));
        if (bits > 32) return error.InvalidContainer;
        var palette: [256]u32 = @splat(0);
        const length = if (bits <= indirect) try readVarint(reader) else 0;
        if (length > palette.len) return error.InvalidContainer;
        for (palette[0..length]) |*entry| entry.* = try readVarint(reader);
        const per_word = 64 / bits;
        var word: u64 = 0;
        for (output, 0..) |*cell, index| {
            if (index % per_word == 0) word = try reader.takeInt(u64, .big);
            const value: u32 = @intCast(word >> @intCast(index % per_word * bits) & ((@as(u64, 1) << @intCast(bits)) - 1));
            cell.* = if (bits > indirect) value else if (value < length) palette[value] else return error.InvalidContainer;
        }
    }

    /// Holds the packet to a frame's sections and light: `states` stands for every disclosed
    /// section with blocks, and a section not disclosed is the concealment.
    fn expectFrame(self: *const Decoded, view: *const chunks.Light.View, states: []const u16, disclosure: u32, concealment: u16, registry: packets.Registry, selection: ?u32) !void {
        const count = view.header.count;
        for (0..count) |section| {
            const shown = disclosure & (@as(u32, 1) << @intCast(section)) != 0;
            const uniform = view.header.uniform & (@as(u32, 1) << @intCast(section)) != 0;
            var expected: [2]u32 = @splat(0);
            for (self.blocks[section], 0..) |actual, cell| {
                const state = if (!shown) concealment else if (uniform) view.header.states[section] else states[cell];
                try std.testing.expectEqual(@as(u32, @intCast(try registry.blockState(state))), actual);
                expected[0] += @intFromBool(!isAir(state));
                expected[1] += @intFromBool(game_data.registry.stateContainsFluid(state));
            }
            try std.testing.expectEqual(expected[0], self.counts[section][0]);
            if (self.fluids) try std.testing.expectEqual(expected[1], self.counts[section][1]);
        }
        const all = (@as(u32, 1) << @intCast(count + 2)) - 1;
        const visible = (disclosure << 1 | 1 | @as(u32, 1) << @intCast(count + 1)) & all;
        for (0..2) |layer| {
            const sent = selection orelse all;
            try std.testing.expectEqual(@as(u32, @intCast(view.masks[layer])) & visible & sent, self.lit[layer]);
            try std.testing.expectEqual(sent & ~self.lit[layer], self.empty[layer]);
            var bits = self.lit[layer];
            while (bits != 0) : (bits &= bits - 1) {
                var expected: [2048]u8 = @splat(0);
                try view.layer(layer, @ctz(bits)).write(&expected);
                try std.testing.expectEqualSlices(u8, &expected, &self.light[layer][@ctz(bits)]);
            }
        }
    }
};

test "packed biome palettes preserve protocol mappings and every rank without expansion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const workspace = try Workspace.init(arena.allocator(), 1 << 20, &.{ .{ .number = 0 }, .{ .number = 1 } }, try testBlocks(arena.allocator()));
    var reversed = game_data.registry.biome_names.*;
    std.mem.reverse([]const u8, &reversed);
    const protocols = [_]sessions.Protocol{
        .{ .number = 0, .registries = &.{.{ .name = "minecraft:worldgen/biome", .entries = game_data.registry.biome_names }} },
        .{ .number = 1, .registries = &.{.{ .name = "minecraft:worldgen/biome", .entries = &reversed }} },
    };
    var random = std.Random.DefaultPrng.init(0x94519);
    var palette_bytes: [26]u8 = undefined;
    var cells: [64]u16 = undefined;
    var expected: [257]u8 = undefined;
    var actual: [257]u8 = undefined;
    for (2..5) |count| for (0..128) |trial| {
        const bits: u4 = @intCast(std.math.log2_int_ceil(usize, count));
        const states = palette_bytes[2..][0 .. count * 2];
        const ranks = palette_bytes[2 + count * 2 ..][0 .. @as(usize, bits) * 8];
        palette_bytes[0] = bits + 2;
        palette_bytes[1] = @intCast(count);
        @memset(ranks, 0);
        for (0..count) |index| std.mem.writeInt(u16, states[index * 2 ..][0..2], @intCast((index + trial) % game_data.registry.biome_names.len), .little);
        for (&cells, 0..) |*cell, index| {
            const rank = if (index < count) index else random.random().uintLessThan(usize, count);
            cell.* = std.mem.readInt(u16, states[rank * 2 ..][0..2], .little);
            const bit = index * bits;
            ranks[bit / 8] |= @as(u8, @intCast(rank)) << @as(u3, @intCast(bit % 8));
        }
        const values: section_views.Biomes = .{ .palette = .{ .bytes = palette_bytes[0 .. 2 + count * 2 + @as(usize, bits) * 8] } };
        for (&protocols) |*protocol| {
            const mapping = try workspace.mapping(protocol);
            var reference: std.Io.Writer = .fixed(&expected);
            try writeBiomeCells(&reference, &cells, protocol, mapping);
            for ([_]section_views.Biomes{ values, values, .{ .values = &cells }, values }) |source| {
                workspace.preparation += 1;
                var writer: std.Io.Writer = .fixed(&actual);
                try writeBiomes(&writer, source, protocol, mapping, workspace);
                try std.testing.expectEqualSlices(u8, reference.buffered(), writer.buffered());
            }
        }
    };
}

test "biome planes match expanded cells through every palette width and protocol mapping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const workspace = try Workspace.init(arena.allocator(), 1 << 20, &.{ .{ .number = 0 }, .{ .number = 1 } }, try testBlocks(arena.allocator()));
    var reversed = game_data.registry.biome_names.*;
    std.mem.reverse([]const u8, &reversed);
    var cells: [64]u16 = undefined;
    var actual: [257]u8 = undefined;
    var expected: [257]u8 = undefined;
    for (0..2) |version| {
        const protocol: sessions.Protocol = .{ .number = @intCast(version), .registries = &.{.{ .name = "minecraft:worldgen/biome", .entries = if (version == 0) game_data.registry.biome_names else &reversed }} };
        const mapping = try workspace.mapping(&protocol);
        for (1..17) |count| {
            for (&cells, 0..) |*value, cell| value.* = @intCast(cell % 16 % count);
            workspace.preparation += 1;
            var writer: std.Io.Writer = .fixed(&actual);
            var oracle: std.Io.Writer = .fixed(&expected);
            try writeBiomes(&writer, .{ .plane = cells[0..16] }, &protocol, mapping, workspace);
            try writeBiomeCells(&oracle, &cells, &protocol, mapping);
            try std.testing.expectEqualSlices(u8, oracle.buffered(), writer.buffered());
        }
    }
}

test "disclosure variants retain immutable source summaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const workspace = try Workspace.init(arena.allocator(), 1 << 20, &.{.{ .number = 0 }}, try testBlocks(arena.allocator()));
    var states: [4096]u16 = @splat(0);
    states[256] = @intCast(game_data.registry.block_stone_default_state);
    const sections = [_]section_views.Section{
        .{ .stamp = .{ .generation = 1, .revision = 1 }, .view = .{ .dense = &states } },
        .{ .stamp = .{ .generation = 2, .revision = 1 }, .view = .{ .dense = &states } },
    };
    var chunk: Chunk = .{ .x = 0, .z = 0, .minimum_section = 0, .sections = .{ .loaded = &sections }, .biome = 0, .workspace = workspace, .light = undefined, .disclosure = 3 };
    try workspace.prepareSections(workspace.representation(chunk));
    try std.testing.expectEqual(@as(u64, 2), workspace.summary_builds);
    const source = workspace.summaries[0].state;
    chunk.disclosure = 2;
    try workspace.prepareSections(workspace.representation(chunk));
    try std.testing.expectEqualDeep(source, workspace.summaries[0].state);
    try std.testing.expectEqual(@as(u16, 0), workspace.summaryAt(0).state.count);
    const builds = workspace.summary_builds;
    chunk.disclosure = 3;
    try workspace.prepareSections(workspace.representation(chunk));
    try std.testing.expectEqual(builds, workspace.summary_builds);
    try std.testing.expectEqual(@as(u16, 1), workspace.summaryAt(0).state.count);
}

test "concealed biome height intervals reuse cells across the full column" {
    const count = 24;
    var values: [64]u16 = undefined;
    for (&values, 0..) |*value, index| value.* = @intCast(index);
    var sections: [9 * count]?section_views.Biomes = @splat(null);
    sections[4 * count + 12] = .{ .values = &values };
    const neighborhood: BiomeNeighborhood = .{ .count = count, .source = .{ .loaded = &sections }, .disclosed = .{ 0, 0, 0, 0, 1 << 12, 0, 0, 0, 0 } };
    var cells: [count][64]u16 = undefined;
    var output: [count]?section_views.Biomes = undefined;
    neighborhood.projectMany((1 << count) - 1, &output, &cells);
    for (output, 0..) |projected, index| {
        if (index == 12) try std.testing.expect(projected.?.values == &values) else try std.testing.expect(projected.?.plane == (if (index < 12) cells[0][0..16] else cells[13][0..16]));
        for (0..64) |cell| {
            const expected: u16 = @intCast(if (index < 12) cell % 16 else if (index == 12) cell else 48 + cell % 16);
            try std.testing.expectEqual(expected, projected.?.get(@intCast(cell)));
        }
    }
}

test "uniform biome projection reads only disclosed sources and preserves unselected sections" {
    const count = 4;
    var sources: [9 * count]?section_views.Biomes = @splat(.{ .constant = 99 });
    var masks: [9]u32 = @splat(0);
    for (&masks, 0..) |*mask, column| {
        mask.* = @as(u32, 1) << @intCast(column % count);
        sources[column * count + column % count] = .{ .constant = 5 };
    }
    const neighborhood: BiomeNeighborhood = .{ .count = count, .source = .{ .loaded = &sources }, .disclosed = masks };
    var padding: [count][64]u16 = undefined;
    var output: [count]?section_views.Biomes = @splat(.{ .constant = 77 });
    neighborhood.projectMany(5, &output, &padding);
    for (output, 0..) |value, index| try std.testing.expectEqual(@as(u16, if (index % 2 == 0) 5 else 77), value.?.get(0));
}

test "concealed biome height intervals preserve exhaustive nearest cells across sparse disclosures" {
    const count = section_views.maximum_sections;
    var values: [9][count][64]u16 = undefined;
    var sources: [9 * count]?section_views.Biomes = undefined;
    for (&values, 0..) |*column, xz| for (column, 0..) |*section, y| {
        for (section, 0..) |*value, cell| value.* = @intCast((xz * count + y) * 64 + cell);
        sources[xz * count + y] = .{ .values = section };
    };
    var projection_cache: BiomeNeighborhood.Cache = .{};
    var random = std.Random.DefaultPrng.init(0xc0a312);
    for (0..64) |trial| {
        if (trial == 12) {
            for (&values, 0..) |*column, xz| for (column, 0..) |*section, y| {
                const biome: u16 = @intCast((xz / 3 + y / 4) % 3);
                section.* = @splat(biome);
                sources[xz * count + y] = .{ .constant = biome };
            };
        }
        var masks: [9]u32 = undefined;
        for (&masks) |*mask| mask.* = random.random().int(u24) & random.random().int(u24) & random.random().int(u24) & random.random().int(u24);
        if (trial == 0) masks = .{ 1, 0, 0, 0, 1 << 12, 0, 0, 0, 1 << 23 };
        if (trial >= 24) {
            for (&values, 0..) |*column, xz| for (column, 0..) |*section, y| {
                for (section, 0..) |*value, cell| value.* = @intCast(xz * 1000 + y * 64 + cell);
                sources[xz * count + y] = .{ .values = section };
            };
            if (trial < 36) {
                const mask = @as(u32, 1) << @intCast((trial - 24) * 2);
                masks = @splat(mask | (if (trial % 2 == 0) @as(u32, 1) << 23 else @as(u32, 0)));
                masks[trial % 4] = 0;
            }
        }
        const neighborhood: BiomeNeighborhood = .{ .count = count, .source = .{ .loaded = &sources }, .disclosed = masks, .cache = &projection_cache };
        var padding: [count][64]u16 = undefined;
        var actual: [count]?section_views.Biomes = undefined;
        for (0..2) |_| neighborhood.projectMany((1 << count) - 1, &actual, &padding);
        for (0..count) |section| for (0..64) |cell| {
            const target_x: i32 = @intCast(cell % 4);
            const target_z: i32 = @intCast(cell / 4 % 4);
            const target_y: i32 = @intCast(section * 4 + cell / 16);
            var closest: i32 = std.math.maxInt(i32);
            var expected: ?u16 = null;
            for (masks, 0..) |mask, column| {
                const origin_x = (@as(i32, @intCast(column % 3)) - 1) * 4;
                const origin_z = (@as(i32, @intCast(column / 3)) - 1) * 4;
                const source_x = std.math.clamp(target_x - origin_x, 0, 3);
                const source_z = std.math.clamp(target_z - origin_z, 0, 3);
                const dx = origin_x + source_x - target_x;
                const dz = origin_z + source_z - target_z;
                for (0..count) |source_section| {
                    if (mask & (@as(u32, 1) << @intCast(source_section)) == 0) continue;
                    for (0..4) |source_y| {
                        const dy = @as(i32, @intCast(source_section * 4 + source_y)) - target_y;
                        const distance = dx * dx + dy * dy + dz * dz;
                        if (distance >= closest) continue;
                        closest = distance;
                        expected = values[column][source_section][source_y * 16 + @as(usize, @intCast(source_z * 4 + source_x))];
                    }
                }
            }
            if (expected) |value| try std.testing.expectEqual(value, actual[section].?.get(@intCast(cell))) else try std.testing.expect(actual[section] == null);
        };
    }
}

test "deliveries from a stored frame decode to it through every selected protocol" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var selected = try protocol_set.Default.init(allocator);
    defer selected.deinit(allocator);
    const compiled = try Workspace.init(allocator, 1 << 20, &selected.values, try testBlocks(allocator));
    var catalog = try Workspace.initDeliveryCatalog(allocator, &selected.values);
    const cache = try delivery_cache.Workspace.init(allocator);
    var requests: [protocol_set.implementations.len]delivery_cache.Request = undefined;
    for (selected.values, &requests) |definition, *request| request.* = .{ .column = .{ .world = 0, .x = -2, .z = 3 }, .protocol = definition.number };
    _ = try cache.begin(&catalog, &requests);
    defer cache.cancel();
    const baker = try chunks.Prepared.Baker.init(allocator);
    const materials = [_]u16{ @intCast(game_data.registry.block_stone_default_state), @intCast(game_data.registry.block_water_default_state), @intCast(game_data.registry.block_chest_default_state) };
    for (&baker.states, 0..) |*state, index| state.* = materials[index % materials.len];
    const plains: u16 = @intCast(game_data.registry.biomeId("minecraft:plains").?);
    const desert: u16 = @intCast(game_data.registry.biomeId("minecraft:desert").?);
    var biomes: [64]u16 = undefined;
    for (&biomes, 0..) |*biome, index| biome.* = if (index % 3 == 0) desert else plains;
    var frame_writer = try chunks.Light.Workspace.init(allocator);
    defer frame_writer.deinit();
    frame_writer.begin(.{ .rules = @splat(5), .minimum = -4, .count = 2, .skylight = true, .coverage = 3, .revisions = @splat(0), .biomes = .{ 0, 0, 0, 0, 3, 0, 0, 0, 0 }, .uniform = 2 });
    frame_writer.biome(&biomes);
    frame_writer.biome(&@as([64]u16, @splat(plains)));
    const baked = try baker.encode(compiled.properties, frame_writer.terrainSection());
    frame_writer.commitTerrain(baked.section.len);
    _ = frame_writer.terrainSection();
    frame_writer.commitUniformTerrain(0);
    try frame_writer.heightmap(&@as([256]u16, @splat(16)));
    for (0..8) |index| {
        @memset(frame_writer.section(), if (index < 4) 0 else 255);
        try frame_writer.commitSection();
    }
    const view = try frame_writer.decode(try frame_writer.finish());
    const output = try allocator.alloc(u8, 1 << 20);
    const inflated = try allocator.alloc(u8, output.len);
    const decoded = try allocator.create(Decoded);
    var chests: u32 = 0;
    for (baker.states) |state| chests += @intFromBool(state == game_data.registry.block_chest_default_state);
    var decoder = try deflate.Decoder.init(allocator);
    defer decoder.deinit();
    inline for (protocol_set.implementations) |Version| {
        const definition = for (&selected.values) |*value| {
            if (value.number == Version.protocol_number) break value;
        } else unreachable;
        const registry = packets.Registry.forVersion(Version);
        for ([_]u32{ 0, 1, 3 }) |mask| {
            const chunk: Chunk = .{ .x = -2, .z = 3, .minimum_section = -4, .sections = .{ .baked = .{ .view = &view } }, .biome = plains, .workspace = compiled, .light = .{ .source = .{ .stored = &view }, .count = 4, .masks = .{ @intCast(view.masks[0]), @intCast(view.masks[1]) }, .coverage = 3, .disclosure = mask, .selection = if (mask == 1) 2 else null }, .disclosure = mask, .biome_disclosure = mask };
            const prepared = try compiled.prepareDelivery(cache, chunk);
            const body = try decoder.decode(try sessions.packet_api.encode(Version, write_delivery, output, .{ registry, &prepared, definition }), inflated);
            var id: std.Io.Reader = .fixed(body);
            _ = try readVarint(&id);
            const layout = comptime sessions.packet_api.select(Version, write_delivery);
            try decoded.decode(body[id.seek..], 2, layout != 0, if (layout == 2) .bytes else .longs);
            try decoded.expectFrame(&view, &baker.states, mask, 0, registry, if (mask == 1) 2 else null);
            try std.testing.expectEqual(if (mask & 1 != 0) chests else 0, decoded.entities);
            if (mask & 1 != 0) for (decoded.biomes[0], biomes) |actual, biome| {
                try std.testing.expectEqual(try (try compiled.mapping(definition)).biome(definition, biome), @as(i32, @intCast(actual)));
            };
        }
    }
    // Every protocol encoded from the frame, so nothing was compiled or written.
    try std.testing.expectEqual(@as(usize, 1), cache.count);
    try std.testing.expectEqual(@as(usize, 0), cache.write_count);
    try std.testing.expectEqual(@as(usize, 0), cache.used);
    // Storing the frame keeps it alone, once, however many protocols ask.
    for (selected.values) |_| try compiled.storeFrame(cache, requests[0].column, &view, null);
    try std.testing.expectEqual(@as(usize, 1), cache.write_count);
    const column = try chunks.Delivery.Column.read(cache.values[0].?);
    try std.testing.expectEqualSlices(u8, view.bytes, column.frame);
}

test "uniform columns store their frame once a batch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var selected = try protocol_set.Default.init(allocator);
    defer selected.deinit(allocator);
    const compiled = try Workspace.init(allocator, 1 << 20, &selected.values, try testBlocks(allocator));
    var catalog = try Workspace.initDeliveryCatalog(allocator, &selected.values);
    const cache = try delivery_cache.Workspace.init(allocator);
    const column: chunks.Light.Column = .{ .world = 0, .x = 4, .z = -9 };
    const requests = [_]delivery_cache.Request{.{ .column = column, .protocol = selected.values[0].number }};
    _ = try cache.begin(&catalog, &requests);
    defer cache.cancel();
    const plains: u16 = @intCast(game_data.registry.biomeId("minecraft:plains").?);
    var frame_writer = try chunks.Light.Workspace.init(allocator);
    defer frame_writer.deinit();
    frame_writer.begin(.{ .rules = @splat(5), .minimum = -4, .count = 2, .skylight = true, .coverage = 3, .revisions = @splat(0), .biomes = .{ 0, 0, 0, 0, 3, 0, 0, 0, 0 }, .uniform = 3 });
    for (0..2) |_| frame_writer.biome(&@as([64]u16, @splat(plains)));
    for (0..2) |_| {
        _ = frame_writer.terrainSection();
        frame_writer.commitUniformTerrain(0);
    }
    try frame_writer.heightmap(&@as([256]u16, @splat(0)));
    for (0..8) |_| {
        @memset(frame_writer.section(), 255);
        try frame_writer.commitSection();
    }
    const view = try frame_writer.decode(try frame_writer.finish());
    // Every protocol sends the same column. Only the first stores the frame.
    for (selected.values) |_| try compiled.storeFrame(cache, column, &view, null);
    try std.testing.expectEqual(@as(usize, 1), cache.write_count);
    const stored = try chunks.Delivery.Column.read(cache.values[0].?);
    try std.testing.expectEqualSlices(u8, view.bytes, stored.frame);
    try std.testing.expectEqual(column, stored.column);
}

test "a column with no stored biomes around it shows the fallback biome" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var selected = try protocol_set.Default.init(allocator);
    defer selected.deinit(allocator);
    const compiled = try Workspace.init(allocator, 1 << 20, &selected.values, try testBlocks(allocator));
    var catalog = try Workspace.initDeliveryCatalog(allocator, &selected.values);
    const cache = try delivery_cache.Workspace.init(allocator);
    const column: chunks.Light.Column = .{ .world = 0, .x = 7, .z = 2 };
    const requests = [_]delivery_cache.Request{.{ .column = column, .protocol = selected.values[0].number }};
    var frame_writer = try chunks.Light.Workspace.init(allocator);
    defer frame_writer.deinit();
    frame_writer.begin(.{ .rules = @splat(5), .minimum = -4, .count = 2, .skylight = true, .coverage = 3, .revisions = @splat(0), .biomes = @splat(0), .uniform = 3 });
    for (0..2) |_| {
        _ = frame_writer.terrainSection();
        frame_writer.commitUniformTerrain(0);
    }
    try frame_writer.heightmap(&@as([256]u16, @splat(0)));
    for (0..8) |_| {
        @memset(frame_writer.section(), 255);
        try frame_writer.commitSection();
    }
    const view = try frame_writer.decode(try frame_writer.finish());
    _ = try cache.begin(&catalog, &requests);
    try std.testing.expectError(error.MissingBiomeData, compiled.storeFrame(cache, column, &view, null));
    cache.cancel();
    _ = try cache.begin(&catalog, &requests);
    defer cache.cancel();
    const void_biome: u16 = @intCast(game_data.registry.biomeId("minecraft:the_void").?);
    try compiled.storeFrame(cache, column, &view, void_biome);
    try std.testing.expectEqual(@as(usize, 1), cache.write_count);
}

/// Runs of alike uniform sections compressed once: a column's sky and deep ground are mostly
/// such runs, and storing them raw cost more than the rest of a flat column. Entries are replaced
/// on collision, so a run that misses is compressed again, never sent wrong.
const SectionRuns = struct {
    const capacity = 64;
    const pattern_maximum = 16;
    const count_maximum = section_views.maximum_sections;

    const Entry = struct {
        key: [pattern_maximum + 1]u8 = undefined,
        key_length: u8 = 0,
        bytes: [128]u8 = undefined,
        fragment: deflate.fragments.Fragment = undefined,
    };

    entries: [capacity]Entry = @splat(.{}),

    /// The run of `count` copies of `pattern` as a fragment, or null when it does not fit one.
    fn get(self: *SectionRuns, baker: *deflate.fragments.Baker, pattern: []const u8, count: usize) ?deflate.fragments.Fragment {
        assert(count > 1);
        if (pattern.len == 0 or pattern.len > pattern_maximum or count > count_maximum) return null;
        var key: [pattern_maximum + 1]u8 = undefined;
        @memcpy(key[0..pattern.len], pattern);
        key[pattern.len] = @intCast(count);
        const length = pattern.len + 1;
        const entry = &self.entries[std.hash.Wyhash.hash(0, key[0..length]) % capacity];
        if (entry.key_length == length and std.mem.eql(u8, entry.key[0..length], key[0..length])) return entry.fragment;
        var input: [pattern_maximum * count_maximum]u8 = undefined;
        for (0..count) |index| @memcpy(input[index * pattern.len ..][0..pattern.len], pattern);
        entry.key_length = 0;
        entry.fragment = baker.encode(input[0 .. count * pattern.len], &entry.bytes) catch return null;
        @memcpy(entry.key[0..length], key[0..length]);
        entry.key_length = @intCast(length);
        return entry.fragment;
    }
};

test "runs of alike sections compress once and decode to the run" {
    var baker = try deflate.fragments.Baker.init(std.testing.allocator);
    defer baker.deinit();
    var decoder = try deflate.fragments.Decoder.init(std.testing.allocator, 1024);
    defer decoder.deinit();
    var runs: SectionRuns = .{};
    var output: [1024]u8 = undefined;
    const pattern = [_]u8{ 0, 0, 0, 1, 0, 0x28, 0 };
    for (2..section_views.maximum_sections + 1) |count| {
        const fragment = runs.get(&baker, &pattern, count).?;
        try std.testing.expectEqual(fragment.bytes.ptr, runs.get(&baker, &pattern, count).?.bytes.ptr);
        const decoded = try decoder.decode(fragment, &output);
        try std.testing.expectEqual(count * pattern.len, decoded.len);
        for (0..count) |index| try std.testing.expectEqualSlices(u8, &pattern, decoded[index * pattern.len ..][0..pattern.len]);
        try std.testing.expect(fragment.bytes.len < 32);
    }
    const long: [17]u8 = @splat(1);
    try std.testing.expectEqual(null, runs.get(&baker, &long, 2));
}

test "deliveries carry the block entity data stored as the column was prepared, exactly as large as it" {
    const io = std.testing.io;
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/data", .{directory.sub_path});
    var registry_metrics = try metrics.Registry.init(allocator, io, .{ .enabled = false });
    var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path });
    defer store.deinit();
    const terrain = try chunks.Chunks.init(allocator, io, .{ .edit_sections = 1, .simulation_sections = 0, .cache_sections = 2 }, .{ .metrics = &registry_metrics, .storage = try store.openSpace(chunks.Chunks.id), .record_workspaces = try records.Workspaces.init(allocator, io, .{}) });
    var selected = try protocol_set.Default.init(allocator);
    defer selected.deinit(allocator);
    // Chests carry data here.
    const blocks = try testBlocks(allocator);
    var types = [_]BlockProperties.EntityType{ .{ .name = "minecraft:chest", .data_max = 64 }, .{ .name = "minecraft:furnace" } };
    blocks.* = .init(blocks.light, blocks.entities, &types);
    blocks.seal();
    const plain = try Workspace.init(allocator, 1 << 20, &selected.values, try testBlocks(allocator));
    const carrying = try Workspace.init(allocator, 1 << 20, &selected.values, blocks);
    try carrying.readDataFrom(allocator, terrain);
    var catalog = try Workspace.initDeliveryCatalog(allocator, &selected.values);
    const cache = try delivery_cache.Workspace.init(allocator);
    var requests: [protocol_set.implementations.len]delivery_cache.Request = undefined;
    for (selected.values, &requests) |definition, *request| request.* = .{ .column = .{ .world = 2, .x = -2, .z = 3 }, .protocol = definition.number };
    _ = try cache.begin(&catalog, &requests);
    defer cache.cancel();
    const baker = try chunks.Prepared.Baker.init(allocator);
    const chest: u16 = @intCast(game_data.registry.block_chest_default_state);
    const materials = [_]u16{ @intCast(game_data.registry.block_stone_default_state), @intCast(game_data.registry.block_water_default_state), chest };
    for (&baker.states, 0..) |*state, index| state.* = materials[index % materials.len];
    const plains: u16 = @intCast(game_data.registry.biomeId("minecraft:plains").?);
    var frame_writer = try chunks.Light.Workspace.init(allocator);
    defer frame_writer.deinit();
    frame_writer.begin(.{ .rules = @splat(5), .minimum = -4, .count = 2, .skylight = true, .coverage = 3, .revisions = @splat(0), .biomes = .{ 0, 0, 0, 0, 3, 0, 0, 0, 0 }, .uniform = 2 });
    frame_writer.biome(&@as([64]u16, @splat(plains)));
    frame_writer.biome(&@as([64]u16, @splat(plains)));
    const baked = try baker.encode(carrying.properties, frame_writer.terrainSection());
    frame_writer.commitTerrain(baked.section.len);
    _ = frame_writer.terrainSection();
    frame_writer.commitUniformTerrain(0);
    try frame_writer.heightmap(&@as([256]u16, @splat(16)));
    for (0..8) |index| {
        @memset(frame_writer.section(), if (index < 4) 0 else 255);
        try frame_writer.commitSection();
    }
    const view = try frame_writer.decode(try frame_writer.finish());
    // Two of the chests, the first and one past a read batch, have data: a compound with a marker.
    const cells = [_]u16{ 2, 2 + 3 * 300 };
    const tags = [_][]const u8{ &.{ 10, 1, 0, 1, 'a', 7, 0 }, &.{ 10, 3, 0, 1, 'b', 0, 1, 'Z', 0 } };
    for (cells, tags) |cell_value, tag| {
        const cell: i32 = cell_value;
        const position: chunks.Position = .{ .x = -2 * 16 + @rem(cell, 16), .y = -4 * 16 + @divTrunc(cell, 256), .z = 3 * 16 + @rem(@divTrunc(cell, 16), 16) };
        try terrain.setBlockEntities(2, &.{.{ .position = position, .state = chest, .bytes = tag }});
    }
    const reference_bytes = try allocator.alloc(u8, 1 << 20);
    const output = try allocator.alloc(u8, 1 << 20);
    const inflated = try allocator.alloc(u8, 1 << 20);
    const expected = try allocator.alloc(u8, 1 << 20);
    var decoder = try deflate.Decoder.init(allocator);
    defer decoder.deinit();
    const Version = protocol_set.implementations[0];
    const definition = &selected.values[0];
    const registry = packets.Registry.forVersion(Version);
    var chunk: Chunk = .{ .world = 2, .x = -2, .z = 3, .minimum_section = -4, .sections = .{ .baked = .{ .view = &view } }, .biome = plains, .workspace = plain, .light = .{ .source = .{ .stored = &view }, .count = 4, .masks = .{ @intCast(view.masks[0]), @intCast(view.masks[1]) }, .coverage = 3 } };
    const without = try plain.prepareDelivery(cache, chunk);
    const reference = try decoder.decode(try sessions.packet_api.encode(Version, write_delivery, reference_bytes, .{ registry, &without, definition }), expected);
    chunk.workspace = carrying;
    const prepared = try carrying.prepareDelivery(cache, chunk);
    try std.testing.expectEqual(@as(usize, 4096 / 3), carrying.data.count);
    try std.testing.expectEqual(without.maximumSize() + tags[0].len - 2 + tags[1].len - 2, prepared.maximumSize());
    const packet = try decoder.decode(try sessions.packet_api.encode(Version, write_delivery, output, .{ registry, &prepared, definition }), inflated);
    try std.testing.expectEqual(reference.len + tags[0].len - 2 + tags[1].len - 2, packet.len);
    for (tags) |tag| try std.testing.expect(std.mem.indexOf(u8, packet, tag) != null);
    // Written again, as for a player of another protocol, it is the same.
    const again = try decoder.decode(try sessions.packet_api.encode(Version, write_delivery, output, .{ registry, &prepared, definition }), inflated);
    try std.testing.expectEqual(packet.len, again.len);

    // A column whose data no packet holds cannot be sent at all.
    var huge: [64]u8 = @splat(1);
    huge[0] = 10;
    carrying.data.bytes = carrying.data.bytes[0..70];
    try terrain.setBlockEntities(2, &.{.{ .position = .{ .x = -2 * 16 + 5, .y = -4 * 16, .z = 3 * 16 }, .state = chest, .bytes = &huge }});
    const refused = try carrying.prepareDelivery(cache, chunk);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(usize)), refused.maximumSize());
}

test "a block entity type a client's release lacks is left out, as 26.2 has none for beds" {
    var selected = try protocol_set.Default.init(std.testing.allocator);
    defer selected.deinit(std.testing.allocator);
    for (&selected.values) |*definition| {
        try std.testing.expect(blockEntityType(definition, "minecraft:chest") != null);
        // BedBlockEntity is gone from 26.2, protocol 776.
        try std.testing.expectEqual(definition.number < 776, blockEntityType(definition, "minecraft:bed") != null);
    }
}
