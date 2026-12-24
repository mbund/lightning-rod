const std = @import("std");
const storage = @import("storage");
const Bytes = storage.system.Reserved(u8);
const records = @import("records");
const metrics = @import("metrics");
const zstandard = @import("zstandard");
const deflate = @import("deflate");
const encoding = @import("encoding.zig");
const patch = @import("patch.zig");
const light = @import("light.zig");
const delivery = @import("delivery.zig");
const classification = @import("classification.zig");

const maximum_sections = 64;
const Projection = enum { encoded, decoded, classification };
const Properties = struct { table: []const u8 = &.{}, selected: u8 = 1, reads: []const Store.ClassificationRead = &.{} };
const overlay_bytes = 1 + patch.maximum;
const section_bytes = encoding.maximum_decoded_bytes;
const format_magic = "LRCHNK06";
const derived_magic = "LRDER006";
/// No cache generation reaches this value, so a store holding it has no roots yet.
const derived_detached = std.math.maxInt(u32);
/// Page zero holds file metadata and never a table directory.
const derived_unrooted: storage.PageId = @fromBackingInt(0);
const base_root_offset = 8;
const overlay_root_offset = 16;
const group_side_offset = 24;
const revision_root_offset = 32;
const classification_root_offset = 40;
const block_entity_root_offset = 48;
/// Where the derived root page keeps the digest of the table its fragments were coded with.
const derived_table_offset = 64;
/// A write names its own column and the four beside it whose face it changed.
const revision_batch_max = 5 * records.Table.write_batch_size;
const OverlayHeader = packed struct(u8) {
    kind: enum(u6) { removed, patch, _ },
    compressed: bool = false,
    biomes: bool = false,
};

/// The chunk store: the world's sections, and what is made of them, which its cache file keeps.
///
/// The world's own tables, and the groups of them held decoded, are touched in steps alone, on the
/// keeper's thread: see `step`. A step waits for nothing, and whoever asks for one waits for it or, as
/// a write does, for nothing either. The cache's tables have locks of their own, which no step takes.
pub const Store = struct {
    pub const Options = struct { side: u8 };
    /// What steps work with.
    const Workspace = struct {
        input: [192][]const u8,
        batch: Batch,
        slots: [192]u16,
        /// The tiles being read, and what each has.
        loading: [192]u16,
        loading_keys: [192][]const u8,
        frames: [192]?[]const u8,
        complete: [192]bool,
        overlay_reads: [192]records.Get,
        lengths: [192]?usize,
        overlay_writes: [192]records.Write,
        /// The sections of one group.
        section_keys: [maximum_sections][16]u8,
        section_slices: [maximum_sections][]const u8,
        parts: [maximum_sections][]const u8,
        /// The neighbours whose frames each write of the batch changes, by `light.Column.neighbors` index.
        neighbours: [192]u9,
        before: [4096]u16,
        after: [4096]u16,
        old_biomes: [64]u16,
        new_biomes: [64]u16,
        raw: [section_bytes]u8,
        patch_bytes: [patch.maximum]u8,
        revision_keys: [revision_batch_max][13]u8,
        revision_writes: [revision_batch_max]records.Write,
        revision_values: [revision_batch_max][8]u8,
        revision_reads: [revision_batch_max]records.Get,
        revision_lengths: [revision_batch_max]?usize,
    };
    /// What reading classifications works with, under `derived_mutex`.
    const ReadWorkspace = struct {
        overlays: [192]records.Get,
        lengths: [192]?usize,
        classification_keys: [192][classification.key_bytes]u8,
        classifications: []u8,
        classification_raw: []u8,
        codec: zstandard.Decompressor,
    };
    /// What writing to the cache works with, under `derived_tables` held exclusively.
    const WriteWorkspace = struct {
        light_record: []u8,
        classification_keys: [][classification.key_bytes]u8 = &.{},
        classification_headers: [][classification.Header.maximum_size]u8 = &.{},
        classification_decoded: []classification.Header = &.{},
        classification_reads: []records.Get = &.{},
        classification_lengths: []?usize = &.{},
        classifications: []u8 = &.{},
        classification_writes: []records.Write = &.{},
        classification_source: []u8 = &.{},
        classification_results: []encoding.Classification = &.{},
    };

    // The keeper's, in steps.
    bases: records.Table,
    overlays: records.Table,
    revisions: records.Table,
    /// What clients are sent of block entities, by position: see `blockEntityKey`.
    block_entities: records.Table,
    tiles: []Tile,
    tile_bytes: []u8,
    /// Counts the uses of the tiles.
    uses: u64 = 0,
    work: *Workspace,
    compressor: zstandard.Compressor,
    decompressor: zstandard.Decompressor,
    /// A group as it is put together, and its row.
    scratch: []u8,
    frame: []u8,
    /// Overlay rows of a window, or base rows as they are read.
    rows: []u8,

    side: u8,
    section_count: usize,
    header_bytes: usize,
    group_bytes: usize,
    /// Sections one step reads or writes at most.
    window: usize,
    /// Sections were written since `merge` last looked for a group to merge.
    unmerged: std.atomic.Value(bool) = .init(false),
    io: std.Io,

    lights: records.Table,
    classifications: records.Table,
    derived: *storage.DiskCache,
    derived_mutex: std.Io.Mutex = .init,
    /// A write of the derived cache found the disk full: the owner's next poll stops with it.
    derived_full: std.atomic.Value(bool) = .init(false),
    /// The cache generation that holds this store's roots. Changes only while derived_tables
    /// is held exclusively.
    derived_generation: u32 = derived_detached,
    derived_identity: [16]u8,
    /// The cache had no place for this store when it opened: its names were all taken, or
    /// it had been dropped. The store never reads or writes it.
    derived_unplaced: bool = false,
    derived_tables: std.Io.RwLock = .init,
    classification_indices: ?*classification.Index = null,
    classification_bytes: usize = 0,
    classifying: *ReadWorkspace,
    writer: *WriteWorkspace,

    derived_resets: metrics.Counter,
    derived_disables: metrics.Counter,
    loads: metrics.Counter,
    decoding: metrics.Timer,
    decoded_bytes: metrics.Counter,
    merged: metrics.Counter,
    merge_cpu: metrics.Timer,
    classification_reading: metrics.Timer,
    classification_decoding: metrics.Timer,
    light_reading: metrics.Timer,
    classification_decoded_bytes: metrics.Counter,
    classification_header_reads: metrics.Counter,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, space: storage.Space, capacity: usize, registry: *metrics.Registry, table_resources: *records.Resources, options: Options) !Store {
        var self = try allocate(allocator, io, space, capacity, registry, table_resources, options);
        try self.open();
        return self;
    }

    pub fn open(self: *Store) !void {
        const space = self.bases.space;
        const root = try space.getRoot() orelse blk: {
            var ids: [1]storage.PageId = undefined;
            try space.allocatePages(&ids);
            var page: storage.Page = @splat(0);
            @memcpy(page[0..8], format_magic);
            page[group_side_offset] = self.side;
            try space.writePages(&.{.{ .id = ids[0], .source = &page }});
            try space.setRoot(ids[0]);
            break :blk ids[0];
        };
        var page: storage.Page = undefined;
        try space.readPages(&.{.{ .id = root, .destination = &page }});
        if (!std.mem.eql(u8, page[0..8], format_magic)) return error.UnsupportedFormat;
        if (page[group_side_offset] != self.side) return error.UnsupportedFormat;
        self.bases.directory = root;
        self.overlays.directory = root;
        self.revisions.directory = root;
        self.block_entities.directory = root;
    }

    pub fn allocate(allocator: std.mem.Allocator, io: std.Io, space: storage.Space, capacity: usize, registry: *metrics.Registry, table_resources: *records.Resources, options: Options) !Store {
        if (capacity == 0 or (options.side != 1 and options.side != 2 and options.side != 4)) return error.InvalidArgument;
        const section_count = @as(usize, options.side) * options.side * options.side;
        const header = 8 + section_count * 2;
        const maximum = header + section_count * section_bytes;
        const derived = try space.store.openCache(".cache", .{});
        var name_buffer: [63]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "chunks_{d}_{d}", .{ @backingInt(space.id), if (space.root) |reference| @backingInt(reference.page) else @as(u64, 0) });
        // A disposable cache never stops a store from opening. Without a place in it the
        // store derives everything again, as it does after the cache is dropped.
        const cache_space: ?storage.Space = derived.openSpace(name) catch |err| placed: {
            // A damaged cache is emptied by its next writer. Nobody may have written since.
            if (err == error.FailedTransaction and derived.state.load(.acquire) == .damaged) {
                if (derived.reset() catch false) {
                    if (derived.openSpace(name)) |space_again| break :placed space_again else |_| {}
                }
            }
            if (err != error.NoSpace and err != error.FailedTransaction) return err;
            std.log.warn("event=chunk_cache_unplaced reason={t} store={s}", .{ err, name });
            break :placed null;
        };
        if (cache_space) |placed| std.debug.assert(placed.store != space.store);
        // The terrain thread reads frames and the simulation thread reads light for edits.
        // Each has a reader of its own, so that neither waits for the disk read of the other.
        const derived_resources = try records.Resources.init(allocator, io, .{ .readers = 2, .writers = 1 });
        const source_identity = (try space.revision()).identity;
        const tiles = try allocator.alloc(Tile, capacity);
        errdefer allocator.free(tiles);
        @memset(tiles, .{});
        // Buffers are written before they are read, so they are reserved, not filled.
        const tile_bytes = try Bytes.places(allocator, try std.math.mul(usize, capacity, maximum));
        errdefer Bytes.release(allocator, tile_bytes);
        const scratch = try Bytes.places(allocator, maximum);
        errdefer Bytes.release(allocator, scratch);
        const stride = zstandard.bound(maximum);
        const frame = try Bytes.places(allocator, stride);
        errdefer Bytes.release(allocator, frame);
        const window: usize = @min(192, capacity * section_count);
        const rows = try Bytes.places(allocator, @max(window * overlay_bytes, stride));
        errdefer Bytes.release(allocator, rows);
        const work = try allocator.create(Workspace);
        errdefer allocator.destroy(work);
        const writer = try allocator.create(WriteWorkspace);
        errdefer allocator.destroy(writer);
        // A record is written whole before it is put.
        writer.* = .{ .light_record = try Bytes.places(allocator, light.maximum_bytes + delivery.Column.header_size) };
        errdefer Bytes.release(allocator, writer.light_record);
        const classifying = try allocator.create(ReadWorkspace);
        errdefer allocator.destroy(classifying);
        classifying.codec = try .init(allocator);
        errdefer classifying.codec.deinit();
        classifying.classifications = &.{};
        classifying.classification_raw = &.{};
        var compressor = try zstandard.Compressor.init(allocator, maximum);
        errdefer compressor.deinit();
        var decompressor = try zstandard.Decompressor.init(allocator);
        errdefer decompressor.deinit();
        var store: Store = .{
            .merged = try registry.counter(.{ .name = "chunks.merge.published", .description = "Chunk groups merged with their overlays" }),
            .merge_cpu = try registry.timer(.{ .name = "chunks.merge.cpu", .description = "Chunk consolidation CPU time", .clock = .thread_cpu, .detailed = true }),
            .loads = try registry.counter(.{ .name = "chunks.bases.reads", .description = "Chunk groups read from storage and decoded" }),
            .decoding = try registry.timer(.{ .name = "chunks.bases.decode.cpu", .description = "Decompress stored chunk groups after batched reads", .clock = .thread_cpu, .detailed = true }),
            .decoded_bytes = try registry.counter(.{ .name = "chunks.bases.decoded_bytes", .description = "Decoded chunk group bytes including repeated cache fills", .unit = .bytes }),
            .classification_reading = try registry.timer(.{ .name = "chunks.classifications.read.cpu", .description = "Read baked classification headers and section records", .clock = .thread_cpu, .detailed = true }),
            .classification_decoding = try registry.timer(.{ .name = "chunks.classifications.decode.cpu", .description = "Decode prepared section classification records", .clock = .thread_cpu, .detailed = true }),
            .light_reading = try registry.timer(.{ .name = "chunks.light.read.cpu", .description = "Read stored lighting or bake dependency revisions", .clock = .thread_cpu, .detailed = true }),
            .classification_decoded_bytes = try registry.counter(.{ .name = "chunks.classifications.decoded_bytes", .description = "Decompressed prepared classification bytes", .unit = .bytes }),
            .classification_header_reads = try registry.counter(.{ .name = "chunks.classifications.header_reads", .description = "Classification column summaries read from the record index" }),
            .side = options.side,
            .section_count = section_count,
            .tiles = tiles,
            .tile_bytes = tile_bytes,
            .header_bytes = header,
            .group_bytes = maximum,
            .io = io,
            .scratch = scratch,
            .frame = frame,
            .rows = rows,
            .compressor = compressor,
            .decompressor = decompressor,
            .work = work,
            .writer = writer,
            .classifying = classifying,
            .window = window,
            .bases = .{ .space = space, .root_offset = base_root_offset, .resources = table_resources, .value_cache = .stream },
            .overlays = .{ .space = space, .root_offset = overlay_root_offset, .resources = table_resources },
            .revisions = .{ .space = space, .root_offset = revision_root_offset, .resources = table_resources },
            .block_entities = .{ .space = space, .root_offset = block_entity_root_offset, .resources = table_resources },
            .derived = derived,
            .derived_identity = source_identity,
            .derived_resets = try registry.counter(.{ .name = "chunks.disk_cache.resets", .description = "Times the derived chunk cache was emptied after damage and kept in use" }),
            .derived_disables = try registry.counter(.{ .name = "chunks.disk_cache.disabled", .description = "Times the derived chunk cache was switched off for the rest of the process" }),
            .derived_unplaced = cache_space == null,
            // Tables of an unplaced store are never rooted, so the space they name is never used.
            .lights = .{ .space = cache_space orelse space, .directory = derived_unrooted, .root_offset = 32, .resources = derived_resources, .value_cache = .stream },
            .classifications = .{ .space = cache_space orelse space, .directory = derived_unrooted, .root_offset = classification_root_offset, .resources = derived_resources },
        };
        store.rootDerived();
        return store;
    }

    const Address = struct { key: [16]u8, part: usize };
    const Batch = struct {
        const absent = std.math.maxInt(u16);
        addresses: [192]Address = undefined,
        keys: [192][]const u8 = undefined,
        mapping: [192]usize = undefined,
        first: [192]u16 = undefined,
        last: [192]u16 = undefined,
        next: [192]u16 = undefined,
        count: usize = 0,
        unique: usize = 0,

        fn plan(self: *Batch, input: []const []const u8, capacity: usize, side: u8) !void {
            std.debug.assert(self.count == 0 and self.unique == 0);
            std.debug.assert(input.len > 0 and input.len <= self.addresses.len and capacity > 0);
            var buckets: [512]u16 = @splat(absent);
            for (input) |key| {
                const at = try address(key, side);
                var bucket: usize = @intCast(std.hash.Wyhash.hash(0, &at.key) & (buckets.len - 1));
                while (buckets[bucket] != absent and !std.mem.eql(u8, self.keys[buckets[bucket]], &at.key)) {
                    bucket = (bucket + 1) & (buckets.len - 1);
                }
                const group: usize = if (buckets[bucket] == absent) self.unique else buckets[bucket];
                if (group == self.unique and self.unique == capacity) break;
                self.addresses[self.count] = at;
                if (group == self.unique) {
                    self.keys[group] = &self.addresses[self.count].key;
                    self.first[group] = @intCast(self.count);
                    buckets[bucket] = @intCast(group);
                    self.unique += 1;
                } else self.next[self.last[group]] = @intCast(self.count);
                self.last[group] = @intCast(self.count);
                self.next[self.count] = absent;
                self.mapping[self.count] = group;
                self.count += 1;
            }
            std.debug.assert(self.count > 0 and self.unique <= capacity);
        }
    };
    pub fn address(key: []const u8, side: u8) !Address {
        if (key.len != 16) return error.InvalidArgument;
        const x = std.mem.readInt(i32, key[4..8], .big);
        const z = std.mem.readInt(i32, key[8..12], .big);
        const y = std.mem.readInt(i32, key[12..16], .big);
        const group_side: i32 = side;
        var result: Address = .{ .key = undefined, .part = @intCast((@mod(x, group_side) * group_side + @mod(z, group_side)) * group_side + @mod(y, group_side)) };
        @memcpy(result.key[0..4], key[0..4]);
        std.mem.writeInt(i32, result.key[4..8], @divFloor(x, group_side), .big);
        std.mem.writeInt(i32, result.key[8..12], @divFloor(z, group_side), .big);
        std.mem.writeInt(i32, result.key[12..16], @divFloor(y, group_side), .big);
        return result;
    }

    const Location = struct { begin: usize, end: usize };
    /// A group as its base row has it, decoded, with what a write of it needs to know.
    const Tile = struct {
        key: [16]u8 = undefined,
        held: bool = false,
        /// The use of the tiles it was last in: the lowest makes room.
        used: u64 = 0,
        /// The base's bytes, none for a group without one, whose overlays are patches of generation 1.
        length: usize = 0,
        generation: u64 = 1,
        locations: [maximum_sections]Location = undefined,
        /// The bytes of its base row.
        stored: usize = 0,
        /// The sections that may have an overlay row, a bit each: all of them once the group is
        /// loaded, then as written since.
        overlaid: u64 = std.math.maxInt(u64),
        /// The bytes of each section's overlay row, and their sum, read once it is first written.
        overlay_lengths: [maximum_sections]u16 = undefined,
        overlay_sum: usize = 0,
        overlays_known: bool = false,
        /// Its overlays reached its stored base: it is merged next. Lost as it makes room, and marked
        /// again when it is loaded and written.
        due: bool = false,
    };

    pub fn getBatch(self: *Store, requests: []const records.Get, lengths: []?usize) !void {
        try self.readBatch(requests, lengths, .encoded, .{});
    }

    pub fn decodeBatch(self: *Store, requests: []const records.Get, lengths: []?usize) !void {
        try self.readBatch(requests, lengths, .decoded, .{});
    }

    /// Initialization only. Tiles for one more reader, which reads that many groups over and over,
    /// so none of what readers come back for makes room for the others.
    pub fn reserveTiles(self: *Store, allocator: std.mem.Allocator, groups: usize) !void {
        std.debug.assert(records.Keeper.of(self.bases) == null);
        const count = try std.math.add(usize, self.tiles.len, groups);
        const tiles = try allocator.alloc(Tile, count);
        errdefer allocator.free(tiles);
        @memset(tiles, .{});
        const bytes = try Bytes.places(allocator, try std.math.mul(usize, count, self.group_bytes));
        allocator.free(self.tiles);
        Bytes.release(allocator, self.tile_bytes);
        self.tiles = tiles;
        self.tile_bytes = bytes;
    }

    pub const ClassificationRead = struct { key: []const u8, result: *encoding.Classification, prepared: ?*classification.Prepared = null, projection: classification.Projection = .full };

    /// Register immutable projections during initialization. Missing records are built on demand.
    pub fn registerClassification(self: *Store, allocator: std.mem.Allocator, properties: []const u8, selected: u8, codec: ?classification.Codec) !*const classification.Index {
        if (properties.len == 0 or !std.math.isPowerOfTwo(selected)) return error.InvalidArgument;
        if (codec) |extra| if (extra.identity.len == 0 or extra.maximum == 0 or extra.prefix_bytes > classification.maximum_prefix or extra.prefix_bytes > extra.maximum) return error.InvalidArgument;
        if (codec) |extra| if (extra.column) |column| if (column.identity.len == 0 or column.maximum == 0 or column.maximum > light.maximum_metadata) return error.InvalidArgument;
        const identity = classification.Index.fingerprint(properties, selected, codec);
        var cursor = self.classification_indices;
        while (cursor) |index| : (cursor = index.next) {
            if (std.mem.eql(u8, &index.identity, &identity)) return index;
        }
        if (self.classification_indices == null) {
            const groups = self.window;
            self.writer.classification_source = try Bytes.places(allocator, self.window * section_bytes);
            self.writer.classification_results = try allocator.alloc(encoding.Classification, self.window);
            self.writer.classification_keys = try allocator.alloc([classification.key_bytes]u8, groups + self.window);
            self.writer.classification_headers = try allocator.alloc([classification.Header.maximum_size]u8, groups);
            self.writer.classification_decoded = try allocator.alloc(classification.Header, groups);
            self.writer.classification_reads = try allocator.alloc(records.Get, groups);
            self.writer.classification_lengths = try allocator.alloc(?usize, groups);
            self.writer.classification_writes = try allocator.alloc(records.Write, groups + self.window);
        }
        const raw_bytes = try std.math.add(usize, 8 + classification.bytes, if (codec) |extra| extra.maximum else @as(usize, 0));
        const compressor = try allocator.create(zstandard.Compressor);
        compressor.* = try .init(allocator, raw_bytes);
        const encoder = try compressor.borrow(raw_bytes);
        const stride = @max(classification.Header.size(if (codec) |extra| extra.prefix_bytes else 0), try std.math.add(usize, 1, zstandard.bound(raw_bytes)));
        const workspace = self.classifying;
        if (stride > self.classification_bytes) {
            // Buffers each read or write fills before it reads them: what they held is not kept.
            Bytes.release(allocator, self.writer.classifications);
            self.writer.classifications = try Bytes.places(allocator, try std.math.mul(usize, self.window, stride));
            Bytes.release(allocator, workspace.classifications);
            workspace.classifications = try Bytes.places(allocator, try std.math.mul(usize, 192, stride));
            self.classification_bytes = stride;
        }
        if (workspace.classification_raw.len < raw_bytes) {
            Bytes.release(allocator, workspace.classification_raw);
            workspace.classification_raw = try Bytes.places(allocator, raw_bytes);
        }
        const scratch = try allocator.alloc(u8, raw_bytes);
        errdefer allocator.free(scratch);
        const index = try allocator.create(classification.Index);
        index.* = .{ .identity = identity, .properties = properties, .selected = selected, .codec = codec, .table = records.Table.init(self.classifications.space, self.classifications.resources), .encoder = encoder, .scratch = scratch };
        self.attachClassification(index);
        index.next = self.classification_indices;
        self.classification_indices = index;
        return index;
    }

    /// Roots a new index in the cache. A file too damaged to open is left for the next
    /// writer to empty, which roots every registered index again, so a disposable file
    /// never stops the server from starting.
    fn attachClassification(self: *Store, index: *classification.Index) void {
        self.derived_tables.lockUncancelable(self.io);
        defer self.derived_tables.unlock(self.io);
        const use = self.beginDerivedWrite() orelse return;
        defer use.end();
        self.openClassification(index) catch |err| return self.failDerived(use, err);
        // The pages it allocated are part of the file only once the header says so. A
        // server that stopped before any other cache write would otherwise leave a file
        // longer than its header, which the next start takes for damage and deletes.
        self.commitDerived(use);
    }

    fn openClassification(self: *Store, index: *classification.Index) !void {
        const space = self.classifications.space;
        var encoded_directory: [8]u8 = undefined;
        var length: [1]?usize = undefined;
        try self.classifications.getBatch(&.{.{ .key = &index.identity, .destination = &encoded_directory }}, &length);
        const directory: storage.PageId = if (length[0]) |n| existing: {
            if (n != 8) return error.Corrupt;
            const id = std.mem.readInt(u64, &encoded_directory, .little);
            if (id == 0) return error.Corrupt;
            break :existing @fromBackingInt(id);
        } else create: {
            var ids: [1]storage.PageId = undefined;
            try space.allocatePages(&ids);
            const page: storage.Page = @splat(0);
            try space.writePages(&.{.{ .id = ids[0], .source = &page }});
            std.mem.writeInt(u64, &encoded_directory, @backingInt(ids[0]), .little);
            try self.classifications.putBatch(&.{.{ .key = &index.identity, .value = &encoded_directory }});
            break :create ids[0];
        };
        index.table = records.Table.rooted(space, directory, 0, self.classifications.resources);
    }

    /// What is stored of the sections of columns, without making what is not.
    pub fn storedSummaries(self: *Store, columns: []const classification.Column, output: []classification.ColumnSummary, properties: []const u8, selected: u8) !void {
        self.derived_mutex.lockUncancelable(self.io);
        defer self.derived_mutex.unlock(self.io);
        try self.readSummaries(columns, output, properties, selected);
    }

    fn readSummaries(self: *Store, columns: []const classification.Column, output: []classification.ColumnSummary, properties: []const u8, selected: u8) !void {
        const generation = self.derived.generation.load(.acquire);
        self.summarizeCached(columns, output, properties, selected) catch |err| {
            // The revisions it reads are the world's own, not derived: failing, they failed the store.
            if (self.revisions.space.store.failed) return err;
            self.failDerivedSince(err, generation);
            @memset(output, .{});
        };
    }

    /// The sections of columns, classified and kept for those that were not.
    pub fn summarize(self: *Store, columns: []const classification.Column, output: []classification.ColumnSummary, properties: []const u8, selected: u8) !void {
        self.derived_mutex.lockUncancelable(self.io);
        defer self.derived_mutex.unlock(self.io);
        try self.readSummaries(columns, output, properties, selected);
        const index = self.findClassification(properties, selected) orelse return;
        var keys: [192][16]u8 = undefined;
        var reads: [192]ClassificationRead = undefined;
        var locations: [192]struct { column: usize, section: u5 } = undefined;
        const results = self.writer.classification_results;
        var count: usize = 0;
        for (columns, output, 0..) |column, summary, column_index| {
            for (0..column.count) |section| {
                if ((summary.known | summary.missing) & (@as(u32, 1) << @intCast(section)) != 0) continue;
                keys[count] = chunksKey(column, @intCast(section));
                reads[count] = .{ .key = &keys[count], .result = &results[count], .projection = .prefix };
                locations[count] = .{ .column = column_index, .section = @intCast(section) };
                count += 1;
                if (count == self.window) {
                    try self.buildClassifications(reads[0..count], index);
                    for (results[0..count], locations[0..count]) |result, location| applySummary(&output[location.column], location.section, result, index);
                    count = 0;
                }
            }
        }
        if (count != 0) {
            try self.buildClassifications(reads[0..count], index);
            for (results[0..count], locations[0..count]) |result, location| applySummary(&output[location.column], location.section, result, index);
        }
    }

    fn applySummary(summary: *classification.ColumnSummary, section: u5, result: encoding.Classification, index: *const classification.Index) void {
        if (result == .unavailable) return;
        const value = result.summary;
        const bit = @as(u32, 1) << section;
        summary.known |= bit;
        summary.common[section] = value.common;
        summary.prefix_bytes = if (index.codec) |codec| codec.prefix_bytes else 0;
        if (value.prefix_len != 0) {
            summary.prefixed |= bit;
            @memcpy(summary.prefixes[section][0..value.prefix_len], value.prefix[0..value.prefix_len]);
        }
    }

    fn chunksKey(column: classification.Column, offset: i32) [16]u8 {
        var key: [16]u8 = undefined;
        std.mem.writeInt(u32, key[0..4], column.world, .big);
        std.mem.writeInt(i32, key[4..8], column.x, .big);
        std.mem.writeInt(i32, key[8..12], column.z, .big);
        std.mem.writeInt(i32, key[12..16], column.minimum + offset, .big);
        return key;
    }

    fn findClassification(self: *const Store, properties: []const u8, selected: u8) ?*const classification.Index {
        var cursor = self.classification_indices;
        while (cursor) |index| : (cursor = index.next) {
            if (index.properties.ptr == properties.ptr and index.properties.len == properties.len and index.selected == selected) return index;
        }
        return null;
    }

    fn summarizeCached(self: *Store, columns: []const classification.Column, output: []classification.ColumnSummary, properties: []const u8, selected: u8) !void {
        std.debug.assert(columns.len == output.len and columns.len <= classification.column_batch_max);
        @memset(output, .{});
        if (columns.len == 0) return;
        const index = find: {
            var cursor = self.classification_indices;
            while (cursor) |entry| : (cursor = entry.next) {
                if (entry.properties.ptr == properties.ptr and entry.properties.len == properties.len and entry.selected == selected) break :find entry;
            }
            return;
        };
        const workspace = self.classifying;
        const prefix: usize = if (index.codec) |codec| codec.prefix_bytes else 0;
        var mapping: [classification.column_batch_max][32]u8 = undefined;
        var batch: classification.Header.Batch = .{};
        for (columns, 0..) |column, column_index| {
            std.debug.assert(column.count > 0 and column.count <= 32);
            var offset: usize = 0;
            while (offset < column.count) {
                const y = try std.math.add(i32, column.minimum, @intCast(offset));
                var section_key: [16]u8 = undefined;
                std.mem.writeInt(u32, section_key[0..4], column.world, .big);
                std.mem.writeInt(i32, section_key[4..8], column.x, .big);
                std.mem.writeInt(i32, section_key[8..12], column.z, .big);
                std.mem.writeInt(i32, section_key[12..16], y, .big);
                try batch.append(&section_key);
                const end = @min(column.count, offset + classification.Header.sections - classification.Header.part(&section_key));
                @memset(mapping[column_index][offset..end], batch.mapping[batch.count - 1]);
                offset = end;
            }
        }
        var headers: [192]classification.Header.View = undefined;
        {
            const timing = self.classification_reading.start();
            defer timing.end();
            self.derived_tables.lockSharedUncancelable(self.io);
            defer self.derived_tables.unlockShared(self.io);
            const use = self.derived.use();
            defer use.end();
            if (!self.derivedCurrent(use)) return;
            for (batch.keys[0..batch.unique], 0..) |key, slot| {
                workspace.classification_keys[slot] = key;
                workspace.overlays[slot] = .{ .key = &workspace.classification_keys[slot], .destination = workspace.classifications[slot * self.classification_bytes ..][0..classification.Header.size(prefix)] };
            }
            try self.stampClassificationKeys(workspace.classification_keys[0..batch.unique]);
            try index.table.getBatch(workspace.overlays[0..batch.unique], workspace.lengths[0..batch.unique]);
            self.classification_header_reads.add(batch.unique);
            for (workspace.lengths[0..batch.unique], headers[0..batch.unique], 0..) |length, *header, slot| {
                header.* = if (length) |n| try classification.Header.read(workspace.classifications[slot * self.classification_bytes ..][0..n], prefix) else .{};
            }
        }
        for (columns, output, 0..) |column, *summary, column_index| {
            summary.prefix_bytes = @intCast(prefix);
            for (0..column.count) |offset| {
                const header = &headers[mapping[column_index][offset]];
                const part: usize = @intCast(@mod(@as(i64, column.minimum) + @as(i64, @intCast(offset)), classification.Header.sections));
                const stored = @as(u32, 1) << @intCast(part);
                const bit = @as(u32, 1) << @intCast(offset);
                if (header.missing & stored != 0) summary.missing |= bit;
                if (header.known & stored == 0) continue;
                summary.known |= bit;
                summary.common[offset] = header.commonAt(@intCast(part));
                if (prefix != 0 and header.stored & stored != 0) {
                    summary.prefixed |= bit;
                    @memcpy(summary.prefixes[offset][0..prefix], header.prefixAt(@intCast(part), prefix));
                }
            }
        }
    }

    pub fn classify(self: *Store, reads: []const ClassificationRead, properties: []const u8, selected: u8) !void {
        self.derived_mutex.lockUncancelable(self.io);
        defer self.derived_mutex.unlock(self.io);
        std.debug.assert(reads.len <= 192 and std.math.isPowerOfTwo(selected));
        for (reads) |read| {
            std.debug.assert(read.projection == .full or read.prepared == null);
            if (read.prepared) |prepared| prepared.length = 0;
        }
        var cursor = self.classification_indices;
        while (cursor) |index| : (cursor = index.next) {
            if (index.properties.ptr == properties.ptr and index.properties.len == properties.len and index.selected == selected) {
                const generation = self.derived.generation.load(.acquire);
                self.classifyIndexed(reads, index) catch |err| {
                    self.failDerivedSince(err, generation);
                    var begin: usize = 0;
                    while (begin < reads.len) {
                        const end = @min(reads.len, begin + self.window);
                        try self.buildClassifications(reads[begin..end], index);
                        begin = end;
                    }
                };
                return;
            }
        }
        return self.classifyUnindexed(reads, properties, selected);
    }

    fn classifyIndexed(self: *Store, reads: []const ClassificationRead, index: *const classification.Index) !void {
        const workspace = self.classifying;
        var missing: [192]ClassificationRead = undefined;
        var count: usize = 0;
        {
            var begin: usize = 0;
            while (begin < reads.len) {
                const offered = @min(reads.len - begin, workspace.overlays.len / 2);
                var planned: classification.Header.Batch = .{};
                const batch = &planned;
                for (reads[begin..][0..offered]) |read| try batch.append(read.key);
                const prefix: usize = if (index.codec) |extra| extra.prefix_bytes else 0;
                var total = batch.unique;
                var outputs: [192]usize = undefined;
                for (batch.keys[0..batch.unique], 0..) |key, group| {
                    workspace.classification_keys[group] = key;
                    workspace.overlays[group] = .{ .key = &workspace.classification_keys[group], .destination = workspace.classifications[group * self.classification_bytes ..][0..classification.Header.size(prefix)] };
                }
                for (reads[begin..][0..batch.count], 0..) |read, position| {
                    if (read.projection != .full) continue;
                    const out = total;
                    outputs[position] = out;
                    total += 1;
                    workspace.classification_keys[out] = index.key(read.key);
                    workspace.overlays[out] = .{ .key = &workspace.classification_keys[out], .destination = workspace.classifications[out * self.classification_bytes ..][0..self.classification_bytes] };
                }
                std.debug.assert(total <= batch.unique + batch.count);
                {
                    const reading = self.classification_reading.start();
                    defer reading.end();
                    self.derived_tables.lockSharedUncancelable(self.io);
                    defer self.derived_tables.unlockShared(self.io);
                    const use = self.derived.use();
                    defer use.end();
                    // An absent cache knows no section, so every one is built below.
                    if (self.derivedCurrent(use)) {
                        try self.stampClassificationKeys(workspace.classification_keys[0..total]);
                        try index.table.getBatch(workspace.overlays[0..total], workspace.lengths[0..total]);
                    } else @memset(workspace.lengths[0..total], null);
                }
                const decoding = self.classification_decoding.start();
                defer decoding.end();
                for (reads[begin..][0..batch.count], 0..) |read, position| {
                    const group = batch.mapping[position];
                    const header: classification.Header.View = if (workspace.lengths[group]) |n|
                        try classification.Header.read(workspace.classifications[group * self.classification_bytes ..][0..n], prefix)
                    else
                        .{};
                    const part = batch.parts[position];
                    const bit = @as(u32, 1) << @intCast(part);
                    if (header.known & bit == 0) {
                        read.result.* = .unavailable;
                        if (header.missing & bit == 0) {
                            missing[count] = read;
                            count += 1;
                        }
                        continue;
                    }
                    if (read.projection != .full) {
                        read.result.* = .{ .summary = .{ .common = header.commonAt(part), .property = index.selected } };
                        if (read.projection == .prefix and header.stored & bit != 0) {
                            @memcpy(read.result.summary.prefix[0..prefix], header.prefixAt(@intCast(part), prefix));
                            read.result.summary.prefix_len = @intCast(prefix);
                        }
                        continue;
                    }
                    if (header.stored & bit == 0) {
                        read.result.* = .{ .known = .{ .common = header.commonAt(part), .property = index.selected, .selected = @splat(if (header.commonAt(part) & index.selected != 0) std.math.maxInt(u64) else 0) } };
                        continue;
                    }
                    const out = outputs[position];
                    const n = workspace.lengths[out] orelse return error.Corrupt;
                    if (n < 3) return error.Corrupt;
                    const record = workspace.classifications[out * self.classification_bytes ..][0..n];
                    if (record[0] > 1) return error.Corrupt;
                    var raw: []const u8 = record[1..];
                    if (record[0] == 1) {
                        raw = try workspace.codec.decode(raw, workspace.classification_raw);
                        self.classification_decoded_bytes.add(raw.len);
                    }
                    read.result.* = try index.decode(&workspace.classification_keys[out], raw, read.prepared);
                    if (read.result.known.common != header.commonAt(part)) return error.Corrupt;
                }
                begin += batch.count;
            }
        }
        var begin: usize = 0;
        while (begin < count) {
            const end = @min(count, begin + self.window);
            try self.buildClassifications(missing[begin..end], index);
            begin = end;
        }
    }

    fn classifyUnindexed(self: *Store, reads: []const ClassificationRead, properties: []const u8, selected: u8) !void {
        var requests: [192]records.Get = undefined;
        var lengths: [192]?usize = undefined;
        for (reads, requests[0..reads.len]) |read, *request| {
            request.* = .{ .key = read.key, .destination = &.{} };
        }
        try self.readBatch(requests[0..reads.len], lengths[0..reads.len], .classification, .{ .table = properties, .selected = selected, .reads = reads });
    }

    /// Has the store do something where its tables are, and waits for it: on the keeper's thread, in
    /// its place among what is handed over, or here while no keeper runs. Whoever asks holds no lock
    /// a step takes.
    fn step(self: *Store, comptime Asked: type, asked: *Asked) void {
        const keeper = records.Keeper.of(self.bases) orelse return asked.run();
        const Adapter = struct {
            fn run(context: *anyopaque) void {
                const typed: *Asked = @ptrCast(@alignCast(context));
                typed.run();
            }
        };
        var call: records.Keeper.Call = .{ .context = asked, .run = Adapter.run, .detail = "chunk store" };
        keeper.call(&call);
    }

    /// A step for as many as its window takes at a time, so whoever else waits has its turn between.
    fn readBatch(self: *Store, requests: []const records.Get, lengths: []?usize, comptime projection: Projection, properties: Properties) !void {
        if (requests.len != lengths.len) return error.InvalidArgument;
        const Read = struct {
            store: *Store,
            requests: []const records.Get,
            lengths: []?usize,
            properties: Properties,
            result: anyerror!usize = 0,

            fn run(asked: *@This()) void {
                asked.result = if (asked.store.readWindow(asked.requests, asked.lengths, projection, asked.properties)) |count| count else |err| if (err == error.Corrupt) asked.store.failStep(err) else err;
            }
        };
        var begin: usize = 0;
        while (begin < requests.len) {
            var window = properties;
            if (projection == .classification) window.reads = properties.reads[begin..];
            var asked: Read = .{ .store = self, .requests = requests[begin..], .lengths = lengths[begin..], .properties = window };
            self.step(Read, &asked);
            begin += try asked.result;
        }
    }

    // From here to `mergeDue`, what a step does.

    /// Plans the first of `keys`, as many as the tiles have groups for.
    fn planWindow(self: *Store, comptime Item: type, items: []const Item) !*const Batch {
        const work = self.work;
        const offered: usize = @min(self.window, items.len);
        for (items[0..offered], work.input[0..offered]) |item, *key| key.* = item.key;
        const batch = &work.batch;
        batch.count = 0;
        batch.unique = 0;
        try batch.plan(work.input[0..offered], self.tiles.len, self.side);
        return batch;
    }

    /// Reads the first of the requests, and answers how many.
    fn readWindow(self: *Store, requests: []const records.Get, lengths: []?usize, comptime projection: Projection, properties: Properties) !usize {
        const work = self.work;
        const batch = try self.planWindow(records.Get, requests);
        const slots = self.loadTiles(batch.keys[0..batch.unique]) catch |err| return self.failStep(err);
        const reads = work.overlay_reads[0..batch.count];
        const overlay_lengths = work.lengths[0..batch.count];
        for (requests[0..batch.count], reads, 0..) |request, *read, index| read.* = .{ .key = request.key, .destination = self.rows[index * overlay_bytes ..][0..overlay_bytes] };
        try self.overlays.getBatch(reads, overlay_lengths);
        for (requests[0..batch.count], lengths[0..batch.count], batch.addresses[0..batch.count], batch.mapping[0..batch.count], reads, overlay_lengths, 0..) |request, *length, at, group, read, overlay_length, index| {
            const tile = &self.tiles[slots[group]];
            if (projection == .classification) {
                length.* = null;
                const classified = properties.reads[index];
                classified.result.* = .unavailable;
                const encoded = self.baseSection(tile, at.part);
                if (encoded.len == 0 or overlay_length != null) continue;
                classified.result.* = .{ .known = try encoding.classify(encoded, properties.table, properties.selected) };
                length.* = 1;
                continue;
            }
            length.* = try self.readSection(tile, at.part, if (overlay_length) |n| read.destination[0..n] else null, request.destination, projection == .decoded);
        }
        return batch.count;
    }

    /// A section as its group's base has it, empty where it has none.
    fn baseSection(self: *const Store, tile: *const Tile, part: usize) []const u8 {
        const location = tile.locations[part];
        return self.tileBytes(tile)[location.begin..location.end];
    }

    /// A section as its base and its overlay row make it, written to `destination`. Its length, none
    /// for a section that is not there.
    fn readSection(self: *Store, tile: *const Tile, part: usize, overlay: ?[]const u8, destination: []u8, decoded: bool) !?usize {
        const base = self.baseSection(tile, part);
        const record = overlay orelse {
            if (base.len == 0) return null;
            if (decoded) return try encoding.decodeTo(base, destination);
            if (base.len > destination.len) return error.BufferTooSmall;
            @memcpy(destination[0..base.len], base);
            return base.len;
        };
        if (record.len == 1 and record[0] == 0) return null;
        if (record.len < 2) return error.Corrupt;
        const header: OverlayHeader = @bitCast(record[0]);
        if (header.kind != .patch) return error.Corrupt;
        const work = self.work;
        const states = &work.after;
        const biomes = &work.new_biomes;
        const has_biomes = if (base.len != 0) try decodeStates(base, states, biomes, &work.raw) else empty: {
            @memset(states, 0);
            @memset(biomes, 0);
            break :empty false;
        };
        const payload = if (header.compressed) try self.decompressor.decode(record[1..], &work.patch_bytes) else record[1..];
        const loaded = try patch.Patch.decode(payload, tile.generation, states, biomes);
        if (loaded.biomes and !header.biomes) return error.Corrupt;
        const raw = &work.raw;
        const offset: usize = if (has_biomes or header.biomes) encoding.biome_header_bytes else 0;
        if (offset != 0) {
            raw[0] = 3;
            for (biomes, 0..) |biome, i| std.mem.writeInt(u16, raw[1 + i * 2 ..][0..2], biome, .little);
        }
        raw[offset] = 1;
        for (states, 0..) |state, i| std.mem.writeInt(u16, raw[offset + 1 + i * 2 ..][0..2], state, .little);
        const whole = raw[0 .. offset + encoding.dense_block_bytes];
        const result = if (decoded) whole else try encoding.encode(whole, destination);
        if (result.ptr != destination.ptr) {
            if (result.len > destination.len) return error.BufferTooSmall;
            @memcpy(destination[0..result.len], result);
        }
        return result.len;
    }

    fn tileBytes(self: *const Store, tile: *const Tile) []u8 {
        const index = tile - self.tiles.ptr;
        return self.tile_bytes[index * self.group_bytes ..][0..self.group_bytes];
    }

    /// The tiles of groups, by key, read where they are not held: in place of those used longest ago.
    /// They stay until the next time.
    fn loadTiles(self: *Store, keys: []const []const u8) ![]const u16 {
        std.debug.assert(keys.len <= self.tiles.len);
        const work = self.work;
        const slots = work.slots[0..keys.len];
        const missing = std.math.maxInt(u16);
        self.uses += 1;
        for (keys, slots) |key, *slot| slot.* = for (self.tiles, 0..) |*tile, index| {
            if (!tile.held or !std.mem.eql(u8, &tile.key, key)) continue;
            tile.used = self.uses;
            break @intCast(index);
        } else missing;
        var pending: usize = 0;
        for (keys, slots) |key, *slot| {
            if (slot.* != missing) continue;
            var oldest: usize = 0;
            for (self.tiles, 0..) |tile, index| {
                if (tile.used < self.tiles[oldest].used) oldest = index;
            }
            const tile = &self.tiles[oldest];
            std.debug.assert(tile.used != self.uses);
            tile.held = false;
            tile.used = self.uses;
            @memcpy(&tile.key, key);
            slot.* = @intCast(oldest);
            work.loading[pending] = @intCast(oldest);
            pending += 1;
        }
        if (pending == 0) return slots;
        self.loads.add(pending);
        while (pending != 0) {
            for (work.loading[0..pending], work.loading_keys[0..pending]) |slot, *key| key.* = &self.tiles[slot].key;
            var output: records.PackedRead = .{ .bytes = self.rows, .values = work.frames[0..pending], .complete = work.complete[0..pending] };
            try self.bases.getPacked(work.loading_keys[0..pending], &output);
            const timing = self.decoding.start();
            defer timing.end();
            var left: usize = 0;
            for (0..pending) |index| {
                const slot = work.loading[index];
                if (work.complete[index]) {
                    try self.fillTile(&self.tiles[slot], work.frames[index]);
                } else {
                    work.loading[left] = slot;
                    left += 1;
                }
            }
            // The first of a read always has room, unless it is larger than any group makes.
            if (left == pending) return error.Corrupt;
            pending = left;
        }
        return slots;
    }

    fn fillTile(self: *Store, tile: *Tile, frame: ?[]const u8) !void {
        const length = if (frame) |bytes| (try self.decompressor.decode(bytes, self.tileBytes(tile))).len else 0;
        self.decoded_bytes.add(length);
        try self.locate(tile, length);
        tile.stored = if (frame) |bytes| bytes.len else 0;
        tile.overlaid = std.math.maxInt(u64);
        tile.overlays_known = false;
        tile.due = false;
        tile.held = true;
    }

    /// Takes in where the sections of the group lie in its tile's bytes.
    fn locate(self: *const Store, tile: *Tile, length: usize) !void {
        const locations = tile.locations[0..self.section_count];
        tile.length = length;
        if (length == 0) {
            tile.generation = 1;
            @memset(locations, .{ .begin = self.header_bytes, .end = self.header_bytes });
            return;
        }
        const bytes = self.tileBytes(tile)[0..length];
        if (length < self.header_bytes) return error.Corrupt;
        tile.generation = std.mem.readInt(u64, bytes[0..8], .little);
        if (tile.generation == 0) return error.Corrupt;
        var total = self.header_bytes;
        for (locations, 0..) |*location, index| {
            const size = std.mem.readInt(u16, bytes[8 + index * 2 ..][0..2], .little);
            if (size > section_bytes or size > length - total) return error.Corrupt;
            if (size != 0 and !encoding.valid(bytes[total..][0..size])) return error.Corrupt;
            location.* = .{ .begin = total, .end = total + size };
            total += size;
        }
        if (total != length) return error.Corrupt;
    }

    /// Writes a group's base, whole, or takes it out, and has its tile hold it.
    fn putBase(self: *Store, tile: *Tile, bytes: []const u8) !void {
        const frame = if (bytes.len == 0) null else try self.compressor.encode(bytes, self.frame);
        try self.bases.putBatch(&.{.{ .key = &tile.key, .value = frame }});
        @memcpy(self.tileBytes(tile)[0..bytes.len], bytes);
        try self.locate(tile, bytes.len);
        tile.stored = if (frame) |encoded| encoded.len else 0;
    }

    /// Writes sections, a null value taking one out. They are copied and nobody waits: whatever is
    /// read after sees them. One that is no section is a bug of whoever made it, who is told here:
    /// none of them is written, and no step sees it.
    pub fn putBatch(self: *Store, writes: []const records.Write) !void {
        if (writes.len == 0) return;
        for (writes) |entry| {
            if (entry.key.len != 16) return error.InvalidArgument;
            const value = entry.value orelse continue;
            if (value.len == 0 or (value.len <= section_bytes and encoding.valid(value))) continue;
            const column = sectionColumn(entry.key);
            std.log.warn("event=chunk_section_invalid world={d} x={d} y={d} z={d} bytes={d}", .{ column.world, column.x, std.mem.readInt(i32, entry.key[12..16], .big), column.z, value.len });
            return error.InvalidArgument;
        }
        const Adapter = struct {
            fn run(context: *anyopaque, handed: []const records.Write) anyerror!void {
                const store: *Store = @ptrCast(@alignCast(context));
                return store.writeAll(handed);
            }
        };
        if (records.Keeper.of(self.bases)) |keeper| {
            try keeper.hand(.{ .context = self, .run = Adapter.run }, writes);
        } else try self.writeAll(writes);
        self.unmerged.store(true, .release);
    }

    fn writeAll(self: *Store, writes: []const records.Write) !void {
        var begin: usize = 0;
        while (begin < writes.len) begin += self.writeWindow(writes[begin..]) catch |err| return self.failStep(err);
    }

    /// Writes the first of the writes, and answers how many. A section its group has not goes into
    /// the group's base, any other into its overlay row, as what differs from the base.
    fn writeWindow(self: *Store, all: []const records.Write) !usize {
        const work = self.work;
        const batch = try self.planWindow(records.Write, all);
        const writes = all[0..batch.count];
        const slots = try self.loadTiles(batch.keys[0..batch.unique]);
        const overlay_writes = &work.overlay_writes;
        var overlay_count: usize = 0;
        for (slots, 0..) |slot, group| {
            const tile = &self.tiles[slot];
            try self.learnOverlays(tile);
            // Overlays never reach their base unmarked.
            std.debug.assert(tile.due or tile.overlay_sum == 0 or tile.overlay_sum < tile.stored);
            const parts = work.parts[0..self.section_count];
            for (parts, 0..) |*part, index| part.* = self.baseSection(tile, index);
            var grown = false;
            var member = batch.first[group];
            while (member != Batch.absent) {
                std.debug.assert(member < batch.count and batch.mapping[member] == group);
                const entry = writes[member];
                const target = batch.addresses[member].part;
                const neighbours = &work.neighbours[member];
                member = batch.next[member];
                const value = entry.value orelse &.{};
                const original = parts[target];
                // A section made or taken away changes what every neighbour reads of it.
                neighbours.* = every_neighbour;
                var row: ?[]const u8 = null;
                if (original.len == 0) {
                    parts[target] = value;
                    grown = grown or value.len != 0;
                } else {
                    const output = self.rows[overlay_count * overlay_bytes ..][0..overlay_bytes];
                    if (value.len == 0) {
                        output[0] = 0;
                        row = output[0..1];
                    } else row = try self.overlayRow(original, value, tile.generation, output, neighbours);
                }
                // A section that has no overlay row needs no row taken out.
                const bit = @as(u64, 1) << @intCast(target);
                if (row == null) {
                    if (tile.overlaid & bit == 0) continue;
                    tile.overlaid &= ~bit;
                } else tile.overlaid |= bit;
                setOverlayLength(tile, target, if (row) |bytes| bytes.len else 0);
                overlay_writes[overlay_count] = .{ .key = entry.key, .value = row };
                overlay_count += 1;
            }
            if (grown) {
                const bytes = self.scratch;
                std.mem.writeInt(u64, bytes[0..8], tile.generation, .little);
                var end = self.header_bytes;
                for (parts, 0..) |part, index| {
                    @memcpy(bytes[end..][0..part.len], part);
                    std.mem.writeInt(u16, bytes[8 + index * 2 ..][0..2], @intCast(part.len), .little);
                    end += part.len;
                }
                try self.putBase(tile, bytes[0..end]);
            }
            // A group is merged once the bytes of its overlay rows reach the stored bytes of its base:
            // until then a write costs less than a merge, and after it a merge costs no more than the
            // next write would.
            tile.due = tile.overlay_sum != 0 and tile.overlay_sum >= tile.stored;
        }
        try self.overlays.putBatch(overlay_writes[0..overlay_count]);
        try self.updateRevisions(writes, work.neighbours[0..batch.count]);
        return batch.count;
    }

    /// The overlay row that makes `value` of what the base has, in `output`, or none where they are
    /// the same. Tells which neighbours the difference reaches.
    fn overlayRow(self: *Store, original: []const u8, value: []const u8, generation: u64, output: *[overlay_bytes]u8, neighbours: *u9) !?[]const u8 {
        const work = self.work;
        const before = &work.before;
        const after = &work.after;
        const old_has_biomes = try decodeStates(original, before, &work.old_biomes, &work.raw);
        const new_has_biomes = try decodeStates(value, after, &work.new_biomes, &work.raw);
        var changes: patch.Patch = .{};
        for (before, after, 0..) |a, b, index| {
            if (a == b) continue;
            changes.words[index / 64] |= @as(u64, 1) << @intCast(index % 64);
            changes.count += 1;
        }
        changes.biomes = new_has_biomes and (!old_has_biomes or !std.mem.eql(u16, &work.old_biomes, &work.new_biomes));
        neighbours.* = changedNeighbours(&changes);
        if (changes.count == 0 and !changes.biomes) return null;
        var header: OverlayHeader = .{ .kind = .patch, .biomes = new_has_biomes };
        const encoded = try changes.encode(after, &work.new_biomes, generation, self.scratch);
        var payload = encoded;
        if (changes.preferCompression()) {
            const smaller = self.compressor.encode(encoded, output[1..]) catch |err| switch (err) {
                error.BufferTooSmall => null,
                else => return err,
            };
            if (smaller) |bytes| if (bytes.len < encoded.len) {
                header.compressed = true;
                payload = bytes;
            };
        }
        output[0] = @bitCast(header);
        if (payload.ptr != output[1..].ptr) @memcpy(output[1..][0..payload.len], payload);
        return output[0 .. 1 + payload.len];
    }

    /// What a group about to be written needs to know when it is due: the bytes of its overlay rows,
    /// read once since its load.
    fn learnOverlays(self: *Store, tile: *Tile) !void {
        if (tile.overlays_known) return;
        const work = self.work;
        const keys = work.section_keys[0..self.section_count];
        self.sectionKeys(&tile.key, keys);
        const slices = work.section_slices[0..keys.len];
        for (keys, slices) |*key, *slice| slice.* = key;
        const lengths = work.lengths[0..keys.len];
        try self.overlays.lengthsBatch(slices, lengths);
        tile.overlay_sum = 0;
        for (lengths, tile.overlay_lengths[0..keys.len]) |found, *length| {
            const bytes = found orelse 0;
            if (bytes > overlay_bytes) return error.Corrupt;
            length.* = @intCast(bytes);
            tile.overlay_sum += bytes;
        }
        tile.due = tile.overlay_sum != 0 and tile.overlay_sum >= tile.stored;
        tile.overlays_known = true;
    }

    fn setOverlayLength(tile: *Tile, part: usize, length: usize) void {
        std.debug.assert(tile.overlays_known and length <= overlay_bytes);
        tile.overlay_sum -= tile.overlay_lengths[part];
        tile.overlay_lengths[part] = @intCast(length);
        tile.overlay_sum += length;
    }

    fn buildClassifications(self: *Store, reads: []const ClassificationRead, index: *const classification.Index) !void {
        std.debug.assert(reads.len > 0 and reads.len <= self.window);
        var requests: [192]records.Get = undefined;
        var lengths: [192]?usize = undefined;
        var keys: [192][classification.key_bytes]u8 = undefined;
        for (reads, requests[0..reads.len], keys[0..reads.len], 0..) |read, *request, *key, position| {
            key.* = index.key(read.key);
            request.* = .{ .key = read.key, .destination = self.writer.classification_source[position * section_bytes ..][0..section_bytes] };
            read.result.* = .unavailable;
        }
        try self.stampClassificationKeys(keys[0..reads.len]);
        try self.getBatch(requests[0..reads.len], lengths[0..reads.len]);
        self.derived_tables.lockUncancelable(self.io);
        defer self.derived_tables.unlock(self.io);
        var current: [192][classification.key_bytes]u8 = undefined;
        @memcpy(current[0..reads.len], keys[0..reads.len]);
        try self.stampClassificationKeys(current[0..reads.len]);
        var planned: classification.Header.Batch = .{};
        for (reads) |read| try planned.append(read.key);
        const prefix: usize = if (index.codec) |extra| extra.prefix_bytes else 0;
        const groups = planned.unique;
        for (planned.keys[0..groups], 0..) |key, group| {
            self.writer.classification_keys[group] = key;
            self.writer.classification_reads[group] = .{ .key = &self.writer.classification_keys[group], .destination = &self.writer.classification_headers[group] };
        }
        // A header takes the revision its records were just stamped with. Reading it
        // again could find a newer one, and the header would then vouch at that
        // revision for records written under the older.
        for (current[0..reads.len], 0..) |*stamped, position| {
            @memcpy(self.writer.classification_keys[planned.mapping[position]][17..], stamped[17..]);
        }
        const derived = self.beginDerivedWrite();
        defer if (derived) |use| use.end();
        @memset(self.writer.classification_lengths[0..groups], null);
        if (derived) |use| index.table.getBatch(self.writer.classification_reads[0..groups], self.writer.classification_lengths[0..groups]) catch |err| {
            self.failDerived(use, err);
            @memset(self.writer.classification_lengths[0..groups], null);
        };
        const headers = self.writer.classification_decoded;
        for (headers[0..groups], 0..) |*header, group| {
            header.* = if (self.writer.classification_lengths[group]) |n| classification.Header.decode(self.writer.classification_headers[group][0..n], prefix) catch |err| invalid: {
                self.failDerived(derived.?, err);
                break :invalid .{};
            } else .{};
        }
        var total = groups;
        for (reads, lengths[0..reads.len], keys[0..reads.len], current[0..reads.len], 0..) |read, length, before, after, position| {
            if (!std.mem.eql(u8, &before, &after)) continue;
            const part = planned.parts[position];
            const header = &headers[planned.mapping[position]];
            const bit = @as(u32, 1) << part;
            const n = length orelse {
                header.known &= ~bit;
                header.stored &= ~bit;
                header.missing |= bit;
                continue;
            };
            const projected = try index.encode(&before, requests[position].destination[0..n], self.writer.classifications[position * self.classification_bytes ..][0..self.classification_bytes]);
            read.result.* = try index.decode(&before, projected.raw, read.prepared);
            if (read.projection != .full) read.result.* = .{ .summary = .{ .common = projected.common, .property = index.selected, .prefix_len = if (read.projection == .prefix) @intCast(projected.prefix.len) else 0 } };
            if (read.projection == .prefix) @memcpy(read.result.summary.prefix[0..projected.prefix.len], projected.prefix);
            header.missing &= ~bit;
            header.known |= bit;
            header.stored &= ~bit;
            header.common[part] = projected.common;
            @memset(&header.prefixes[part], 0);
            @memcpy(header.prefixes[part][0..projected.prefix.len], projected.prefix);
            if (projected.stored) {
                header.stored |= bit;
                self.writer.classification_keys[total] = before;
                self.writer.classification_writes[total] = .{ .key = &self.writer.classification_keys[total], .value = projected.bytes };
                total += 1;
            }
        }
        for (headers[0..groups], 0..) |header, group| {
            const encoded = header.encode(&self.writer.classification_headers[group], prefix);
            self.writer.classification_writes[group] = .{ .key = &self.writer.classification_keys[group], .value = if (header.known | header.missing != 0) encoded else null };
        }
        if (derived) |use| if (use.ready()) {
            // A column classified for the first time at this revision has left records
            // behind under its older ones.
            for (0..groups) |group| {
                if (self.writer.classification_lengths[group] != null) continue;
                const key = &self.writer.classification_keys[group];
                if (group != 0 and std.mem.eql(u8, key[1..13], self.writer.classification_keys[group - 1][1..13])) continue;
                self.dropSupersededClassifications(index, use, key);
            }
            index.table.putBatch(self.writer.classification_writes[0..total]) catch |err| self.failDerived(use, err);
            self.commitDerived(use);
        };
    }

    /// Deletes what an index holds for other revisions of a column. `current` is any
    /// classification key of the column, stamped with its revision now. Readers stamp
    /// their keys with the current revision, so a record of another one is never read
    /// again and would only stay in the file until the file is full.
    fn dropSupersededClassifications(self: *Store, index: *const classification.Index, use: storage.DiskCache.Use, current: *const [classification.key_bytes]u8) void {
        var storage_keys: [32][64]u8 = undefined;
        var entries: [32]records.ScanKey = undefined;
        var writes: [32]records.Write = undefined;
        // Section records first, then the headers that list them.
        const section: [16]u8 = @splat(0);
        const kinds = [2]u8{ index.key(&section)[0], (classification.Header.key(&section) catch unreachable)[0] };
        for (kinds) |kind| {
            var after: [64]u8 = undefined;
            after[0] = kind;
            @memcpy(after[1..13], current[1..13]);
            var cursor: records.ScanCursor = .{ .after = &after, .after_len = 13 };
            while (true) {
                for (&storage_keys, &entries) |*key, *entry| entry.* = .{ .key = key };
                const result = index.table.scanKeys(&cursor, &entries) catch |err| return self.failDerived(use, err);
                var count: usize = 0;
                var more = result.more;
                for (entries[0..result.count]) |entry| {
                    if (entry.key_len != classification.key_bytes or entry.key[0] != kind or !std.mem.eql(u8, entry.key[1..13], current[1..13])) {
                        more = false;
                        break;
                    }
                    if (std.mem.eql(u8, entry.key[17..classification.key_bytes], current[17..])) continue;
                    writes[count] = .{ .key = entry.key[0..entry.key_len], .value = null };
                    count += 1;
                }
                if (count != 0) index.table.putBatch(writes[0..count]) catch |err| return self.failDerived(use, err);
                if (!more) break;
            }
        }
    }

    fn stampClassificationKeys(self: *Store, keys: [][classification.key_bytes]u8) !void {
        std.debug.assert(keys.len <= records.Table.read_batch_size);
        var source: [192][13]u8 = undefined;
        var values: [192][8]u8 = undefined;
        var reads: [192]records.Get = undefined;
        var lengths: [192]?usize = undefined;
        for (keys, source[0..keys.len], reads[0..keys.len], values[0..keys.len]) |key, *column, *read, *value| {
            column[0] = 0;
            @memcpy(column[1..], key[1..13]);
            read.* = .{ .key = column, .destination = value };
        }
        try self.revisions.getBatch(reads[0..keys.len], lengths[0..keys.len]);
        for (keys, values[0..keys.len], lengths[0..keys.len]) |*key, value, length| {
            if (length) |n| {
                if (n != 8) {
                    self.revisions.fail();
                    return error.Corrupt;
                }
                @memcpy(key[17..], &value);
            } else @memset(key[17..], 0);
        }
    }

    /// Whether this store's tables are rooted in the file `use` holds and may be touched.
    fn derivedCurrent(self: *const Store, use: storage.DiskCache.Use) bool {
        return use.ready() and use.generation == self.derived_generation;
    }

    /// Call with derived_tables held exclusively and no use open. Empties a damaged cache,
    /// roots this store's tables in the file being served, and returns a use to write under.
    /// Null means the cache was discarded.
    fn beginDerivedWrite(self: *Store) ?storage.DiskCache.Use {
        if (self.derived_unplaced) return null;
        // Each pass either returns or follows a reset, and resets are limited.
        while (true) {
            const use = self.derived.use();
            switch (self.derived.state.load(.acquire)) {
                .discarded => {
                    use.end();
                    return null;
                },
                .damaged => {
                    use.end();
                    const emptied = self.derived.reset() catch |err| {
                        self.reportDisabled(err);
                        return null;
                    };
                    if (!emptied) continue;
                    self.derived_resets.add(1);
                    std.log.warn("event=chunk_cache_reset resets={d} limit={d}", .{ self.derived.generation.load(.acquire), storage.DiskCache.resets_max });
                },
                .ready => {
                    if (use.generation == self.derived_generation) return use;
                    // Another store emptied the file, or this one has not opened it yet.
                    if (self.attachDerived(use)) |_| return use else |err| self.failDerived(use, err);
                    use.end();
                },
            }
        }
    }

    /// Roots this store's tables in the file `use` holds.
    fn attachDerived(self: *Store, use: storage.DiskCache.Use) !void {
        const space = self.lights.space;
        const root = root: {
            const id = try space.getRoot() orelse break :root try createDerivedRoot(space, self.derived_identity);
            var page: storage.Page = undefined;
            try space.readPages(&.{.{ .id = id, .destination = &page }});
            // Pages derived from another world or layout would stay in the file unreachable, and
            // fragments coded with another table would not decode.
            if (!std.mem.eql(u8, page[0..8], derived_magic) or !std.mem.eql(u8, page[8..24], &self.derived_identity) or !std.mem.eql(u8, page[derived_table_offset..][0..32], &fragmentTable())) return error.Outdated;
            break :root id;
        };
        self.lights.directory = root;
        self.classifications.directory = root;
        var index = self.classification_indices;
        while (index) |value| : (index = value.next) try self.openClassification(value);
        try self.derived.publish();
        self.derived_generation = use.generation;
    }

    fn createDerivedRoot(space: storage.Space, identity: [16]u8) !storage.PageId {
        var ids: [1]storage.PageId = undefined;
        try space.allocatePages(&ids);
        var page: storage.Page = @splat(0);
        @memcpy(page[0..8], derived_magic);
        @memcpy(page[8..24], &identity);
        page[derived_table_offset..][0..32].* = fragmentTable();
        try space.writePages(&.{.{ .id = ids[0], .source = &page }});
        try space.setRoot(ids[0]);
        return ids[0];
    }

    fn fragmentTable() [32]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(&deflate.fragments.shared.identity(), &digest, .{});
        return digest;
    }

    /// Finds or creates this store's roots in the cache file being served.
    fn rootDerived(self: *Store) void {
        self.derived_tables.lockUncancelable(self.io);
        defer self.derived_tables.unlock(self.io);
        if (self.beginDerivedWrite()) |use| use.end();
    }

    /// Call inside the use the failure happened in. Every user treats a damaged file as
    /// empty until the next writer empties it.
    fn failDerived(self: *Store, use: storage.DiskCache.Use, err: anyerror) void {
        // What fails after a full disk fails for it: the cache stays as the disk left it.
        if (self.derived_full.load(.acquire)) return;
        // A full disk halts the server, as damage to the world does: the cache named the file, and
        // the next poll stops with it. Nothing more is written.
        if (err == error.DiskFull) return self.derived_full.store(true, .release);
        // Its page limit would only fill up again.
        if (err == error.NoSpace) return self.disableDerived(err);
        if (use.damage()) std.log.warn("event=chunk_cache_damaged reason={t}", .{err});
    }

    /// Reports a failure noticed after its use ended. A file emptied since `generation`
    /// was read is not the one that failed.
    fn failDerivedSince(self: *Store, err: anyerror, generation: u32) void {
        const use = self.derived.use();
        defer use.end();
        if (use.generation == generation) self.failDerived(use, err);
    }

    fn disableDerived(self: *Store, err: anyerror) void {
        const first = self.derived.discard() catch |failure| first: {
            std.log.warn("event=chunk_cache_discard_failed reason={t}", .{failure});
            break :first true;
        };
        if (first) self.reportDisabled(err);
    }

    fn reportDisabled(self: *Store, err: anyerror) void {
        self.derived_disables.add(1);
        std.log.warn("event=chunk_cache_disabled reason={t}", .{err});
    }

    fn commitDerived(self: *Store, use: storage.DiskCache.Use) void {
        if (!use.ready()) return;
        self.derived.publish() catch |err| self.failDerived(use, err);
    }

    /// A column's revision names its blocks: each write chains into it. Its faces record names what
    /// its frame reads of the columns beside it: a write chains into that of each neighbour whose
    /// frame it changes. A block changed on a face changes the hull of the column across it, and a
    /// section made, taken away or given other biomes changes what all eight read of it.
    fn updateRevisions(self: *Store, writes: []const records.Write, neighbours: []const u9) !void {
        std.debug.assert(writes.len == neighbours.len and writes.len <= records.Table.write_batch_size);
        const keys = &self.work.revision_keys;
        const output = &self.work.revision_writes;
        const values = &self.work.revision_values;
        const reads = &self.work.revision_reads;
        const lengths = &self.work.revision_lengths;
        var buckets: [std.math.ceilPowerOfTwoAssert(usize, revision_batch_max * 2)]u16 = @splat(std.math.maxInt(u16));
        var count: usize = 0;
        for (writes, neighbours) |write, mask| {
            const around = sectionColumn(write.key).neighbors() catch return error.InvalidArgument;
            for (around, 0..) |neighbour, index| {
                if (index == 4 or mask & (@as(u9, 1) << @intCast(index)) != 0) _ = insertRevisionKey(keys, &count, &buckets, &neighbour.key(if (index == 4) .revision else .faces));
            }
        }
        for (keys[0..count], values[0..count], reads[0..count]) |*key, *value, *read| read.* = .{ .key = key, .destination = value };
        var begin: usize = 0;
        while (begin < count) : (begin += records.Table.read_batch_size) {
            const end = @min(count, begin + records.Table.read_batch_size);
            try self.revisions.getBatch(reads[begin..end], lengths[begin..end]);
        }
        for (values[0..count], lengths[0..count]) |*value, length| {
            if (length) |n| {
                if (n != 8) return error.Corrupt;
            } else @memset(value, 0);
        }
        for (writes, neighbours) |write, mask| {
            const around = sectionColumn(write.key).neighbors() catch unreachable;
            const own = findRevisionKey(keys, &buckets, &around[4].key(.revision));
            var hash = std.crypto.hash.Blake3.init(.{});
            hash.update(&values[own]);
            hash.update(write.key);
            var size: [8]u8 = undefined;
            std.mem.writeInt(u64, &size, if (write.value) |value| value.len else std.math.maxInt(u64), .little);
            hash.update(&size);
            if (write.value) |value| hash.update(value);
            hash.final(&values[own]);
            if (mask == 0) continue;
            for (around, 0..) |neighbour, index| {
                if (index == 4 or mask & (@as(u9, 1) << @intCast(index)) == 0) continue;
                const slot = findRevisionKey(keys, &buckets, &neighbour.key(.faces));
                var chained = std.crypto.hash.Blake3.init(.{});
                chained.update(&values[slot]);
                chained.update(&values[own]);
                chained.final(&values[slot]);
            }
        }
        for (keys[0..count], values[0..count], output[0..count]) |*key, *value, *entry| entry.* = .{ .key = key, .value = value };
        begin = 0;
        while (begin < count) : (begin += records.Table.write_batch_size) {
            try self.revisions.putBatch(output[begin..@min(count, begin + records.Table.write_batch_size)]);
        }
    }

    /// Every neighbour, by `light.Column.neighbors` index: all but the column itself.
    const every_neighbour: u9 = 0b111_101_111;

    /// The neighbours whose frames a change of a section reaches: those across a face a changed
    /// block lies on, or all eight when its biomes changed. Blocks are laid out y, z, x.
    fn changedNeighbours(changes: *const patch.Patch) u9 {
        if (changes.biomes) return every_neighbour;
        var west: u64 = 0;
        var east: u64 = 0;
        var north: u64 = 0;
        var south: u64 = 0;
        for (changes.words, 0..) |word, index| {
            west |= word & 0x0001_0001_0001_0001;
            east |= word & 0x8000_8000_8000_8000;
            // A word holds four rows of a layer: the first word of a layer begins at z 0, the
            // last ends at z 15.
            if (index % 4 == 0) north |= word & 0xffff;
            if (index % 4 == 3) south |= word & 0xffff_0000_0000_0000;
        }
        var mask: u9 = 0;
        if (north != 0) mask |= 1 << 1;
        if (west != 0) mask |= 1 << 3;
        if (east != 0) mask |= 1 << 5;
        if (south != 0) mask |= 1 << 7;
        return mask;
    }

    fn sectionColumn(key: []const u8) light.Column {
        return .{ .world = std.mem.readInt(u32, key[0..4], .big), .x = std.mem.readInt(i32, key[4..8], .big), .z = std.mem.readInt(i32, key[8..12], .big) };
    }

    fn findRevisionKey(keys: *const [revision_batch_max][13]u8, buckets: []const u16, key: *const [13]u8) usize {
        var bucket: usize = @intCast(std.hash.Wyhash.hash(0, key) & (buckets.len - 1));
        while (!std.mem.eql(u8, &keys[buckets[bucket]], key)) bucket = (bucket + 1) & (buckets.len - 1);
        return buckets[bucket];
    }

    fn insertRevisionKey(keys: *[revision_batch_max][13]u8, count: *usize, buckets: []u16, key: *const [13]u8) bool {
        std.debug.assert(std.math.isPowerOfTwo(buckets.len));
        var bucket: usize = @intCast(std.hash.Wyhash.hash(0, key) & (buckets.len - 1));
        while (buckets[bucket] != std.math.maxInt(u16)) : (bucket = (bucket + 1) & (buckets.len - 1)) {
            if (std.mem.eql(u8, &keys[buckets[bucket]], key)) return false;
        }
        std.debug.assert(count.* < keys.len);
        keys[count.*] = key.*;
        buckets[bucket] = @intCast(count.*);
        count.* += 1;
        return true;
    }

    pub fn lightDependencies(self: *Store, input: []const light.Request, snapshots: []light.Dependencies) !void {
        std.debug.assert(input.len == snapshots.len and input.len <= light.dependency_batch_max);
        var keys: [192][13]u8 = undefined;
        var values: [192][8]u8 = undefined;
        var reads: [192]records.Get = undefined;
        var lengths: [192]?usize = undefined;
        var count: usize = 0;
        for (input) |entry| {
            for (try entry.column.neighbors()) |neighbor| {
                keys[count] = neighbor.key(.revision);
                reads[count] = .{ .key = &keys[count], .destination = &values[count] };
                count += 1;
            }
            keys[count] = entry.column.key(.faces);
            reads[count] = .{ .key = &keys[count], .destination = &values[count] };
            count += 1;
        }
        try self.revisions.getBatch(reads[0..count], lengths[0..count]);
        for (snapshots, 0..) |*snapshot, column| {
            for (&snapshot.revisions, 0..) |*revision, neighbor| revision.* = try revisionValue(lengths[column * 10 + neighbor], &values[column * 10 + neighbor]);
            // A frame's own entry names the column's blocks and what it reads beside it, so a
            // write beside that changes no face leaves it found. One no write beside has changed
            // is its revision alone.
            const faces = try revisionValue(lengths[column * 10 + 9], &values[column * 10 + 9]);
            if (faces != 0) snapshot.revisions[4] = std.hash.Wyhash.hash(faces, std.mem.asBytes(&snapshot.revisions[4]));
        }
    }

    fn revisionValue(length: ?usize, value: *const [8]u8) !u64 {
        const n = length orelse return 0;
        if (n != 8) return error.Corrupt;
        return std.mem.readInt(u64, value, .little);
    }

    pub fn lightFrames(self: *Store, input: []const light.Request, output: *light.FrameBatch) !void {
        return self.readFrames(input, output, null, .current);
    }

    /// The frames kept for columns whatever blocks they were made for, as one made again reuses
    /// what of it is still of its blocks.
    pub fn lastFrames(self: *Store, input: []const light.Request, output: *light.FrameBatch) !void {
        return self.readFrames(input, output, null, .last);
    }

    pub fn deliveryFrames(self: *Store, input: []const light.Request, output: *light.FrameBatch, additional: ?*delivery.ReadBatch) !void {
        return self.readFrames(input, output, additional, .blocks);
    }

    /// Which frames a read answers: only those of their neighbourhood as it is, those of their
    /// blocks as they are whatever the light (`FrameBatch.trails` tells which trail), or the last
    /// kept.
    const Kept = enum { current, blocks, last };

    fn readFrames(self: *Store, input: []const light.Request, output: *light.FrameBatch, additional: ?*delivery.ReadBatch, kept: Kept) !void {
        std.debug.assert(input.len <= light.frame_batch_max and input.len == output.frames.len and input.len == output.complete.len and input.len == output.clean.len);
        output.used = 0;
        const extra: usize = if (additional) |batch| batch.keys.len else 0;
        std.debug.assert(@max(input.len, extra) <= records.Table.read_batch_size);
        if (@max(input.len, extra) == 0) {
            if (additional) |batch| batch.submitted = true;
            return;
        }
        var column_keys: [records.Table.read_batch_size][13]u8 = undefined;
        var keys: [records.Table.read_batch_size][]const u8 = undefined;
        var read_batch: records.PackedRead = .{ .bytes = output.bytes, .values = output.frames, .complete = output.complete, .prefix_bytes = light.maximum_bytes + delivery.Column.header_size };
        const destination = if (additional) |batch| batch.output else &read_batch;
        if (additional) |batch| {
            std.debug.assert(!batch.submitted);
            for (batch.keys, keys[0..extra]) |*key, *asked| asked.* = key;
        } else for (input, column_keys[0..input.len], keys[0..input.len]) |request, *key, *asked| {
            key.* = request.column.key(.light);
            asked.* = key;
        }
        const timing = self.light_reading.start();
        defer timing.end();
        self.derived_tables.lockSharedUncancelable(self.io);
        defer self.derived_tables.unlockShared(self.io);
        const use = self.derived.use();
        defer use.end();
        if (!self.derivedCurrent(use)) {
            @memset(destination.values, null);
            @memset(destination.complete, true);
        } else self.lights.getPacked(keys[0..if (additional != null) extra else input.len], destination) catch |err| {
            if (err == error.BufferTooSmall) return err;
            self.failDerived(use, err);
            @memset(destination.values, null);
            @memset(destination.complete, true);
        };
        for (input, output.frames, output.complete, 0..) |request, *frame, *complete, index| {
            const slot = if (additional) |batch| found: {
                const key = request.column.key(.light);
                for (batch.keys, 0..) |candidate, slot| if (std.mem.eql(u8, &key, &candidate)) break :found slot;
                unreachable;
            } else index;
            complete.* = destination.complete[slot];
            const bytes = destination.values[slot];
            frame.* = if (bytes) |value| common: {
                const common_frame = delivery.Column.common(value) catch |err| {
                    self.failDerived(use, err);
                    break :common null;
                };
                const column = delivery.Column.columnOf(value);
                if (!std.meta.eql(column, request.column)) {
                    self.failDerived(use, error.Corrupt);
                    break :common null;
                }
                break :common common_frame;
            } else null;
        }
        var begin: usize = 0;
        if (output.trails) |trails| @memset(trails, false);
        while (kept != .last and begin < input.len) {
            const end = @min(input.len, begin + light.dependency_batch_max);
            var dependencies: [light.dependency_batch_max]light.Dependencies = undefined;
            try self.lightDependencies(input[begin..end], dependencies[0 .. end - begin]);
            for (output.frames[begin..end], dependencies[0 .. end - begin], begin..) |*frame, dependency, index| {
                const bytes = frame.* orelse continue;
                const expected = light.Prefix.revisions(bytes) catch {
                    frame.* = null;
                    continue;
                };
                const current = std.mem.eql(u64, &expected, &dependency.revisions);
                if ((kept == .current and !current) or expected[4] != dependency.revisions[4]) {
                    frame.* = null;
                    continue;
                }
                if (output.trails) |trails| trails[index] = !current;
            }
            begin = end;
        }
        output.used = read_batch.used;
        std.debug.assert(output.used <= output.bytes.len);
        if (additional) |batch| batch.submitted = true;
    }

    pub fn lightPrefixes(self: *Store, input: []const light.PrefixRequest, snapshots: []light.PrefixSnapshot) !void {
        std.debug.assert(input.len == snapshots.len and input.len <= light.prefix_batch_max);
        if (input.len == 0) return;
        const timing = self.light_reading.start();
        defer timing.end();
        self.derived_tables.lockSharedUncancelable(self.io);
        defer self.derived_tables.unlockShared(self.io);
        var keys: [light.prefix_batch_max][21]u8 = undefined;
        var reads: [light.prefix_batch_max]records.Get = undefined;
        var lengths: [light.prefix_batch_max]?usize = undefined;
        var expected: [light.prefix_batch_max][9]u64 = undefined;
        var begin: usize = 0;
        while (begin < input.len) {
            const end = @min(input.len, begin + light.dependency_batch_max);
            var requests: [light.dependency_batch_max]light.Request = undefined;
            var dependencies: [light.dependency_batch_max]light.Dependencies = undefined;
            for (input[begin..end], requests[0 .. end - begin]) |request, *query| query.* = .{ .column = request.column, .minimum = request.minimum, .count = request.count };
            try self.lightDependencies(requests[0 .. end - begin], dependencies[0 .. end - begin]);
            for (input[begin..end], dependencies[0 .. end - begin], begin..) |request, dependency, slot| {
                keys[slot] = metadataKey(request.column, dependency.revisions[4]);
                expected[slot] = dependency.revisions;
                reads[slot] = .{ .key = &keys[slot], .destination = request.destination };
            }
            begin = end;
        }
        const use = self.derived.use();
        defer use.end();
        if (!self.derivedCurrent(use)) {
            @memset(lengths[0..input.len], null);
        } else self.lights.prefixesBatch(reads[0..input.len], lengths[0..input.len]) catch |err| {
            self.failDerived(use, err);
            @memset(lengths[0..input.len], null);
        };
        for (input, snapshots, lengths[0..input.len], expected[0..input.len]) |request, *snapshot, length, revisions| {
            snapshot.length = length;
            snapshot.current = false;
            const n = length orelse continue;
            _ = light.Prefix.read(request.destination[0..n]) catch |err| {
                self.failDerived(use, err);
                snapshot.length = null;
                continue;
            };
            const made = light.Prefix.revisions(request.destination[0..n]) catch continue;
            snapshot.current = std.mem.eql(u64, &made, &revisions);
        }
    }

    /// Deletes the light metadata a column has under other revisions than the one `keep` names.
    /// Readers build the key from the current revision, so such a record is never read again.
    fn dropSupersededMetadata(self: *Store, use: storage.DiskCache.Use, keep: *const [21]u8) void {
        var storage_keys: [16][64]u8 = undefined;
        var entries: [16]records.ScanKey = undefined;
        var writes: [16]records.Write = undefined;
        var after: [64]u8 = undefined;
        @memcpy(after[0..13], keep[0..13]);
        var cursor: records.ScanCursor = .{ .after = &after, .after_len = 13 };
        while (true) {
            for (&storage_keys, &entries) |*key, *entry| entry.* = .{ .key = key };
            const result = self.lights.scanKeys(&cursor, &entries) catch |err| return self.failDerived(use, err);
            var count: usize = 0;
            var more = result.more;
            for (entries[0..result.count]) |entry| {
                if (entry.key_len != keep.len or !std.mem.eql(u8, entry.key[0..13], keep[0..13])) {
                    more = false;
                    break;
                }
                if (std.mem.eql(u8, entry.key[0..keep.len], keep)) continue;
                writes[count] = .{ .key = entry.key[0..entry.key_len], .value = null };
                count += 1;
            }
            if (count != 0) self.lights.putBatch(writes[0..count]) catch |err| return self.failDerived(use, err);
            if (!more) break;
        }
    }

    /// Metadata is of a column's blocks, which its own revision names, so an edit beside it
    /// leaves it found.
    fn metadataKey(column: light.Column, revision: u64) [21]u8 {
        var key: [21]u8 = undefined;
        @memcpy(key[0..13], &column.key(.metadata));
        std.crypto.hash.Blake3.hash(std.mem.asBytes(&revision), key[13..], .{});
        return key;
    }

    pub fn putDeliveryRecords(self: *Store, writes: []const records.Write) !void {
        std.debug.assert(writes.len <= records.Table.read_batch_size);
        if (writes.len == 0) return;
        for (writes) |write| {
            std.debug.assert(write.key.len == delivery.key_bytes and write.key[0] == 1);
            std.debug.assert(write.value != null);
            const column = try delivery.Column.read(write.value.?);
            if (column.frame.len == 0) return error.InvalidArgument;
            std.debug.assert(std.mem.eql(u8, write.key, &delivery.key(column.column)));
        }
        self.derived_tables.lockUncancelable(self.io);
        defer self.derived_tables.unlock(self.io);
        var begin: usize = 0;
        while (begin < writes.len) {
            const count: usize = @min(writes.len - begin, light.dependency_batch_max);
            var requests: [light.dependency_batch_max]light.Request = undefined;
            var dependencies: [light.dependency_batch_max]light.Dependencies = undefined;
            var expected: [light.dependency_batch_max][9]u64 = undefined;
            for (writes[begin..][0..count], requests[0..count], expected[0..count]) |write, *request, *revisions| {
                const column: light.Column = .{ .world = std.mem.readInt(u32, write.key[1..5], .big), .x = std.mem.readInt(i32, write.key[5..9], .big), .z = std.mem.readInt(i32, write.key[9..13], .big) };
                const bundle = try delivery.Column.read(write.value.?);
                revisions.* = try light.Prefix.revisions(bundle.frame);
                request.* = .{ .column = column, .minimum = 0, .count = 1 };
            }
            try self.lightDependencies(requests[0..count], dependencies[0..count]);
            var accepted: [2 * light.dependency_batch_max]records.Write = undefined;
            var metadata_keys: [light.dependency_batch_max][21]u8 = undefined;
            var valid: usize = 0;
            for (writes[begin..][0..count], expected[0..count], dependencies[0..count], 0..) |write, revisions, dependency, index| {
                if (!std.mem.eql(u64, &revisions, &dependency.revisions)) continue;
                accepted[valid] = write;
                valid += 1;
                const bundle = try delivery.Column.read(write.value.?);
                metadata_keys[index] = metadataKey(bundle.column, revisions[4]);
                accepted[valid] = .{ .key = &metadata_keys[index], .value = bundle.frame[0..try light.Prefix.recordLength(bundle.frame)] };
                valid += 1;
            }
            if (self.beginDerivedWrite()) |use| {
                defer use.end();
                // Every second accepted write is the metadata of the one before it.
                var written: usize = 1;
                while (written < valid) : (written += 2) self.dropSupersededMetadata(use, accepted[written].key[0..21]);
                self.lights.putBatch(accepted[0..valid]) catch |err| self.failDerived(use, err);
                self.commitDerived(use);
            }
            begin += count;
        }
    }

    pub fn savedLightColumns(self: *Store, cursor: *records.ScanCursor, output: []light.Column) !records.ScanResult {
        std.debug.assert(output.len > 0 and output.len <= records.Table.read_batch_size);
        var keys: [records.Table.read_batch_size][64]u8 = undefined;
        var entries: [records.Table.read_batch_size]records.ScanKey = undefined;
        for (keys[0..output.len], entries[0..output.len]) |*key, *entry| entry.* = .{ .key = key };
        if (cursor.after_len == 0) {
            std.debug.assert(cursor.after.len >= 13);
            cursor.after[0] = 1;
            cursor.after_len = 1;
        }
        self.derived_tables.lockSharedUncancelable(self.io);
        defer self.derived_tables.unlockShared(self.io);
        const use = self.derived.use();
        defer use.end();
        if (!self.derivedCurrent(use)) return .{ .count = 0, .more = false };
        const result = self.lights.scanKeys(cursor, entries[0..output.len]) catch |err| {
            self.failDerived(use, err);
            return .{ .count = 0, .more = false };
        };
        var count: usize = 0;
        for (entries[0..result.count]) |entry| {
            if (entry.key[0] != 1) return .{ .count = count, .more = false };
            if (entry.key_len != 13) return error.Corrupt;
            output[count] = .{ .world = std.mem.readInt(u32, entry.key[1..5], .big), .x = std.mem.readInt(i32, entry.key[5..9], .big), .z = std.mem.readInt(i32, entry.key[9..13], .big) };
            count += 1;
        }
        return .{ .count = count, .more = result.more };
    }

    /// Every column the store holds sections of, by its revision record, which each write of its
    /// sections keeps, in key order from the cursor on.
    pub fn savedColumns(self: *Store, cursor: *records.ScanCursor, output: []light.Column) !records.ScanResult {
        std.debug.assert(output.len > 0 and output.len <= records.Table.read_batch_size);
        var keys: [records.Table.read_batch_size][64]u8 = undefined;
        var entries: [records.Table.read_batch_size]records.ScanKey = undefined;
        for (keys[0..output.len], entries[0..output.len]) |*key, *entry| entry.* = .{ .key = key };
        const result = try self.revisions.scanKeys(cursor, entries[0..output.len]);
        for (entries[0..result.count], output[0..result.count], 0..) |entry, *column, index| {
            if (entry.key_len != 13) return error.Corrupt;
            // Faces records sort after every revision record, and name no column held.
            if (entry.key[0] == @backingInt(light.Column.Kind.faces)) return .{ .count = index, .more = false };
            if (entry.key[0] != @backingInt(light.Column.Kind.revision)) return error.Corrupt;
            column.* = .{ .world = std.mem.readInt(u32, entry.key[1..5], .big), .x = std.mem.readInt(i32, entry.key[5..9], .big), .z = std.mem.readInt(i32, entry.key[9..13], .big) };
        }
        return result;
    }

    pub fn putLight(self: *Store, column: light.Column, revisions: [9]u64, frame: []const u8) !bool {
        if (frame.len == 0) return error.InvalidArgument;
        self.derived_tables.lockUncancelable(self.io);
        defer self.derived_tables.unlock(self.io);
        var dependency: [1]light.Dependencies = undefined;
        try self.lightDependencies(&.{.{ .column = column, .minimum = 0, .count = 1 }}, &dependency);
        if (!std.mem.eql(u64, &dependency[0].revisions, &revisions)) return false;
        const key = column.key(.light);
        const metadata_key = metadataKey(column, revisions[4]);
        const record_length = try light.Prefix.recordLength(frame);
        const column_record = try delivery.Column.write(self.writer.light_record, column, frame);
        const use = self.beginDerivedWrite() orelse return false;
        defer use.end();
        self.dropSupersededMetadata(use, &metadata_key);
        self.lights.putBatch(&.{
            .{ .key = &key, .value = column_record },
            .{ .key = &metadata_key, .value = frame[0..record_length] },
        }) catch |err| {
            self.failDerived(use, err);
            return false;
        };
        self.commitDerived(use);
        return use.ready();
    }

    /// Keeps a frame made again for the blocks the kept one was made for, its light alone
    /// changed: handed over without waiting for anything read. Its metadata takes the key the
    /// kept one has, so there is none superseded to look for, and its revisions are not read
    /// again: a frame whose neighbourhood changed since is not answered, as every read of
    /// frames but the last checks them. False when the cache took none of it.
    pub fn replaceLight(self: *Store, column: light.Column, revisions: [9]u64, frame: []const u8) !bool {
        if (frame.len == 0) return error.InvalidArgument;
        self.derived_tables.lockUncancelable(self.io);
        defer self.derived_tables.unlock(self.io);
        const key = column.key(.light);
        const metadata_key = metadataKey(column, revisions[4]);
        const record_length = try light.Prefix.recordLength(frame);
        const column_record = try delivery.Column.write(self.writer.light_record, column, frame);
        const use = self.beginDerivedWrite() orelse return false;
        defer use.end();
        self.lights.putBatch(&.{
            .{ .key = &key, .value = column_record },
            .{ .key = &metadata_key, .value = frame[0..record_length] },
        }) catch |err| {
            self.failDerived(use, err);
            return false;
        };
        self.commitDerived(use);
        return use.ready();
    }

    /// Columns one column record read or write may name.
    pub const patched_batch_max = 64;

    /// Stores, replaces or with a null value deletes column records of one kind in the
    /// disposable cache, as one write. False when the cache took none of it.
    pub fn putColumnRecords(self: *Store, kind: light.Column.Kind, columns: []const light.Column, values: []const ?[]const u8) bool {
        std.debug.assert(columns.len == values.len and columns.len != 0 and columns.len <= patched_batch_max);
        var keys: [patched_batch_max][13]u8 = undefined;
        var writes: [patched_batch_max]records.Write = undefined;
        for (columns, values, keys[0..columns.len], writes[0..columns.len]) |column, value, *key, *write| {
            if (value) |bytes| std.debug.assert(bytes.len != 0 and bytes.len <= light.maximum_bytes);
            key.* = column.key(kind);
            write.* = .{ .key = key, .value = value };
        }
        self.derived_tables.lockUncancelable(self.io);
        defer self.derived_tables.unlock(self.io);
        const use = self.beginDerivedWrite() orelse return false;
        defer use.end();
        self.lights.putBatch(writes[0..columns.len]) catch |err| {
            self.failDerived(use, err);
            return false;
        };
        self.commitDerived(use);
        return use.ready();
    }

    /// Reads column records of one kind into one buffer. A value is null when
    /// the cache holds none, also after the cache was emptied or dropped. A value the
    /// buffer had no room left for is null and not complete.
    pub fn columnRecords(self: *Store, kind: light.Column.Kind, columns: []const light.Column, output: *records.PackedRead) void {
        std.debug.assert(columns.len == output.values.len and columns.len == output.complete.len and columns.len != 0 and columns.len <= patched_batch_max);
        var keys: [patched_batch_max][13]u8 = undefined;
        var slices: [patched_batch_max][]const u8 = undefined;
        for (columns, keys[0..columns.len], slices[0..columns.len]) |column, *key, *slice| {
            key.* = column.key(kind);
            slice.* = key;
        }
        output.used = 0;
        @memset(output.values, null);
        @memset(output.complete, true);
        self.derived_tables.lockSharedUncancelable(self.io);
        defer self.derived_tables.unlockShared(self.io);
        const use = self.derived.use();
        defer use.end();
        if (!self.derivedCurrent(use)) return;
        self.lights.getPacked(slices[0..columns.len], output) catch |err| {
            self.failDerived(use, err);
            @memset(output.values, null);
            @memset(output.complete, true);
        };
    }

    fn sectionKeys(self: *const Store, group: *const [16]u8, keys: [][16]u8) void {
        std.debug.assert(keys.len == self.section_count);
        const side: i32 = self.side;
        for (keys, 0..) |*key, index| {
            @memcpy(key[0..4], group[0..4]);
            std.mem.writeInt(i32, key[4..8], std.mem.readInt(i32, group[4..8], .big) * side + @as(i32, @intCast(index / self.side / self.side)), .big);
            std.mem.writeInt(i32, key[8..12], std.mem.readInt(i32, group[8..12], .big) * side + @as(i32, @intCast(index / self.side % self.side)), .big);
            std.mem.writeInt(i32, key[12..16], std.mem.readInt(i32, group[12..16], .big) * side + @as(i32, @intCast(index % self.side)), .big);
        }
    }

    /// Merges one group whose overlays reached its base, if a write since the last time may have left
    /// one: whether it did. One a step, as whoever waits for the store waits for it too.
    pub fn merge(self: *Store) !bool {
        if (!self.unmerged.swap(false, .acq_rel)) return false;
        const Merge = struct {
            store: *Store,
            result: anyerror!bool = false,

            fn run(asked: *@This()) void {
                asked.result = if (asked.store.mergeDue()) |merged| merged else |err| asked.store.failStep(err);
            }
        };
        var asked: Merge = .{ .store = self };
        self.step(Merge, &asked);
        const merged = try asked.result;
        if (merged) self.unmerged.store(true, .release);
        return merged;
    }

    /// The sections of a due group with their overlays become its new base, and the rows of those
    /// overlays go.
    fn mergeDue(self: *Store) !bool {
        const timing = self.merge_cpu.start();
        defer timing.end();
        const work = self.work;
        const tile = for (self.tiles) |*tile| {
            if (tile.held and tile.due) break tile;
        } else return false;
        const keys = work.section_keys[0..self.section_count];
        self.sectionKeys(&tile.key, keys);
        const reads = work.overlay_reads[0..keys.len];
        const lengths = work.lengths[0..keys.len];
        for (reads, keys, 0..) |*read, *key, part| read.* = .{ .key = key, .destination = self.rows[part * overlay_bytes ..][0..overlay_bytes] };
        try self.overlays.getBatch(reads, lengths);
        const generation = if (tile.length == 0) 0 else tile.generation;
        if (generation == std.math.maxInt(u64)) return error.NoSpace;
        const merged = self.scratch;
        std.mem.writeInt(u64, merged[0..8], generation + 1, .little);
        var end = self.header_bytes;
        var removed: usize = 0;
        for (lengths, reads, keys, 0..) |length, read, *key, part| {
            const overlay = if (length) |n| read.destination[0..n] else null;
            const size = try self.readSection(tile, part, overlay, merged[end..], false) orelse 0;
            std.mem.writeInt(u16, merged[8 + part * 2 ..][0..2], @intCast(size), .little);
            end += size;
            if (overlay == null) continue;
            work.overlay_writes[removed] = .{ .key = key, .value = null };
            removed += 1;
        }
        try self.putBase(tile, if (end == self.header_bytes) &.{} else merged[0..end]);
        try self.overlays.putBatch(work.overlay_writes[0..removed]);
        tile.overlaid = 0;
        @memset(&tile.overlay_lengths, 0);
        tile.overlay_sum = 0;
        tile.overlays_known = true;
        tile.due = false;
        self.merged.add(1);
        return true;
    }

    pub const block_entity_key_bytes = 17;

    /// A block entity's key: its column first, so a column's lie together, then its height and
    /// place in the layer.
    pub fn blockEntityKey(world: u32, x: i32, y: i32, z: i32) [block_entity_key_bytes]u8 {
        var key: [block_entity_key_bytes]u8 = undefined;
        std.mem.writeInt(u32, key[0..4], world, .big);
        std.mem.writeInt(i32, key[4..8], x >> 4, .big);
        std.mem.writeInt(i32, key[8..12], z >> 4, .big);
        std.mem.writeInt(i32, key[12..16], y, .big);
        key[16] = @intCast((z & 15) << 4 | (x & 15));
        return key;
    }

    /// Writes what clients are sent of block entities, a null value removing it, in order.
    pub fn putBlockEntities(self: *Store, writes: []const records.Write) !void {
        try self.block_entities.putBatch(writes);
    }

    /// Reads what clients are sent of block entities into one buffer: a value is null where
    /// there is none, and not complete where the buffer had no room left for it.
    pub fn blockEntities(self: *Store, keys: []const []const u8, output: *records.PackedRead) !void {
        try self.block_entities.getPacked(keys, output);
    }

    pub fn fail(self: *Store) void {
        self.bases.fail();
    }

    /// In a step: the keeper fails with the reason too, or the next to hand it anything would hear
    /// only that something did.
    fn failStep(self: *Store, err: anyerror) anyerror {
        self.fail();
        if (records.Keeper.writerOf(self.bases)) |keeper| keeper.failWork(err);
        return err;
    }
};

fn decodeStates(encoded: []const u8, states: *[4096]u16, biomes: *[64]u16, buffer: *[section_bytes]u8) !bool {
    const length = try encoding.decodeTo(encoded, buffer);
    const offset = encoding.blockOffset(buffer[0..length]);
    if (offset != 0) {
        for (biomes, 0..) |*biome, index| biome.* = std.mem.readInt(u16, buffer[1 + index * 2 ..][0..2], .little);
    } else @memset(biomes, 0);
    const raw = buffer[offset..length];
    if (raw.len == 3) {
        @memset(states, std.mem.readInt(u16, raw[1..3], .little));
    } else {
        for (states, 0..) |*state, index| state.* = std.mem.readInt(u16, raw[1 + index * 2 ..][0..2], .little);
    }
    return offset != 0;
}
