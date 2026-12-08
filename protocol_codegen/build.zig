const std = @import("std");
const codegen = @import("codegen.zig");
const contracts = @import("contracts.zig");
pub const JavaVersion = @import("java_version.zig").JavaVersion;

pub const Codegen = codegen.Codegen;

pub fn build(b: *std.Build) void {
    inline for (.{ "protocol", "registry" }) |name| {
        const tool = b.addExecutable(.{
            .name = name ++ "-codegen",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/" ++ name ++ ".zig"),
                .target = b.graph.host,
                .optimize = .debug,
            }),
        });
        b.installArtifact(tool);
        if (comptime std.mem.eql(u8, name, "protocol")) contracts.add(b, tool);
    }
    b.installArtifact(b.addExecutable(.{
        .name = "schema-diff",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/schema_diff.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    }));
}
