const std = @import("std");

pub const Codegen = struct {
    builder: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    support: *std.Build.Module,
    packets: *std.Build.Step.Compile,
    registries: *std.Build.Step.Compile,

    pub const Configuration = struct {
        tools: *std.Build.Dependency,
        target: std.Build.ResolvedTarget,
        optimize: std.lang.Optimize,
        support: *std.Build.Module,
    };

    pub const Schema = struct {
        /// The protocol.json registry_snapshotter extracted, which names its protocol number.
        input: std.Build.LazyPath,
        protocol_number: ?i32 = null,
        output: []const u8,
    };

    /// A release's tables from what registry_snapshotter extracted: its data and registry
    /// snapshots, and the same for the canonical release ids translate to.
    pub const Registry = struct {
        data: std.Build.LazyPath,
        snapshot: std.Build.LazyPath,
        canonical_data: std.Build.LazyPath,
        canonical_snapshot: std.Build.LazyPath,
        output: []const u8,
    };

    pub fn init(b: *std.Build, config: Configuration) Codegen {
        return .{
            .builder = b,
            .target = config.target,
            .optimize = config.optimize,
            .support = config.support,
            .packets = config.tools.artifact("protocol-codegen"),
            .registries = config.tools.artifact("registry-codegen"),
        };
    }

    pub fn schema(self: Codegen, options: Schema) *std.Build.Module {
        const b = self.builder;
        const command = b.addRunArtifact(self.packets);
        command.addFileArg(options.input);
        const output = command.addOutputFileArg(options.output);
        if (options.protocol_number) |number| command.addArg(b.fmt("{d}", .{number}));
        return b.createModule(.{
            .root_source_file = output,
            .target = self.target,
            .optimize = self.optimize,
            .imports = &.{.{ .name = "protocol_support", .module = self.support }},
        });
    }

    pub fn registry(self: Codegen, options: Registry) *std.Build.Module {
        const b = self.builder;
        const command = b.addRunArtifact(self.registries);
        command.addFileArg(options.data);
        command.addFileArg(options.snapshot);
        command.addFileArg(options.canonical_data);
        command.addFileArg(options.canonical_snapshot);
        return b.createModule(.{
            .root_source_file = command.addOutputFileArg(options.output),
            .target = self.target,
            .optimize = self.optimize,
        });
    }
};
