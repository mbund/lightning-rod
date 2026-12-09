const std = @import("std");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const BlockPosition = @import("chunks").Position;
const Chunks = @import("chunks").Chunks;
const Inventories = @import("inventories").Inventories;
const Players = @import("players").players.Players;
const protocols = @import("protocols");
const sessions = @import("sessions");
const e2e = @import("e2e");

pub fn main(init: std.process.Init) !void {
    const plugins = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.replace(e2e.profile.plugins(), .{
            lightning_rod.plugin.configured(Players, .{ .quick_moves_put_back = false, .maximum = 2, .render_distance = 2 }),
            lightning_rod.plugin.configured(vanilla.PlayerStates, .{ .gamemode = .survival }),
        }),
        lightning_rod.plugin.configured(Probe, .{}),
    });
    try e2e.profile.run(init, plugins, .{});
}

const sign: BlockPosition = .{ .x = 4, .y = 65, .z = 2 };
const campfire: BlockPosition = .{ .x = 6, .y = 65, .z = 2 };

/// Alice writes a sign, dyes it and puts food on a campfire, and the server checks each as it is
/// stored before bob is asked whether he sees it.
const Probe = struct {
    pub const id = "e2e:block-entity-data";
    pub const Configuration = struct {};
    pub const Dependencies = struct {
        players: *Players,
        menus: *vanilla.PlayerInventory,
        inventories: *Inventories,
        items: *vanilla.Items,
        chunks: *Chunks,
        control: *e2e.Control,
    };

    deps: Dependencies,
    ready: [2]u32 = @splat(0),
    frames: []vanilla.sign_text.Frame,
    stored: []u8,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*Probe {
        const self = try allocator.create(Probe);
        self.* = .{
            .deps = deps,
            .frames = try allocator.alloc(vanilla.sign_text.Frame, vanilla.sign_text.frames_max),
            .stored = try allocator.alloc(u8, vanilla.sign_text.data_max),
        };
        deps.control.on(self, message);
        return self;
    }

    fn message(self: *Probe, handle: sessions.Handle, text: []const u8) !e2e.Control.Result {
        if (std.mem.eql(u8, text, "ready")) {
            if (self.ready[handle.index] == handle.generation) return error.DuplicateReady;
            self.ready[handle.index] = handle.generation;
            for (self.ready) |generation| if (generation == 0) return .handled;
            try self.setup();
            try self.tell("setup");
        } else if (std.mem.eql(u8, text, "signed")) {
            const written = try self.readSign(handle);
            for ([_][]const u8{ "Hello", "from", "alice", "" }, written.front.lines) |expected, line| {
                if (line.tag != .string or !std.mem.eql(u8, line.payload[2..], expected)) return error.SignTextNotStored;
            }
            if (written.back.hasMessage()) return error.SignBackWritten;
            std.log.info("event=sign_written", .{});
            try self.tell("check_sign");
        } else if (std.mem.eql(u8, text, "sign_seen")) {
            try self.tell("dye");
        } else if (std.mem.eql(u8, text, "dyed")) {
            if ((try self.readSign(handle)).front.color != .red) return error.SignNotDyed;
            std.log.info("event=sign_dyed", .{});
            try self.tell("check_dye");
        } else if (std.mem.eql(u8, text, "dye_seen")) {
            try self.tell("campfire");
        } else if (std.mem.eql(u8, text, "fed")) {
            const tag = try self.data(handle, campfire) orelse return error.CampfireDataMissing;
            if (std.mem.indexOf(u8, tag, "minecraft:beef") == null) return error.CampfireFoodNotStored;
            std.log.info("event=campfire_fed", .{});
            try self.tell("check_campfire");
        } else if (std.mem.eql(u8, text, "campfire_seen")) {
            try self.tell("complete");
        } else return .unhandled;
        return .handled;
    }

    fn tell(self: *Probe, text: []const u8) !void {
        for (self.deps.players.activeSlots()) |index| try self.deps.control.send(self.deps.players.records[index].handle.?, text);
    }

    fn data(self: *Probe, handle: sessions.Handle, position: BlockPosition) !?[]const u8 {
        var values: [1]?[]const u8 = undefined;
        var complete: [1]bool = undefined;
        var output: Chunks.DataRead = .{ .bytes = self.stored, .values = &values, .complete = &complete };
        try self.deps.chunks.blockEntities(self.deps.players.records[handle.index].world, &.{position}, &output);
        return values[0];
    }

    fn readSign(self: *Probe, handle: sessions.Handle) !vanilla.sign_text.Sign {
        return vanilla.sign_text.Sign.decode(try self.data(handle, sign) orelse return error.SignDataMissing, self.frames);
    }

    /// A stone floor, alice south of where the sign goes, looking north, with what she places
    /// and uses, and bob beside her.
    fn setup(self: *Probe) !void {
        const world = self.deps.players.records[0].world;
        for (0..9) |x| for (0..7) |z| try self.deps.chunks.setBlock(world, .{ .x = @intCast(x), .y = 64, .z = @intCast(z) }, @intCast(protocols.registry.block_stone_default_state));
        for (self.deps.players.activeSlots()) |index| {
            const player = &self.deps.players.records[index];
            const alice = std.mem.eql(u8, player.name[0..player.name_len], "alice");
            const at: f64 = if (alice) 4.5 else 6.5;
            try self.deps.players.teleport(player, world, .{ .x = at, .y = 65, .z = 4.5 }, .{ .yaw = 180, .pitch = 0 });
            if (!alice) continue;
            const Spec = struct { slot: u16, name: []const u8 };
            for ([_]Spec{
                .{ .slot = 36, .name = "minecraft:oak_sign" },
                .{ .slot = 37, .name = "minecraft:red_dye" },
                .{ .slot = 38, .name = "minecraft:campfire" },
                .{ .slot = 39, .name = "minecraft:beef" },
            }) |spec| {
                const value = try self.deps.inventories.get(.{ .owner = player.uuid, .index = spec.slot });
                const committed = try self.deps.inventories.set(.{ .owner = player.uuid, .index = spec.slot }, value.revision, .{ .item = try self.deps.items.define(spec.name), .count = 1 });
                std.debug.assert(committed);
            }
            self.deps.menus.changed(index);
        }
    }
};
