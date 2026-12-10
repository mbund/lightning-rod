const std = @import("std");
const chunks = @import("chunks");
const minecraft = @import("minecraft_model");
const Players = @import("players").players.Players;
const inventories = @import("inventories");
const game_data = @import("game_data");
const state_names = @import("vanilla_content").state_names;

pub const BlockActions = struct {
    pub const id = "minecraft:block_actions";

    pub const Configuration = struct {};

    pub const Request = struct {
        action: enum { place, use, remove },
        player: *const Players.Player,
        position: chunks.Position,
        state: u16,
        hit: ?minecraft.Place = null,
        /// What the hand that used the block holds, for a use: what useItemOn is given.
        held: ?inventories.Stack = null,
    };

    pub const Result = enum { pass, applied, denied };

    pub const Handler = struct {
        context: *anyopaque,
        vtable: *const VTable,

        pub const VTable = struct {
            apply: *const fn (*anyopaque, Request) anyerror!Result,
        };

        pub fn init(owner: anytype, comptime handler: anytype) Handler {
            const Adapter = struct {
                const vtable: VTable = .{ .apply = @This().invoke };

                fn invoke(raw: *anyopaque, request: Request) anyerror!Result {
                    const typed: @TypeOf(owner) = @ptrCast(@alignCast(raw));
                    return handler(typed, request);
                }
            };
            return .{ .context = owner, .vtable = &Adapter.vtable };
        }
    };

    /// By block: who uses, places and removes it.
    handlers: []?Handler,

    pub fn init(allocator: std.mem.Allocator, _: Configuration) !*BlockActions {
        const self = try allocator.create(BlockActions);
        self.* = .{ .handlers = try allocator.alloc(?Handler, game_data.registry.blocks.len) };
        @memset(self.handlers, null);
        return self;
    }

    /// Startup only: who acts for blocks, by name, one for each block.
    pub fn register(self: *BlockActions, names: []const []const u8, handler: Handler) !void {
        for (names) |name| {
            const block = state_names.block(name) orelse return error.UnknownBlock;
            if (self.handlers[block] != null) return error.BlockActionTaken;
            self.handlers[block] = handler;
        }
    }

    pub fn apply(self: *BlockActions, request: Request) !Result {
        const handler = self.handlers[game_data.registry.block_state_to_block[request.state]] orelse return .pass;
        return handler.vtable.apply(handler.context, request);
    }
};
