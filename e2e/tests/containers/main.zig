const std = @import("std");
const inventories = @import("inventories");
const lightning_rod = @import("lightning_rod");
const vanilla = @import("vanilla");
const BlockPosition = @import("chunks").Position;
const Chunks = @import("chunks").Chunks;
const Inventories = @import("inventories").Inventories;
const Players = @import("players").players.Players;
const Reload = @import("reload").Reload;
const protocols = @import("protocols");
const sessions = @import("sessions");
const e2e = @import("e2e");

pub fn main(init: std.process.Init) !void {
    const args = try e2e.profile.arguments(init);
    const mode: Mode = if (std.mem.startsWith(u8, args.fixture, "chests")) .chests else if (std.mem.startsWith(u8, args.fixture, "furnace")) .furnace else .crafting;
    const plugins = lightning_rod.plugin.compose(.{
        lightning_rod.plugin.replace(e2e.profile.plugins(), .{
            lightning_rod.plugin.configured(Players, .{ .quick_moves_put_back = false, .maximum = if (mode == .chests) 2 else 1, .render_distance = 2 }),
            lightning_rod.plugin.configured(vanilla.PlayerStates, .{ .gamemode = .survival }),
        }),
        lightning_rod.plugin.configured(Probe, .{ .mode = mode, .fuel_callback = std.mem.eql(u8, args.fixture, "furnace-callback") }),
    });
    try e2e.profile.run(init, plugins, .{ .reload_executable = "/proc/self/exe" });
}

const Mode = enum { chests, furnace, crafting };
const chest: BlockPosition = .{ .x = 2, .y = 65, .z = 0 };
const oven: BlockPosition = .{ .x = 4, .y = 65, .z = 0 };
const bread_count = 17;

const Probe = struct {
    pub const id = "e2e:containers";
    pub const Configuration = struct { mode: Mode, fuel_callback: bool = false };
    pub const Parameters = struct {};
    pub const Dependencies = struct {
        players: *Players,
        player_states: *vanilla.PlayerStates,
        menus: *vanilla.PlayerInventory,
        furnaces: *vanilla.Furnaces,
        inventories: *Inventories,
        items: *vanilla.Items,
        chunks: *Chunks,
        containers: *vanilla.Containers,
        furnace_blocks: *vanilla.FurnaceBlocks,
        chests: *vanilla.Chests,
        crafting_tables: *vanilla.CraftingTables,
        reload: *Reload,
        control: *e2e.Control,
    };
    deps: Dependencies,
    config: Configuration,
    ready: [2]u32 = @splat(0),
    resumed: bool,

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Probe {
        const self = try allocator.create(Probe);
        self.* = .{ .deps = deps, .config = config, .resumed = if (deps.reload.latest()) |request| request.sequence > 0 else false };
        if (config.fuel_callback) try deps.furnaces.addFuels(&.{.{
            .input = .{ .item = "minecraft:coal" },
            .callback = try vanilla.fuel.Handler(Probe, Probe.Parameters, Probe.prepare).define(allocator, self, .{}),
        }});
        deps.control.on(self, message);
        return self;
    }

    pub fn prepare(self: *Probe, _: *const Parameters, context: *const vanilla.fuel.Context) !?vanilla.fuel.Plan {
        const position = context.location.position;
        if (position.x != oven.x or position.y != oven.y or position.z != oven.z) return null;
        const data = try context.fuel.customData() orelse return null;
        if ((try data.getInt("charge") orelse return null) != 7) return null;
        const properties: vanilla.fuel.Properties = .{ .ticks = context.standard.ticks * 2 };
        if (context.phase == .admission) {
            if (context.player != self.deps.players.records[0].uuid) return null;
            return .{ .properties = properties };
        }
        var editor = try data.edit(context.scratch.allocator());
        var identity: [32]u8 = undefined;
        const player = try std.fmt.bufPrint(&identity, "{x:0>32}", .{self.deps.players.records[0].uuid});
        if (context.phase == .insertion) {
            if (context.player != self.deps.players.records[0].uuid) return null;
            try editor.setString("actor", player);
        } else {
            if (context.player != null) return error.InventedFuelActor;
            const stored = try data.getString("actor", context.scratch.allocator()) orelse return null;
            if (!std.mem.eql(u8, stored, player)) return null;
            try editor.setInt("charge", 0);
        }
        var result = try context.result(context.fuel.view.kind, context.fuel.stack.count);
        try result.copyComponents(context.fuel.view);
        try result.set(.custom_data, try editor.finish());
        return .{ .properties = properties, .replacement = .{ .stack = result.finish() } };
    }

    fn checkFuel(self: *Probe, player: *const Players.Player) !void {
        if (!self.config.fuel_callback) return;
        const value = self.deps.furnace_blocks.furnaceState(player.world, oven);
        if (value.burn_total != self.deps.furnaces.table.fuels[itemKind("minecraft:coal")].ticks * 2) return error.CustomFuelDuration;
        const stack = (try self.deps.inventories.get(vanilla.Containers.slot(player.world, oven, 1))).stack orelse return error.CustomFuelMissing;
        const pinned = try self.deps.items.acquire(stack);
        defer pinned.release();
        const data = try vanilla.custom_data.Compound.init(pinned.view.value(.custom_data) orelse return error.CustomFuelDataMissing);
        if ((try data.getInt("charge")) != 0) return error.CustomFuelNotConsumed;
        var bytes: [128]u8 = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&bytes);
        const actor = try data.getString("actor", scratch.allocator()) orelse return error.FuelProvenanceMissing;
        if ((try std.fmt.parseInt(u128, actor, 16)) != player.uuid) return error.FuelProvenanceChanged;
    }

    fn message(self: *Probe, handle: sessions.Handle, text: []const u8) !e2e.Control.Result {
        const player = self.deps.players.records[handle.index];
        if (std.mem.eql(u8, text, "ready")) {
            if (self.ready[handle.index] == handle.generation) return error.DuplicateContainerReady;
            self.ready[handle.index] = handle.generation;
            if (self.resumed) {
                if (self.config.mode == .furnace) {
                    const value = self.deps.furnace_blocks.furnaceState(player.world, oven);
                    if (value.burn_left == 0 or value.burn_left > value.burn_total) return error.FurnaceDidNotResume;
                    try self.checkFuel(&player);
                    const completed = std.mem.eql(u8, self.deps.reload.latest().?.token(), "e2e:furnace-taken");
                    if (completed) {
                        try self.assertPlayerCount(handle.index, "minecraft:iron_ingot", 2);
                        const total = self.deps.player_states.of(&player).experience.total;
                        if (total < 1 or total > 2) return error.FurnaceExperienceLost;
                    }
                    try self.deps.control.send(handle, if (completed) "complete" else "reloaded");
                } else try self.deps.control.send(handle, "reloaded");
                return .handled;
            }
            const expected: usize = if (self.config.mode == .chests) 2 else 1;
            for (self.ready[0..expected]) |generation| if (generation == 0) return .handled;
            try self.setup();
            for (self.deps.players.activeSlots()) |index| try self.deps.control.send(self.deps.players.records[index].handle.?, "setup");
        } else if (std.mem.eql(u8, text, "placed")) {
            const at = if (self.config.mode == .chests) chest else oven;
            const state = try (try self.deps.chunks.simulation(1)).getBlock(player.world, at);
            switch (self.config.mode) {
                .chests => {
                    const chests = &self.deps.chests.states;
                    if (!chests.is(state) or chests.facing(state) != .north or chests.side(state) == .single) return error.ChestOrientation;
                    const partner = chests.partner(state, at).?;
                    const other = try (try self.deps.chunks.simulation(1)).getBlock(player.world, partner);
                    if (!chests.is(other) or !std.meta.eql(chests.partner(other, partner).?, at)) return error.ChestPairing;
                },
                .furnace => {
                    const furnaces = &self.deps.furnace_blocks.states;
                    if (!furnaces.is(state) or furnaces.infoOf(state).facing != .east) return error.FurnaceOrientation;
                },
                .crafting => if (state != self.deps.crafting_tables.state) return error.CraftingTableNotPlaced,
            }
            try self.deps.control.send(handle, "placed");
        } else if (std.mem.eql(u8, text, "deposited") or std.mem.eql(u8, text, "chest_checked")) {
            const view = self.deps.containers.views[handle.index];
            const value = try self.deps.inventories.get(.{ .owner = view.owners[0], .index = 0 });
            if (value.stack == null or value.stack.?.count != bread_count or try self.deps.items.kind(value.stack.?) != itemKind("minecraft:bread")) return error.ChestContentsIncorrect;
            if (std.mem.eql(u8, text, "deposited")) try self.deps.control.broadcast("deposited") else if (!self.resumed) try self.deps.reload.stage("e2e:chests") else try self.deps.control.send(handle, "verified");
        } else if (std.mem.eql(u8, text, "started")) {
            const value = self.deps.furnace_blocks.furnaceState(player.world, oven);
            const input = protocols.registry.itemId("minecraft:raw_iron").?;
            if (value.burn_left == 0 or value.duration != self.deps.furnaces.table.recipes[@intCast(input)].?.ticks or value.cook == 0) return error.FurnaceTiming;
            try self.checkFuel(&player);
            try self.deps.reload.stage("e2e:furnace-started");
        } else if (std.mem.eql(u8, text, "cooked")) {
            const value = (try self.deps.inventories.get(vanilla.Containers.slot(player.world, oven, 2))).stack orelse return error.FurnaceOutputMissing;
            if (value.count != 2 or try self.deps.items.kind(value) != itemKind("minecraft:iron_ingot")) return error.FurnaceOutputIncorrect;
            if ((try self.deps.inventories.get(vanilla.Containers.slot(player.world, oven, 0))).stack != null) return error.FurnaceInputNotConsumed;
            try self.deps.control.send(handle, "cooked");
        } else if (std.mem.eql(u8, text, "taken")) {
            const total = self.deps.player_states.of(&player).experience.total;
            if (total < 1 or total > 2) return error.FurnaceExperienceIncorrect;
            try self.assertPlayerCount(handle.index, "minecraft:iron_ingot", 2);
            if ((try self.deps.inventories.get(vanilla.Containers.slot(player.world, oven, 2))).stack != null) return error.FurnaceOutputDuplicated;
            try self.deps.reload.stage("e2e:furnace-taken");
        } else if (std.mem.eql(u8, text, "crafted")) {
            try self.assertCount(handle.index, "minecraft:oak_planks", 4, true);
            try self.assertCount(handle.index, "minecraft:furnace", 1, true);
            try self.deps.reload.stage("e2e:crafting");
        } else if (std.mem.eql(u8, text, "crafting_checked")) {
            try self.assertPlayerCount(handle.index, "minecraft:oak_planks", 4);
            try self.assertPlayerCount(handle.index, "minecraft:furnace", 1);
            try self.deps.control.send(handle, "verified");
        } else return .unhandled;
        return .handled;
    }

    fn setup(self: *Probe) !void {
        const world = self.deps.players.records[0].world;
        for (0..9) |x| for (0..7) |z| try self.deps.chunks.setBlock(world, .{ .x = @intCast(x), .y = 64, .z = @intCast(z) }, @intCast(protocols.registry.block_stone_default_state));
        for (self.deps.players.activeSlots()) |index| {
            const player = &self.deps.players.records[index];
            try self.deps.players.teleport(player, world, .{ .x = 4.5 + @as(f64, @floatFromInt(index)), .y = 65, .z = 3.5 }, .{ .yaw = 0, .pitch = 0 });
            try self.deps.menus.closeMenu(index);
            if (self.config.mode == .chests and !std.mem.eql(u8, player.name[0..player.name_len], "alice")) continue;
            const Spec = struct { slot: u16, name: []const u8, count: u16 };
            const specs: []const Spec = switch (self.config.mode) {
                .chests => &.{ .{ .slot = 36, .name = "minecraft:chest", .count = 2 }, .{ .slot = 37, .name = "minecraft:bread", .count = bread_count } },
                .furnace => &.{ .{ .slot = 36, .name = "minecraft:furnace", .count = 1 }, .{ .slot = 37, .name = "minecraft:raw_iron", .count = 2 }, .{ .slot = 38, .name = "minecraft:coal", .count = 1 } },
                .crafting => &.{ .{ .slot = 36, .name = "minecraft:crafting_table", .count = 1 }, .{ .slot = 37, .name = "minecraft:oak_log", .count = 1 }, .{ .slot = 38, .name = "minecraft:cobblestone", .count = 8 } },
            };
            for (specs) |spec| {
                const value = try self.deps.inventories.get(.{ .owner = player.uuid, .index = spec.slot });
                const item = if (self.config.fuel_callback and std.mem.eql(u8, spec.name, "minecraft:coal"))
                    try vanilla.item_data.define(self.deps.inventories, itemKind(spec.name), &.{.{ .key = vanilla.item_data.key(.custom_data), .value = &.{ 10, 3, 0, 6, 'c', 'h', 'a', 'r', 'g', 'e', 0, 0, 0, 7, 0 } }})
                else
                    try self.deps.items.define(spec.name);
                const committed = try self.deps.inventories.set(.{ .owner = player.uuid, .index = spec.slot }, value.revision, .{ .item = item, .count = spec.count });
                std.debug.assert(committed);
            }
            self.deps.menus.changed(index);
        }
    }

    fn assertPlayerCount(self: *Probe, index: usize, name: []const u8, expected: u32) !void {
        return self.assertCount(index, name, expected, false);
    }

    fn assertCount(self: *Probe, index: usize, name: []const u8, expected: u32, transient: bool) !void {
        var count: u32 = 0;
        const owner = self.deps.players.records[index].uuid;
        var slots: [47]inventories.Slot = undefined;
        var contents: [47]inventories.Contents = undefined;
        const length: usize = if (transient) 47 else 37;
        for (slots[0..length], 0..) |*slot, at| slot.* = .{ .owner = owner, .index = if (at < 37) @intCast(9 + at) else if (at == 37) std.math.maxInt(u16) else @intCast(vanilla.PlayerInventory.table_grid_first + at - 38) };
        try self.deps.inventories.getMany(slots[0..length], contents[0..length]);
        for (contents[0..length]) |value| if (value.stack) |stack| {
            if (try self.deps.items.kind(stack) == itemKind(name)) count += stack.count;
        };
        if (count != expected) return error.ContainerOwnershipIncorrect;
    }
};

fn itemKind(name: []const u8) u32 {
    return @intCast(protocols.registry.itemId(name).?);
}
