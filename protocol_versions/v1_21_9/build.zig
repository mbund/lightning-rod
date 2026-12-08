const codegen = @import("protocol_codegen");
const game_data = @import("game_data");
const std = @import("std");
const version = @import("src/version.zig");

pub fn build(b: *std.Build) void {
    _ = (codegen.JavaVersion{
        .minecraft_version = version.minecraft_name,
        .canonical_version = game_data.minecraft_version,
    }).add(b);
}
