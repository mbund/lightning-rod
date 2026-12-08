const wire_26_1 = @import("wire_26_1");
const std = @import("std");
const wire = @import("wire_1_21_5");
const inventories = @import("inventories");
const sessions = @import("sessions");
const protocols = @import("minecraft_packets").protocols;
const packets = @import("minecraft_packets");
const components = @import("item_components.zig");
const data = @import("item_data.zig");
const Items = @import("items.zig").Items;

pub const Incoming = struct { count: u16, kind: u32, components: []const data.Component, encoded_bytes: usize };

/// ServerboundSetCreativeModeSlotPacket after its slot: the stack, ItemStack's untrusted codec,
/// whose components each carry their length.
pub const CreativeStack = @typeInfo(packets.Returned(wire.play.toServer.packet_set_creative_mode_slot.Reader.slotNum)).@"struct".field_types[1];

/// Reads the stack a creative slot packet carries, and the packet's end.
pub fn readStack(items: *Items, scratch: []u8, entries: []data.Component, packet: CreativeStack, selected: *const sessions.Protocol, recipient: u128) !?Incoming {
    const count, const counted = try packet.count();
    var choice = try counted.data();
    const branch = try choice.begin();
    if (count == 0) {
        _, const done = try branch.case_0();
        try (try choice.advance(done)).finish();
        return null;
    }
    if (count < 0 or count > 99) return error.InvalidItemCount;
    var contents = try branch.case_default();
    const item, const identified = try (try contents.begin()).item();
    var kind: ?u32 = null;
    inline for (protocols.implementations) |Version| {
        if (selected.number == Version.protocol_number) {
            if (item < 0 or item >= Version.Registry.wire_item_to_canonical.len) return error.UnsupportedItem;
            const mapped = Version.Registry.wire_item_to_canonical[@intCast(item)];
            if (mapped < 0) return error.UnsupportedItem;
            kind = @intCast(mapped);
        }
    }
    const canonical = kind orelse return error.UnsupportedProtocol;
    const added, const after_added = try identified.mapCount();
    const removed, const counts = try after_added.map2Count();
    if (added < 0 or removed < 0 or added > data.maximum_components or removed > data.maximum_components - added) return error.ItemTooLarge;
    if (entries.len < @as(usize, @intCast(added + removed))) return error.ItemTooLarge;
    var seen: [data.maximum_components]u64 = undefined;
    var seen_count: usize = 0;
    var output = scratch;
    var added_entries = try counts.map();
    var index: usize = 0;
    while (try added_entries.next()) |entry| {
        const tag, const payload = try entry.key();
        const encoded, const done = try payload.value();
        const start = output;
        var retain = true;
        const key = try items.components.dispatch.readPayload(selected.number, tag, encoded, .{ .output = &output, .retain = &retain, .selected = selected, .recipient = recipient });
        for (seen[0..seen_count]) |previous| if (previous == key) return error.DuplicateComponent;
        seen[seen_count] = key;
        seen_count += 1;
        const component: data.Component = .{ .key = key, .value = start[0 .. start.len - output.len] };
        if (retain and try items.components.retain(.{ .kind = canonical, .recipient = recipient, .component = component })) {
            entries[index] = component;
            index += 1;
        } else output = start;
        try added_entries.advance(done);
    }
    var removed_entries = try (try added_entries.finish()).map2();
    while (try removed_entries.next()) |entry| {
        const tag, const done = try entry.value();
        const key = try items.components.dispatch.keyForTag(selected.number, tag);
        for (seen[0..seen_count]) |previous| if (previous == key) return error.DuplicateComponent;
        seen[seen_count] = key;
        seen_count += 1;
        const component: data.Component = .{ .key = key, .value = null };
        if (try items.components.retain(.{ .kind = canonical, .recipient = recipient, .component = component })) {
            entries[index] = component;
            index += 1;
        }
        try removed_entries.advance(done);
    }
    try (try choice.advance(try contents.advance(try removed_entries.finish()))).finish();
    if (count > try items.maximumDefinition(canonical, entries[0..index])) return error.InvalidItemCount;
    return .{ .count = @intCast(count), .kind = canonical, .components = entries[0..index], .encoded_bytes = 10 + index * 12 + scratch.len - output.len };
}

pub const SlotArguments = struct {
    registry: packets.Registry,
    items: *Items,
    stack: ?inventories.Stack,
    recipient: u128,
    /// Borrowed from a pinned definition for the duration of encoding.
    view: ?data.View,
};

pub const writeSlot: fn (destination: wire.OptionalItemStack.Destination, args: SlotArguments) anyerror!wire.OptionalItemStack.Completion = packets.nested(.{encodeSlot}).write;

pub const writeTemplate: fn (destination: wire_26_1.ItemStackTemplate.Destination, args: SlotArguments) anyerror!wire_26_1.ItemStackTemplate.Completion = packets.nested(.{encodeTemplate}).write;

fn encodeSlot(packet: wire.OptionalItemStack.Writer, args: SlotArguments) !wire.OptionalItemStack.Writer.Done {
    std.debug.assert((args.stack == null) == (args.view == null));
    const counted = try packet.count(if (args.stack) |value| value.count else 0);
    var choice = try counted.data();
    const branch = try choice.begin();
    if (args.stack == null) return choice.advance(try branch.case_0());
    var contents = try branch.case_default();
    var patch = try (try (try contents.begin()).item(try args.registry.itemId(@intCast(args.view.?.kind)))).value();
    return choice.advance(try contents.advance(try patch.advance(try packets.nested(.{encodePatch}).write(try patch.begin(), args))));
}

fn encodeTemplate(packet: wire_26_1.ItemStackTemplate.Writer, args: SlotArguments) !wire_26_1.ItemStackTemplate.Writer.Done {
    var patch = try (try (try packet.item(try args.registry.itemId(@intCast(args.view.?.kind)))).count(args.stack.?.count)).components();
    return patch.advance(try packets.nested(.{encodePatch}).write(try patch.begin(), args));
}

/// DataComponentPatch: the components a stack adds, then those it removes, each by its type.
fn encodePatch(packet: wire.DataComponentPatch.Writer, args: SlotArguments) !wire.DataComponentPatch.Writer.Done {
    const registry = args.registry;
    const items = args.items;
    const recipient = args.recipient;
    const view = args.view.?;
    std.debug.assert(items.components.dispatch.count <= data.maximum_components);
    var offsets: [data.maximum_components]usize = undefined;
    const count = items.components.dispatch.count;
    try items.components.resolve(view, offsets[0..count]);
    // The stack's damage shows as the definition would hold it, which holds no value of it.
    var damage_buffer: [5]u8 = undefined;
    const damage: ?data.Component = if (args.stack.?.item.damage.value()) |amount| .{ .key = data.key(.damage), .value = data.writeDamage(&damage_buffer, amount) } else null;
    const damage_index = if (damage != null) items.components.indexOf(data.key(.damage)) orelse return error.UnsupportedComponent else std.math.maxInt(usize);
    var emitted: std.StaticBitSet(data.maximum_components) = .empty;
    var removals: std.StaticBitSet(data.maximum_components) = .empty;
    for (offsets[0..count], 0..) |offset, index| {
        const stored = if (index == damage_index) damage else if (offset == std.math.maxInt(usize)) null else view.at(offset);
        switch (items.components.present(index, view, recipient, stored)) {
            .stored => if (stored.?.value != null) emitted.set(index) else removals.set(index),
            .added => emitted.set(index),
            .removed => removals.set(index),
            .absent => {},
        }
    }
    const counts = try (try packet.mapCount(@intCast(emitted.count()))).map2Count(@intCast(removals.count()));
    var entries = try counts.map();
    var writing = emitted.iterator(.{});
    while (writing.next()) |index| {
        const entry = (try entries.next()).?;
        try entries.advance(try items.components.dispatch.writeAt(entry, index, components.WriteContext{
            .item = view,
            .value = if (index == damage_index) damage.?.value else if (offsets[index] == std.math.maxInt(usize)) null else view.at(offsets[index]).value,
            .registry = registry,
            .protocol = packet._cursor.protocol_number,
            .recipient = recipient,
        }));
    }
    var removed_entries = try (try entries.finish()).map2();
    for (items.components.order[0..count]) |index| {
        if (!removals.isSet(index)) continue;
        removed_entries = try removed_entries.element(@intCast(try items.components.dispatch.tagAt(packet._cursor.protocol_number, index)));
    }
    return removed_entries.finish();
}
