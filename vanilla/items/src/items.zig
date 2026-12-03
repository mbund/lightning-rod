const ItemRegistry = @import("item_registry.zig").ItemRegistry;
const RegistryIdentity = @import("vanilla_content").registry_identity.RegistryIdentity;
const std = @import("std");
const inventories = @import("inventories");
const game_data = @import("game_data");
const records = @import("records");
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
    views: []Cached,
    /// Every plain item's definition, by kind: a plain item's view reads it here.
    plain: [][inventories.plain_bytes]u8,
    plain_lengths: []u8,

    const Cached = struct {
        generation: u64 = 0,
        revision: u64 = 0,
        view: View = undefined,
    };

    pub const Prepared = struct {
        /// Held for a custom item, whose definition the view reads.
        lease: ?records.Cache.Lease,
        view: View,

        pub fn release(self: Prepared) void {
            if (self.lease) |lease| lease.release();
        }
    };

    pub fn init(allocator: std.mem.Allocator, config: Configuration, deps: Dependencies) !*Items {
        if (config.maximum_components == 0 or config.maximum_components > data.maximum_components) return error.InvalidConfiguration;
        const self = try allocator.create(Items);
        self.* = .{ .deps = deps, .components = try .init(allocator, config.maximum_components), .views = try allocator.alloc(Cached, deps.inventories.items.entries.len), .plain = try allocator.alloc([inventories.plain_bytes]u8, game_data.registry.items.len), .plain_lengths = try allocator.alloc(u8, game_data.registry.items.len) };
        @memset(self.views, .{});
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

    pub fn acquireMany(self: *Items, stacks: []const inventories.Stack, output: []Prepared) !void {
        return self.prepareBatch(128, stacks, output);
    }

    fn prepareBatch(self: *Items, comptime capacity: usize, stacks: []const inventories.Stack, output: []Prepared) !void {
        if (stacks.len != output.len or stacks.len > capacity) return error.WorkingSetTooLarge;
        if (stacks.len == 0) {
            if (self.deps.inventories.items.failed) return error.FailedTransaction;
            return;
        }
        var ids: [capacity]inventories.ItemId = undefined;
        var kept: [capacity]inventories.ItemView = undefined;
        var count: usize = 0;
        for (stacks) |stack| {
            if (!inventories.isCustom(stack.item.definition)) continue;
            ids[count] = stack.item.definition;
            count += 1;
        }
        try self.deps.inventories.acquireItems(ids[0..count], kept[0..count]);
        // Those handed out so far, and the custom ones taken from `kept`.
        var done: usize = 0;
        var taken: usize = 0;
        errdefer {
            for (output[0..done]) |prepared| prepared.release();
            for (kept[taken..count]) |view| view.release();
        }
        for (stacks, output) |stack, *prepared| {
            const definition = stack.item.definition;
            if (!inventories.isCustom(definition)) {
                if (definition >= self.plain.len) return error.UnknownItem;
                prepared.* = .{ .lease = null, .view = try View.parse(self.plain[definition][0..self.plain_lengths[definition]]) };
                done += 1;
                continue;
            }
            const lease = kept[taken].lease.?;
            const cached = &self.views[lease.index];
            const revision = lease.revision();
            if (cached.generation != lease.generation or cached.revision != revision) {
                const view = try View.parse(lease.read().?);
                cached.* = .{ .generation = lease.generation, .revision = revision, .view = view };
            }
            taken += 1;
            prepared.* = .{ .lease = lease, .view = cached.view };
            done += 1;
        }
    }

    pub fn acquire(self: *Items, stack: inventories.Stack) !Prepared {
        var prepared: [1]Prepared = undefined;
        try self.prepareBatch(1, &.{stack}, &prepared);
        return prepared[0];
    }

    pub fn kind(self: *Items, stack: inventories.Stack) !u32 {
        const prepared = try self.acquire(stack);
        defer prepared.release();
        return prepared.view.kind;
    }

    pub fn stackLimit(self: *Items, stack: inventories.Stack) !u16 {
        const prepared = try self.acquire(stack);
        defer prepared.release();
        return self.maximum(prepared.view);
    }

    pub fn stackLimits(self: *Items, stacks: []const inventories.Stack, limits: []u16) !void {
        if (stacks.len != limits.len or stacks.len > 128) return error.WorkingSetTooLarge;
        std.debug.assert(self.views.len > 0);
        var order: [128]u8 = undefined;
        for (order[0..stacks.len], 0..) |*index, at| index.* = @intCast(at);
        std.sort.pdq(u8, order[0..stacks.len], stacks, struct {
            fn less(values: []const inventories.Stack, a: u8, b: u8) bool {
                // By item, then by place: the order a stable sort gives.
                const left: u64 = @bitCast(values[a].item);
                const right: u64 = @bitCast(values[b].item);
                return if (left == right) a < b else left < right;
            }
        }.less);
        var cursor: usize = 0;
        while (cursor < stacks.len) {
            var unique: [128]inventories.Stack = undefined;
            var ends: [128]usize = undefined;
            var prepared: [128]Prepared = undefined;
            var count: usize = 0;
            const begin = cursor;
            while (cursor < stacks.len and count < @min(unique.len, self.views.len)) {
                const stack = stacks[order[cursor]];
                unique[count] = stack;
                cursor += 1;
                while (cursor < stacks.len and inventories.Stack.sameItem(stack, stacks[order[cursor]])) cursor += 1;
                ends[count] = cursor;
                count += 1;
            }
            try self.acquireMany(unique[0..count], prepared[0..count]);
            defer for (prepared[0..count]) |value| value.release();
            var at = begin;
            for (prepared[0..count], ends[0..count]) |value, end| {
                const limit = try self.maximum(value.view);
                for (order[at..end]) |index| limits[index] = limit;
                at = end;
            }
        }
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
