const std = @import("std");
const custom_data = @import("custom_data.zig");
const tags = @import("content_tags.zig");
const ids = @import("content_ids.zig");
const game_data = @import("game_data");

pub const Registries = struct {
    pub const Entry = struct {
        name: []const u8,
        nbt: []const u8,
        baseline: ?[]const u8 = null,
    };
    pub const Registry = struct {
        name: []const u8,
        synchronized: bool,
        entries: []const Entry,
        /// Of `entries`, sorted by name, which is unique.
        order: []const u32,
        tags: tags.Tags,

        pub fn id(self: *const Registry, name: []const u8) ?u32 {
            return find(Entry, self.entries, self.order, name);
        }
        pub fn get(self: *const Registry, name: []const u8) ?*const Entry {
            return &self.entries[self.id(name) orelse return null];
        }
    };
    values: []const Registry,
    /// Of `values`, sorted by name, which is unique.
    order: []const u32,

    pub fn get(self: *const Registries, name: []const u8) ?*const Registry {
        return &self.values[find(Registry, self.values, self.order, name) orelse return null];
    }

    /// Where the one of a name is among `items`, found by `order`, their places sorted by name.
    fn find(comptime T: type, items: []const T, order: []const u32, name: []const u8) ?u32 {
        const Sought = struct { name: []const u8, items: []const T };
        const sought: Sought = .{ .name = name, .items = items };
        const at = std.sort.lowerBound(u32, order, sought, struct {
            fn compare(key: Sought, index: u32) std.math.Order {
                return std.mem.order(u8, key.name, key.items[index].name);
            }
        }.compare);
        if (at == order.len or !std.mem.eql(u8, items[order[at]].name, name)) return null;
        return order[at];
    }

    /// The places of `items`, sorted by their names, which must be unique.
    pub fn sorted(comptime T: type, allocator: std.mem.Allocator, items: []const T) ![]const u32 {
        const order = try allocator.alloc(u32, items.len);
        for (order, 0..) |*index, at| index.* = @intCast(at);
        std.mem.sortUnstable(u32, order, items, struct {
            fn less(context: []const T, a: u32, b: u32) bool {
                return std.mem.lessThan(u8, context[a].name, context[b].name);
            }
        }.less);
        if (order.len > 1) for (order[1..], order[0 .. order.len - 1]) |index, previous| {
            if (std.mem.eql(u8, items[index].name, items[previous].name)) return error.DuplicateRegistryName;
        };
        return order;
    }

    pub const Presentation = struct {
        protocol: i32,
        registry: []const u8,
        name: []const u8,
        nbt: []const u8,
    };

    pub fn validatePresentations(self: *const Registries, presentations: []const Presentation) !void {
        for (presentations) |entry| {
            if (entry.protocol <= 0) return error.InvalidPresentationProtocol;
            const registry = self.get(entry.registry) orelse return error.UnknownRegistry;
            if (!registry.synchronized) return error.StaticRegistry;
            if (registry.get(entry.name) == null) return error.UnknownRegistryEntry;
            _ = try custom_data.Compound.init(entry.nbt);
        }
    }

    pub const Definition = struct { registry: []const u8, name: []const u8, nbt: []const u8 };
    pub fn prepare(allocator: std.mem.Allocator, scratch: std.mem.Allocator, definitions: []const Definition, tag_definitions: []const tags.Definition) !Registries {
        return prepareSubset(allocator, scratch, &.{}, definitions, tag_definitions);
    }

    pub fn prepareSubset(allocator: std.mem.Allocator, scratch: std.mem.Allocator, selected: []const []const u8, definitions: []const Definition, tag_definitions: []const tags.Definition) !Registries {
        var registries: std.ArrayList(Registry) = .empty;
        var iterator = try game_data.snapshot.Iterator.init(game_data.registry_snapshot);
        while (try iterator.next()) |native| {
            if (selected.len > 0) {
                const included = for (selected) |name| {
                    if (std.mem.eql(u8, name, native.name)) break true;
                } else false;
                if (!included) continue;
            }
            var entries: std.ArrayList(Entry) = .empty;
            var names: std.StringHashMapUnmanaged(u32) = .empty;
            var native_entries = native.entries();
            while (try native_entries.next()) |entry| {
                if (native.synchronized) continue;
                try names.put(scratch, entry.name, @intCast(entries.items.len));
                try entries.append(scratch, .{ .name = entry.name, .nbt = entry.nbt, .baseline = entry.nbt });
            }
            for (definitions) |definition| {
                if (!std.mem.eql(u8, definition.registry, native.name)) continue;
                if (!ids.validName(definition.name)) return error.InvalidRegistryDefinition;
                _ = try custom_data.Compound.init(definition.nbt);
                if (!native.synchronized) return error.StaticRegistry;
                if (names.get(definition.name)) |index| {
                    entries.items[index].nbt = definition.nbt;
                } else {
                    try names.put(scratch, definition.name, @intCast(entries.items.len));
                    try entries.append(scratch, .{ .name = definition.name, .nbt = definition.nbt });
                }
            }
            const entry_names = try scratch.alloc([]const u8, entries.items.len);
            for (entries.items, entry_names) |entry, *name| name.* = entry.name;
            const resolved = try tags.Tags.prepare(allocator, scratch, tag_definitions, native.name, entry_names);
            const kept = try allocator.dupe(Entry, entries.items);
            try registries.append(scratch, .{ .name = native.name, .synchronized = native.synchronized, .entries = kept, .order = try sorted(Entry, allocator, kept), .tags = resolved });
        }
        const values = try allocator.dupe(Registry, registries.items);
        const result: Registries = .{ .values = values, .order = try sorted(Registry, allocator, values) };
        for (definitions) |definition| if (result.get(definition.registry) == null) return error.UnknownRegistry;
        for (tag_definitions) |definition| if (result.get(definition.registry) == null) return error.UnknownTagRegistry;
        return result;
    }
};
