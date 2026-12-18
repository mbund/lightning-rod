const std = @import("std");
const chunks = @import("chunks");
const records = @import("records");
const packets = @import("minecraft_packets");
const sessions = @import("sessions");
const game_data = @import("game_data");
const assert = std.debug.assert;
const metrics = @import("metrics");

pub const batch_max = 32;
pub const Codec = struct { number: i32, fluids: bool, registry: packets.Registry };
pub const Variant = struct { identity: [32]u8, codec: Codec, definition: *const sessions.Protocol };

pub const Catalog = struct {
    const Protocol = struct { number: i32, variant: usize };
    variants: []Variant,
    protocols: []Protocol,
    definitions: []const sessions.Protocol,
    codecs: []Codec,
    initialized: bool = false,
    metrics: struct {
        /// Bundles of frames baked for a delivery and kept for those after it.
        stored_bytes: metrics.Counter = .{},
    } = .{},

    pub fn init(allocator: std.mem.Allocator, definitions: []const sessions.Protocol, codecs: []const Codec) !Catalog {
        const variants = try allocator.alloc(Variant, definitions.len);
        const protocols = try allocator.alloc(Protocol, definitions.len);
        const selected = try allocator.alloc(Codec, definitions.len);
        for (definitions, selected) |definition, *codec| {
            codec.* = for (codecs) |candidate| {
                if (candidate.number == definition.number) break candidate;
            } else return error.UnsupportedProtocol;
        }
        return .{ .variants = variants, .protocols = protocols, .definitions = definitions, .codecs = selected };
    }

    fn prepare(self: *Catalog) !void {
        if (self.initialized) return;
        const variants = self.variants;
        var count: usize = 0;
        for (self.definitions, self.protocols, self.codecs) |*definition, *protocol, codec| {
            var hash = std.crypto.hash.Blake3.init(.{});
            hash.update("lightning_rod:delivery:2");
            hash.update(&game_data.canonical_identity);
            hash.update(&.{ @intFromBool(codec.fluids), codec.registry.block_state_bits });
            var integer: [4]u8 = undefined;
            std.mem.writeInt(u32, &integer, @intCast(codec.registry.block_states.len), .little);
            hash.update(&integer);
            for (codec.registry.block_states) |state| {
                std.mem.writeInt(i32, &integer, state, .little);
                hash.update(&integer);
            }
            for ([_][]const u8{ "minecraft:worldgen/biome", "minecraft:block_entity_type" }) |name| {
                const entries = for (definition.registries) |registry| {
                    if (std.mem.eql(u8, registry.name, name)) break registry.entries;
                } else &.{};
                std.mem.writeInt(u32, &integer, @intCast(entries.len), .little);
                hash.update(&integer);
                for (entries) |entry| {
                    std.mem.writeInt(u32, &integer, @intCast(entry.len), .little);
                    hash.update(&integer);
                    hash.update(entry);
                }
            }
            var identity: [32]u8 = undefined;
            hash.final(&identity);
            const variant = for (variants[0..count], 0..) |selected, candidate_index| {
                if (std.mem.eql(u8, &selected.identity, &identity)) break candidate_index;
            } else new: {
                variants[count] = .{ .identity = identity, .codec = codec, .definition = definition };
                count += 1;
                break :new count - 1;
            };
            protocol.* = .{ .number = definition.number, .variant = variant };
        }
        self.variants = variants[0..count];
        self.initialized = true;
    }

    pub fn index(self: *Catalog, number: i32) !usize {
        try self.prepare();
        for (self.protocols) |protocol| if (protocol.number == number) return protocol.variant;
        return error.UnsupportedProtocol;
    }
};

pub const Request = struct { column: chunks.Light.Column, protocol: i32 };

pub const Workspace = struct {
    catalog: *Catalog = undefined,
    read_bank: []u8,
    write_bank: []u8,
    columns: [batch_max]chunks.Light.Column = undefined,
    keys: [batch_max][chunks.Delivery.key_bytes]u8 = undefined,
    values: [batch_max]?[]const u8 = undefined,
    complete: [batch_max]bool = undefined,
    /// Kept in this batch already.
    stored: [batch_max]bool = @splat(false),
    writes: [batch_max]records.Write = undefined,
    write_count: usize = 0,
    count: usize = 0,
    used: usize = 0,
    output: records.PackedRead = undefined,
    batch: chunks.Delivery.ReadBatch = undefined,
    active: bool = false,
    generation: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) !*Workspace {
        const self = try allocator.create(Workspace);
        self.* = .{
            // Banks are written before they are read.
            .read_bank = try @import("lightning_rod").system.Reserved(u8).places(allocator, chunks.Delivery.Column.bound),
            .write_bank = try @import("lightning_rod").system.Reserved(u8).places(allocator, chunks.Delivery.Column.bound),
        };
        return self;
    }

    pub fn begin(self: *Workspace, catalog: *Catalog, input: []const Request) !*chunks.Delivery.ReadBatch {
        assert(input.len <= batch_max and self.write_count == 0 and !self.active and self.generation < std.math.maxInt(u64));
        self.active = true;
        errdefer self.active = false;
        self.catalog = catalog;
        self.generation += 1;
        self.count = 0;
        self.used = 0;
        self.stored = @splat(false);
        for (input) |request| {
            _ = try self.catalog.index(request.protocol);
            var duplicate = false;
            for (self.columns[0..self.count]) |column| {
                if (std.meta.eql(column, request.column)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            self.columns[self.count] = request.column;
            self.keys[self.count] = chunks.Delivery.key(request.column);
            self.count += 1;
        }
        @memset(self.values[0..self.count], null);
        @memset(self.complete[0..self.count], true);
        self.output = .{ .bytes = self.read_bank, .values = self.values[0..self.count], .complete = self.complete[0..self.count], .prefix_bytes = self.read_bank.len };
        self.batch = .{ .keys = self.keys[0..self.count], .output = &self.output };
        return &self.batch;
    }

    /// The batch slot of a requested column.
    pub fn slotOf(self: *const Workspace, column: chunks.Light.Column) usize {
        assert(self.active);
        for (self.columns[0..self.count], 0..) |selected, slot| {
            if (std.meta.eql(selected, column)) return slot;
        }
        unreachable;
    }

    pub fn destination(self: *Workspace) []u8 {
        assert(self.active and self.used <= self.write_bank.len);
        return self.write_bank[self.used..];
    }

    /// The bundle written at `destination` is kept, once a batch for a column.
    pub fn commit(self: *Workspace, slot: usize, bytes: []const u8) void {
        assert(self.active and !self.stored[slot]);
        assert(slot < self.count and bytes.ptr == self.write_bank[self.used..].ptr and bytes.len <= self.write_bank.len - self.used);
        assert(std.meta.eql((chunks.Delivery.Column.read(bytes) catch unreachable).column, self.columns[slot]));
        self.catalog.metrics.stored_bytes.add(bytes.len);
        self.used += bytes.len;
        self.values[slot] = bytes;
        self.complete[slot] = true;
        self.stored[slot] = true;
        assert(self.write_count < self.count);
        self.writes[self.write_count] = .{ .key = &self.keys[slot], .value = bytes };
        self.write_count += 1;
    }

    pub fn finish(self: *Workspace, terrain: ?*chunks.Chunks) !void {
        assert(self.active);
        if (terrain) |store| try store.putDeliveryRecords(self.writes[0..self.write_count]);
        self.cancel();
    }

    pub fn cancel(self: *Workspace) void {
        self.write_count = 0;
        self.count = 0;
        self.active = false;
    }
};
