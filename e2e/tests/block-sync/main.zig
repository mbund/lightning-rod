const std = @import("std");
const lightning_rod = @import("lightning_rod");
const protocols = @import("protocols");
const BlockEdit = @import("chunks").BlockEdit;
const BlockChanges = @import("terrain").block_changes.BlockChanges;
const Chunks = @import("chunks").Chunks;
const Players = @import("players").players.Players;
const SectionEdits = @import("chunks").SectionEdits;
const Streaming = @import("terrain").streaming.Streaming;
const e2e = @import("e2e");
const sessions = @import("sessions");

pub fn main(init: std.process.Init) !void {
    const plugins = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.replace(e2e.profile.plugins(), .{
            lightning_rod.plugin.configured(Streaming, .{ .occlusion = false }),
        }),
        lightning_rod.plugin.configured(Probe, .{}),
    });
    try e2e.profile.run(init, plugins, .{});
}

const Probe = struct {
    pub const id = "e2e:block-sync";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        chunks: *Chunks,
        control: *e2e.Control,
        players: *Players,
        changes: *BlockChanges,
    };
    const clock_ticks = 64;

    deps: Dependencies,
    burst_blocks: u64 = 0,
    burst_sections: u64 = 0,
    single_blocks: u64 = 0,
    single_sections: u64 = 0,
    clock_left: u16 = 0,
    clock_blocks: u64 = 0,
    clock_sections: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Probe {
        const self = try allocator.create(Probe);
        self.* = .{ .deps = deps };
        deps.control.on(self, message);
        return self;
    }

    fn message(self: *Probe, handle: sessions.Handle, text: []const u8) !e2e.Control.Result {
        const player = &self.deps.players.records[handle.index];
        if (player.stage != .ready or !player.loaded) return .unhandled;
        if (std.mem.eql(u8, text, "blocks_clock")) {
            self.clock_left = clock_ticks;
            self.clock_blocks = self.deps.changes.blocks;
            self.clock_sections = self.deps.changes.sections;
            return .handled;
        }

        if (std.mem.eql(u8, text, "blocks_clock_check")) {
            const sent = self.deps.changes.blocks - self.clock_blocks;
            if (self.clock_left != 0 or sent < clock_ticks or sent > 2 * clock_ticks or self.deps.changes.sections != self.clock_sections)
                return error.BlockClockAmplification;
            std.log.info("event=block_clock_verified ticks={d} encoded_blocks={d}", .{ clock_ticks, sent });
            try self.deps.control.send(handle, "Block clock verified");
            return .handled;
        }

        if (std.mem.eql(u8, text, "blocks_burst")) {
            self.burst_blocks = self.deps.changes.blocks;
            self.burst_sections = self.deps.changes.sections;
            var edits: [4096]BlockEdit = undefined;
            var sections: [125]SectionEdits = undefined;

            for (&edits, 0..) |*edit, local| edit.* = .{
                .index = @intCast(local),
                .state = if (local % 2 == 0) protocols.registry.block_stone_default_state else protocols.registry.block_dirt_default_state,
            };

            for (&sections, 0..) |*batch, section| batch.* = .{
                .section = .{
                    .world = 0,
                    .x = @as(i32, @intCast(section % 5)) - 2,
                    .y = 9 + @as(i32, @intCast(section / 25)),
                    .z = @as(i32, @intCast(section / 5 % 5)) - 2,
                },
                .edits = &edits,
            };
            try self.deps.chunks.setSections(&sections);
            try self.deps.chunks.setBlock(0, .{ .x = -32, .y = 144, .z = -32 }, @intCast(protocols.registry.blockStateId("minecraft:gold_block").?));
            return .handled;
        }

        if (std.mem.eql(u8, text, "blocks_single")) {
            self.single_blocks = self.deps.changes.blocks;
            self.single_sections = self.deps.changes.sections;
            try self.deps.chunks.setBlocks(.{ .world = 0, .x = std.math.maxInt(i32), .y = 4, .z = std.math.minInt(i32) }, &.{.{ .index = 0, .state = protocols.registry.block_stone_default_state }});
            const gold: u16 = @intCast(protocols.registry.blockStateId("minecraft:gold_block").?);

            for (0..64) |step| try self.deps.chunks.setBlock(0, .{ .x = 33, .y = 208, .z = 33 }, if (step % 2 == 0) protocols.registry.block_dirt_default_state else gold);
            return .handled;
        }

        if (std.mem.eql(u8, text, "blocks_check")) {
            const changes = self.deps.changes;
            // The burst went as one section update a section, the single edits as one block update.
            const burst_blocks = self.single_blocks - self.burst_blocks;
            const burst_sections = self.single_sections - self.burst_sections;
            const single_blocks = changes.blocks - self.single_blocks;
            if (burst_blocks < 125 * 4096 or burst_sections < 125 or single_blocks == 0 or single_blocks > 2 or changes.sections != self.single_sections)
                return error.BlockSynchronizationAccounting;
            std.log.info("event=block_sync_verified burst_blocks={d} burst_sections={d} single_blocks={d}", .{ burst_blocks, burst_sections, single_blocks });
            try self.deps.control.send(handle, "Block synchronization verified");
            return .handled;
        }

        const added = std.mem.eql(u8, text, "blocks_add");
        const removed = std.mem.eql(u8, text, "blocks_remove");
        if (!added and !removed) return .unhandled;
        try self.deps.chunks.setBlocks(.{ .world = 0, .x = 0, .y = 4, .z = 0 }, &.{
            .{ .index = 2, .state = if (added) protocols.registry.block_dirt_default_state else 0 },
            .{ .index = 2, .state = if (added) protocols.registry.block_stone_default_state else 0 },
            .{ .index = 18, .state = if (added) protocols.registry.block_dirt_default_state else 0 },
        });
        try self.deps.chunks.setBlock(0, .{ .x = -1, .y = 64, .z = -1 }, if (added) protocols.registry.block_stone_default_state else 0);
        return .handled;
    }

    pub fn tick(self: *Probe) !void {
        if (self.clock_left > 0) {
            self.clock_left -= 1;
            try self.deps.chunks.setBlock(0, .{ .x = 32 + self.clock_left % 16, .y = 209, .z = 32 + self.clock_left / 16 }, @intCast(protocols.registry.blockStateId("minecraft:gold_block").?));
            if (self.clock_left == 0) for (self.deps.players.records) |player| {
                const handle = player.handle orelse continue;
                try self.deps.control.send(handle, "Block clock completed");
            };
        }
    }
};
