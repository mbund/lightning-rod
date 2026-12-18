const std = @import("std");

/// One release's tables, read from what registry_snapshotter extracted from the game: its data
/// snapshot (blocks, items, collision, protocol number) and its registry snapshot (every
/// registry's names in id order).
const Release = struct {
    data: std.json.Value,
    registries: std.StringHashMapUnmanaged([]const []const u8),

    fn read(io: std.Io, cwd: std.Io.Dir, allocator: std.mem.Allocator, data_path: []const u8, snapshot_path: []const u8) !Release {
        const bytes = try cwd.readFileAlloc(io, data_path, allocator, .limited(64 * 1024 * 1024));
        const data = (try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{})).value;
        return .{ .data = data, .registries = try readSnapshot(io, cwd, allocator, snapshot_path) };
    }

    fn blocks(self: Release) []const std.json.Value {
        return self.data.object.get("blocks").?.array.items;
    }

    fn items(self: Release) []const std.json.Value {
        return self.data.object.get("items").?.array.items;
    }

    /// A registry's names in id order, without the minecraft namespace.
    fn names(self: Release, registry: []const u8) ![]const []const u8 {
        return self.registries.get(registry) orelse error.MissingRegistry;
    }
};

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.next();
    const data_path = args.next() orelse return error.MissingDataPath;
    const snapshot_path = args.next() orelse return error.MissingSnapshotPath;
    const canonical_data_path = args.next() orelse return error.MissingCanonicalDataPath;
    const canonical_snapshot_path = args.next() orelse return error.MissingCanonicalSnapshotPath;
    const output_path = args.next() orelse return error.MissingOutputPath;
    if (args.next() != null) return error.TooManyArguments;

    const cwd = std.Io.Dir.cwd();
    const release = try Release.read(init.io, cwd, allocator, data_path, snapshot_path);
    const canonical = if (std.mem.eql(u8, data_path, canonical_data_path)) release else try Release.read(init.io, cwd, allocator, canonical_data_path, canonical_snapshot_path);
    const blocks = release.blocks();

    var output = std.array_list.Managed(u8).init(allocator);
    try output.appendSlice(
        "// Generated from what registry_snapshotter extracted from the game. Do not edit by hand.\n\n" ++
            "const std = @import(\"std\");\n\n" ++
            "pub const ItemInfo = struct { stack_size: u8, max_durability: u16, block_state: i32 };\n" ++
            "pub const BlockInfo = struct { default_state: i32, min_state: i32, max_state: i32, hardness: f32, resistance: f32, tool_offset: u32, tool_count: u8, requires_tool: bool, diggable: bool, visually_transparent: bool };\n" ++
            "/// A tool's Tool component on a block: its speed, and whether it is correct for the drops of a block that needs one.\n" ++
            "pub const ToolSpeed = struct { item_id: i32, multiplier: f32, harvest: bool };\n" ++
            "pub const CollisionBox = packed struct { min_x: i8, min_y: i8, min_z: i8, max_x: i8, max_y: i8, max_z: i8 };\n" ++
            "pub const CollisionShape = struct { offset: u32, count: u8 };\n\n" ++
            "pub const LightFace = [4]u64;\n\n",
    );

    for (blocks) |entry| {
        const block = entry.object;
        try output.print("pub const block_{s}_default_state: i32 = {};\n", .{ bare(try stringField(block, "name")), try intField(block, "default") });
    }

    var maximum_block_state: u64 = 0;
    for (blocks) |entry| maximum_block_state = @max(maximum_block_state, @as(u64, @intCast(try intField(entry.object, "maximum"))));
    try output.print("\npub const maximum_block_state: u32 = {};\n", .{maximum_block_state});
    try output.print("pub const block_state_bits: u8 = {};\n\n", .{std.math.log2_int_ceil(u64, maximum_block_state + 1)});

    // Where each state's name lies in the output, by state, to sort them once written.
    var spans = std.array_list.Managed(Span).init(allocator);
    try output.appendSlice("pub const block_state_names = &[_][]const u8{\n");
    for (blocks) |entry| {
        const block = entry.object;
        const min_state: usize = @intCast(try intField(block, "minimum"));
        const max_state: usize = @intCast(try intField(block, "maximum"));
        const is_door = std.mem.endsWith(u8, try stringField(block, "name"), "_door");
        var state_count: usize = 1;

        for (try properties(block)) |property| state_count *= (try arrayField(property.object, "values")).len;
        if (state_count != max_state - min_state + 1) return error.InvalidBlockStateProduct;
        if (is_door and state_count != 64) return error.InvalidDoorStates;
        // The names are written in state order, each state its place in the list.
        if (min_state != spans.items.len) return error.InvalidBlockStateOrder;

        for (0..state_count) |offset| {
            try output.appendSlice("    \"");
            const name_start = output.items.len;
            try writeBlockStateName(&output, block, offset);
            try spans.append(.{ .start = name_start, .end = output.items.len });
            if (is_door) {
                const name = output.items[name_start..];
                if (std.mem.indexOf(u8, name, ([_][]const u8{ "facing=north", "facing=south", "facing=west", "facing=east" })[offset / 16]) == null or
                    std.mem.indexOf(u8, name, if (offset & 8 == 0) "half=upper" else "half=lower") == null or
                    std.mem.indexOf(u8, name, if (offset & 4 == 0) "hinge=left" else "hinge=right") == null or
                    std.mem.indexOf(u8, name, if (offset & 2 == 0) "open=true" else "open=false") == null or
                    std.mem.indexOf(u8, name, if (offset & 1 == 0) "powered=true" else "powered=false") == null)
                    return error.InvalidDoorStates;
            }
            try output.appendSlice("\",\n");
        }
    }

    try output.appendSlice("};\n\n");
    try writeStateOrder(&output, allocator, spans.items);
    try output.appendSlice(
        "pub fn blockStateName(state: i32) ?[]const u8 {\n" ++
            "    if (state < 0 or state >= block_state_names.len) return null;\n" ++
            "    return block_state_names[@intCast(state)];\n" ++
            "}\n\n" ++
            "/// A state by its name, found by halving `block_state_order`.\n" ++
            "pub fn blockStateId(name: []const u8) ?i32 {\n" ++
            "    var low: usize = 0;\n" ++
            "    var high: usize = block_state_order.len;\n" ++
            "    while (low < high) {\n" ++
            "        const middle = low + (high - low) / 2;\n" ++
            "        const state = block_state_order[middle];\n" ++
            "        switch (std.mem.order(u8, block_state_names[state], name)) {\n" ++
            "            .lt => low = middle + 1,\n" ++
            "            .gt => high = middle,\n" ++
            "            .eq => return state,\n" ++
            "        }\n" ++
            "    }\n" ++
            "    return null;\n" ++
            "}\n\n",
    );

    try output.appendSlice("pub const door_state_ranges = [_]struct { minimum: u16, maximum: u16 }{\n");
    for (blocks) |entry| {
        const block = entry.object;
        if (!std.mem.endsWith(u8, try stringField(block, "name"), "_door")) continue;
        try output.print("    .{{ .minimum = {}, .maximum = {} }},\n", .{ try intField(block, "minimum"), try intField(block, "maximum") });
    }
    try output.appendSlice("};\n\n");

    try writeNamedRegistry(&output, allocator, "item", try release.names("minecraft:item"));
    try output.append('\n');
    try writeNamedRegistry(&output, allocator, "enchantment", try release.names("minecraft:enchantment"));
    try writeMappedRegistry(&output, allocator, "data_component", "dataComponent", try release.names("minecraft:data_component_type"));
    try writeMappedRegistry(&output, allocator, "particle", "particle", try release.names("minecraft:particle_type"));

    try writeSoundIds(&output, allocator, try release.names("minecraft:sound_event"));

    try writeCanonicalTranslations(&output, allocator, release, canonical);
    _ = try writeIdTranslations(&output, allocator, "sound", try release.names("minecraft:sound_event"), try canonical.names("minecraft:sound_event"), 1);
    _ = try writeIdTranslations(&output, allocator, "block", try release.names("minecraft:block"), try canonical.names("minecraft:block"), 0);
    _ = try writeIdTranslations(&output, allocator, "effect", try release.names("minecraft:mob_effect"), try canonical.names("minecraft:mob_effect"), 0);
    _ = try writeIdTranslations(&output, allocator, "attribute", try release.names("minecraft:attribute"), try canonical.names("minecraft:attribute"), 0);
    const snapshot = try cwd.readFileAlloc(init.io, canonical_snapshot_path, allocator, .limited(16 * 1024 * 1024));
    var reader = std.Io.Reader.fixed(snapshot);
    if (!std.mem.eql(u8, try reader.take(8), "LRREG002")) return error.InvalidSnapshot;
    _ = try reader.take(try reader.takeInt(u16, .big));
    const registry_count = try reader.takeInt(u32, .big);
    try output.appendSlice("\npub const NamedRegistry = struct { name: []const u8, entries: []const []const u8 };\npub const named_registries = [_]NamedRegistry{\n");
    for (0..registry_count) |_| {
        const name = try reader.take(try reader.takeInt(u16, .big));
        if (try reader.takeByte() > 1) return error.InvalidSnapshot;
        const count = try reader.takeInt(u32, .big);
        try output.print("    .{{ .name = \"{f}\", .entries = &.{{\n", .{std.zig.fmtString(name)});
        for (0..count) |_| {
            const entry = try reader.take(try reader.takeInt(u16, .big));
            _ = try reader.take(try reader.takeInt(u32, .big));
            try output.print("        \"{f}\",\n", .{std.zig.fmtString(entry)});
        }
        try output.appendSlice("    } },\n");
    }
    _ = try reader.take(try reader.takeInt(u32, .big));
    if (reader.seek != snapshot.len) return error.InvalidSnapshot;
    try output.appendSlice("};\n");

    const biomes = try release.names("minecraft:worldgen/biome");
    if (biomes.len > std.math.maxInt(u8) + 1) return error.TooManyBiomes;
    try output.appendSlice("\npub const biome_names = &[_][]const u8{\n");
    for (biomes) |name| try output.print("    \"minecraft:{s}\",\n", .{name});
    try output.appendSlice("};\n\n");
    try writeNameOrder(&output, allocator, "biome", biomes);
    try writeNameSearch(&output, "biome", "biome", "u8");

    try output.appendSlice("\npub const items = &[_]ItemInfo{\n");
    var blocks_by_name = std.StringHashMap(std.json.ObjectMap).init(allocator);
    for (blocks) |entry| try blocks_by_name.putNoClobber(try stringField(entry.object, "name"), entry.object);
    for (release.items()) |entry| {
        const item = entry.object;
        // An item places the block of its own name.
        const block_state = if (blocks_by_name.get(try stringField(item, "name"))) |block| try intField(block, "default") else 0;
        try output.print("    .{{ .stack_size = {}, .max_durability = {}, .block_state = {} }},\n", .{
            try intField(item, "stack_size"), try intField(item, "max_damage"), block_state,
        });
    }
    try output.appendSlice("};\n\n");

    const shapes = try arrayField(release.data.object, "shapes");
    try output.appendSlice("pub const collision_shapes = &[_]CollisionShape{\n");
    var collision_box_offset: usize = 0;
    for (shapes) |shape| {
        const count = shape.array.items.len;
        if (count > std.math.maxInt(u8)) return error.CollisionShapeTooLarge;
        try output.print("    .{{ .offset = {}, .count = {} }},\n", .{ collision_box_offset, count });
        collision_box_offset += count;
    }

    try output.appendSlice("};\n\npub const collision_boxes = &[_]CollisionBox{\n");
    for (shapes) |shape| {
        for (shape.array.items) |box_value| {
            if (box_value.array.items.len != 6) return error.InvalidCollisionBox;
            try output.appendSlice("    .{");
            const names = [_][]const u8{ "min_x", "min_y", "min_z", "max_x", "max_y", "max_z" };
            for (box_value.array.items, names) |coordinate, name| try output.print(" .{s} = {} ,", .{ name, try collisionCoordinate(coordinate) });
            try output.appendSlice(" },\n");
        }
    }
    try output.appendSlice("};\n\n");

    var light_faces: std.AutoArrayHashMapUnmanaged([4]u64, void) = .empty;
    try output.appendSlice("const collision_light_faces = &[_][6]u16{\n");
    for (shapes) |shape| {
        try output.appendSlice("    .{");
        for (0..6) |face| {
            const mask = try collisionLightFaceMask(shape, face);
            const result = try light_faces.getOrPut(allocator, mask);
            if (result.index > std.math.maxInt(u16)) return error.TooManyLightFaces;
            try output.print(" {},", .{result.index});
        }
        try output.appendSlice(" },\n");
    }
    try output.appendSlice("};\nconst light_faces = &[_]LightFace{\n");
    for (light_faces.keys()) |mask| try output.print("    .{{ 0x{x}, 0x{x}, 0x{x}, 0x{x} }},\n", .{ mask[0], mask[1], mask[2], mask[3] });
    try output.appendSlice("};\npub fn collisionLightFace(shape: u16, face: usize) LightFace {\n    return light_faces[collision_light_faces[shape][face]];\n}\n\n");

    try output.appendSlice("pub const block_state_collision_shape = &[_]u16{\n");
    var state: usize = 0;
    for (blocks) |entry| {
        const block = entry.object;
        const collision = try arrayField(block, "collision");
        if (try intField(block, "minimum") != state or collision.len != try intField(block, "maximum") - try intField(block, "minimum") + 1) return error.BlockCollisionStateCountMismatch;
        for (collision) |shape_id| {
            if (shape_id.integer < 0 or shape_id.integer >= shapes.len) return error.InvalidBlockCollisionShape;
            if (state % 16 == 0) try output.appendSlice("    ");
            try output.print("{},", .{shape_id.integer});
            if (state % 16 == 15) try output.append('\n') else try output.append(' ');
            state += 1;
        }
    }
    if (state != maximum_block_state + 1) return error.NonDenseBlockStateRegistry;
    if (state % 16 != 0) try output.append('\n');
    try output.appendSlice("};\n\n");
    try writeFluidStates(&output, blocks, @intCast(maximum_block_state + 1));

    try output.appendSlice("pub const block_tools = &[_]ToolSpeed{\n");
    for (blocks) |entry| {
        for (try arrayField(entry.object, "tools")) |tool| {
            const fields = tool.array.items;
            if (fields.len != 3) return error.InvalidTool;
            try output.print("    .{{ .item_id = {}, .multiplier = {e}, .harvest = {} }},\n", .{ fields[0].integer, @as(f32, @floatCast(try numberValue(fields[1]))), fields[2].bool });
        }
    }

    try output.appendSlice("};\n\npub const blocks = &[_]BlockInfo{\n");
    var tool_offset: u32 = 0;
    for (blocks) |entry| {
        const block = entry.object;
        const tool_count = (try arrayField(block, "tools")).len;
        if (tool_count > std.math.maxInt(u8)) return error.TooManyTools;
        try output.print("    .{{ .default_state = {}, .min_state = {}, .max_state = {}, .hardness = {d}, .resistance = {d}, .tool_offset = {}, .tool_count = {}, .requires_tool = {}, .diggable = {}, .visually_transparent = {} }},\n", .{
            try intField(block, "default"),                    try intField(block, "minimum"), try intField(block, "maximum"),
            try numberValue(block.get("hardness").?),          try numberValue(block.get("resistance").?), tool_offset,
            tool_count,                                        try boolField(block, "requires_tool"), try boolField(block, "diggable"),
            !try boolField(block, "occludes"),
        });
        tool_offset += @intCast(tool_count);
    }

    try output.appendSlice("};\n\npub const block_state_to_block = &[_]u16{\n");
    var state_blocks = try allocator.alloc(u16, @intCast(maximum_block_state + 1));
    @memset(state_blocks, 0);
    for (blocks, 0..) |entry, block_index| {
        const block = entry.object;
        const min_state: usize = @intCast(try intField(block, "minimum"));
        const max_state: usize = @intCast(try intField(block, "maximum"));
        @memset(state_blocks[min_state .. max_state + 1], @intCast(block_index));
    }
    for (state_blocks, 0..) |block_id, index| {
        if (index % 16 == 0) try output.appendSlice("    ");
        try output.print("{},", .{block_id});
        if (index % 16 == 15 or index + 1 == state_blocks.len) try output.append('\n') else try output.append(' ');
    }
    try output.appendSlice("};\n\n");

    try cwd.writeFile(init.io, .{ .sub_path = output_path, .data = output.items });
}

/// Every registry's names in id order, without the minecraft namespace, from a registry snapshot.
fn readSnapshot(io: std.Io, cwd: std.Io.Dir, allocator: std.mem.Allocator, path: []const u8) !std.StringHashMapUnmanaged([]const []const u8) {
    const snapshot = try cwd.readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024));
    var reader = std.Io.Reader.fixed(snapshot);
    if (!std.mem.eql(u8, try reader.take(8), "LRREG002")) return error.InvalidSnapshot;
    _ = try reader.take(try reader.takeInt(u16, .big));
    var result: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    for (0..try reader.takeInt(u32, .big)) |_| {
        const name = try reader.take(try reader.takeInt(u16, .big));
        if (try reader.takeByte() > 1) return error.InvalidSnapshot;
        const entries = try allocator.alloc([]const u8, try reader.takeInt(u32, .big));
        for (entries) |*entry| {
            entry.* = bare(try reader.take(try reader.takeInt(u16, .big)));
            _ = try reader.take(try reader.takeInt(u32, .big));
        }
        try result.putNoClobber(allocator, name, entries);
    }
    return result;
}

fn bare(name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, name, "minecraft:")) name["minecraft:".len..] else name;
}

fn properties(block: std.json.ObjectMap) ![]const std.json.Value {
    return arrayField(block, "properties");
}

fn writeFluidStates(output: *std.array_list.Managed(u8), blocks: []const std.json.Value, state_count: usize) !void {
    try output.appendSlice("pub const fluid_state_bits = &[_]u64{\n");
    var word: u64 = 0;
    var state_id: usize = 0;

    for (blocks) |entry| {
        const block = entry.object;
        const min_state: usize = @intCast(try intField(block, "minimum"));
        const max_state: usize = @intCast(try intField(block, "maximum"));
        if (min_state != state_id) return error.NonDenseBlockStateRegistry;
        var intrinsic_fluid = false;
        for ([_][]const u8{ "water", "lava", "kelp", "kelp_plant", "seagrass", "tall_seagrass", "bubble_column" }) |name| {
            intrinsic_fluid = intrinsic_fluid or std.mem.eql(u8, bare(try stringField(block, "name")), name);
        }

        for (0..max_state - min_state + 1) |offset| {
            if (intrinsic_fluid or try boolStateProperty(block, offset, "waterlogged"))
                word |= @as(u64, 1) << @intCast(state_id % 64);
            state_id += 1;

            if (state_id % 64 == 0) {
                try output.print("    0x{x},\n", .{word});
                word = 0;
            }
        }
    }

    if (state_id != state_count) return error.NonDenseBlockStateRegistry;

    if (state_id % 64 != 0) try output.print("    0x{x},\n", .{word});
    try output.appendSlice(
        \\};
    ++ "pub inline fn stateContainsFluid(block_state: i32) bool {\n" ++
        \\    if (block_state < 0 or block_state >= block_state_to_block.len) return false;
        \\    const state: usize = @intCast(block_state);
    ++ "    return fluid_state_bits[state >> 6] & (@as(u64, 1) << @intCast(state & 63)) != 0;\n" ++
        \\}
        \\
        \\
    );
}

fn writeCanonicalTranslations(output: *std.array_list.Managed(u8), allocator: std.mem.Allocator, target: Release, canonical: Release) !void {
    var block_ids = std.StringHashMap(i32).init(allocator);
    var name_buffer = std.array_list.Managed(u8).init(allocator);

    for (target.blocks()) |entry| {
        const block = entry.object;
        const min_state: usize = @intCast(try intField(block, "minimum"));
        const max_state: usize = @intCast(try intField(block, "maximum"));

        for (0..max_state - min_state + 1) |offset| {
            name_buffer.clearRetainingCapacity();
            try writeBlockStateName(&name_buffer, block, offset);
            try block_ids.put(try allocator.dupe(u8, name_buffer.items), @intCast(min_state + offset));
        }
    }

    var identity = true;
    try output.appendSlice("\npub const canonical_block_state_to_wire = &[_]i32{\n");

    for (canonical.blocks()) |entry| {
        const block = entry.object;
        const min_state: usize = @intCast(try intField(block, "minimum"));
        const max_state: usize = @intCast(try intField(block, "maximum"));

        for (0..max_state - min_state + 1) |offset| {
            name_buffer.clearRetainingCapacity();
            try writeBlockStateName(&name_buffer, block, offset);
            const wire_id = block_ids.get(name_buffer.items) orelse renamed: {
                const name = blockAlias(bare(try stringField(block, "name"))) orelse break :renamed -1;
                name_buffer.clearRetainingCapacity();
                try writeBlockStateNameAs(&name_buffer, block, offset, name);
                break :renamed block_ids.get(name_buffer.items) orelse -1;
            };

            if (wire_id != @as(i32, @intCast(min_state + offset))) identity = false;
            try output.print("    {},\n", .{wire_id});
        }
    }

    try output.appendSlice("};\n");

    const item_identity = try writeIdTranslations(output, allocator, "item", try target.names("minecraft:item"), try canonical.names("minecraft:item"), 0);
    try writeNamedRegistry(output, allocator, "entity", try target.names("minecraft:entity_type"));
    const entity_identity = try writeIdTranslations(output, allocator, "entity", try target.names("minecraft:entity_type"), try canonical.names("minecraft:entity_type"), 0);
    identity = identity and item_identity and entity_identity;
    try output.print("\npub const canonical_registries_identity = {};\n", .{identity});
}

/// Ids from the canonical release to this one by name, and back. The first `offset` ids are
/// reserved and kept as they are.
fn writeIdTranslations(output: *std.array_list.Managed(u8), allocator: std.mem.Allocator, comptime prefix: []const u8, target: []const []const u8, canonical: []const []const u8, offset: usize) !bool {
    var target_ids = std.StringHashMap(i32).init(allocator);
    const reverse = try allocator.alloc(i32, target.len + offset);
    @memset(reverse, -1);
    for (0..offset) |index| reverse[index] = @intCast(index);
    for (target, offset..) |name, id| try target_ids.put(name, @intCast(id));

    var identity = target.len == canonical.len;
    try output.print("\npub const canonical_{s}_to_wire = &[_]i32{{\n", .{prefix});
    for (0..offset) |index| try output.print("    {},\n", .{index});
    for (canonical, offset..) |name, id| {
        const mapped = target_ids.get(name) orelse renamed: {
            if (comptime !std.mem.eql(u8, prefix, "block") and !std.mem.eql(u8, prefix, "item")) break :renamed -1;
            const alias = blockAlias(name) orelse break :renamed -1;
            break :renamed target_ids.get(alias) orelse -1;
        };
        if (mapped >= 0) reverse[@intCast(mapped)] = @intCast(id);
        identity = identity and mapped == id;
        try output.print("    {},\n", .{mapped});
    }
    try output.print("}};\npub const wire_{s}_to_canonical = &[_]i32{{\n", .{prefix});
    for (reverse) |id| try output.print("    {},\n", .{id});
    try output.print("}};\npub const {s}_identity = {};\n", .{ prefix, identity });
    return identity;
}

/// Sounds by name, sorted, and the id a holder of each carries: one more than its registry id.
fn writeSoundIds(output: *std.array_list.Managed(u8), allocator: std.mem.Allocator, names: []const []const u8) !void {
    const Sound = struct { name: []const u8, id: usize };
    const sorted = try allocator.alloc(Sound, names.len);
    for (sorted, names, 1..) |*sound, name, id| sound.* = .{ .name = name, .id = id };
    std.sort.pdq(Sound, sorted, {}, struct {
        fn less(_: void, a: Sound, b: Sound) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);
    try output.appendSlice("pub const sounds = [_]struct { name: []const u8, id: i32 }{\n");
    for (sorted) |sound| try output.print("    .{{ .name = \"minecraft:{s}\", .id = {} }},\n", .{ sound.name, sound.id });
    try output.appendSlice(
        "};\n\n" ++
            "pub fn soundId(name: []const u8) ?i32 {\n" ++
            "    var low: usize = 0;\n" ++
            "    var high: usize = sounds.len;\n" ++
            "    while (low < high) {\n" ++
            "        const middle = low + (high - low) / 2;\n" ++
            "        switch (std.mem.order(u8, sounds[middle].name, name)) {\n" ++
            "            .lt => low = middle + 1,\n" ++
            "            .gt => high = middle,\n" ++
            "            .eq => return sounds[middle].id,\n" ++
            "        }\n" ++
            "    }\n" ++
            "    return null;\n" ++
            "}\n\n",
    );
}

fn writeNamedRegistry(output: *std.array_list.Managed(u8), allocator: std.mem.Allocator, comptime prefix: []const u8, names: []const []const u8) !void {
    try output.print("pub const {s}_names = &[_][]const u8{{\n", .{prefix});
    for (names) |name| try output.print("    \"minecraft:{s}\",\n", .{name});
    try writeRegistryLookup(output, allocator, prefix, prefix, names);
    try output.print("pub const {s}_ids = struct {{\n", .{prefix});
    for (names, 0..) |name, id| try output.print("    pub const @\"{s}\": i32 = {};\n", .{ name, id });
    try output.appendSlice("};\n\n");
}

fn writeMappedRegistry(output: *std.array_list.Managed(u8), allocator: std.mem.Allocator, comptime prefix: []const u8, comptime function_prefix: []const u8, names: []const []const u8) !void {
    try output.print("pub const {s}_names = &[_][]const u8{{\n", .{prefix});
    for (names) |name| try output.print("    \"minecraft:{s}\",\n", .{name});
    try writeRegistryLookup(output, allocator, prefix, function_prefix, names);
}

fn writeRegistryLookup(output: *std.array_list.Managed(u8), allocator: std.mem.Allocator, comptime names: []const u8, comptime functions: []const u8, entries: []const []const u8) !void {
    try output.print(
        "}};\n\npub fn {s}Name(id: i32) ?[]const u8 {{\n" ++
            "    if (id < 0 or id >= {s}_names.len) return null;\n" ++
            "    return {s}_names[@intCast(id)];\n" ++
            "}}\n\n",
        .{ functions, names, names },
    );
    try writeNameOrder(output, allocator, names, entries);
    try writeNameSearch(output, names, functions, "i32");
}

/// The entries of a registry in the byte order of their names, which a lookup by name halves. All
/// share the `minecraft:` the names are written with, so the bare names sort the same. Two entries of
/// one name would make the lookup ambiguous, so none may.
fn writeNameOrder(output: *std.array_list.Managed(u8), allocator: std.mem.Allocator, comptime names: []const u8, entries: []const []const u8) !void {
    if (entries.len > std.math.maxInt(u16) + 1) return error.TooManyRegistryEntries;
    const order = try allocator.alloc(u16, entries.len);
    defer allocator.free(order);
    for (order, 0..) |*entry, index| entry.* = @intCast(index);
    const Names = struct {
        fn before(all: []const []const u8, a: u16, b: u16) bool {
            return std.mem.order(u8, all[a], all[b]) == .lt;
        }
    };
    std.sort.pdq(u16, order, entries, Names.before);
    if (order.len > 1) for (order[1..], order[0 .. order.len - 1]) |entry, previous| {
        if (!Names.before(entries, previous, entry)) return error.DuplicateRegistryName;
    };
    try output.print("/// Every entry of {s}_names, in the byte order of its name.\npub const {s}_order = [_]u16{{\n", .{ names, names });
    for (order) |entry| try output.print("    {},\n", .{entry});
    try output.appendSlice("};\n\n");
}

/// An entry by its name, found by halving the order `writeNameOrder` wrote.
fn writeNameSearch(output: *std.array_list.Managed(u8), comptime names: []const u8, comptime functions: []const u8, comptime result: []const u8) !void {
    try output.print(
        "/// An entry by its name, found by halving `{s}_order`.\n" ++
            "pub fn {s}Id(name: []const u8) ?{s} {{\n" ++
            "    var low: usize = 0;\n" ++
            "    var high: usize = {s}_order.len;\n" ++
            "    while (low < high) {{\n" ++
            "        const middle = low + (high - low) / 2;\n" ++
            "        const id = {s}_order[middle];\n" ++
            "        switch (std.mem.order(u8, {s}_names[id], name)) {{\n" ++
            "            .lt => low = middle + 1,\n" ++
            "            .gt => high = middle,\n" ++
            "            .eq => return @intCast(id),\n" ++
            "        }}\n" ++
            "    }}\n" ++
            "    return null;\n" ++
            "}}\n\n",
        .{ names, functions, result, names, names, names },
    );
}

/// Where a name lies in the output.
const Span = struct { start: usize, end: usize };

/// The states in the byte order of their names, which a lookup by name halves. Two states of one
/// name would make it ambiguous, so none may. Checked here and by game_data's tests, not as the
/// generated file compiles: a comptime check of 29,671 names takes 36 s a release.
fn writeStateOrder(output: *std.array_list.Managed(u8), allocator: std.mem.Allocator, spans: []const Span) !void {
    if (spans.len > std.math.maxInt(u16) + 1) return error.TooManyBlockStates;
    const order = try allocator.alloc(u16, spans.len);
    for (order, 0..) |*state, index| state.* = @intCast(index);
    const Names = struct {
        bytes: []const u8,
        spans: []const Span,
        fn name(self: @This(), state: u16) []const u8 {
            return self.bytes[self.spans[state].start..self.spans[state].end];
        }
        fn before(self: @This(), a: u16, b: u16) bool {
            return std.mem.order(u8, self.name(a), self.name(b)) == .lt;
        }
    };
    const names: Names = .{ .bytes = output.items, .spans = spans };
    std.sort.pdq(u16, order, names, Names.before);
    if (order.len > 1) for (order[1..], order[0 .. order.len - 1]) |state, previous| {
        if (!names.before(previous, state)) return error.DuplicateBlockStateName;
    };
    try output.appendSlice("/// Every state, in the byte order of its name.\npub const block_state_order = [_]u16{\n");
    for (order) |state| try output.print("    {},\n", .{state});
    try output.appendSlice("};\n\n");
}

fn writeBlockStateName(output: *std.array_list.Managed(u8), block: std.json.ObjectMap, offset: usize) !void {
    return writeBlockStateNameAs(output, block, offset, bare(try stringField(block, "name")));
}

fn blockAlias(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "chain")) return "iron_chain";
    if (std.mem.eql(u8, name, "iron_chain")) return "chain";
    return null;
}

/// A state's name with the first property most significant in its offset, the order the
/// snapshotter checked the game's states follow.
fn writeBlockStateNameAs(output: *std.array_list.Managed(u8), block: std.json.ObjectMap, offset: usize, name: []const u8) !void {
    try output.appendSlice("minecraft:");
    try output.appendSlice(name);
    const states = try properties(block);
    if (states.len == 0) return;
    try output.append('[');

    for (states, 0..) |state_value, property_index| {
        const state = state_value.object;
        var stride: usize = 1;
        for (states[property_index + 1 ..]) |later| stride *= (try arrayField(later.object, "values")).len;
        const values = try arrayField(state, "values");
        if (property_index != 0) try output.append(',');
        try output.appendSlice(try stringField(state, "name"));
        try output.append('=');
        try output.appendSlice(values[(offset / stride) % values.len].string);
    }

    try output.append(']');
}

fn boolStateProperty(block: std.json.ObjectMap, offset: usize, property_name: []const u8) !bool {
    const states = try properties(block);

    for (states, 0..) |state_value, property_index| {
        const state = state_value.object;
        if (!std.mem.eql(u8, try stringField(state, "name"), property_name)) continue;
        const values = try arrayField(state, "values");
        if (values.len != 2 or !std.mem.eql(u8, values[0].string, "true") or !std.mem.eql(u8, values[1].string, "false")) return error.BlockStatePropertyIsNotBoolean;

        var stride: usize = 1;
        for (states[property_index + 1 ..]) |later| stride *= (try arrayField(later.object, "values")).len;
        return ((offset / stride) % 2) == 0;
    }

    return false;
}

fn intField(object: std.json.ObjectMap, name: []const u8) !i64 {
    return switch (object.get(name) orelse return error.MissingField) {
        .integer => |v| v,
        else => error.FieldIsNotInteger,
    };
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    return switch (object.get(name) orelse return error.MissingField) {
        .string => |v| v,
        else => error.FieldIsNotString,
    };
}

fn arrayField(object: std.json.ObjectMap, name: []const u8) ![]const std.json.Value {
    return switch (object.get(name) orelse return error.MissingField) {
        .array => |v| v.items,
        else => error.FieldIsNotArray,
    };
}

fn boolField(object: std.json.ObjectMap, name: []const u8) !bool {
    return switch (object.get(name) orelse return error.MissingField) {
        .bool => |v| v,
        else => error.FieldIsNotBoolean,
    };
}

fn numberValue(value: std.json.Value) !f64 {
    return switch (value) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        else => error.FieldIsNotNumber,
    };
}

fn collisionCoordinate(value: std.json.Value) !i8 {
    const scaled = (try numberValue(value)) * 64.0;
    const rounded = @round(scaled);
    if (@abs(scaled - rounded) > 0.0000001 or rounded < std.math.minInt(i8) or rounded > std.math.maxInt(i8))
        return error.InvalidCollisionCoordinate;
    return @intFromFloat(rounded);
}

fn collisionLightFaceMask(shape: std.json.Value, face: usize) ![4]u64 {
    std.debug.assert(face < 6);
    var rows: [64]u64 = @splat(0);
    const axis = face / 2;
    const horizontal: usize = if (axis == 0) 1 else 0;
    const vertical: usize = if (axis == 2) 1 else 2;

    for (shape.array.items) |box| {
        if (box.array.items.len != 6) return error.InvalidCollisionBox;

        var coordinates: [6]i8 = undefined;

        for (box.array.items, &coordinates) |value, *coordinate| coordinate.* = try collisionCoordinate(value);
        if (coordinates[axis + (face % 2) * 3] != (if (face % 2 == 0) @as(i8, 0) else 64)) continue;

        const left: usize = @intCast(std.math.clamp(coordinates[horizontal], 0, 64));
        const right: usize = @intCast(std.math.clamp(coordinates[horizontal + 3], 0, 64));
        const bottom: usize = @intCast(std.math.clamp(coordinates[vertical], 0, 64));
        const top: usize = @intCast(std.math.clamp(coordinates[vertical + 3], 0, 64));
        if (left >= right or bottom >= top) continue;

        const full: u64 = std.math.maxInt(u64);
        const mask = (full << @as(u6, @intCast(left))) & (full >> @as(u6, @intCast(64 - right)));
        std.debug.assert(mask != 0);

        for (rows[bottom..top]) |*row| row.* |= mask;
    }

    var result: [4]u64 = @splat(0);

    for (0..16) |v| {
        const covered = rows[v * 4] & rows[v * 4 + 1] & rows[v * 4 + 2] & rows[v * 4 + 3];

        for (0..16) |u| {
            const mask = @as(u64, 15) << @as(u6, @intCast(u * 4));

            if (covered & mask == mask) {
                const bit = v * 16 + u;
                result[bit >> 6] |= @as(u64, 1) << @intCast(bit & 63);
            }
        }
    }

    return result;
}
