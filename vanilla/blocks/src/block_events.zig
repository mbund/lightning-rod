//! Runs the block events of a tick in vanilla's place for them, after random ticks and before entities,
//! and tells those near of each that did something: ServerLevel.runBlockEvents.

const std = @import("std");
const world_blocks = @import("world_blocks");
const Domains = @import("domains").domains.Domains;
const Players = @import("players").players.Players;
const Effects = @import("vanilla_world").world_effects.Effects;

const Event = world_blocks.block_events.Event;

pub const BlockEvents = struct {
    pub const id = "minecraft:block_events";
    pub const Configuration = struct {};
    pub const Dependencies = struct { world_blocks: *world_blocks.WorldBlocks, domains: *Domains, players: *Players };

    deps: Dependencies,
    effects: Effects,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*BlockEvents {
        const self = try allocator.create(BlockEvents);
        self.* = .{ .deps = deps, .effects = try .init(allocator, deps.players) };
        return self;
    }

    pub fn tick(self: *BlockEvents) !void {
        try self.deps.world_blocks.runEvents(.init(BlockEvents, self, ticks), .init(BlockEvents, self, tell));
    }

    /// ServerLevel.shouldTickBlocksAt.
    fn ticks(self: *BlockEvents, event: Event) !bool {
        return self.deps.domains.ticksBlocks(.{ .world = event.world, .x = event.position.x >> 4, .z = event.position.z >> 4 });
    }

    fn tell(self: *BlockEvents, event: Event) !bool {
        self.effects.blockEvent(event.world, event.position, event.block, event.a, event.b);
        return true;
    }
};
