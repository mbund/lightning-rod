//! Content composition: native vanilla definitions, plugin registrations, datapacks and client
//! registries, each registration staged whole and committed or cancelled.

const std = @import("std");
const game_data = @import("game_data");
const vanilla = @import("lib.zig");
const defaults = @import("vanilla_definitions").defaults;
const provider = @import("vanilla_definitions").definition_provider;
const JavaRandom = @import("vanilla_content").java_random.JavaRandom;
const loot = @import("vanilla_items").loot;
fn item(name: []const u8) u32 {
    return @intCast(game_data.registry.itemId(name).?);
}

test "native Zig loot handlers compose and own their parameters" {
    const Gate = struct {
        pub const kind: loot.Kind = .condition;
        pub const Parameters = struct { player: u128 };
        pub fn matches(_: *const @This(), parameters: *const Parameters, context: *const loot.Context) !bool {
            return context.player == parameters.player;
        }
    };
    const Multiply = struct {
        pub const kind: loot.Kind = .function;
        pub const Parameters = struct { multiplier: u16 };
        pub fn apply(_: *const @This(), parameters: *const Parameters, _: *const loot.Context, stack: *loot.Stack) !void {
            stack.count *|= parameters.multiplier;
        }
    };
    const Generate = struct {
        pub const kind: loot.Kind = .entry;
        pub const Parameters = struct { count: u16 };
        pub fn generate(_: *const @This(), parameters: *const Parameters, _: *const loot.Context, output: *loot.Output) !void {
            try output.append(.{ .kind = item("minecraft:paper"), .count = parameters.count });
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const gate: Gate = .{};
    const multiply: Multiply = .{};
    const generate: Generate = .{};
    const content = try defaults.prepare(allocator);
    {
        var temporary = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer temporary.deinit();
        const scratch = temporary.allocator();
        const table: loot.TableDefinition = .{
            .pools = &.{.{
                .conditions = &.{.{ .custom = try loot.Implementation(Gate).define(scratch, &gate, .{ .player = 7 }) }},
                .entries = &.{.{ .kind = .{ .custom = try loot.Implementation(Generate).define(scratch, &generate, .{ .count = 40 }) }, .functions = &.{.{ .operation = .{ .custom = try loot.Implementation(Multiply).define(scratch, &multiply, .{ .multiplier = 2 }) } }} }},
                .functions = &.{.{ .operation = .{ .count = .{ .value = .{ .constant = 1 }, .add = true } } }},
            }},
            .functions = &.{.{ .operation = .{ .custom = try loot.Implementation(Multiply).define(scratch, &multiply, .{ .multiplier = 2 }) } }},
        };
        _ = try provider.register(content, allocator, .{ .loot_tables = &.{.{ .name = "test:reward", .table = table }} }, null, false);
    }
    var random: JavaRandom = .init(7);
    var bytes: [8192]u8 = undefined;
    var scratch: std.heap.FixedBufferAllocator = .init(&bytes);
    var output: [3]loot.Drop = undefined;
    const table = content.loot.tables.get("test:reward").?;
    var context: loot.Context = .{ .items = content.items, .player = 7, .random = &random, .scratch = &scratch };
    const drops = try table.evaluate(&context, &output);
    try std.testing.expectEqual(@as(usize, 3), drops.len);
    try std.testing.expectEqual(@as(u16, 34), drops[2].count);
    scratch.reset();
    try std.testing.expectError(error.LootCapacity, table.evaluate(&context, output[0..2]));
    context.player = 8;
    scratch.reset();
    try std.testing.expectEqual(@as(usize, 0), (try table.evaluate(&context, &output)).len);
}
