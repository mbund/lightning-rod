//! Every Minecraft release the server can speak, the one table the build reads them from: its
//! protocol number, the client releases that share it, and the extractor its jar needs.
const std = @import("std");

/// The registry extractor a release's jar needs, as build.gradle picks its sources.
pub const Api = enum { legacy, input, network, modern, current, layered };

pub const Version = struct {
    minecraft_version: []const u8,
    accepted_names: []const []const u8,
    protocol_number: i32,
    api: Api,
};

pub const versions = [_]Version{
    .{ .minecraft_version = "1.21.5", .accepted_names = &.{"1.21.5"}, .protocol_number = 770, .api = .legacy },
    .{ .minecraft_version = "1.21.6", .accepted_names = &.{"1.21.6"}, .protocol_number = 771, .api = .legacy },
    .{ .minecraft_version = "1.21.8", .accepted_names = &.{ "1.21.7", "1.21.8" }, .protocol_number = 772, .api = .legacy },
    .{ .minecraft_version = "1.21.9", .accepted_names = &.{ "1.21.9", "1.21.10" }, .protocol_number = 773, .api = .input },
    .{ .minecraft_version = "1.21.11", .accepted_names = &.{"1.21.11"}, .protocol_number = 774, .api = .network },
    .{ .minecraft_version = "26.1", .accepted_names = &.{ "26.1", "26.1.1", "26.1.2" }, .protocol_number = 775, .api = .modern },
    .{ .minecraft_version = "26.2", .accepted_names = &.{"26.2"}, .protocol_number = 776, .api = .current },
    .{ .minecraft_version = "26.3", .accepted_names = &.{"26.3"}, .protocol_number = 777, .api = .layered },
};

/// A server that names no releases speaks every one from this on.
pub const default_minimum = "1.21.6";

pub const latest: Version = latest: {
    var result = versions[0];
    for (versions) |version| {
        if (version.protocol_number > result.protocol_number) result = version;
    }
    break :latest result;
};

pub fn releaseIndex(name: []const u8) ?usize {
    for (versions, 0..) |version, index| {
        if (std.mem.eql(u8, version.minecraft_version, name)) return index;
        for (version.accepted_names) |accepted| if (std.mem.eql(u8, accepted, name)) return index;
    }
    return null;
}

comptime {
    for (versions, 0..) |version, index| {
        if (version.minecraft_version.len == 0 or version.accepted_names.len == 0)
            @compileError("invalid protocol selection");
        for (versions[index + 1 ..]) |other| {
            if (version.protocol_number == other.protocol_number) @compileError("duplicate protocol number");
            for (version.accepted_names) |name|
                for (other.accepted_names) |other_name|
                    if (std.mem.eql(u8, name, other_name)) @compileError("duplicate Minecraft release");
        }
    }
}
