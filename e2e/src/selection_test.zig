const std = @import("std");
const manifest = @import("manifest.zig");
const protocols = @import("protocol_catalog");
const selection = @import("selection.zig");

test "mixed matrix covers the catalog and rotates the primary through peer versions" {
    const allocator = std.testing.allocator;
    const case: manifest.Scenario = .{ .name = "mixed", .mixed_versions = true, .peers = &.{ "alice", "bob", "carol", "dave", "eve", "frank", "grace", "heidi" } };
    const supported = protocols.versions;
    const versions = try selection.matrixVersions(protocols, allocator, case, null);
    defer allocator.free(versions);
    try std.testing.expectEqual(supported.len, versions.len);
    for (supported, versions) |supported_version, primary| {
        try std.testing.expectEqualStrings(supported_version.minecraft_version, primary);
        const peers = try selection.peerVersions(protocols, allocator, case, primary);
        defer allocator.free(peers);
        for (peers, 0..) |version, peer| try std.testing.expectEqualStrings(protocols.versions[(protocols.releaseIndex(primary).? + peer) % protocols.versions.len].minecraft_version, version);
        try std.testing.expect(!std.mem.eql(u8, peers[0], peers[1]));
    }
}
