const packets = @import("packets.zig");
const registry = @import("registry.zig");
/// The protocol releases this server speaks. Whoever builds the server selects them, and
/// every package reaches the selection here.
pub const protocols = @import("protocols");
const support = @import("protocol_support");

pub const Packets = packets.Packets;
pub const Registry = registry.Registry;
pub const Particle = registry.Particle;

pub fn nested(comptime handlers: anytype) type {
    return support.cursor.Nested(protocols.implementations, handlers);
}

/// What a cursor method gives on success: the cursor after a field, for writing a packet's
/// fields from a function that takes the packet part way.
pub fn Returned(comptime method: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(method)).@"fn".return_type.?).error_union.payload;
}
