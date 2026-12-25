const ItemRegistry = @import("item_registry.zig").ItemRegistry;
const RegistryIdentity = @import("vanilla_content").registry_identity.RegistryIdentity;
const std = @import("std");
const inventories = @import("inventories");
const game_data = @import("game_data");
const data = @import("item_data.zig");
const components = @import("item_components.zig");

pub const Items = struct {
    pub const Registry = ItemRegistry;
    pub const id = "minecraft:items";
    pub const Configuration = struct { maximum_components: usize = 32 };
    pub const Dependencies = struct { definitions: *Registry, registry_identity: *RegistryIdentity, inventories: *inventories.Inventories };
    pub const View = data.View;
    pub const Component = data.Component;
    pub const key = data.key;

    deps: Dependencies,
    components: components.Components,
    /// Every plain item's definition, by kind: a plain item's view reads it here.
    plain: [][inventories.plain_bytes]u8,
    plain_lengths: []u8,

    /// An item as it is defined, good until the tick ends.
    pub const Prepared = struct { view: View };

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Items {
        if (config.maximum_components == 0 or config.maximum_components > data.maximum_components) return error.InvalidConfiguration;
        const self = try allocator.create(Items);
        self.* = .{ .deps = deps, .components = try .init(allocator, config.maximum_components), .plain = try allocator.alloc([inventories.plain_bytes]u8, game_data.registry.items.len), .plain_lengths = try allocator.alloc(u8, game_data.registry.items.len) };
        for (self.plain, self.plain_lengths, 0..) |*definition, *length, kind_id| length.* = @intCast(data.format.definition(@intCast(kind_id), definition).len);
        return self;
    }

    pub fn define(self: *Items, name: []const u8) !inventories.Item {
        const kind_id = game_data.registry.itemId(name) orelse return error.UnknownItem;
        return self.defineKind(@intCast(kind_id));
    }

    pub fn defineKind(self: *Items, kind_id: u32) !inventories.Item {
        if (kind_id >= game_data.registry.items.len) return error.UnknownItem;
        return data.define(self.deps.inventories, kind_id, &.{});
    }

    pub fn acquire(self: *Items, stack: inventories.Stack) !Prepared {
        const definition = stack.item.definition;
        if (inventories.isCustom(definition)) return .{ .view = try View.parse((try self.deps.inventories.itemView(definition)).custom.?) };
        if (definition >= self.plain.len) return error.UnknownItem;
        return .{ .view = try View.parse(self.plain[definition][0..self.plain_lengths[definition]]) };
    }

    pub fn kind(self: *Items, stack: inventories.Stack) !u32 {
        return (try self.acquire(stack)).view.kind;
    }

    pub fn stackLimit(self: *Items, stack: inventories.Stack) !u16 {
        return self.maximum((try self.acquire(stack)).view);
    }

    pub fn stackLimits(self: *Items, stacks: []const inventories.Stack, limits: []u16) !void {
        for (stacks, limits) |stack, *limit| limit.* = try self.stackLimit(stack);
    }

    pub fn maximum(self: *const Items, view: View) !u16 {
        return self.maximumComponent(view.kind, view.get(key(.max_stack_size)));
    }

    pub fn maximumDefinition(self: *const Items, kind_id: u32, entries: []const Component) !u16 {
        for (entries) |component| if (component.key == key(.max_stack_size)) return self.maximumComponent(kind_id, component);
        return self.maximumComponent(kind_id, null);
    }

    fn maximumComponent(self: *const Items, kind_id: u32, component: ?Component) !u16 {
        if (kind_id >= game_data.registry.items.len) return error.UnknownItem;
        const limit = component orelse return self.deps.definitions.properties[kind_id].stack_size;
        const bytes = limit.value orelse return error.InvalidStackLimit;
        const count, const rest = try game_data.encoding.read_varint(bytes);
        if (rest.len != 0 or count <= 0 or count > 99) return error.InvalidStackLimit;
        return @intCast(count);
    }
};
