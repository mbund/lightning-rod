//! What changed on the wire between two releases' extracted protocol.json: the packets one
//! release has and the other does not, and those whose layout differs, in the packet itself or
//! in a named type it reaches. Each packet and type is compared once, as written.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const before_path = args.next() orelse return error.MissingInput;
    const after_path = args.next() orelse return error.MissingInput;
    if (args.next() != null) return error.TooManyArguments;
    const before = try read(init.io, allocator, before_path);
    const after = try read(init.io, allocator, after_path);
    var buffer: [16 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    try out.print("protocol {} to {}\n", .{ before.object.get("version").?.integer, after.object.get("version").?.integer });

    const global = try changedTypes(allocator, types(before), types(after), null);
    const global_names = try allocator.dupe([]const u8, global.keys());
    std.mem.sort([]const u8, global_names, {}, lessThan);
    for (global_names) |name| try out.print("type {s}\n", .{name});

    var count: usize = 0;
    for ([_][]const u8{ "handshake", "status", "login", "configuration", "play" }) |phase| {
        for ([_][]const u8{ "toClient", "toServer" }) |direction| {
            const old = scope(before, phase, direction);
            const new = scope(after, phase, direction);
            const local = try changedTypes(allocator, old, new, &global);
            for (old.keys()) |name| {
                if (!std.mem.startsWith(u8, name, "packet_")) continue;
                if (!new.contains(name)) {
                    try out.print("removed {s} {s} {s}\n", .{ phase, direction, name["packet_".len..] });
                    count += 1;
                } else if (local.contains(name)) {
                    try out.print("changed {s} {s} {s}\n", .{ phase, direction, name["packet_".len..] });
                    count += 1;
                }
            }
            for (new.keys()) |name| {
                if (!std.mem.startsWith(u8, name, "packet_") or old.contains(name)) continue;
                try out.print("added {s} {s} {s}\n", .{ phase, direction, name["packet_".len..] });
                count += 1;
            }
        }
    }
    try out.print("{} packets changed\n", .{count});
    try out.flush();
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn read(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !std.json.Value {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
    return (try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always })).value;
}

const empty: std.json.ObjectMap = .empty;

fn types(document: std.json.Value) std.json.ObjectMap {
    return document.object.get("types").?.object;
}

/// The types of one phase and direction: its packets and the records they alone use.
fn scope(document: std.json.Value, phase: []const u8, direction: []const u8) std.json.ObjectMap {
    const by_phase = document.object.get(phase) orelse return empty;
    const flow = by_phase.object.get(direction) orelse return empty;
    return flow.object.get("types").?.object;
}

const Names = std.StringArrayHashMapUnmanaged(void);

/// The types in both releases written differently, or reaching one that is: what differs in
/// itself, then until nothing more joins, what names a type already in. `outer` is the changed
/// set of the enclosing scope, names a scope does not define being looked up there.
fn changedTypes(allocator: std.mem.Allocator, old: std.json.ObjectMap, new: std.json.ObjectMap, outer: ?*const Names) !Names {
    var changed: Names = .empty;
    for (old.keys(), old.values()) |name, wire| {
        const other = new.get(name) orelse continue;
        const a = try std.json.Stringify.valueAlloc(allocator, wire, .{});
        const b = try std.json.Stringify.valueAlloc(allocator, other, .{});
        if (!std.mem.eql(u8, a, b)) try changed.put(allocator, name, {});
    }
    while (true) {
        var grew = false;
        for (new.keys(), new.values()) |name, wire| {
            if (changed.contains(name) or !old.contains(name)) continue;
            if (reaches(wire, &changed, outer)) {
                try changed.put(allocator, name, {});
                grew = true;
            }
        }
        if (!grew) break;
    }
    return changed;
}

/// Whether a wire names a type in the changed set or the enclosing one.
fn reaches(wire: std.json.Value, changed: *const Names, outer: ?*const Names) bool {
    switch (wire) {
        .string => |name| return changed.contains(name) or (outer != null and outer.?.contains(name)),
        .array => |items| {
            for (items.items) |item| if (reaches(item, changed, outer)) return true;
            return false;
        },
        .object => |fields| {
            for (fields.keys(), fields.values()) |key, value| {
                // A mapper's names and the fields a switch or count refers to are not types.
                if (std.mem.eql(u8, key, "mappings") or std.mem.eql(u8, key, "compareTo") or std.mem.eql(u8, key, "count") or std.mem.eql(u8, key, "name")) continue;
                if (reaches(value, changed, outer)) return true;
            }
            return false;
        },
        else => return false,
    }
}
