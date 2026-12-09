const crafting = @import("crafting.zig");
const std = @import("std");
const packets = @import("minecraft_packets");
const recipes = @import("recipes.zig");
const game_data = @import("game_data");
const data = @import("vanilla_items").item_data;
const item_packets = @import("vanilla_items").item_packets;
const Items = @import("vanilla_items").items.Items;
const inventories = @import("inventories");
const wire_1_21_5 = @import("wire_1_21_5");
const wire_1_21_6 = @import("wire_1_21_6");
const wire_1_21_8 = @import("wire_1_21_8");
const wire_1_21_9 = @import("wire_1_21_9");
const wire_1_21_11 = @import("wire_1_21_11");
const wire_26_1 = @import("wire_26_1");
const wire_26_2 = @import("wire_26_2");
const wire_26_3 = @import("wire_26_3");

pub const Slot = union(enum) {
    empty,
    fuel,
    item: u32,
    stack: struct { view: data.View, count: u16 },
    composite: []const Slot,
    remainder: struct { input: *const Slot, remainder: *const Slot },
};
pub const Display = struct {
    ingredients: []const Slot,
    result: Slot,
    station: Slot,
    base_bytes: usize,
    stack_count: usize,

    pub fn maximumBytes(self: Display, component_bytes: usize) !usize {
        return std.math.add(usize, self.base_bytes, try std.math.mul(usize, self.stack_count, component_bytes));
    }
};
pub const Context = struct { table: *const recipes.BookTable, displays: []const Display, items: *Items, recipient: u128 };
const SlotArgs = struct { slot: *const Slot, registry: packets.Registry, context: Context };
const DisplayArgs = struct { id: usize, registry: packets.Registry, context: Context };
const slot_callbacks = .{ Codec(wire_1_21_5).slot, Codec(wire_1_21_6).slot, Codec(wire_1_21_8).slot, Codec(wire_1_21_9).slot, Codec(wire_1_21_11).slot, Codec(wire_26_1).slot, Codec(wire_26_2).slot, Codec(wire_26_3).slot };
const display_callbacks = .{ Codec(wire_1_21_5).display, Codec(wire_1_21_6).display, Codec(wire_1_21_8).display, Codec(wire_1_21_9).display, Codec(wire_1_21_11).display, Codec(wire_26_1).display, Codec(wire_26_2).display, Codec(wire_26_3).display };
const writeSlot = packets.nested(slot_callbacks).write;
const writeDisplay = packets.nested(display_callbacks).write;
const CompositeArgs = struct { values: []const Slot, registry: packets.Registry, context: Context };
const composite_callbacks = .{ Codec(wire_1_21_5).composite, Codec(wire_1_21_6).composite, Codec(wire_1_21_8).composite, Codec(wire_1_21_9).composite, Codec(wire_1_21_11).composite, Codec(wire_26_1).composite, Codec(wire_26_2).composite, Codec(wire_26_3).composite };
const writeComposite = packets.nested(composite_callbacks).write;
const RemainderArgs = struct { input: *const Slot, remainder: *const Slot, registry: packets.Registry, context: Context };
const remainder_callbacks = .{ Codec(wire_1_21_5).withRemainder, Codec(wire_1_21_6).withRemainder, Codec(wire_1_21_8).withRemainder, Codec(wire_1_21_9).withRemainder, Codec(wire_1_21_11).withRemainder, Codec(wire_26_1).withRemainder, Codec(wire_26_2).withRemainder, Codec(wire_26_3).withRemainder };
const writeRemainder = packets.nested(remainder_callbacks).write;
pub const add = .{ Codec(wire_1_21_5).add, Codec(wire_1_21_6).add, Codec(wire_1_21_8).add, Codec(wire_1_21_9).add, Codec(wire_1_21_11).add, Codec(wire_26_1).add, Codec(wire_26_2).add, Codec(wire_26_3).add };
pub const ghost = .{ Codec(wire_1_21_5).ghost, Codec(wire_1_21_6).ghost, Codec(wire_1_21_8).ghost, Codec(wire_1_21_9).ghost, Codec(wire_1_21_11).ghost, Codec(wire_26_1).ghost, Codec(wire_26_2).ghost, Codec(wire_26_3).ghost };
pub const settings = .{ writeSettings_1_21_5, writeSettings_1_21_6 };
pub const properties = .{ Codec(wire_1_21_5).properties, Codec(wire_1_21_6).properties, Codec(wire_1_21_8).properties, Codec(wire_1_21_9).properties, Codec(wire_1_21_11).properties, Codec(wire_26_1).properties, Codec(wire_26_2).properties, Codec(wire_26_3).properties };
pub const remove = .{ Codec(wire_1_21_5).remove, Codec(wire_1_21_6).remove, Codec(wire_1_21_8).remove, Codec(wire_1_21_9).remove, Codec(wire_1_21_11).remove, Codec(wire_26_1).remove, Codec(wire_26_2).remove, Codec(wire_26_3).remove };

const IDsArgs = struct { ingredient: recipes.Ingredient, registry: packets.Registry, table: *const recipes.BookTable };
const writeIDs = packets.nested(.{encodeIDs}).write;
fn encodeIDs(packet: wire_1_21_5.ContentsIngredient.Writer, args: IDsArgs) !wire_1_21_5.ContentsIngredient.Writer.Done {
    const choices = args.table.alternatives[args.ingredient.offset..][0..args.ingredient.count];
    var count: usize = 0;
    for (choices) |kind| if (args.registry.items[kind] >= 0) {
        count += 1;
    };
    var values = try packet.ids(count);
    for (choices) |kind| if (args.registry.items[kind] >= 0) {
        values = try values.element(args.registry.items[kind]);
    };
    return values.finish();
}

/// RecipeBookSettings: whether each book is open and filtering, two bits a book from crafting up.
fn writeSettings_1_21_5(packet: wire_1_21_5.play.toClient.packet_recipe_book_settings.Writer, value: u8) ![]u8 {
    const crafting_book = try (try packet.craftingOpen(value & 1 != 0)).craftingFiltering(value & 2 != 0);
    const furnace = try (try crafting_book.furnaceOpen(value & 4 != 0)).furnaceFiltering(value & 8 != 0);
    const blast = try (try furnace.blastFurnaceOpen(value & 16 != 0)).blastFurnaceFiltering(value & 32 != 0);
    return (try (try blast.smokerOpen(value & 64 != 0)).smokerFiltering(value & 128 != 0)).finish();
}

/// 1.21.6 writes each book's two flags as a TypeSettings.
fn writeSettings_1_21_6(packet: wire_1_21_6.play.toClient.packet_recipe_book_settings.Writer, value: u8) ![]u8 {
    var crafting_book = try packet.crafting();
    var furnace = try (try crafting_book.advance(try writeBook(try crafting_book.begin(), value & 3))).furnace();
    var blast = try (try furnace.advance(try writeBook(try furnace.begin(), (value >> 2) & 3))).blastFurnace();
    var smoker = try (try blast.advance(try writeBook(try blast.begin(), (value >> 4) & 3))).smoker();
    return (try smoker.advance(try writeBook(try smoker.begin(), (value >> 6) & 3))).finish();
}

const writeBook = packets.nested(.{encodeBook}).write;
fn encodeBook(packet: wire_1_21_6.TypeSettings.Writer, value: u8) !wire_1_21_6.TypeSettings.Writer.Done {
    return (try packet.open(value & 1 != 0)).filtering(value & 2 != 0);
}

pub fn supported(slot: *const Slot, mapping: []const i32, items: *const Items, protocol: i32) bool {
    return switch (slot.*) {
        .empty, .fuel => true,
        .item => |kind| kind < mapping.len and mapping[kind] >= 0,
        .stack => |value| check: {
            if (value.view.kind >= mapping.len or mapping[value.view.kind] < 0) break :check false;
            var iterator = value.view.iterator();
            while (iterator.next()) |component| _ = items.components.dispatch.tagForKey(protocol, component.key) catch break :check false;
            break :check true;
        },
        .remainder => |value| supported(value.input, mapping, items, protocol) and supported(value.remainder, mapping, items, protocol),
        .composite => |values| for (values) |*value| {
            if (supported(value, mapping, items, protocol)) break true;
        } else false,
    };
}

pub fn available(display: Display, recipe: recipes.BookEntry, mapping: []const i32, items: *const Items, protocol: i32) bool {
    if (!supported(&display.result, mapping, items, protocol) or !supported(&display.station, mapping, items, protocol)) return false;
    for (display.ingredients, recipe.ingredients) |*slot, ingredient| {
        if (ingredient.ingredient.required and ingredient.ingredient.count == 0) return false;
        if (!supported(slot, mapping, items, protocol)) return false;
    }
    return true;
}

pub fn prepare(allocator: std.mem.Allocator, table: *const recipes.BookTable, items: *const Items) ![]const Display {
    const displays = try allocator.alloc(Display, table.book.len);
    for (table.book, displays) |entry, *display| {
        const ingredients = try allocator.alloc(Slot, entry.ingredients.len);
        var maximum: usize = 64;
        var stacks: usize = 1;
        for (entry.ingredients, ingredients) |input, *out| {
            const choices = table.alternatives[input.ingredient.offset..][0..input.ingredient.count];
            const variants = try allocator.alloc(Slot, choices.len);
            for (choices, variants) |kind, *variant| {
                variant.* = if (input.components.len == 0) .{ .item = kind } else try stack(allocator, items, .{ .kind = kind, .count = 1, .components = input.components });
                stacks += @intFromBool(input.components.len != 0);
                maximum += 16 + (try data.encodedSize(input.components)) * 2;
                if (table.remainders[kind]) |remainder| {
                    const original = try allocator.create(Slot);
                    original.* = variant.*;
                    const remaining = try allocator.create(Slot);
                    remaining.* = .{ .item = remainder };
                    variant.* = .{ .remainder = .{ .input = original, .remainder = remaining } };
                }
            }
            out.* = if (variants.len == 0) .empty else if (variants.len == 1) variants[0] else .{ .composite = variants };
        }
        display.* = .{
            .ingredients = ingredients,
            .result = try stack(allocator, items, entry.result),
            .station = .{ .item = @intCast(game_data.registry.itemId(if (entry.furnace) "minecraft:furnace" else "minecraft:crafting_table").?) },
            .stack_count = stacks,
            .base_bytes = maximum + (try data.encodedSize(entry.result.components)) * 2 + 64,
        };
    }
    return displays;
}

fn stack(allocator: std.mem.Allocator, items: *const Items, draft: crafting.Draft) !Slot {
    if (draft.count == 0 or draft.count > try items.maximumDefinition(draft.kind, draft.components)) return error.InvalidRecipeDisplay;
    return .{ .stack = .{ .count = draft.count, .view = try data.encode(try allocator.alloc(u8, try data.encodedSize(draft.components)), draft.kind, draft.components) } };
}

fn Codec(comptime Wire: type) type {
    return struct {
        const SlotTag = Wire.SlotDisplay.cases.data.Tag;
        const RecipeTag = Wire.RecipeDisplay.cases.data.Tag;
        fn slot(packet: Wire.SlotDisplay.Writer, args: SlotArgs) anyerror!Wire.SlotDisplay.Writer.Done {
            switch (args.slot.*) {
                .empty => {
                    var choice = try (try packet.type(@intCast(@backingInt(SlotTag.empty)))).data();
                    return choice.advance(try (try choice.begin()).case_empty());
                },
                .fuel => {
                    var choice = try (try packet.type(@intCast(@backingInt(SlotTag.any_fuel)))).data();
                    return choice.advance(try (try choice.begin()).case_any_fuel());
                },
                .item => |kind| {
                    var choice = try (try packet.type(@intCast(@backingInt(SlotTag.item)))).data();
                    return choice.advance(try (try choice.begin()).case_item(try args.registry.itemId(@intCast(kind))));
                },
                .stack => |value| {
                    var choice = try (try packet.type(@intCast(@backingInt(SlotTag.item_stack)))).data();
                    var item = try (try choice.begin()).case_item_stack();
                    const writer = if (comptime std.mem.eql(u8, @TypeOf(try item.begin()).wire_type_name, "ItemStackTemplate")) item_packets.writeTemplate else item_packets.writeSlot;
                    const done = try writer(try item.begin(), .{
                        .registry = args.registry,
                        .items = args.context.items,
                        .stack = .{ .item = data.defaultId(value.view.kind), .count = value.count },
                        .view = value.view,
                        .recipient = args.context.recipient,
                    });
                    return choice.advance(try item.advance(done));
                },
                .composite => |values| {
                    var choice = try (try packet.type(@intCast(@backingInt(SlotTag.composite)))).data();
                    var composite_field = try (try choice.begin()).case_composite();
                    const written = try writeComposite(try composite_field.begin(), .{ .values = values, .registry = args.registry, .context = args.context });
                    return choice.advance(try composite_field.advance(written));
                },
                .remainder => |value| {
                    var choice = try (try packet.type(@intCast(@backingInt(SlotTag.with_remainder)))).data();
                    var body = try (try choice.begin()).case_with_remainder();
                    const written = try writeRemainder(try body.begin(), .{ .input = value.input, .remainder = value.remainder, .registry = args.registry, .context = args.context });
                    return choice.advance(try body.advance(written));
                },
            }
        }

        /// SlotDisplay.WithRemainder: an input and what using it leaves.
        fn withRemainder(packet: Wire.WithRemainder.Writer, args: RemainderArgs) anyerror!Wire.WithRemainder.Writer.Done {
            var input = try packet.input();
            const after_input = try input.advance(try writeSlot(try input.begin(), .{ .slot = args.input, .registry = args.registry, .context = args.context }));
            var remaining = try after_input.remainder();
            return remaining.advance(try writeSlot(try remaining.begin(), .{ .slot = args.remainder, .registry = args.registry, .context = args.context }));
        }

        /// SlotDisplay.Composite: the slots this release can show.
        fn composite(packet: Wire.Composite.Writer, args: CompositeArgs) anyerror!Wire.Composite.Writer.Done {
            var count: usize = 0;
            for (args.values) |*value| if (supported(value, args.registry.items, args.context.items, packet._cursor.protocol_number)) {
                count += 1;
            };
            var values_packet = try packet.value(count);
            for (args.values) |*value| {
                if (!supported(value, args.registry.items, args.context.items, packet._cursor.protocol_number)) continue;
                const entry = (try values_packet.next()).?;
                try values_packet.advance(try writeSlot(entry, .{ .slot = value, .registry = args.registry, .context = args.context }));
            }
            return values_packet.finish();
        }

        fn display(packet: Wire.RecipeDisplay.Writer, args: DisplayArgs) anyerror!Wire.RecipeDisplay.Writer.Done {
            const recipe = args.context.table.book[args.id];
            const slots = args.context.displays[args.id];
            if (recipe.furnace) {
                var choice = try (try packet.type(@intCast(@backingInt(RecipeTag.furnace)))).data();
                var body = try (try choice.begin()).case_furnace();
                var input = try (try body.begin()).ingredient();
                const fuel_start = try input.advance(try writeSlot(try input.begin(), .{ .slot = &slots.ingredients[0], .registry = args.registry, .context = args.context }));
                var fuel = try fuel_start.fuel();
                const fuel_slot: Slot = .fuel;
                const result_start = try fuel.advance(try writeSlot(try fuel.begin(), .{ .slot = &fuel_slot, .registry = args.registry, .context = args.context }));
                var result = try result_start.result();
                const station_start = try result.advance(try writeSlot(try result.begin(), .{ .slot = &slots.result, .registry = args.registry, .context = args.context }));
                var station = try station_start.craftingStation();
                const end = try station.advance(try writeSlot(try station.begin(), .{ .slot = &slots.station, .registry = args.registry, .context = args.context }));
                return choice.advance(try body.advance(try (try end.duration(@intCast(recipe.ticks))).experience(recipe.experience)));
            }
            if (recipe.width == 0) {
                var choice = try (try packet.type(@intCast(@backingInt(RecipeTag.crafting_shapeless)))).data();
                var body = try (try choice.begin()).case_crafting_shapeless();
                var ingredients = try (try body.begin()).ingredients(slots.ingredients.len);
                for (slots.ingredients) |*value| {
                    const entry = (try ingredients.next()).?;
                    try ingredients.advance(try writeSlot(entry, .{ .slot = value, .registry = args.registry, .context = args.context }));
                }
                var result = try (try ingredients.finish()).result();
                const station_start = try result.advance(try writeSlot(try result.begin(), .{ .slot = &slots.result, .registry = args.registry, .context = args.context }));
                var station = try station_start.craftingStation();
                return choice.advance(try body.advance(try station.advance(try writeSlot(try station.begin(), .{ .slot = &slots.station, .registry = args.registry, .context = args.context }))));
            }
            var choice = try (try packet.type(@intCast(@backingInt(RecipeTag.crafting_shaped)))).data();
            var body = try (try choice.begin()).case_crafting_shaped();
            const shape = try (try (try body.begin()).width(recipe.width)).height(recipe.height);
            var ingredients = try shape.ingredients(slots.ingredients.len);
            for (slots.ingredients) |*value| {
                const entry = (try ingredients.next()).?;
                try ingredients.advance(try writeSlot(entry, .{ .slot = value, .registry = args.registry, .context = args.context }));
            }
            var result = try (try ingredients.finish()).result();
            const station_start = try result.advance(try writeSlot(try result.begin(), .{ .slot = &slots.result, .registry = args.registry, .context = args.context }));
            var station = try station_start.craftingStation();
            return choice.advance(try body.advance(try station.advance(try writeSlot(try station.begin(), .{ .slot = &slots.station, .registry = args.registry, .context = args.context }))));
        }

        pub fn add(packet: Wire.play.toClient.packet_recipe_book_add.Writer, registry: packets.Registry, context: Context, ids: []const u32, entry_flags: []const u8, replace: bool) ![]u8 {
            std.debug.assert(ids.len == entry_flags.len);
            var entries = try packet.entries(ids.len);
            for (ids, entry_flags) |id, flags_value| {
                const recipe = context.table.book[id];
                var display_child = try (try (try entries.next()).?.id(@intCast(id))).display();
                const after_display = try display_child.advance(try writeDisplay(try display_child.begin(), .{ .id = id, .registry = registry, .context = context }));
                const grouped = try after_display.group(recipe.group_id);
                var requirements = try (try grouped.category(@intCast(@backingInt(recipe.category)))).craftingRequirements();
                const optional = try requirements.begin();
                var requirement_count: usize = 0;
                for (recipe.ingredients) |ingredient| if (ingredient.ingredient.required or ingredient.ingredient.count != 0) {
                    requirement_count += 1;
                };
                var required = try optional.some(requirement_count);
                for (recipe.ingredients) |ingredient| {
                    if (!ingredient.ingredient.required and ingredient.ingredient.count == 0) continue;
                    const target = (try required.next()).?;
                    try required.advance(try writeIDs(target, .{ .ingredient = ingredient.ingredient, .registry = registry, .table = context.table }));
                }
                const completed = try required.finish();
                const required_done = try requirements.advance(completed);
                // RecipeBookAdd.Entry flags: notification, then highlight.
                const notification: i8 = @intFromBool(flags_value & 1 != 0 and recipe.show_notification);
                const highlight: i8 = @intFromBool(flags_value & 2 != 0);
                try entries.advance(try required_done.flags(notification | highlight << 1));
            }
            return (try (try entries.finish()).replace(replace)).finish();
        }

        pub fn ghost(packet: Wire.play.toClient.packet_place_ghost_recipe.Writer, registry: packets.Registry, context: Context, window: i32, id: usize) ![]u8 {
            var child = try (try packet.containerId(@intCast(window))).recipeDisplay();
            return (try child.advance(try writeDisplay(try child.begin(), .{ .id = id, .registry = registry, .context = context }))).finish();
        }

        pub fn remove(packet: Wire.play.toClient.packet_recipe_book_remove.Writer, ids: []const u32) ![]u8 {
            var values = try packet.recipes(ids.len);
            for (ids) |id| values = try values.element(@intCast(id));
            return (try values.finish()).finish();
        }

        pub fn properties(packet: Wire.play.toClient.packet_update_recipes.Writer, registry: packets.Registry, table: *const recipes.BookTable) ![]u8 {
            // RecipePropertySet: what goes in a furnace, and what a campfire takes, which the client
            // reads to put food on one rather than eat it.
            var values = try packet.itemSets(2);
            for ([_][]const u8{ "minecraft:furnace_input", "minecraft:campfire_input" }, [_][]const ?recipes.Recipe{ table.cooking, table.campfire }) |key, cooked| {
                const entry = (try values.next()).?;
                var count: usize = 0;
                for (cooked, 0..) |recipe, id| if (recipe != null and registry.items[id] >= 0) {
                    count += 1;
                };
                var inputs = try (try entry.key(key)).value(count);
                for (cooked, 0..) |recipe, id| if (recipe != null and registry.items[id] >= 0) {
                    inputs = try inputs.element(registry.items[id]);
                };
                try values.advance(try inputs.finish());
            }
            return (try (try (try values.finish()).stonecutterRecipes(0)).finish()).finish();
        }
    };
}
