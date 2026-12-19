const std = @import("std");
const storage = @import("storage");
const records = @import("records");
const metrics = @import("metrics");
const ItemEntities = @import("vanilla_item_entities").item_entities.ItemEntities;
const InventoryFixture = @import("inventory_test_fixture.zig").InventoryFixture;
const protocols = @import("minecraft_packets").protocols;
const packets = @import("minecraft_packets");
const inventories = @import("inventories");
const sessions = @import("sessions");
const PlayerInventory = @import("vanilla_inventory").player_inventory.PlayerInventory;
const DeterministicIo = storage.system.DeterministicIo;

test "survival cursor placements drops and close preserve ownership across restart" {
    const selected = [_]sessions.Protocol{.{ .number = protocols.implementations[0].protocol_number }};
    const Cut = enum { picked, placed, dropped, closed };
    for (std.enums.values(Cut)) |cut| {
        var deterministic: DeterministicIo = try .init(std.testing.allocator, .{});
        defer deterministic.deinit();
        const io = deterministic.io();
        const path = "cursor";
        var registry = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
        defer registry.deinit();
        {
            var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
            defer store.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
            defer fixture.service.deinit();
            fixture.player_states.records[0].gamemode = .survival;
            const bread: inventories.Stack = .{ .item = try fixture.items.define("minecraft:bread"), .count = 17 };
            try std.testing.expect(try fixture.ownership.set(.{ .owner = 1, .index = 36 }, 0, bread));
            var slots: [47]inventories.Slot = undefined;
            var contents: [47]inventories.Contents = undefined;
            try fixture.menu.load(0, &slots, &contents);
            var next: [47]?inventories.Stack = undefined;
            for (&next, contents) |*stack, entry| stack.* = entry.stack;
            next[36] = null;
            next[PlayerInventory.cursor] = bread;
            try std.testing.expect(try fixture.menu.apply(0, &slots, &contents, &next, &.{}));
            try std.testing.expect((try fixture.ownership.get(slots[36])).stack == null);
            try std.testing.expectEqual(bread, (try fixture.ownership.get(slots[PlayerInventory.cursor])).stack.?);
            if (cut != .picked) {
                next[38] = .{ .item = bread.item, .count = 1 };
                next[PlayerInventory.cursor].?.count = 16;
                try std.testing.expect(try fixture.menu.apply(0, &slots, &contents, &next, &.{}));
                try std.testing.expectEqual(@as(u16, 1), (try fixture.ownership.get(slots[38])).stack.?.count);
            }
            if (cut == .dropped or cut == .closed) {
                next[PlayerInventory.cursor].?.count = 15;
                try std.testing.expect(try fixture.menu.apply(0, &slots, &contents, &next, &.{.{ .item = bread.item, .count = 1 }}));
                try std.testing.expectEqual(@as(usize, 1), fixture.dropped.count());
            }
            if (cut == .closed) {
                var buffer: [16]u8 = undefined;
                const packet = try protocols.implementations[0].Protocol.play.toServer.write(&buffer).container_close();
                const incoming = [_][]const u8{(try packet.containerId(0)).finish()};
                const events = [_]sessions.Event{.{ .input = .{ .handle = fixture.players.records[0].handle.?, .protocol = selected[0].number, .packets = .{ .packets = &incoming } } }};
                fixture.service.input_events = &events;
                try fixture.input.tick(std.testing.failing_allocator);
                fixture.service.input_events = &.{};
                try std.testing.expect((try fixture.ownership.get(slots[PlayerInventory.cursor])).stack == null);
            }
            try fixture.ownership.checkpoint(fixture.ownership.deps.storage);
            try fixture.bodies.checkpoint(fixture.bodies.deps.storage, .tick);
            try fixture.dropped.checkpoint(fixture.dropped.deps.storage);
            _ = try store.commit(1);
            try store.waitDurable(store.lastCommit());
        }
        {
            var store = try storage.Store.init(std.testing.allocator, io, .{ .path = path, .io_mode = .standard });
            defer store.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const fixture = try InventoryFixture.init(arena.allocator(), &store, &registry, &selected);
            defer fixture.service.deinit();
            var slots: [47]inventories.Slot = undefined;
            var contents: [47]inventories.Contents = undefined;
            try fixture.menu.load(0, &slots, &contents);
            try std.testing.expect(contents[PlayerInventory.cursor].stack == null);
            if (cut == .picked) {
                try std.testing.expectEqual(@as(u16, 17), contents[36].stack.?.count);
                try std.testing.expect(contents[38].stack == null);
            } else {
                try std.testing.expect(contents[36].stack == null);
                try std.testing.expectEqual(@as(u16, if (cut == .placed) 17 else 16), contents[38].stack.?.count);
            }
            var total: u32 = 0;
            for (contents) |entry| if (entry.stack) |stack| {
                total += stack.count;
            };
            var rows = fixture.dropped.rows();
            while ((try rows.next())) |row| {
                if (!row.metadata.alive) continue;
                const body = (try fixture.bodies.getById(row.id)).?;
                const stack = (try fixture.ownership.get(ItemEntities.slot(body))).stack.?;
                try std.testing.expectEqual(@as(u16, 1), stack.count);
                total += stack.count;
            }
            try std.testing.expectEqual(@as(u32, 17), total);
        }
    }
}
