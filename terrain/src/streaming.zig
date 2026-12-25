//! Sends players their columns, on the tick. As a tick ends, whoever moved is followed, what they left
//! is unloaded, light that changed goes to those who hold it, and what is wanted next is asked for of
//! `preparing`. At its place in the next tick, what landed goes out. `choosing` knows
//! who holds what, and the network makes the packets.

const std = @import("std");
const chunks = @import("chunks");
const game_data = @import("game_data");
const lightning_rod = @import("lightning_rod");
const metrics = @import("metrics");
const packets = @import("minecraft_packets");
const sessions = @import("sessions");
const wire_1_21_5 = @import("wire_1_21_5");
const worlds = @import("worlds");
const geometry_bounds = @import("occlusion").bounds;
const chunk_horizon = @import("occlusion").chunk_horizon;
const section_hull = @import("occlusion").section_hull;
const players = @import("players").players;
const BlockProperties = @import("block_properties").BlockProperties;
const Light = @import("lighting").patch.Light;
const WorldBlocks = @import("world_blocks").WorldBlocks;
const chunk_encoding = @import("chunk_encoding.zig");
const delivery_cache = @import("delivery_cache.zig");
const lighting = @import("lighting.zig");
const memory_light = @import("memory_light.zig");
const stitching = @import("stitching.zig");
const streaming_debug = @import("streaming_debug.zig");
const repairing = @import("repair.zig");
const choosing_module = @import("choosing.zig");
const preparing_module = @import("preparing.zig");

const assert = std.debug.assert;
const bit_sets = lightning_rod.system.bit_sets;
const parcel = sessions.parcel;
const Ask = preparing_module.Ask;
const Changed = repairing.Changed;
const Choice = choosing_module.Choice;
const Choosing = choosing_module.Choosing;
const Column = @import("domains").area.Column;
const Eye = @import("floods.zig").Eye;
const IndexSet = lightning_rod.system.IndexSet;
const Place = choosing_module.Place;
const Preparing = preparing_module.Preparing;
const Repair = repairing.Repair;
const Reserved = lightning_rod.system.Reserved;

pub const Streaming = struct {
    pub const id = "minecraft:chunk_streaming";

    pub const Configuration = struct {
        /// Sections read at once to learn occlusion geometry, generation it waits for included.
        chunk_sections: usize = (Preparing.Configuration{}).chunk_sections,
        /// Columns sent past what a player sees.
        prefetch: u2 = 0,
        occlusion: bool = true,
        /// Shown where a chunk source stores no biomes. Plains, as vanilla generates by default.
        fallback_biome: i32 = game_data.registry.biomeId("minecraft:plains").?,
        /// How many columns a player is sent a tick: as many as its client asks for, up to vanilla's
        /// 64, or every column ready. Either way no more go while the batches of ten ticks wait for
        /// the client's acknowledgement, so a client that stops answering stops being sent.
        column_rate: ColumnRate = .client,
        /// Memory the sections changed between two passes are kept in, two sets of them, an owner's
        /// budget: with none left, every view is looked at again, as if all had changed.
        geometry_memory: usize = (Preparing.Configuration{}).geometry_memory,
    };

    pub const ColumnRate = choosing_module.Rate;

    pub const Dependencies = struct {
        metrics: *metrics.Registry,
        players: *players.Players,
        chunks: *chunks.Chunks,
        sessions: *sessions.Service,
        packets: *packets.Packets,
        worlds: *worlds.Worlds,
        lighting: *lighting.Lighting,
        blocks: *BlockProperties,
        /// Whether a player's terrain is ready to place it comes from the network's side: each tick
        /// records whom it placed.
        inputs: *lightning_rod.Inputs,
        /// The blocks in memory. Without them every edit has whoever holds its column sent it again.
        world_blocks: ?*WorldBlocks = null,
    };

    pub const Position = chunk_horizon.Position;
    pub const Horizon = chunk_horizon;

    /// How far from its eye block a player reaches blocks: creative's block interaction range,
    /// the largest a player has by default. A client predicts only what it can mine or build
    /// against, so blocks within reach are held with every true state, the rest with hull filler.
    pub const reach = 5;
    /// The most sections on one axis that blocks within `reach` span.
    pub const reach_sections_max = (2 * reach + 15) / 16 + 1;
    pub const Reach = struct { min: [3]i32, max: [3]i32 };

    /// The most a chunk batch's start or end takes: its id and a count, each a varint.
    const batch_end_bytes = 10;
    /// A light update before its light: its packet id and the column's x and z, each a varint.
    const light_update_header = 15;

    /// A player as a tick ended.
    pub const View = struct {
        handle: ?sessions.Handle,
        world: u32,
        protocol: i32,
        life: u32,
        teleport_id: i32 = 0,
        ready: bool,
        /// The position for this life has gone out.
        placed: bool = false,
        center: Position,
        eye_min: [3]i32 = .{ 0, 0, 0 },
        eye_max: i32 = 0,
        occlusion: bool = true,
        frontier_debug: bool = false,
        /// The chunks around its center the player is sent, as its client asked. The server's own
        /// limit applies on top. Unlimited for views made without a player.
        view_distance: i32 = std.math.maxInt(i32),

        pub fn eyePoint(self: View) [3]i32 {
            return .{ self.eye_min[0], self.eye_max, self.eye_min[2] };
        }

        /// The section the player's eyes are in, the middle of the sections it always holds whole.
        pub fn eyeSection(self: View) chunks.Section {
            return .{ .world = self.world, .x = @divFloor(self.eye_min[0], 16), .y = @divFloor(self.eye_max, 16), .z = @divFloor(self.eye_min[2], 16) };
        }

        /// The sections holding blocks within `reach` of the player's eye block, as the lowest
        /// and highest section on each axis.
        pub fn reachSections(self: View) Reach {
            var result: Reach = undefined;
            for (self.eyePoint(), 0..) |block, axis| {
                result.min[axis] = @divFloor(block - reach, 16);
                result.max[axis] = @divFloor(block + reach, 16);
                assert(result.max[axis] - result.min[axis] < reach_sections_max);
            }
            return result;
        }

        pub fn capture(player: players.Players.Player) View {
            return .{
                .view_distance = player.view_distance,
                .eye_min = .{ @intFromFloat(@floor(player.position.x)), @intFromFloat(@floor(player.position.y + @as(f64, @as(f32, 0.2)))), @intFromFloat(@floor(player.position.z)) },
                .eye_max = @intFromFloat(@floor(player.position.y + @as(f64, @as(f32, 1.62)))),
                .occlusion = player.occluded,
                .handle = player.handle,
                .world = player.world,
                .protocol = player.protocol,
                .life = player.life,
                .teleport_id = player.teleport_id,
                .ready = switch (player.stage) {
                    .teleport, .awaiting_teleport, .ready => !player.configuring,
                    else => false,
                },
                .placed = (player.stage == .awaiting_teleport or player.stage == .ready) and !player.configuring,
                .center = .{ .x = @intFromFloat(@floor(player.position.x / 16)), .z = @intFromFloat(@floor(player.position.z / 16)) },
            };
        }

        /// Whether a client that held something as this was taken holds it still.
        pub fn same(self: View, player: players.Players.Player) bool {
            return self.handle != null and std.meta.eql(self.handle, player.handle) and self.life == player.life and self.world == player.world and !player.configuring;
        }
    };

    /// Of the sections around a patched column, the faces that pass light into the section beside
    /// them: a face with a cell lit 2 or more, in either layer, lights the cell across it. A client
    /// holds a hidden section as air lit 0, which passes none, so where a hidden section's face
    /// feeds a changed one the client's own relight of that one goes wrong. A face of opaque blocks
    /// holds 0 unless they glow, and a face lit 1 passes 0: either is as the stand-in has it.
    const Feeds = struct {
        /// Light sections of the column whose top face feeds the section above.
        up: u32 = 0,
        /// Light sections of the column whose bottom face feeds the section below.
        down: u32 = 0,
        /// Light sections of the columns west, east, north and south of it whose face toward it
        /// feeds it.
        sides: [4]u32 = @splat(0),

        const Face = enum { top, bottom, east, west, south, north };
        /// The neighbours in `sides`, and the face of each toward the column.
        const offsets = [4][2]i32{ .{ -1, 0 }, .{ 1, 0 }, .{ 0, -1 }, .{ 0, 1 } };
        const toward = [4]Face{ .east, .west, .south, .north };

        /// Whether a face of a light section has a cell lit 2 or more. Cells lie in YZX order,
        /// two to a byte, the even one low.
        fn lit(light: Light, face: Face) bool {
            const bytes = switch (light) {
                .uniform => |level| return level >= 2,
                .dense => |levels| levels,
            };
            switch (face) {
                .top, .bottom => {
                    const start: usize = if (face == .top) 15 * 128 else 0;
                    for (bytes[start..][0..128]) |byte| if (byte & 0xee != 0) return true;
                },
                .south, .north => {
                    const offset: usize = if (face == .south) 120 else 0;
                    for (0..16) |y| for (bytes[y * 128 + offset ..][0..8]) |byte| if (byte & 0xee != 0) return true;
                },
                .east, .west => {
                    // x 15 is the high cell of the last byte of a row, x 0 the low cell of its first.
                    const offset: usize, const mask: u8 = if (face == .east) .{ 7, 0xe0 } else .{ 0, 0x0e };
                    for (0..16 * 16) |row| if (bytes[row * 8 + offset] & mask != 0) return true;
                },
            }
            return false;
        }

        /// What feeds the changed sections of a column, from its light and its neighbours', and the
        /// sections of its neighbours that changed with it (`Lighting.Sink`). A neighbour whose
        /// light is not in memory feeds every changed section, as nothing says it does not.
        fn of(changed: [2]u32, changed_beside: [4]u32, count: usize, light: *const memory_light.Sections, neighbours: [4]?*const memory_light.Sections) Feeds {
            const all = (@as(u32, 1) << @intCast(count)) - 1;
            const touched = (changed[0] | changed[1]) & all;
            var feeds: Feeds = .{};
            // Below a changed section, the top face. Above one, the bottom face. One that changed
            // too may have fed it before, which a client never saw go.
            feeds.up = touched & (touched >> 1);
            feeds.down = touched & (touched << 1);
            var below = (touched >> 1) & ~touched & all;
            while (below != 0) : (below &= below - 1) {
                const section = @ctz(below);
                if (lit(light.light[0][section], .top) or lit(light.light[1][section], .top)) feeds.up |= @as(u32, 1) << @intCast(section);
            }
            var above = (touched << 1) & ~touched & all;
            while (above != 0) : (above &= above - 1) {
                const section = @ctz(above);
                if (lit(light.light[0][section], .bottom) or lit(light.light[1][section], .bottom)) feeds.down |= @as(u32, 1) << @intCast(section);
            }
            // A section beside that changed too may have fed it before, as above and below.
            for (&feeds.sides, neighbours, toward, changed_beside) |*side, neighbour, face, also| {
                const beside = neighbour orelse {
                    side.* = touched;
                    continue;
                };
                side.* = touched & also;
                var bits = touched & ~also;
                while (bits != 0) : (bits &= bits - 1) {
                    const section = @ctz(bits);
                    if (lit(beside.light[0][section], face) or lit(beside.light[1][section], face)) side.* |= @as(u32, 1) << @intCast(section);
                }
            }
            return feeds;
        }
    };

    /// What a player's client was told of where it is, for those who ask what it holds.
    const Snapshot = struct {
        generation: u32 = 0,
        life: u32 = 0,
        world: u32 = 0,
        prepared_teleport: i32 = 0,
        center: Position = .{ .x = 0, .z = 0 },
        minimum_section: i32 = 0,
        section_count: usize = 24,
        view_distance: i32 = 0,
    };

    /// What decides a protocol's chunk packets beyond the delivery variant.
    const ProtocolWire = struct { number: i32, chunk_id: i32, chunk_layout: [32]u8, chunk_writer: usize };

    const protocol_wires = wires: {
        const implementations = packets.protocols.implementations;
        var result: [implementations.len]ProtocolWire = undefined;
        for (implementations, &result) |Version, *wire| {
            const Clientbound = Version.Protocol.play.toClient;
            wire.* = .{
                .number = Version.protocol_number,
                .chunk_id = Clientbound.packetId(.level_chunk_with_light),
                .chunk_layout = Clientbound.PacketBody(.level_chunk_with_light).layout_fingerprint,
                .chunk_writer = sessions.packet_api.select(Version, chunk_encoding.write_delivery),
            };
        }
        break :wires result;
    };

    /// A chunk going out and whom it is for, chained through `next_recipient`.
    const Line = struct { hash: u64, slot: u32, first: u32, last: u32, chunk: parcel.Chunk };
    const none = std.math.maxInt(u32);

    /// A player light goes to, with what its client lacks of the change.
    const LightTarget = struct { player: u32, occluded: u32 };

    deps: Dependencies,
    config: Configuration,
    io: std.Io,
    preparing: Preparing,
    choosing: Choosing,
    repair: Repair,
    /// Where a frame over several pages is gathered to be repaired, and what reads it back.
    frame_bytes: []u8,
    reader: chunks.Light.Workspace,
    entity_data: chunk_encoding.BlockEntityData,

    // By player.
    views: []View,
    eyes: []Eye,
    tracked: IndexSet,
    /// Told that its terrain is there, once in every world and life.
    announced: []bool,
    frontier_debug: []bool,
    /// The biome each player was last shown for sections kept from them.
    biomes: []?u16,

    // By player and column.
    light_receipts: lighting.Receipts,
    /// Its client's light of the column is wrong: all of it goes with the column, sent again.
    light_owed: []u64,

    /// By slot, the block its frame lies in, and by block, how many slots, or a lending, hold it.
    slot_blocks: []?*parcel.Block,
    block_users: []u32,
    /// Blocks nobody holds any more, let go of once the tick sent what names them.
    loose: []*parcel.Block,
    loose_count: usize = 0,
    lent: usize = 0,

    // What a tick works in.
    landed: []u32,
    asks: []Ask,
    answered: IndexSet,
    behind: []u32,
    looks: struct { players: []u32, eyes: []Eye, anew: []bool },
    generation_updates: []chunks.Generation.Update,
    going: []Choice,
    next_recipient: []u32,
    lines: []Line,
    /// By hash, the line there and one, zero of none.
    line_places: []u32,
    batch_players: []u32,
    batch_handles: []sessions.Handle,
    batch_sizes: []u32,
    light_targets: []LightTarget,
    targets: []sessions.Service.Target,
    delivered: []sessions.Service.Delivery,
    /// The most columns a tick may always send.
    batch_max: usize,

    visibility: Visibility,
    /// Players whose columns began anew since the last consumers looked.
    reset: IndexSet,
    stitchers: []stitching.Stitcher,
    delivery_catalog: delivery_cache.Catalog,
    /// By protocol implementation, the first that takes the same chunk packets, found when first
    /// asked, as the catalog only knows its variants once configuration completes.
    families: [protocol_wires.len]?i32 = @splat(null),
    debug_slots: []streaming_debug.Slot = &.{},

    cpu: struct { send: metrics.Timer, choose: metrics.Timer, repair: metrics.Timer },
    counts: struct { columns: metrics.Counter, behind: metrics.Counter, repaired: metrics.Counter, left: metrics.Counter },

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Configuration, deps: Dependencies) !*Streaming {
        if (config.fallback_biome < 0 or config.fallback_biome >= game_data.registry.biome_names.len) return error.UnsupportedBiome;
        // What each block entity type sends is fixed from here: the reads are sized by it.
        deps.blocks.seal();
        const count = deps.players.records.len;
        const radius = deps.players.config.render_distance + @as(i32, config.prefetch);
        const slots = Choosing.slotCount(count);
        // Frames lie in blocks lent for them, any of which holds the largest column.
        const block_bytes = Preparing.blockBytes(deps.blocks);
        const lent = Preparing.lent_max * block_bytes;
        if (lent > deps.sessions.frameRoom()) {
            std.log.err("event=frame_room_too_small room_bytes={d} needed_bytes={d}, the sessions' page_bytes set it", .{ deps.sessions.frameRoom(), lent });
            return error.FrameRoomTooSmall;
        }
        const batch_max = batchMax(slots, count, deps.sessions);
        if (batch_max < count) return error.InvalidConfiguration;
        const self = try allocator.create(Streaming);
        self.* = .{
            .deps = deps,
            .config = config,
            .io = io,
            .preparing = try .init(allocator, io, .{ .chunk_sections = config.chunk_sections, .occlusion = config.occlusion, .geometry_memory = config.geometry_memory }, .{
                .metrics = deps.metrics,
                .chunks = deps.chunks,
                .sessions = deps.sessions,
                .worlds = deps.worlds,
                .lighting = deps.lighting,
                .blocks = deps.blocks,
            }, count, slots, radius),
            .choosing = undefined,
            .repair = try .init(allocator, deps.lighting.sectionBaking()),
            .frame_bytes = try Reserved(u8).places(allocator, chunks.Light.maximum_bytes),
            .reader = try .init(allocator),
            .entity_data = try .init(allocator, deps.chunks, deps.blocks),
            .views = try allocator.alloc(View, count),
            .eyes = try allocator.alloc(Eye, count),
            .tracked = try .init(allocator, count),
            .announced = try allocator.alloc(bool, count),
            .frontier_debug = try allocator.alloc(bool, count),
            .biomes = try allocator.alloc(?u16, count),
            .light_receipts = undefined,
            .light_owed = undefined,
            .slot_blocks = try allocator.alloc(?*parcel.Block, slots),
            .block_users = try Reserved(u32).places(allocator, deps.sessions.log.frames.blocks.len),
            .loose = try Reserved(*parcel.Block).places(allocator, deps.sessions.log.frames.blocks.len),
            .landed = try Reserved(u32).places(allocator, slots),
            .asks = try Reserved(Ask).places(allocator, slots),
            .answered = try .init(allocator, count),
            .behind = try Reserved(u32).places(allocator, slots),
            .looks = .{ .players = try allocator.alloc(u32, count), .eyes = try allocator.alloc(Eye, count), .anew = try allocator.alloc(bool, count) },
            .generation_updates = try allocator.alloc(chunks.Generation.Update, count),
            .going = try Reserved(Choice).places(allocator, batch_max),
            .next_recipient = try Reserved(u32).places(allocator, batch_max),
            .lines = try Reserved(Line).places(allocator, batch_max),
            .line_places = try allocator.alloc(u32, try std.math.ceilPowerOfTwo(usize, 2 * batch_max)),
            .batch_players = try allocator.alloc(u32, count),
            .batch_handles = try allocator.alloc(sessions.Handle, count),
            .batch_sizes = try allocator.alloc(u32, count),
            .light_targets = try allocator.alloc(LightTarget, count),
            .targets = try allocator.alloc(sessions.Service.Target, count),
            .delivered = try allocator.alloc(sessions.Service.Delivery, count),
            .batch_max = batch_max,
            .visibility = undefined,
            .reset = try .init(allocator, count),
            .stitchers = try allocator.alloc(stitching.Stitcher, deps.sessions.shares.count),
            .delivery_catalog = try chunk_encoding.Workspace.initDeliveryCatalog(allocator, deps.sessions.config.protocols),
            .cpu = .{
                .send = try deps.metrics.timer(.{ .name = "streaming.send.cpu", .description = "Send the columns that landed", .clock = .thread_cpu }),
                .choose = try deps.metrics.timer(.{ .name = "streaming.choose.cpu", .description = "Follow players and ask for their columns", .clock = .thread_cpu }),
                .repair = try deps.metrics.timer(.{ .name = "streaming.repair.cpu", .description = "Make frames that landed behind current", .clock = .thread_cpu }),
            },
            .counts = .{
                .columns = try deps.metrics.counter(.{ .name = "streaming.columns", .description = "Columns sent, each once for every player" }),
                .behind = try deps.metrics.counter(.{ .name = "streaming.behind", .description = "Frames due to be sent that the tick had changed since" }),
                .repaired = try deps.metrics.counter(.{ .name = "streaming.repaired", .description = "Of those, the ones made current and sent" }),
                .left = try deps.metrics.counter(.{ .name = "streaming.left_behind", .description = "Of those, the ones left for a later tick" }),
            },
        };
        try self.preparing.settle(allocator);
        self.choosing = try .init(allocator, .{
            .players = count,
            .radius = radius,
            .tile_side = deps.chunks.storageGroup(.{ .world = 0, .x = 0, .y = 0, .z = 0 }).side,
            .rate = config.column_rate,
        }, try Preparing.initAnswers(allocator, count, radius), self.preparing.wanted);
        const choosing = &self.choosing;
        self.light_receipts = try .init(allocator, choosing.occluded.len, deps.lighting.rules);
        self.light_owed = try allocator.alloc(u64, choosing.sent.len);
        self.visibility = .{
            .reset = try .init(allocator, count),
            .changed = try allocator.alloc(u64, choosing.sent.len),
            .changed_words = try .init(allocator, choosing.sent.len),
            .streams = try allocator.alloc(Snapshot, count),
            .sent = choosing.sent,
            .occluded = choosing.occluded,
            .grid = choosing.grid,
            .radius = deps.players.config.render_distance,
        };
        for (self.views, deps.players.records) |*view, player| {
            view.* = .capture(player);
            view.handle = null;
        }
        @memset(self.eyes, .{});
        @memset(self.announced, false);
        @memset(self.frontier_debug, false);
        @memset(self.biomes, null);
        @memset(self.light_owed, 0);
        @memset(self.slot_blocks, null);
        @memset(self.line_places, 0);
        @memset(self.batch_sizes, 0);
        @memset(self.visibility.changed, 0);
        @memset(self.visibility.streams, .{});
        for (self.stitchers, deps.sessions.stitchers[0..self.stitchers.len]) |*stitcher, *place| {
            stitcher.* = try .init(allocator, deps.packets, deps.sessions.config.page_bytes, deps.sessions.config.protocols, deps.blocks);
            place.* = stitcher.interface();
        }
        try deps.chunks.observe(chunks.Observer.init(self, blocksChanged));
        deps.lighting.setSink(.{ .context = self, .patched = lightPatched, .unlit = lightUnlit });
        try deps.sessions.subscribeOutput(deps.chunks.ready());
        try deps.chunks.subscribeReady(deps.chunks.ready());
        deps.players.gateTeleports(players.Players.TeleportGate.init(Streaming, self, teleportReady));
        // A tick places at most every player.
        deps.inputs.reserve(count);
        return self;
    }

    pub const prepareMetadata = Preparing.prepareMetadata;

    pub fn close(self: *Streaming, _: *lightning_rod.Closing) void {
        self.deps.sessions.unsubscribeOutput(self.deps.chunks.ready());
        self.deps.chunks.unsubscribeReady(self.deps.chunks.ready());
    }

    /// The most that goes out with so many columns: each for one player at the least, whose batch
    /// begins and ends.
    fn batchContent(columns: usize, playing: usize) sessions.Service.Content {
        const batches = @min(columns, playing);
        return .{ .chunks = columns, .packets = 2 * batches, .recipients = columns + 2 * batches, .bytes = 2 * batches * batch_end_bytes };
    }

    fn batchMax(slots: usize, playing: usize, service: *const sessions.Service) usize {
        var fits: usize = 0;
        var over = slots + 1;
        while (over - fits > 1) {
            const middle = fits + (over - fits) / 2;
            if (service.fitsChunks(batchContent(middle, playing))) fits = middle else over = middle;
        }
        return fits;
    }

    // The tick's start: what landed goes out.

    /// Ahead of whoever asks what players hold, and of the tick's own block changes, which then reach
    /// whoever was sent a column now.
    pub fn tick(self: *Streaming) !void {
        const cpu = self.cpu.send.start();
        defer cpu.end();
        self.receive();
        for (self.tracked.values()) |player| {
            const record = self.deps.players.records[player];
            const sender = &self.choosing.senders[player];
            sender.pace(record.batches_received, record.chunks_per_tick, self.config.column_rate);
            // Since the tick before ended it left the life or world its columns are for.
            if (!self.views[player].same(record)) sender.grant = 0;
        }
        try self.sendColumns();
        self.tellAsks();
        self.releaseSlots();
        for (self.tracked.values()) |player| {
            const stream = &self.visibility.streams[player];
            const teleport = self.views[player].teleport_id;
            if (stream.prepared_teleport != teleport and self.placementReady(player)) stream.prepared_teleport = teleport;
        }
        self.publishDebug();
        self.handOver();
    }

    fn receive(self: *Streaming) void {
        var sealed: [Preparing.lent_max]*parcel.Block = undefined;
        const taken = self.preparing.take(self.landed, &sealed, self.choosing.answers, &self.answered);
        for (taken.landed) |slot| {
            const frame = &self.preparing.frames[slot];
            assert(self.slot_blocks[slot] == null);
            switch (frame.state) {
                .ready => self.holdFrame(slot, frame.block),
                .none => {},
                .too_large => self.tooLarge(slot),
            }
            self.choosing.land(slot, frame.state == .ready);
            const entry = &self.choosing.slots[slot];
            // Any of it may differ from the light in memory.
            if (entry.landed and frame.trailing) {
                entry.changed.light = @splat(lightSections(frame.count));
                entry.compared = false;
            }
        }
        for (taken.sealed) |block| {
            self.deps.sessions.trimFrames(block);
            self.dropBlock(block);
            self.lent -= 1;
        }
        for (self.answered.values()) |player| {
            self.choosing.answered(player);
            if (self.frontier_debug[player]) self.repaint(player);
        }
    }

    /// No client takes the column, so whoever waits for it can't be here.
    fn tooLarge(self: *Streaming, slot: u32) void {
        const column = self.choosing.slots[slot].column;
        std.log.warn("event=column_exceeds_packet world={d} x={d} z={d}", .{ column.world, column.x, column.z });
        for (self.choosing.waitersOf(slot), 0..) |word, at| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) if (self.views[at * 64 + @ctz(bits)].handle) |handle| self.deps.sessions.disconnect(handle);
        }
    }

    fn holdFrame(self: *Streaming, slot: u32, block: *parcel.Block) void {
        self.slot_blocks[slot] = block;
        self.block_users[self.deps.sessions.log.frames.idOf(block)] += 1;
    }

    fn dropFrame(self: *Streaming, slot: u32) void {
        const block = self.slot_blocks[slot] orelse return;
        self.slot_blocks[slot] = null;
        self.dropBlock(block);
    }

    fn dropBlock(self: *Streaming, block: *parcel.Block) void {
        const users = &self.block_users[self.deps.sessions.log.frames.idOf(block)];
        users.* -= 1;
        if (users.* != 0) return;
        self.loose[self.loose_count] = block;
        self.loose_count += 1;
    }

    /// What nobody waits for any more goes, its slot free for another.
    fn releaseSlots(self: *Streaming) void {
        for (self.choosing.released[0..self.choosing.released_count]) |slot| self.dropFrame(slot);
        self.choosing.recycle();
        if (self.loose_count != 0) self.deps.sessions.letGoOf(self.loose[0..self.loose_count]);
        self.loose_count = 0;
    }

    fn askAgain(self: *Streaming, slot: u32, lit: bool) void {
        self.dropFrame(slot);
        self.choosing.askAgain(slot, lit);
    }

    fn tellAsks(self: *Streaming) void {
        const choosing = &self.choosing;
        const asked = choosing.asks[0..choosing.ask_count];
        for (asked, self.asks[0..asked.len]) |slot, *ask| {
            const entry = &choosing.slots[slot];
            const player = for (choosing.waitersOf(slot), 0..) |word, at| {
                if (word != 0) break at * 64 + @ctz(word);
            } else 0;
            ask.* = .{ .slot = slot, .world = entry.column.world, .x = entry.column.x, .z = entry.column.z, .player = @intCast(player), .lit = entry.lit };
        }
        self.preparing.tell(self.asks[0..asked.len]);
        choosing.ask_count = 0;
    }

    fn sendColumns(self: *Streaming) !void {
        const choices = self.choosing.list(self.batch_max);
        if (choices.len == 0) return;
        try self.askForLight(choices);
        try self.repairBehind(choices);
        for (self.sendChosen(choices)) |*line| self.followLight(line);
    }

    /// What each may be sent of what is here. Without room for it nothing is marked sent, and it all
    /// goes in a tick to come.
    fn sendChosen(self: *Streaming, choices: []const Choice) []const Line {
        const choosing = &self.choosing;
        const service = self.deps.sessions;
        const going, const playing = self.chooseGoing(choices);
        if (going.len == 0) return &.{};
        defer for (self.batch_players[0..playing]) |player| {
            self.batch_sizes[player] = 0;
        };
        if (!service.hasRoomFor(batchContent(going.len, playing))) return &.{};
        const lines = self.gatherLines(going);
        const out = service.beginChunks();
        defer out.end();
        var buffer: [batch_end_bytes]u8 = undefined;
        for (self.batch_players[0..playing]) |player| {
            const view = &self.views[player];
            out.packet(&.{view.handle.?}, .{ .protocol = view.protocol }, self.deps.packets.writePacket(writeBatchStart, view.protocol, &buffer, .{}) catch unreachable);
        }
        for (lines) |*line| {
            var count: usize = 0;
            var at = line.first;
            while (at != none) : (at = self.next_recipient[at]) {
                self.batch_handles[count] = self.views[going[at].player].handle.?;
                count += 1;
            }
            out.chunk(self.batch_handles[0..count], &line.chunk, self.slot_blocks[line.slot].?);
        }
        for (self.batch_players[0..playing]) |player| {
            const view = &self.views[player];
            const size = self.batch_sizes[player];
            out.packet(&.{view.handle.?}, .{ .protocol = view.protocol }, self.deps.packets.writePacket(writeBatchFinished, view.protocol, &buffer, .{size}) catch unreachable);
            choosing.senders[player].sent(size);
        }
        self.counts.columns.add(going.len);
        return lines;
    }

    /// Light in memory that differs from a frame's follows it in the same tick, to whoever was sent it.
    /// It is there (`askForLight`).
    fn followLight(self: *Streaming, line: *const Line) void {
        const entry = &self.choosing.slots[line.slot];
        const column = entry.column;
        const sections = entry.changed.light;
        if (sections[0] | sections[1] == 0) return;
        var count: usize = 0;
        var going = line.first;
        while (going != none) : (going = self.next_recipient[going]) {
            // Every section its client now holds light of, seen or not.
            self.light_targets[count] = .{ .player = self.going[going].player, .occluded = ~line.chunk.light.disclosure };
            count += 1;
        }
        const targets = self.light_targets[0..count];
        var light: memory_light.Sections = undefined;
        assert(self.deps.lighting.storedLight(column.world, column.x, column.z, &light));
        self.sendLight(column, sections, self.preparing.frames[line.slot].count + 2, &light, targets);
    }

    /// Columns whose light changed since and is not in memory are read again with it, as nothing could
    /// follow them. Of the others, what follows is what differs, found once however many are sent it.
    fn askForLight(self: *Streaming, choices: []const Choice) !void {
        for (choices) |choice| {
            const entry = &self.choosing.slots[choice.slot];
            if (!entry.landed or entry.changed.light[0] | entry.changed.light[1] == 0) continue;
            var light: memory_light.Sections = undefined;
            if (!self.deps.lighting.storedLight(entry.column.world, entry.column.x, entry.column.z, &light)) {
                self.askAgain(choice.slot, true);
                continue;
            }
            if (entry.compared) continue;
            entry.compared = true;
            const view = try self.reader.decode(self.deps.sessions.log.frames.whole(self.preparing.frames[choice.slot].bytes, self.frame_bytes));
            for (&entry.changed.light, 0..) |*sections, layer| {
                var bits = sections.*;
                while (bits != 0) : (bits &= bits - 1) {
                    if (try sameLight(view.layer(layer, @ctz(bits)), light.light[layer][@ctz(bits)])) sections.* &= ~(bits & -%bits);
                }
            }
        }
    }

    /// Whether a frame's section is lit as memory's. Neither holds one level all through as more.
    fn sameLight(framed: chunks.Light.Layer, stored: @import("lighting").patch.Light) !bool {
        if (framed == .uniform or stored == .uniform) return framed == .uniform and stored == .uniform and framed.uniform == stored.uniform;
        var levels: [memory_light.section_bytes]u8 = undefined;
        try framed.write(&levels);
        return std.mem.eql(u8, &levels, stored.dense);
    }

    /// Of what was chosen, what can go. How many each player gets is counted.
    fn chooseGoing(self: *Streaming, choices: []const Choice) struct { []Choice, usize } {
        var count: usize = 0;
        var playing: usize = 0;
        for (choices) |choice| {
            const entry = &self.choosing.slots[choice.slot];
            if (!entry.landed or entry.changed.stale()) continue;
            if (self.batch_sizes[choice.player] == 0) {
                self.batch_players[playing] = choice.player;
                playing += 1;
            }
            self.batch_sizes[choice.player] += 1;
            self.going[count] = choice;
            count += 1;
        }
        return .{ self.going[0..count], playing };
    }

    /// Players sent the same of a column share a line.
    fn gatherLines(self: *Streaming, going: []const Choice) []Line {
        const mask = self.line_places.len - 1;
        var line_count: usize = 0;
        for (going, 0..) |choice, at| {
            const chunk = self.columnFor(choice);
            const hash = std.hash.Wyhash.hash(choice.slot, std.mem.asBytes(&chunk));
            self.next_recipient[at] = none;
            var place = hash & mask;
            while (self.line_places[place] != 0) : (place = (place + 1) & mask) {
                const line = &self.lines[self.line_places[place] - 1];
                if (line.hash != hash or line.slot != choice.slot or !std.mem.eql(u8, std.mem.asBytes(&line.chunk), std.mem.asBytes(&chunk))) continue;
                self.next_recipient[line.last] = @intCast(at);
                line.last = @intCast(at);
                break;
            } else {
                self.lines[line_count] = .{ .hash = hash, .slot = choice.slot, .first = @intCast(at), .last = @intCast(at), .chunk = chunk };
                line_count += 1;
                self.line_places[place] = @intCast(line_count);
            }
        }
        // Each is found where its chain leads, so all go before the places are empty again.
        for (self.lines[0..line_count]) |*line| {
            var place = line.hash & mask;
            while (self.line_places[place] != 0) : (place = (place + 1) & mask) self.line_places[place] = 0;
        }
        return self.lines[0..line_count];
    }

    /// What a player is sent of a column, from its frame, and its client holds from here on.
    fn columnFor(self: *Streaming, choice: Choice) parcel.Chunk {
        const choosing = &self.choosing;
        const player = choice.player;
        const at = choice.at;
        const frame = &self.preparing.frames[choice.slot];
        const place = choosing.places[player].?;
        const column = player * choosing.grid.columns + choice.cell;
        const valid = place.all();
        const again = choosing.hasSent(player, at);
        const stale = if (again) choosing.stale[column] else 0;
        const known = if (again) choosing.disclosed[column] & ~(stale | choosing.painted[column]) else 0;
        const seen = choosing.seenIn(player, at);
        const debug = self.frontier_debug[player];
        const frontier = if (debug) self.frontierAt(player, at) & ~place.near(at) & valid else 0;
        // Sections past the world's height are none a client can tell from others.
        const disclosure = seen | (frame.sky & ~stale) | (if (debug) 0 else known) | ~valid;
        const biome_disclosure = (seen & disclosure) | if (again) choosing.biomes[column] & ~stale else 0;
        const biome_neighbors = self.biomeNeighbors(player, place, at, biome_disclosure, &frame.biomes);
        const light = self.lightFor(choice, frame, disclosure & ~frame.stone, disclosure & ~known & valid, again);
        choosing.wentOut(choice, .{ .visible = seen, .disclosed = disclosure, .biomes = biome_disclosure, .truthful = 0, .painted = frontier });
        return .{
            .world = place.world,
            .x = at.x,
            .z = at.z,
            .protocol = self.familyOf(self.views[player].protocol),
            .biome = self.coverBiome(player, frame, &biome_neighbors),
            .whole_biomes = !self.config.occlusion,
            .disclosure = disclosure,
            .biome_disclosure = biome_disclosure,
            .frontier = frontier,
            .biome_neighbors = biome_neighbors,
            .light = light,
            .frame = frame.bytes,
            .entities = frame.entities,
        };
    }

    /// The light sent with a column: all of a new one, or where its client's is wrong, else that
    /// around the sections it lacked. What its client holds already is left out.
    fn lightFor(self: *Streaming, choice: Choice, frame: *const preparing_module.Frame, disclosure: u32, missing: u32, again: bool) parcel.Chunk.Light {
        const column = choice.player * self.choosing.grid.columns + choice.cell;
        const word = choice.player * self.choosing.grid.words + choice.cell / 64;
        const bit = @as(u64, 1) << @intCast(choice.cell % 64);
        const whole = !again or self.light_owed[word] & bit != 0;
        self.light_owed[word] &= ~bit;
        if (!again) self.light_receipts.reset(column, 1);
        const all = lightSections(frame.count);
        const selection = if (whole) all else (missing | missing << 1 | missing << 2) & all;
        const shown = disclosure << 1 | 1 | @as(u32, 1) << @intCast(frame.count + 1);
        var update: lighting.Receipt.Update = .{
            .owner = &self.light_receipts,
            .version = frame.light_version,
            .count = @intCast(frame.count + 2),
            .selection = selection,
            .selected = .{ selection, selection },
            .nonzero = .{ frame.light[0] & shown, frame.light[1] & shown },
        };
        const retained = self.light_receipts.retained(column, update);
        for (&update.selected, retained) |*selected, held| selected.* &= ~held;
        const implied = if (whole) topRun(frame.light_top & update.nonzero[1] & self.light_receipts.absentSky(column, update), frame.count + 2) else 0;
        update.selected[1] &= ~implied;
        self.light_receipts.apply(column, update);
        return .{ .disclosure = disclosure, .selection = selection, .retained = retained, .implied = implied };
    }

    /// Of the set sections, those that go down from the top with none missing.
    fn topRun(sections: u32, count: usize) u32 {
        const above = ~sections << @intCast(32 - count);
        const run: u6 = @min(@clz(above), count);
        const all = (@as(u64, 1) << @intCast(count)) - 1;
        return @intCast(all & ~(all >> run));
    }

    /// Light sections of a column of so many: one below the world and one above.
    fn lightSections(count: usize) u32 {
        return (@as(u32, 1) << @intCast(count + 2)) - 1;
    }

    /// The sections about a column whose biomes its client holds, its own as they are sent now.
    fn biomeNeighbors(self: *const Streaming, player: usize, place: Place, at: Position, own: u32, available: *const [9]u32) [9]u32 {
        var masks: [9]u32 = @splat(0);
        masks[4] = own & available[4];
        if (!self.config.occlusion) return masks;
        for (&masks, available, 0..) |*mask, there, offset| {
            if (offset == 4 or there == 0) continue;
            const beside: Position = .{ .x = at.x + @as(i32, @intCast(offset % 3)) - 1, .z = at.z + @as(i32, @intCast(offset / 3)) - 1 };
            if (@abs(@as(i64, beside.x) - place.center.x) > place.radius or @abs(@as(i64, beside.z) - place.center.z) > place.radius) continue;
            if (!self.choosing.hasSent(player, beside)) continue;
            const column = self.choosing.index(player, beside);
            mask.* = self.choosing.biomes[column] & ~self.choosing.stale[column] & there;
        }
        return masks;
    }

    /// The biome of the sections kept from a player: one it was shown, of the column if it can be.
    fn coverBiome(self: *Streaming, player: usize, frame: *const preparing_module.Frame, shown: *const [9]u32) u16 {
        if (shown[4] != 0) self.biomes[player] = frame.biome[4][@ctz(shown[4])] else for (shown, &frame.biome) |mask, *first| {
            if (mask == 0) continue;
            self.biomes[player] = first[@ctz(mask)];
            break;
        }
        return self.biomes[player] orelse @intCast(self.config.fallback_biome);
    }

    /// The protocol whose chunk packets a player's are, byte for byte: the first with the same id,
    /// layout, writer and delivery variant.
    fn familyOf(self: *Streaming, protocol: i32) i32 {
        const at = for (protocol_wires, 0..) |wire, index| {
            if (wire.number == protocol) break index;
        } else unreachable;
        if (self.families[at]) |known| return known;
        const own = protocol_wires[at];
        const variant = self.delivery_catalog.index(protocol) catch unreachable;
        const found = for (protocol_wires[0..at]) |wire| {
            const other = self.delivery_catalog.index(wire.number) catch continue;
            if (other == variant and wire.chunk_id == own.chunk_id and wire.chunk_writer == own.chunk_writer and std.mem.eql(u8, &wire.chunk_layout, &own.chunk_layout)) break wire.number;
        } else protocol;
        self.families[at] = found;
        return found;
    }

    // Frames that landed behind.

    /// Makes again the frames about to go whose blocks the tick changed since, whoever waited longest
    /// first, as many as a tick has time for. The others go in a tick to come.
    fn repairBehind(self: *Streaming, choices: []const Choice) !void {
        const choosing = &self.choosing;
        var count: usize = 0;
        for (choices) |choice| {
            const entry = &choosing.slots[choice.slot];
            if (!entry.changed.stale() or entry.seen == choosing.tick) continue;
            entry.seen = choosing.tick;
            self.behind[count] = choice.slot;
            count += 1;
        }
        if (count == 0) return;
        const cpu = self.cpu.repair.start();
        defer cpu.end();
        self.counts.behind.add(count);
        std.sort.pdq(u32, self.behind[0..count], choosing, askedFirst);
        var room = Preparing.blockBytes(self.deps.blocks);
        const block = self.deps.sessions.reserveFrames(room) orelse {
            self.counts.left.add(count);
            return;
        };
        self.block_users[self.deps.sessions.log.frames.idOf(block)] = 1;
        const most = @min(count, Repair.columns_max);
        const repaired = for (self.behind[0..most], 0..) |slot, done| {
            if (!try self.repairSlot(slot, block, &room)) break done;
        } else most;
        self.counts.repaired.add(repaired);
        self.counts.left.add(count - repaired);
        self.deps.sessions.trimFrames(block);
        self.dropBlock(block);
    }

    fn askedFirst(choosing: *const Choosing, a: u32, b: u32) bool {
        return choosing.slots[a].asked < choosing.slots[b].asked;
    }

    /// Makes a slot's frame again of the blocks and light in memory. The light is there
    /// (`askForLight`), and blocks that are not have it read again. False without room for it in the
    /// block.
    fn repairSlot(self: *Streaming, slot: u32, block: *parcel.Block, room: *usize) !bool {
        const entry = &self.choosing.slots[slot];
        const frame = &self.preparing.frames[slot];
        const column = entry.column;
        var blocks: repairing.Blocks = .{};
        if (!self.blocksOf(column, frame.count, &blocks)) {
            self.askAgain(slot, entry.lit);
            return true;
        }
        var light: memory_light.Sections = undefined;
        if (entry.changed.light[0] | entry.changed.light[1] != 0) assert(self.deps.lighting.storedLight(column.world, column.x, column.z, &light));
        const frames = &self.deps.sessions.log.frames;
        const bytes = try self.repair.make(frames.whole(frame.bytes, self.frame_bytes), entry.changed, &blocks, &light);
        const view = try self.reader.decode(bytes);
        const all: u32 = @truncate((@as(u64, 1) << @intCast(frame.count)) - 1);
        const entities = self.entity_data.read(.{ .world = column.world, .x = column.x, .z = column.z }, &view, all) catch |err| switch (err) {
            error.ColumnExceedsPacket => {
                self.tooLarge(slot);
                self.askAgain(slot, entry.lit);
                return true;
            },
            else => return err,
        };
        const taken = bytes.len + entities.lengths.len + entities.bytes.len;
        if (taken > room.*) return false;
        room.* -= taken;
        const data = lighting.Lighting.frameData(&view);
        const kinds = blocks.kinds(frame.count, self.preparing.floods.geometry.properties);
        frame.bytes = frames.put(block, bytes);
        frame.entities = .{};
        if (entities.lengths.len != 0) {
            frame.entities = frames.put(block, entities.lengths);
            if (entities.bytes.len != 0) frame.entities.length += frames.put(block, entities.bytes).length;
        }
        frame.sky = kinds.sky;
        frame.stone = kinds.stone;
        frame.light_version = null;
        frame.light = data.masks;
        frame.light_top = data.fullSkyTop();
        entry.changed = .{};
        self.dropFrame(slot);
        frame.block = block;
        self.holdFrame(slot, block);
        return true;
    }

    /// The blocks of a column and the four beside it, false where one is not in memory.
    fn blocksOf(self: *const Streaming, column: Column, count: usize, blocks: *repairing.Blocks) bool {
        const loaded = self.deps.world_blocks orelse return false;
        const minimum = (self.deps.worlds.get(column.world) orelse return false).dimension.minimumSection();
        const offsets = [1][2]i32{.{ 0, 0 }} ++ Feeds.offsets;
        for (offsets, 0..) |offset, at| for (0..count) |index| {
            const place = loaded.place(column.world, column.x + offset[0], minimum + @as(i32, @intCast(index)), column.z + offset[1]) orelse return false;
            const cells = loaded.view(place).blocks;
            if (at == 0) blocks.column[index] = cells else blocks.beside[at - 1][index] = cells;
        };
        return true;
    }

    // The tick's end: who is where, and what is wanted next.

    pub fn endTick(self: *Streaming) !void {
        // Light is patched for the edits of this tick, and goes to those who hold the columns still.
        self.deps.lighting.finishTick();
        const cpu = self.cpu.choose.start();
        defer cpu.end();
        self.look();
        self.choosing.follow();
        try self.sendMoves();
        const room = self.lendBlocks();
        if (!room) self.choosing.letGoStalled();
        self.releaseSlots();
        self.choosing.ask(room, self.preparing.takesMore(self.choosing.given_up));
        self.tellAsks();
        self.preparing.endTick();
    }

    /// Where everybody is now, for whoever chooses, floods and generates for them.
    fn look(self: *Streaming) void {
        for (self.deps.players.activeSlots()) |player| self.tracked.insert(player);
        var looks: usize = 0;
        var updates: usize = 0;
        var at: usize = 0;
        while (at < self.tracked.count) {
            const player = self.tracked.values()[at];
            const record = self.deps.players.records[player];
            const before = self.views[player];
            var view: View = .capture(record);
            const same = before.same(record);
            if (!same) {
                self.biomes[player] = null;
                if (!std.meta.eql(before.handle, view.handle)) self.frontier_debug[player] = false;
            }
            view.frontier_debug = self.frontier_debug[player];
            self.views[player] = view;
            if (before.teleport_id != view.teleport_id) self.visibility.streams[player].prepared_teleport = 0;
            const place = self.placeOf(view);
            const anew = place != null and (!same or !before.ready);
            if (anew) self.choosing.answers[player].radius = -1;
            self.choosing.placed(player, place, anew, record.batches_received);
            const eye: Eye = if (place) |to| .{
                .world = to.world,
                .point = to.point,
                .center = to.center,
                .radius = to.radius,
                .there = true,
                .hides = to.hides,
                .frontier = view.frontier_debug,
            } else .{};
            if (anew or !std.meta.eql(eye, self.eyes[player])) {
                self.eyes[player] = eye;
                self.looks.players[looks] = @intCast(player);
                self.looks.eyes[looks] = eye;
                self.looks.anew[looks] = anew;
                looks += 1;
            }
            if (!same or before.ready != view.ready or !std.meta.eql(before.center, view.center) or before.view_distance != view.view_distance) {
                self.generation_updates[updates] = .{ .player = player, .interest = if (place) |to| .{ .world = to.world, .x = to.center.x, .z = to.center.z, .radius = @intCast(to.radius + 1) } else null };
                updates += 1;
            }
            // Whoever is gone was seen to be: nothing more comes of it until its slot is another's.
            if (record.handle == null) self.gone(player) else at += 1;
        }
        self.preparing.look(self.looks.players[0..looks], self.looks.eyes[0..looks], self.looks.anew[0..looks]);
        self.deps.chunks.generation.updateMany(self.generation_updates[0..updates]);
    }

    fn gone(self: *Streaming, player: usize) void {
        self.closeStream(player);
        self.tracked.remove(player);
    }

    fn placeOf(self: *const Streaming, view: View) ?Place {
        if (view.handle == null or !view.ready) return null;
        const dimension = (self.deps.worlds.get(view.world) orelse return null).dimension;
        const eye = view.eyeSection();
        return .{
            .world = view.world,
            .center = view.center,
            .radius = self.deliveryFor(view.view_distance),
            .count = @intCast(dimension.sectionCount()),
            .eye = .{ eye.x, eye.y - dimension.minimumSection(), eye.z },
            .point = view.eyePoint(),
            .hides = self.config.occlusion and view.occlusion,
        };
    }

    /// What left whoever moved is unloaded, then they are told where their columns are now.
    fn sendMoves(self: *Streaming) !void {
        for (self.choosing.unloads[0..self.choosing.unload_count]) |unload| try self.sendTo(unload.player, writeUnload, .{unload.at});
        for (self.tracked.values()) |player| {
            const view = self.views[player];
            const place = self.choosing.places[player] orelse {
                self.closeStream(player);
                continue;
            };
            const stream = &self.visibility.streams[player];
            const handle = view.handle.?;
            const opened = stream.generation != handle.generation or stream.life != view.life or stream.world != view.world;
            if (opened) {
                const dimension = self.deps.worlds.get(view.world).?.dimension;
                stream.* = .{ .generation = handle.generation, .life = view.life, .world = view.world, .minimum_section = dimension.minimumSection(), .section_count = dimension.sectionCount() };
                self.announced[player] = false;
            }
            if (opened or !std.meta.eql(stream.center, place.center)) {
                stream.center = place.center;
                self.reset.insert(player);
                try self.sendTo(player, writeViewCenter, .{place.center});
            }
            stream.view_distance = place.radius - @as(i32, self.config.prefetch);
            if (!self.announced[player] and view.placed) {
                self.announced[player] = true;
                try self.sendTo(player, writeTerrainReady, .{});
            }
        }
    }

    fn closeStream(self: *Streaming, player: usize) void {
        if (self.visibility.streams[player].generation == 0) return;
        self.visibility.streams[player] = .{};
        self.reset.insert(player);
    }

    fn sendTo(self: *Streaming, player: usize, comptime encode: anytype, arguments: anytype) !void {
        const view = self.views[player];
        self.deps.packets.sendPacket(encode, view.protocol, view.handle.?, arguments, 32) catch |err| switch (err) {
            error.Closed => {},
            else => return err,
        };
    }

    /// Keeps blocks lent for the frames to come. False when there is no memory for one.
    fn lendBlocks(self: *Streaming) bool {
        while (self.lent < Preparing.lent_max) : (self.lent += 1) {
            const block = self.deps.sessions.reserveFrames(Preparing.blockBytes(self.deps.blocks)) orelse return false;
            self.block_users[self.deps.sessions.log.frames.idOf(block)] = 1;
            self.preparing.lend(block);
        }
        return true;
    }

    // What the tick changes.

    /// Simulation thread, as edits are written. A client that sees the section was told by
    /// `block_changes`. One it is hidden from, or whose blocks are not in memory, is sent it again
    /// once it is seen, and a frame on its way is behind.
    fn blocksChanged(self: *Streaming, section: chunks.Section, edits: []const chunks.BlockEdit, previous: []const u16) void {
        assert(edits.len == previous.len);
        if (!self.inWorld(section)) return;
        self.preparing.blocksChanged(section, edits, previous);
        const there = self.inMemory(section);
        self.sectionChanged(section, there);
        // An edit that hides or shows blocks of the sections beside changes what is sent of those.
        const table = self.repair.baking.table;
        var beside: [6]bool = @splat(false);
        for (edits, previous) |edit, old| {
            if ((table[edit.state] ^ table[old]) & section_hull.occluder == 0) continue;
            const cell = [3]u16{ edit.index % 16, edit.index / 256, edit.index / 16 % 16 };
            for (cell, 0..) |along, axis| {
                if (along == 0) beside[axis * 2] = true;
                if (along == 15) beside[axis * 2 + 1] = true;
            }
        }
        for (beside, 0..) |some, side| {
            if (!some) continue;
            var other = section;
            const step: i32 = if (side % 2 == 0) -1 else 1;
            switch (side / 2) {
                0 => other.x += step,
                1 => other.y += step,
                else => other.z += step,
            }
            if (self.inWorld(other)) self.sectionChanged(other, there and self.inMemory(other));
        }
    }

    pub fn inWorld(self: *const Streaming, section: chunks.Section) bool {
        const dimension = (self.deps.worlds.get(section.world) orelse return false).dimension;
        const offset = section.y - dimension.minimumSection();
        return offset >= 0 and offset < dimension.sectionCount();
    }

    fn inMemory(self: *const Streaming, section: chunks.Section) bool {
        const loaded = self.deps.world_blocks orelse return false;
        return loaded.place(section.world, section.x, section.y, section.z) != null;
    }

    /// What is sent of a section changed. `told` if whoever sees it is told of the blocks.
    pub fn sectionChanged(self: *Streaming, section: chunks.Section, told: bool) void {
        const column: Column = .{ .world = section.world, .x = section.x, .z = section.z };
        const holders = self.choosing.holdersAt(column) orelse return;
        const minimum = self.deps.worlds.get(section.world).?.dimension.minimumSection();
        const bit = @as(u32, 1) << @intCast(section.y - minimum);
        const at: Position = .{ .x = section.x, .z = section.z };
        self.choosing.changedIn(column, .{ .blocks = bit });
        for (holders, 0..) |word, index| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const player = index * 64 + @ctz(bits);
                if (told and self.choosing.occluded[self.choosing.index(player, at)] & bit == 0) continue;
                self.choosing.outdate(player, at, bit);
            }
        }
    }

    /// Simulation thread, from the lighting service. Patches changed these sections of a column.
    /// Whoever holds it is sent them where its client can't tell itself, or owed all its light where
    /// they do not go on what it holds.
    fn lightPatched(raw: *anyopaque, world: u32, x: i32, z: i32, sections: [2]u32, beside: [4]u32) void {
        const self: *Streaming = @ptrCast(@alignCast(raw));
        const column: Column = .{ .world = world, .x = x, .z = z };
        const at: Position = .{ .x = x, .z = z };
        const holders = self.choosing.holdersAt(column) orelse return;
        self.choosing.changedIn(column, .{ .light = sections });
        for (holders) |word| {
            if (word != 0) break;
        } else return;
        var light: memory_light.Sections = undefined;
        if (!self.deps.lighting.storedLight(world, x, z, &light)) return self.oweLight(column);
        const count = self.deps.worlds.get(world).?.dimension.sectionCount() + 2;
        var stored: [4]memory_light.Sections = undefined;
        var neighbours: [4]?*const memory_light.Sections = undefined;
        for (&stored, &neighbours, Feeds.offsets) |*held, *neighbour, offset| {
            neighbour.* = if (self.deps.lighting.storedLight(world, x + offset[0], z + offset[1], held)) held else null;
        }
        const feeds: Feeds = .of(sections, beside, count, &light, neighbours);
        var target_count: usize = 0;
        for (holders, 0..) |word, index| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const player: u32 = @intCast(index * 64 + @ctz(bits));
                if (!self.views[player].same(self.deps.players.records[player]) or !self.owesLight(player, at, sections, &feeds)) continue;
                const held = self.choosing.index(player, at);
                const occluded = self.choosing.occluded[held];
                // Sections it sees that it lacks come with the column again, and all its light then.
                if (self.choosing.stale[held] & ~occluded != 0) {
                    self.owe(player, at);
                    continue;
                }
                self.light_targets[target_count] = .{ .player = player, .occluded = occluded };
                target_count += 1;
            }
        }
        const targets = self.light_targets[0..target_count];
        std.sort.pdq(LightTarget, targets, {}, occludedFirst);
        var first: usize = 0;
        while (first < targets.len) {
            var end = first + 1;
            while (end < targets.len and targets[end].occluded == targets[first].occluded) end += 1;
            self.sendLight(column, sections, count, &light, targets[first..end]);
            first = end;
        }
    }

    fn occludedFirst(_: void, a: LightTarget, b: LightTarget) bool {
        return if (a.occluded != b.occluded) a.occluded < b.occluded else a.player < b.player;
    }

    /// Sections of a column's light to players the same of its sections are hidden from. Without room
    /// for it they are owed it, and are sent all of it with the column.
    fn sendLight(self: *Streaming, column: Column, sections: [2]u32, count: usize, light: *const memory_light.Sections, to: []const LightTarget) void {
        const at: Position = .{ .x = column.x, .z = column.z };
        self.writeLight(at, sections, count, light, to) catch |err| {
            if (err != error.NoRoom) std.log.warn("event=light_update_failed world={d} x={d} z={d} reason={t}", .{ column.world, at.x, at.z, err });
            for (to) |target| self.owe(target.player, at);
        };
    }

    fn writeLight(self: *Streaming, at: Position, sections: [2]u32, count: usize, light: *const memory_light.Sections, to: []const LightTarget) !void {
        const occluded = to[0].occluded;
        const selection = (~occluded << 1 | 1 | @as(u32, 1) << @intCast(count - 1)) & (sections[0] | sections[1]) & ((@as(u32, 1) << @intCast(count)) - 1);
        // All of it is hidden from them. Showing it sends its light.
        if (selection == 0) return;
        var masks: [2]u32 = .{ 0, 0 };
        for (&masks, sections, 0..) |*mask, changed, layer| {
            var bits = changed;
            while (bits != 0) : (bits &= bits - 1) {
                // A dense section holds more than one level, so some cell is lit.
                const lit = switch (light.light[layer][@ctz(bits)]) {
                    .uniform => |level| level != 0,
                    .dense => true,
                };
                if (lit) mask.* |= bits & -%bits;
            }
        }
        var data: lighting.Data = .{ .source = .{ .patched = light }, .count = count, .masks = masks, .disclosure = ~occluded, .selection = selection };
        var update = self.light_receipts.capture(data);
        var retained: [2]u32 = @splat(std.math.maxInt(u32));
        for (to, self.targets[0..to.len]) |target, *recipient| {
            const known = self.light_receipts.retained(self.choosing.index(target.player, at), update);
            for (&retained, known) |*bits, held| bits.* &= held;
            const view = self.views[target.player];
            recipient.* = .{ .handle = view.handle.?, .protocol = view.protocol };
        }
        // A section only the other layer changed in keeps the client's copy of this one.
        for (&retained, &update.selected, sections) |*kept, *selected, changed| {
            kept.* |= selection & ~changed;
            selected.* &= ~kept.*;
        }
        data.retained = retained;
        const bytes = light_update_header + data.encodedSize();
        // One packet for each protocol among them. Whoever it had no room for would be cut off.
        const written = @min(to.len, protocol_wires.len);
        if (!self.deps.sessions.hasRoomFor(.{ .packets = written, .recipients = to.len, .bytes = written * bytes })) return error.NoRoom;
        try self.deps.packets.fanout(lighting.writeUpdate, self.targets[0..to.len], .{ at.x, at.z, data }, bytes, self.delivered[0..to.len]);
        for (to) |target| self.light_receipts.apply(self.choosing.index(target.player, at), update);
    }

    /// Simulation thread, from the lighting service. No patch could follow an edit, so the light of the
    /// nine columns around it is gone from memory.
    fn lightUnlit(raw: *anyopaque, world: u32, x: i32, z: i32) void {
        const self: *Streaming = @ptrCast(@alignCast(raw));
        for (0..9) |offset| self.oweLight(.{
            .world = world,
            .x = std.math.add(i32, x, @as(i32, @intCast(offset % 3)) - 1) catch continue,
            .z = std.math.add(i32, z, @as(i32, @intCast(offset / 3)) - 1) catch continue,
        });
    }

    /// A column's light changed, and which of it is not known.
    fn oweLight(self: *Streaming, column: Column) void {
        const holders = self.choosing.holdersAt(column) orelse return;
        const count = (self.deps.worlds.get(column.world) orelse return).dimension.sectionCount();
        self.choosing.changedIn(column, .{ .light = @splat(lightSections(count)) });
        const at: Position = .{ .x = column.x, .z = column.z };
        for (holders, 0..) |word, index| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const player = index * 64 + @ctz(bits);
                if (self.owesLight(player, at, @splat(std.math.maxInt(u32)), null)) self.owe(player, at);
            }
        }
    }

    fn owe(self: *Streaming, player: usize, at: Position) void {
        const slot = self.choosing.grid.bit(player, at);
        self.light_owed[slot.word] |= slot.mask;
        self.choosing.want(player, at);
    }

    /// Whether a holder's client is owed a column's changed light. Vanilla sends it only where the
    /// column is on the border of what a player holds (ChunkMap.isChunkOnTrackedBorder): a client
    /// relights the rest itself from the block changes it is sent. A client holds a section hidden
    /// from its player as air lit 0, so it relights a changed section beside one wrongly only where
    /// the hidden section's face feeds it (`Feeds`): then it is owed too. Without `feeds`, which
    /// sections changed and what feeds them is not known, so any hidden section in the column or
    /// one beside it owes it.
    fn owesLight(self: *const Streaming, player: usize, at: Position, changed: [2]u32, feeds: ?*const Feeds) bool {
        for (0..9) |offset| {
            if (offset == 4) continue;
            if (!self.choosing.hasSent(player, .{ .x = at.x + @as(i32, @intCast(offset % 3)) - 1, .z = at.z + @as(i32, @intCast(offset / 3)) - 1 })) return true;
        }
        // Light section i lies over block section i - 1, and those beyond the world are never hidden.
        const hidden = self.hiddenLight(player, at);
        const known = feeds orelse {
            if (hidden != 0) return true;
            for (Feeds.offsets) |offset| {
                if (self.hiddenLight(player, .{ .x = at.x + offset[0], .z = at.z + offset[1] }) != 0) return true;
            }
            return false;
        };
        // The changed sections the client holds, relit from what lies beside them.
        const shown = (changed[0] | changed[1]) & ~hidden;
        if (shown & ((hidden & known.down) >> 1) != 0) return true;
        if (shown & ((hidden & known.up) << 1) != 0) return true;
        for (Feeds.offsets, known.sides) |offset, side| {
            if (shown & side & self.hiddenLight(player, .{ .x = at.x + offset[0], .z = at.z + offset[1] }) != 0) return true;
        }
        return false;
    }

    /// The light sections over the sections of a column hidden from a player.
    fn hiddenLight(self: *const Streaming, player: usize, at: Position) u32 {
        return (self.choosing.occluded[self.choosing.index(player, at)] & self.choosing.places[player].?.all()) << 1;
    }

    // Placing players.

    fn teleportReady(self: *Streaming, player: *const players.Players.Player) bool {
        const handle = player.handle.?;
        const stream = self.visibility.streams[handle.index];
        assert(player.stage == .teleport);
        // A replayed tick places whom the tick it replays placed.
        const inputs = self.deps.inputs;
        if (inputs.replaying()) return inputs.holds(.teleport, handle.index);
        const ready = stream.generation == handle.generation and stream.life == player.life and stream.prepared_teleport == player.teleport_id;
        if (ready) inputs.note(.{ .kind = .teleport, .sequence = handle.index });
        return ready;
    }

    /// Whether a player's client holds what lies about it where it is to stand.
    fn placementReady(self: *const Streaming, player: usize) bool {
        const choosing = &self.choosing;
        const place = choosing.places[player] orelse return false;
        if (choosing.delivered[player] == 0 or !std.meta.eql(place.center, self.views[player].center)) return false;
        for (0..9) |offset| {
            const beside = chunk_horizon.spiral(offset);
            const at: Position = .{ .x = place.eye[0] + beside.x, .z = place.eye[2] + beside.z };
            const near = place.near(at);
            if (near == 0 or !choosing.within(player, at)) continue;
            const column = choosing.index(player, at);
            // Past where worlds end there is none to wait for.
            if (choosing.rows[column] == none) continue;
            if (!choosing.hasSent(player, at)) return false;
            if (near & (choosing.occluded[column] | ~choosing.disclosed[column] | choosing.stale[column]) != 0) return false;
        }
        return true;
    }

    // What players hold, for the rest of the tick.

    /// What changed since the last time is told to those who follow it, once a tick.
    fn handOver(self: *Streaming) void {
        const visibility = &self.visibility;
        const choosing = &self.choosing;
        for (visibility.changed_words.values()) |word| visibility.changed[word] = 0;
        visibility.changed_words.clear();
        visibility.reset.clear();
        for (choosing.touched.values()) |word| {
            visibility.changed[word] = choosing.changed[word];
            choosing.changed[word] = 0;
            visibility.changed_words.insert(word);
        }
        choosing.touched.clear();
        for (self.reset.values()) |player| visibility.reset.insert(player);
        self.reset.clear();
    }

    pub const Visibility = struct {
        reset: IndexSet,
        /// Cells that may show something else than before, and the words of them.
        changed: []u64,
        changed_words: IndexSet,
        streams: []Snapshot,
        sent: []u64,
        occluded: []u32,
        grid: chunk_horizon.Index,
        radius: i32,

        pub fn viewCenter(self: *const Visibility, player: usize) Position {
            return self.streams[player].center;
        }

        pub fn sectionVisible(self: *const Visibility, player: usize, record: *const players.Players.Player, section: chunks.Section) bool {
            if (!self.visible(player, record, section.world, section.x, section.z)) return false;
            const stream = &self.streams[player];
            const offset = std.math.clamp(section.y - stream.minimum_section, 0, @as(i32, @intCast(stream.section_count)) - 1);
            const slot = player * self.grid.columns + self.grid.at(.{ .x = section.x, .z = section.z });
            return self.occluded[slot] & (@as(u32, 1) << @intCast(offset)) == 0;
        }

        /// A column of a subject, placed in the grid once for every player it is checked for.
        const Cell = struct {
            at: Position,
            slot: usize,

            fn init(grid: chunk_horizon.Index, x: i32, z: i32) Cell {
                return .{ .at = .{ .x = x, .z = z }, .slot = grid.at(.{ .x = x, .z = z }) };
            }
        };

        /// What a subject shows of itself: its box in a world, the column it stands in when that
        /// must be sent, and a block whose section must be shown too.
        pub const Sight = struct {
            world: u32,
            bounds: geometry_bounds.Box,
            column: ?Position = null,
            block: ?[3]i32 = null,
        };

        /// Of `audience`, keeps those shown a section the sight's box touches, its column and its
        /// block's section when it has them: who sees an entity, and the block a player digs. The
        /// columns are placed once for everyone, so each player costs its own bits alone.
        pub fn filter(self: *const Visibility, records: []const players.Players.Player, sight: Sight, audience: bit_sets.Row) void {
            const bounds = sight.bounds;
            bounds.validate();
            // The widest entity, the ender dragon, is 16 blocks across, so a box touches at most
            // two columns each way.
            var places: [4]Cell = undefined;
            var count: usize = 0;
            var z = @divFloor(bounds.minimum[2], 16);
            while (z <= @divFloor(bounds.maximum[2] - 1, 16)) : (z += 1) {
                var x = @divFloor(bounds.minimum[0], 16);
                while (x <= @divFloor(bounds.maximum[0] - 1, 16)) : (x += 1) {
                    assert(count < places.len);
                    places[count] = .init(self.grid, x, z);
                    count += 1;
                }
            }
            const low = @divFloor(bounds.minimum[1], 16);
            const high = @divFloor(bounds.maximum[1] - 1, 16);
            const column: ?Cell = if (sight.column) |at| .init(self.grid, at.x, at.z) else null;
            const target: ?Cell = if (sight.block) |point| .init(self.grid, @divFloor(point[0], 16), @divFloor(point[2], 16)) else null;
            const target_y = if (sight.block) |point| @divFloor(point[1], 16) else 0;
            var members = audience.view().iterator();
            while (members.next()) |player| {
                const record = &records[player];
                const stream = &self.streams[player];
                const keep = keep: {
                    if (!self.streamShown(player, record, sight.world)) break :keep false;
                    if (column) |place| if (!self.columnShown(player, place.at, place.slot)) break :keep false;
                    const last = stream.minimum_section + @as(i32, @intCast(stream.section_count)) - 1;
                    const first_offset: u5 = @intCast(std.math.clamp(low, stream.minimum_section, last) - stream.minimum_section);
                    const last_offset: u5 = @intCast(std.math.clamp(high, stream.minimum_section, last) - stream.minimum_section);
                    const sections = (@as(u32, std.math.maxInt(u32)) >> (31 - last_offset)) & (@as(u32, std.math.maxInt(u32)) << first_offset);
                    const occluded = self.occluded[player * self.grid.columns ..][0..self.grid.columns];
                    const seen = for (places[0..count]) |place| {
                        if (self.columnShown(player, place.at, place.slot) and ~occluded[place.slot] & sections != 0) break true;
                    } else false;
                    if (!seen) break :keep false;
                    const place = target orelse break :keep true;
                    const offset: u5 = @intCast(std.math.clamp(target_y - stream.minimum_section, 0, @as(i32, @intCast(stream.section_count)) - 1));
                    break :keep self.columnShown(player, place.at, place.slot) and occluded[place.slot] & (@as(u32, 1) << offset) == 0;
                };
                if (!keep) audience.remove(player);
            }
        }

        pub fn visible(self: *const Visibility, player: usize, record: *const players.Players.Player, world: u32, x: i32, z: i32) bool {
            return self.streamShown(player, record, world) and self.columnShown(player, .{ .x = x, .z = z }, self.grid.at(.{ .x = x, .z = z }));
        }

        /// Whether the player's stream is the one of its life in `world` and is under way.
        fn streamShown(self: *const Visibility, player: usize, record: *const players.Players.Player, world: u32) bool {
            const stream = &self.streams[player];
            const handle = record.handle orelse return false;
            return record.world == world and stream.world == world and stream.generation == handle.generation and stream.life == record.life;
        }

        /// Whether the column at grid `slot` lies in the player's view and was sent it.
        fn columnShown(self: *const Visibility, player: usize, at: Position, slot: usize) bool {
            const stream = &self.streams[player];
            const word = player * self.grid.words + slot / 64;
            return chunk_horizon.contains(self.radiusOf(stream.*), stream.center, at) and self.sent[word] & (@as(u64, 1) << @intCast(slot % 64)) != 0;
        }

        /// How far the player sees: its own view distance, within the server's.
        fn radiusOf(self: *const Visibility, stream: Snapshot) i32 {
            return @min(stream.view_distance, self.radius);
        }
    };

    /// What clients hold, as it is now. What changed of it is told once a tick, ahead of those who
    /// follow it.
    pub fn snapshotVisibility(self: *Streaming) *const Visibility {
        return &self.visibility;
    }

    /// The farthest any player is sent columns: the server's view distance and the prefetch band.
    pub fn deliveryRadius(self: *const Streaming) i32 {
        return self.choosing.config.radius;
    }

    /// How far columns go out for a view distance, within the server's: with the prefetch band.
    fn deliveryFor(self: *const Streaming, view_distance: i32) i32 {
        return @min(view_distance, self.deps.players.config.render_distance) + @as(i32, self.config.prefetch);
    }

    /// Whether the player's client was sent a column its view takes, null for a column outside the
    /// view or a player not sent any yet: what measures how long a column waits to go out.
    pub fn sentInView(self: *const Streaming, player: usize, at: Position) ?bool {
        const view = self.views[player];
        if (self.choosing.places[player] == null) return null;
        if (!chunk_horizon.contains(@min(view.view_distance, self.deps.players.config.render_distance), view.center, at)) return null;
        return self.choosing.hasSent(player, at);
    }

    /// Nothing is left to send a player: its client holds what it sees. For tests and benches.
    pub fn settled(self: *const Streaming, player: usize) bool {
        return self.choosing.settled(player);
    }

    pub fn allSettled(self: *const Streaming) bool {
        for (self.tracked.values()) |player| if (!self.settled(player)) return false;
        return true;
    }

    /// No client is owed light, and light in memory waits for nothing.
    pub fn lightSettled(self: *const Streaming) bool {
        for (self.light_owed) |word| if (word != 0) return false;
        return self.deps.lighting.memoryIdle();
    }

    /// Whether what is sent of a section within a player's reach is still to be made true, and what it
    /// is then marked as. Its column has to be here, and what the player sees of it current.
    pub fn takeTruth(self: *Streaming, player: usize, section: chunks.Section) bool {
        const at: Position = .{ .x = section.x, .z = section.z };
        if (!self.choosing.hasSent(player, at) or !self.inWorld(section)) return false;
        const column = self.choosing.index(player, at);
        const occluded = self.choosing.occluded[column];
        if (self.choosing.stale[column] & ~occluded != 0) return false;
        const bit = @as(u32, 1) << @intCast(section.y - self.visibility.streams[player].minimum_section);
        if ((occluded | self.choosing.truthful[column]) & bit != 0 or !self.inMemory(section)) return false;
        self.choosing.truthful[column] |= bit;
        return true;
    }

    /// What a client in a test or a bench does with a packet it takes: acknowledges each batch
    /// of chunks it closes, as fast as it comes.
    pub fn clientsTook(self: *Streaming, taken: sessions.Service.Taken) void {
        // The packet id that closes a batch, a varint and all the two share, written once for each
        // protocol met: every packet goes past this, to every recipient.
        var buffer: [16]u8 = undefined;
        var protocol: ?i32 = null;
        var closing_id: []const u8 = &.{};
        var pieces = sessions.Pieces.ofBytes(taken.bytes, taken.meta.pieces);
        while (pieces.next()) |bytes| {
            var recipients = taken.recipients.iterator();
            while (recipients.next()) |handle| {
                const player = &self.deps.players.records[handle.index];
                if (protocol != player.protocol) {
                    const closing = self.deps.packets.writePacket(writeBatchFinished, player.protocol, &buffer, .{0}) catch continue;
                    var last: usize = 0;
                    while (closing[last] & 0x80 != 0) last += 1;
                    closing_id = closing[0 .. last + 1];
                    protocol = player.protocol;
                }
                // The first byte rules out nearly every packet without a call.
                if (bytes.len >= closing_id.len and bytes[0] == closing_id[0] and std.mem.eql(u8, bytes[0..closing_id.len], closing_id)) player.batches_received +%= 1;
            }
        }
    }

    // The debug view.

    pub fn attachDebug(self: *Streaming, slots: []streaming_debug.Slot) void {
        assert(self.debug_slots.len == 0 and slots.len != 0);
        self.debug_slots = slots;
    }

    /// Has a player shown where its view ends, or no more. False if it is not here.
    pub fn debugFrontier(self: *Streaming, handle: sessions.Handle, enabled: bool) bool {
        if (handle.index >= self.views.len or !std.meta.eql(self.views[handle.index].handle, handle)) return false;
        if (self.frontier_debug[handle.index] == enabled) return true;
        self.frontier_debug[handle.index] = enabled;
        self.repaint(handle.index);
        return true;
    }

    /// Columns painted otherwise than the view now ends are sent again.
    fn repaint(self: *Streaming, player: usize) void {
        const choosing = &self.choosing;
        const place = choosing.places[player] orelse return;
        for (0..choosing.grid.columns) |cell| {
            const at = choosing.positionOf(place.center, cell);
            if (!choosing.hasSent(player, at)) continue;
            const painted = if (self.frontier_debug[player]) self.frontierAt(player, at) & ~place.near(at) & place.all() else 0;
            if (painted != choosing.painted[player * choosing.grid.columns + cell]) choosing.want(player, at);
        }
    }

    fn frontierAt(self: *const Streaming, player: usize, at: Position) u32 {
        const answer = &self.choosing.answers[player];
        return if (answer.at(at)) |index| answer.frontier[index] else 0;
    }

    pub fn requestDebug(self: *Streaming, index: usize, handle: sessions.Handle, world: u32, life: u32) void {
        const slot = &self.debug_slots[index];
        if (!std.meta.eql(slot.handle, handle) or slot.world != world or slot.life != life) slot.* = .{};
        slot.handle = handle;
        slot.world = world;
        slot.life = life;
        slot.requested = true;
    }

    pub fn readDebug(self: *const Streaming, index: usize, handle: sessions.Handle, world: u32, life: u32, output: *streaming_debug.Snapshot) bool {
        const slot = &self.debug_slots[index];
        if (!slot.ready or !std.meta.eql(slot.handle, handle) or slot.world != world or slot.life != life) return false;
        output.* = slot.snapshot;
        return true;
    }

    pub fn clearDebug(self: *Streaming, index: usize) void {
        self.debug_slots[index] = .{};
    }

    fn publishDebug(self: *const Streaming) void {
        const choosing = &self.choosing;
        for (self.debug_slots) |*slot| {
            if (!slot.requested) continue;
            const handle = slot.handle orelse continue;
            if (handle.index >= self.views.len) continue;
            const view = self.views[handle.index];
            const place = choosing.places[handle.index] orelse continue;
            if (!std.meta.eql(view.handle, handle) or view.world != slot.world or view.life != slot.life) continue;
            const stream = self.visibility.streams[handle.index];
            const answer = &choosing.answers[handle.index];
            const known = place.hides and answer.radius >= 0;
            const eye = view.eyeSection();
            const snapshot = &slot.snapshot;
            snapshot.* = .{
                .world = view.world,
                .life = view.life,
                .epoch = choosing.tick,
                .cell = .{ eye.x, eye.y, eye.z },
                .source = if (known) answer.source.bounds() else null,
                .component = if (known) answer.source.component else 0,
                .occlusion_active = known,
                .queued_columns = choosing.delivered[handle.index],
                .total_columns = chunk_horizon.count(place.radius),
            };
            const middle_y = @divFloor(view.eye_min[1], 16);
            for (0..streaming_debug.Snapshot.capacity) |i| {
                const at: Position = .{ .x = view.center.x + @as(i32, @intCast(i % 3)) - 1, .z = view.center.z + @as(i32, @intCast(i / 3 % 3)) - 1 };
                const y = middle_y + @as(i32, @intCast(i / 9)) - 1;
                const offset = y - stream.minimum_section;
                if (offset < 0 or offset >= stream.section_count) continue;
                const bit = @as(u32, 1) << @intCast(offset);
                // After a teleport the view is where the player is and its columns are still where it
                // was. Nothing is known there about columns around the view.
                const sent = choosing.hasSent(handle.index, at);
                const column = if (sent) choosing.index(handle.index, at) else 0;
                snapshot.sections[snapshot.count] = .{
                    .bounds = .{ .minimum = .{ at.x * 16, y * 16, at.z * 16 }, .maximum = .{ at.x * 16 + 16, y * 16 + 16, at.z * 16 + 16 } },
                    .status = streaming_debug.Status.classify(sent, sent and choosing.occluded[column] & bit == 0, sent and choosing.disclosed[column] & bit != 0, sent and choosing.stale[column] & ~choosing.occluded[column] != 0),
                };
                snapshot.count += 1;
            }
            slot.ready = true;
            slot.requested = false;
        }
    }

    // Packets.

    fn writeBatchStart(packet: wire_1_21_5.play.toClient.packet_chunk_batch_start.Writer) ![]u8 {
        return packet.finish();
    }

    fn writeBatchFinished(packet: wire_1_21_5.play.toClient.packet_chunk_batch_finished.Writer, size: u32) ![]u8 {
        return (try packet.batchSize(@intCast(size))).finish();
    }

    fn writeUnload(packet: wire_1_21_5.play.toClient.packet_forget_level_chunk.Writer, at: Position) ![]u8 {
        return (try packet.pos(.{ .z = at.z, .x = at.x })).finish();
    }

    fn writeTerrainReady(packet: wire_1_21_5.play.toClient.packet_game_event.Writer) ![]u8 {
        return (try (try packet.id(13)).param(0)).finish();
    }

    fn writeViewCenter(packet: wire_1_21_5.play.toClient.packet_set_chunk_cache_center.Writer, at: Position) ![]u8 {
        return (try (try packet.x(at.x)).z(at.z)).finish();
    }
};

test "a filtered audience keeps whoever sees a section of the box, its column and its block, one at a time" {
    const allocator = std.testing.allocator;
    const count = 16;
    const grid = comptime chunk_horizon.Index.init(7);
    var streams: [count]Streaming.Snapshot = undefined;
    var records: [count]players.Players.Player = undefined;
    var sent: [count * grid.words]u64 = undefined;
    var occluded: [count * grid.columns]u32 = undefined;
    var snapshot: Streaming.Visibility = .{ .occluded = &occluded, .reset = undefined, .changed = undefined, .changed_words = undefined, .streams = &streams, .sent = &sent, .grid = grid, .radius = 3 };
    var audience = try bit_sets.Matrix.init(allocator, 1, count);
    defer audience.deinit(allocator);
    var random = std.Random.DefaultPrng.init(0xf117e7);
    const rng = random.random();
    for (0..2000) |_| {
        for (&streams, &records, 0..) |*stream, *record, index| {
            stream.* = .{
                .generation = rng.uintLessThan(u32, 2) + 1,
                .life = rng.uintLessThan(u32, 2),
                .world = rng.uintLessThan(u32, 2),
                .center = .{ .x = rng.intRangeAtMost(i32, -3, 3), .z = rng.intRangeAtMost(i32, -3, 3) },
                .minimum_section = rng.intRangeAtMost(i32, -4, 0),
                .section_count = rng.intRangeAtMost(usize, 1, 24),
                .view_distance = rng.intRangeAtMost(i32, 0, 4),
            };
            record.* = .{ .handle = if (rng.uintLessThan(u8, 8) == 0) null else .{ .index = @intCast(index), .generation = rng.uintLessThan(u32, 2) + 1 }, .world = stream.world, .life = rng.uintLessThan(u32, 2) };
            if (rng.uintLessThan(u8, 8) == 0) record.world ^= 1;
        }
        rng.bytes(std.mem.sliceAsBytes(&sent));
        // Mostly shown, so a few occluded sections decide.
        for (&occluded) |*mask| mask.* = rng.int(u32) & rng.int(u32) & rng.int(u32);
        // An entity's box, from its feet up its height and as wide as the widest, the column it
        // stands in, and maybe a block it digs.
        const feet: [3]f64 = .{ rng.float(f64) * 96 - 48, rng.float(f64) * 512 - 128, rng.float(f64) * 96 - 48 };
        const half = if (rng.uintLessThan(u8, 4) == 0) rng.float(f64) * 8 else 0.3;
        const bounds: geometry_bounds.Box = .{
            .minimum = .{ @intFromFloat(@floor(feet[0] - half)), @intFromFloat(@floor(feet[1])), @intFromFloat(@floor(feet[2] - half)) },
            .maximum = .{ @intFromFloat(@ceil(feet[0] + half)), @intFromFloat(@ceil(feet[1] + 1.8)), @intFromFloat(@ceil(feet[2] + half)) },
        };
        const column: ?Streaming.Position = if (rng.boolean()) .{ .x = @intFromFloat(@floor(feet[0] / 16)), .z = @intFromFloat(@floor(feet[2] / 16)) } else null;
        const block: ?[3]i32 = if (rng.boolean()) .{ bounds.minimum[0] + rng.intRangeAtMost(i32, -6, 6), bounds.minimum[1] + rng.intRangeAtMost(i32, -6, 6), bounds.minimum[2] + rng.intRangeAtMost(i32, -6, 6) } else null;
        const world = rng.uintLessThan(u32, 2);
        const row = audience.row(0);
        row.clear();
        for (0..count) |index| if (rng.uintLessThan(u8, 4) != 0) row.insert(index);
        var expected: [count]bool = undefined;
        for (&expected, 0..) |*keep, player| {
            // One player and one section at a time.
            const stream = streams[player];
            const radius = @min(stream.view_distance, snapshot.radius);
            const last = stream.minimum_section + @as(i32, @intCast(stream.section_count)) - 1;
            var seen = false;
            var z = @max(@divFloor(bounds.minimum[2], 16), stream.center.z - radius);
            while (z <= @min(@divFloor(bounds.maximum[2] - 1, 16), stream.center.z + radius)) : (z += 1) {
                var x = @max(@divFloor(bounds.minimum[0], 16), stream.center.x - radius);
                while (x <= @min(@divFloor(bounds.maximum[0] - 1, 16), stream.center.x + radius)) : (x += 1) {
                    var y = std.math.clamp(@divFloor(bounds.minimum[1], 16), stream.minimum_section, last);
                    while (y <= std.math.clamp(@divFloor(bounds.maximum[1] - 1, 16), stream.minimum_section, last)) : (y += 1) {
                        seen = seen or snapshot.sectionVisible(player, &records[player], .{ .world = world, .x = x, .y = y, .z = z });
                    }
                }
            }
            if (column) |at| seen = seen and snapshot.visible(player, &records[player], world, at.x, at.z);
            if (block) |point| seen = seen and snapshot.sectionVisible(player, &records[player], .{ .world = world, .x = @divFloor(point[0], 16), .y = @divFloor(point[1], 16), .z = @divFloor(point[2], 16) });
            keep.* = row.view().contains(player) and seen;
        }
        snapshot.filter(&records, .{ .world = world, .bounds = bounds, .column = column, .block = block }, row);
        for (expected, 0..) |keep, player| try std.testing.expectEqual(keep, row.view().contains(player));
    }
}

test "a face feeds the section across it where a cell of it holds light 2 or more" {
    var bytes: [memory_light.section_bytes]u8 = undefined;
    const faces = [_]Streaming.Feeds.Face{ .top, .bottom, .east, .west, .south, .north };
    // One cell on each face, lit 2 in the even or odd half of its byte, the rest lit 1: only the
    // face it lies on feeds.
    const cells = [_][3]usize{ .{ 5, 15, 9 }, .{ 6, 0, 3 }, .{ 15, 7, 2 }, .{ 0, 11, 14 }, .{ 4, 3, 15 }, .{ 9, 12, 0 } };
    for (cells) |cell| {
        @memset(&bytes, 0x11);
        const index = cell[1] * 256 + cell[2] * 16 + cell[0];
        bytes[index / 2] = if (index % 2 == 0) 0x12 else 0x21;
        for (faces) |other| {
            const on = switch (other) {
                .top => cell[1] == 15,
                .bottom => cell[1] == 0,
                .east => cell[0] == 15,
                .west => cell[0] == 0,
                .south => cell[2] == 15,
                .north => cell[2] == 0,
            };
            try std.testing.expectEqual(on, Streaming.Feeds.lit(.{ .dense = &bytes }, other));
        }
    }
    try std.testing.expect(!Streaming.Feeds.lit(.{ .uniform = 1 }, .top));
    try std.testing.expect(Streaming.Feeds.lit(.{ .uniform = 2 }, .north));

    // A column with sections 2 and 3 changed, a lit section 1 under them and a dark section 4
    // over them, a lit neighbour to the west, a dark one to the east whose sections 1 and 2 changed
    // with it, and one whose light is not in memory to the south.
    var light: memory_light.Sections = undefined;
    for (&light.light) |*layer| for (layer) |*section| {
        section.* = .{ .uniform = 0 };
    };
    light.light[1][1] = .{ .uniform = 15 };
    var west = light;
    west.light[0][3] = .{ .uniform = 14 };
    const dark = light;
    const feeds: Streaming.Feeds = .of(.{ 0b1000, 0b100 }, .{ 0, 0b0110, 0, 0 }, 6, &light, .{ &west, &dark, &dark, null });
    // Section 2 feeds 3 and 3 feeds 2, as both changed and may have fed each other before.
    try std.testing.expectEqual(@as(u32, 0b0110), feeds.up);
    try std.testing.expectEqual(@as(u32, 0b1000), feeds.down);
    // The east's section 2 changed beside a changed section, so may have fed it before.
    try std.testing.expectEqual([4]u32{ 0b1000, 0b0100, 0, 0b1100 }, feeds.sides);
}
