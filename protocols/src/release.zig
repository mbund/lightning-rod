//! One release's protocol. build.zig copies this file once per release in the catalog and
//! gives each copy that release's facts as `release` and its generated modules.
const java = @import("minecraft_java");
const release = @import("release");
const prepared = @import("registry_packets");
pub const Protocol = @import("wire");
pub const Registry = @import("registry");

pub const protocol_number = release.protocol_number;
pub const minecraft_name = release.minecraft_name;
pub const releases = release.releases;

pub const registry_snapshot = @embedFile("registry_snapshot");
pub const registry_packets = prepared.value;
pub const RegistryProvider = java.Registries(@This());
pub const Connection = java.Connection(Protocol);
pub const Bootstrap = java.Bootstrap;
