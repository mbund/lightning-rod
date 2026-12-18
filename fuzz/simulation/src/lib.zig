//! The fuzz library: a harness that runs seeds under explorers' events and holds every run to the
//! straight one, and the explorer every fuzzer has, drawn from the registries. A package adds an
//! explorer of its own with addFuzzer in this package's build.zig, and gets every check.

pub const server = @import("server.zig");
pub const Server = server.Server;
pub const Simulation = server.Simulation;
pub const tape = @import("tape.zig");
pub const explorer = @import("explorer.zig");
pub const Explorer = explorer.Explorer;
pub const World = explorer.World;
pub const Player = explorer.Player;
pub const Protocol = explorer.Protocol;
pub const Release = explorer.Release;
pub const harness = @import("harness.zig");
pub const swarm = @import("swarm.zig");
pub const Options = harness.Options;
pub const run = harness.run;
pub const runBytes = harness.runBytes;
pub const registry = @import("registry.zig");

// What explorers read the simulation through.
pub const vanilla = @import("vanilla");
pub const game_data = @import("game_data");
pub const entities = @import("entities");
pub const protocols = @import("protocols");
pub const sessions = @import("sessions");
pub const players = @import("players");
