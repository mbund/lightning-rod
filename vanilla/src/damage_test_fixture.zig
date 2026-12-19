//! A player with inventories, and PlayerDamage over them, for tests of what hurts players.
const std = @import("std");
const storage = @import("storage");
const metrics = @import("metrics");
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;
const game_data = @import("game_data");
const inventories = @import("inventories");
const InventoryFixture = @import("inventory_test_fixture.zig").InventoryFixture;
const PlayerDamage = @import("vanilla_survival").player_damage.PlayerDamage;
const chunks = @import("chunks");
const test_levels = @import("test_levels.zig");

pub const Test = struct {
    deterministic: *storage.system.DeterministicIo,
    store: *storage.Store,
    metrics: *metrics.Registry,
    fixture: InventoryFixture,

    pub fn init(allocator: std.mem.Allocator) !Test {
        const deterministic = try std.testing.allocator.create(storage.system.DeterministicIo);
        errdefer std.testing.allocator.destroy(deterministic);
        deterministic.* = try .init(std.testing.allocator, .{});
        errdefer deterministic.deinit();
        const io = deterministic.io();
        const store = try std.testing.allocator.create(storage.Store);
        errdefer std.testing.allocator.destroy(store);
        store.* = try storage.Store.init(std.testing.allocator, io, .{ .path = "enchantments", .io_mode = .standard });
        errdefer store.deinit();
        const registry = try std.testing.allocator.create(metrics.Registry);
        errdefer std.testing.allocator.destroy(registry);
        registry.* = try metrics.Registry.init(std.testing.allocator, io, .{ .enabled = false });
        errdefer registry.deinit();
        const selected = try allocator.dupe(sessions.Protocol, &.{.{ .number = protocols.implementations[0].protocol_number }});
        const fixture = try InventoryFixture.init(allocator, store, registry, selected);
        return .{ .deterministic = deterministic, .store = store, .metrics = registry, .fixture = fixture };
    }

    pub fn deinit(self: *Test) void {
        self.fixture.service.deinit();
        self.metrics.deinit();
        std.testing.allocator.destroy(self.metrics);
        self.store.deinit();
        std.testing.allocator.destroy(self.store);
        self.deterministic.deinit();
        std.testing.allocator.destroy(self.deterministic);
    }
};
