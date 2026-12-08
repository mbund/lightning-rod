const std = @import("std");
const wire = @import("wire_1_21_5");
const game_data = @import("game_data");
const encoding = @import("protocol_support");
const components = @import("item_components.zig");
const Items = @import("items.zig").Items;
const packets = @import("minecraft_packets");
const Packets = packets.Packets;
const custom_data = @import("vanilla_content").custom_data;

const Custom = wire.TypedDataComponent.cases.value.custom_data.Payload;
const Stew = wire.TypedDataComponent.cases.value.suspicious_stew_effects.Payload;
const Potion = wire.TypedDataComponent.cases.value.potion_contents.Payload;
const BlockState = wire.TypedDataComponent.cases.value.block_state.Payload;

pub const ItemContent = struct {
    pub const id = "minecraft:item_content";
    pub const Configuration = struct {};
    pub const Dependencies = struct { items: *Items, packets: *Packets };
    deps: Dependencies,
    normalization: std.heap.FixedBufferAllocator,

    pub fn init(allocator: std.mem.Allocator, deps: Dependencies) !*ItemContent {
        const self = try allocator.create(ItemContent);
        const fields = deps.items.deps.inventories.config.max_item_bytes / 4;
        const bytes = try std.math.add(usize, try std.math.mul(usize, fields, @sizeOf(custom_data.Field)), @alignOf(custom_data.Field));
        self.* = .{ .deps = deps, .normalization = .init(try allocator.alloc(u8, bytes)) };
        try deps.items.components.on(.custom_data, self, .{ .read = readCustom, .write = writeCustom });
        try deps.items.components.on(.suspicious_stew_effects, self, .{ .read = readStew, .write = writeStew });
        try deps.items.components.on(.potion_contents, self, .{ .read = readPotion, .write = writePotion });
        try deps.items.components.on(.block_state, self, .{ .read = readBlockState, .write = writeBlockState });
        return self;
    }

    fn readCustom(packet: Custom.Reader, self: *ItemContent, context: components.ReadContext) !Custom.Reader.Done {
        const value, const done = try packet.value();
        self.normalization.reset();
        defer self.normalization.reset();
        const canonical = try custom_data.canonicalize(value, context.output.*, self.normalization.allocator());
        context.output.* = context.output.*[canonical.len..];
        return done;
    }

    fn writeCustom(packet: Custom.Writer, _: *ItemContent, context: components.WriteContext) !Custom.Writer.Done {
        return packet.value(context.value orelse return error.Corrupt);
    }

    fn readBlockState(packet: BlockState.Reader, _: *ItemContent, context: components.ReadContext) !BlockState.Reader.Done {
        var properties = try packet.value();
        if (properties.remaining > 64) return error.InvalidComponent;
        const Property = struct { name: []const u8, value: []const u8 };
        var values: [64]Property = undefined;
        var count: usize = 0;
        while (try properties.next()) |property| {
            const name, const next = try property.key();
            const value, const done = try next.value();
            const existing = for (values[0..count]) |*entry| {
                if (std.mem.eql(u8, entry.name, name)) break entry;
            } else null;
            if (existing) |entry| entry.value = value else {
                values[count] = .{ .name = name, .value = value };
                count += 1;
            }
            try properties.advance(done);
        }
        std.mem.sortUnstable(Property, values[0..count], {}, struct {
            fn less(_: void, a: Property, b: Property) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        context.output.* = try encoding.write_varint(context.output.*, @intCast(count));
        for (values[0..count]) |entry| {
            context.output.* = try encoding.write_pstring(context.output.*, entry.name, i32);
            context.output.* = try encoding.write_pstring(context.output.*, entry.value, i32);
        }
        return properties.finish();
    }

    fn writeBlockState(packet: BlockState.Writer, _: *ItemContent, context: components.WriteContext) !BlockState.Writer.Done {
        const count, var bytes = try encoding.read_varint(context.value orelse return error.Corrupt);
        if (count < 0 or count > 64) return error.Corrupt;
        var properties = try packet.value(@intCast(count));
        for (0..@intCast(count)) |_| {
            const name, const after_name = try encoding.read_buffer_counted(bytes, i32);
            const value, const rest = try encoding.read_buffer_counted(after_name, i32);
            const entry = (try properties.next()).?;
            try properties.advance(try (try entry.key(name)).value(value));
            bytes = rest;
        }
        if (bytes.len != 0) return error.Corrupt;
        return properties.finish();
    }

    fn readStew(packet: Stew.Reader, _: *ItemContent, context: components.ReadContext) !Stew.Reader.Done {
        var effects = try packet.value();
        if (effects.remaining > 256) return error.InvalidComponent;
        context.output.* = try encoding.write_varint(context.output.*, @intCast(effects.remaining));
        while (try effects.next()) |entry| {
            const effect_id, const next = try entry.effect();
            const duration, const done = try next.duration();
            if (duration < 0) return error.InvalidComponent;
            const name = try context.selected.registryName("minecraft:mob_effect", effect_id);
            const canonical = try game_data.snapshot.id(game_data.registry_snapshot, "minecraft:mob_effect", name) orelse return error.UnsupportedComponent;
            context.output.* = try encoding.write_varint(context.output.*, @intCast(canonical));
            context.output.* = try encoding.write_varint(context.output.*, duration);
            try effects.advance(done);
        }
        return effects.finish();
    }

    fn writeStew(packet: Stew.Writer, self: *ItemContent, context: components.WriteContext) !Stew.Writer.Done {
        const count, var bytes = try encoding.read_varint(context.value orelse return error.Corrupt);
        if (count < 0 or count > 256) return error.Corrupt;
        const selected = try self.deps.packets.definition(context.protocol);
        var effects = try packet.value(@intCast(count));
        for (0..@intCast(count)) |_| {
            const effect_id, const after_id = try encoding.read_varint(bytes);
            const duration, const rest = try encoding.read_varint(after_id);
            if (effect_id < 0 or duration < 0) return error.Corrupt;
            const name = try game_data.snapshot.name(game_data.registry_snapshot, "minecraft:mob_effect", @intCast(effect_id)) orelse return error.Corrupt;
            const entry = (try effects.next()).?;
            try effects.advance(try (try entry.effect(try selected.registryId("minecraft:mob_effect", name))).duration(duration));
            bytes = rest;
        }
        if (bytes.len != 0) return error.Corrupt;
        return effects.finish();
    }

    /// The deepest chain of hidden effects a potion's effect may carry: one per amplifier.
    const max_hidden = 256;
    const max_potion_effects = 256;

    /// PotionContents as kept: a flag byte (1 potion, 2 color, 4 name), the potion by canonical
    /// id, the color, the custom effects each as its canonical id and its details down the hidden
    /// chain, then the name.
    fn readPotion(packet: Potion.Reader, _: *ItemContent, context: components.ReadContext) !Potion.Reader.Done {
        const flags = &context.output.*[0];
        flags.* = 0;
        context.output.* = context.output.*[1..];
        var potion_field = try packet.potion();
        var potion = try potion_field.begin();
        const after_potion = switch (try potion.value()) {
            .none => |done| try potion_field.advance(done),
            .some => |found| some: {
                var child = found;
                const potion_id, const read = try (try child.begin()).value();
                const name = try context.selected.registryName("minecraft:potion", potion_id);
                const canonical = try game_data.snapshot.id(game_data.registry_snapshot, "minecraft:potion", name) orelse return error.UnsupportedComponent;
                context.output.* = try encoding.write_varint(context.output.*, @intCast(canonical));
                flags.* |= 1;
                break :some try potion_field.advance(try child.advance(read));
            },
        };
        var color_field = try after_potion.customColor();
        var color = try color_field.begin();
        const after_color = switch (try color.value()) {
            .none => |done| try color_field.advance(done),
            .some => |found| some: {
                var child = found;
                const value, const read = try (try child.begin()).value();
                if (context.output.len < 4) return error.NoSpaceLeft;
                std.mem.writeInt(i32, context.output.*[0..4], value, .little);
                context.output.* = context.output.*[4..];
                flags.* |= 2;
                break :some try color_field.advance(try child.advance(read));
            },
        };
        var effects = try after_color.customEffects();
        if (effects.remaining > max_potion_effects) return error.InvalidComponent;
        context.output.* = try encoding.write_varint(context.output.*, @intCast(effects.remaining));
        while (try effects.next()) |entry| {
            const effect_id, const next = try entry.effect();
            const name = try context.selected.registryName("minecraft:mob_effect", effect_id);
            const canonical = try game_data.snapshot.id(game_data.registry_snapshot, "minecraft:mob_effect", name) orelse return error.UnsupportedComponent;
            context.output.* = try encoding.write_varint(context.output.*, @intCast(canonical));
            const level, const after_amplifier = try next.amplifier();
            const duration, const after_duration = try after_amplifier.duration();
            const ambient, const after_ambient = try after_duration.ambient();
            const particles, const after_particles = try after_ambient.showParticles();
            const icon, const after_icon = try after_particles.showIcon();
            const effect_flags = try keepDetails(context, level, duration, ambient, particles, icon);
            var hidden_field = try after_icon.hiddenEffect();
            try effects.advance(try hidden_field.advance(try readHidden(@TypeOf(try hidden_field.begin()), try hidden_field.begin(), context, effect_flags, 0)));
        }
        const after_effects = try effects.finish();
        var name_field = try after_effects.customName();
        var name = try name_field.begin();
        return switch (try name.value()) {
            .none => |done| try name_field.advance(done),
            .some => |found| some: {
                var child = found;
                const text, const read = try (try child.begin()).value();
                context.output.* = try encoding.write_pstring(context.output.*, text, i32);
                flags.* |= 4;
                break :some try name_field.advance(try child.advance(read));
            },
        };
    }

    /// A MobEffectInstance.Details: amplifier, duration and a flag byte (1 ambient, 2 particles,
    /// 4 icon, 8 hides another), then what it hides.
    /// MobEffectInstance.Details, an effect's settings, kept as its level, duration and flags.
    fn readDetails(details: wire.Details.Reader, context: components.ReadContext, depth: usize) anyerror!wire.Details.Reader.Done {
        if (depth >= max_hidden) return error.InvalidComponent;
        const level, const after_amplifier = try details.amplifier();
        const duration, const after_duration = try after_amplifier.duration();
        const ambient, const after_ambient = try after_duration.ambient();
        const particles, const after_particles = try after_ambient.showParticles();
        const icon, const after_icon = try after_particles.showIcon();
        const flags = try keepDetails(context, level, duration, ambient, particles, icon);
        var hidden_field = try after_icon.hiddenEffect();
        return hidden_field.advance(try readHidden(@TypeOf(try hidden_field.begin()), try hidden_field.begin(), context, flags, depth));
    }

    /// The effect a stronger one hides, which returns when that one ends, flagged in the details.
    fn readHidden(comptime Option: type, hidden: Option, context: components.ReadContext, flags: *u8, depth: usize) !Option.Done {
        return switch (try hidden.value()) {
            .none => |done| done,
            .some => |found| some: {
                flags.* |= 8;
                var child = found;
                break :some try child.advance(try readDetails(try child.begin(), context, depth + 1));
            },
        };
    }

    fn keepDetails(context: components.ReadContext, level: i32, duration: i32, ambient: bool, particles: bool, icon: bool) !*u8 {
        if (level < 0 or level > 255 or duration < -1) return error.InvalidComponent;
        context.output.* = try encoding.write_varint(context.output.*, level);
        context.output.* = try encoding.write_varint(context.output.*, duration);
        if (context.output.len < 1) return error.NoSpaceLeft;
        const flags = &context.output.*[0];
        flags.* = @as(u8, @intFromBool(ambient)) | @as(u8, @intFromBool(particles)) << 1 | @as(u8, @intFromBool(icon)) << 2;
        context.output.* = context.output.*[1..];
        return flags;
    }

    fn writePotion(packet: Potion.Writer, self: *ItemContent, context: components.WriteContext) !Potion.Writer.Done {
        var bytes = context.value orelse return error.Corrupt;
        if (bytes.len < 1) return error.Corrupt;
        const flags = bytes[0];
        bytes = bytes[1..];
        const selected = try self.deps.packets.definition(context.protocol);
        var potion_field = try packet.potion();
        const after_potion = if (flags & 1 != 0) present: {
            const canonical, const rest = try encoding.read_varint(bytes);
            bytes = rest;
            const name = try game_data.snapshot.name(game_data.registry_snapshot, "minecraft:potion", std.math.cast(u32, canonical) orelse return error.Corrupt) orelse return error.Corrupt;
            break :present try potion_field.advance(try (try potion_field.begin()).some(try selected.registryId("minecraft:potion", name)));
        } else try potion_field.advance(try (try potion_field.begin()).none());
        var color_field = try after_potion.customColor();
        const after_color = if (flags & 2 != 0) present: {
            if (bytes.len < 4) return error.Corrupt;
            const value = std.mem.readInt(i32, bytes[0..4], .little);
            bytes = bytes[4..];
            break :present try color_field.advance(try (try color_field.begin()).some(value));
        } else try color_field.advance(try (try color_field.begin()).none());
        const count, bytes = try encoding.read_varint(bytes);
        if (count < 0 or count > max_potion_effects) return error.Corrupt;
        var effects = try after_color.customEffects(@intCast(count));
        for (0..@intCast(count)) |_| {
            const canonical, const rest = try encoding.read_varint(bytes);
            bytes = rest;
            const name = try game_data.snapshot.name(game_data.registry_snapshot, "minecraft:mob_effect", std.math.cast(u32, canonical) orelse return error.Corrupt) orelse return error.Corrupt;
            const entry = (try effects.next()).?;
            try effects.advance(try packets.nested(.{writePotionEffect}).write(entry, .{ .id = try selected.registryId("minecraft:mob_effect", name), .bytes = &bytes }));
        }
        const after_effects = try effects.finish();
        var name_field = try after_effects.customName();
        if (flags & 4 != 0) {
            const text, const rest = try encoding.read_buffer_counted(bytes, i32);
            bytes = rest;
            if (bytes.len != 0) return error.Corrupt;
            return name_field.advance(try (try name_field.begin()).some(text));
        }
        if (bytes.len != 0) return error.Corrupt;
        return name_field.advance(try (try name_field.begin()).none());
    }

    const KeptEffect = struct { id: i32, bytes: *[]const u8 };

    fn writePotionEffect(packet: wire.MobEffectInstance.Writer, kept: KeptEffect) !wire.MobEffectInstance.Writer.Done {
        const details = try takeDetails(kept.bytes);
        const shown = try (try (try (try (try (try packet.effect(kept.id)).amplifier(details.level)).duration(details.duration)).ambient(details.flags & 1 != 0)).showParticles(details.flags & 2 != 0)).showIcon(details.flags & 4 != 0);
        var hidden_field = try shown.hiddenEffect();
        return hidden_field.advance(try writeHidden(@TypeOf(try hidden_field.begin()), try hidden_field.begin(), kept.bytes, details.flags, 0));
    }

    const KeptDetails = struct { bytes: *[]const u8, depth: usize };

    fn writeDetails(packet: wire.Details.Writer, kept: KeptDetails) anyerror!wire.Details.Writer.Done {
        if (kept.depth >= max_hidden) return error.Corrupt;
        const details = try takeDetails(kept.bytes);
        const shown = try (try (try (try (try packet.amplifier(details.level)).duration(details.duration)).ambient(details.flags & 1 != 0)).showParticles(details.flags & 2 != 0)).showIcon(details.flags & 4 != 0);
        var hidden_field = try shown.hiddenEffect();
        return hidden_field.advance(try writeHidden(@TypeOf(try hidden_field.begin()), try hidden_field.begin(), kept.bytes, details.flags, kept.depth));
    }

    fn writeHidden(comptime Option: type, hidden: Option, bytes: *[]const u8, flags: u8, depth: usize) !Option.Done {
        if (flags & 8 == 0) return hidden.none();
        var inner = try hidden.some();
        return inner.advance(try packets.nested(.{writeDetails}).write(try inner.begin(), .{ .bytes = bytes, .depth = depth + 1 }));
    }

    /// An effect's kept level, duration and flags, from the item's canonical bytes.
    fn takeDetails(bytes: *[]const u8) !struct { level: i32, duration: i32, flags: u8 } {
        const level, const after_level = try encoding.read_varint(bytes.*);
        const duration, const after_duration = try encoding.read_varint(after_level);
        if (after_duration.len < 1) return error.Corrupt;
        bytes.* = after_duration[1..];
        return .{ .level = level, .duration = duration, .flags = after_duration[0] };
    }
};
