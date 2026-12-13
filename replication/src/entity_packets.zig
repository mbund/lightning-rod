const std = @import("std");
const entities = @import("entities");
const packets = @import("minecraft_packets");
const wire = @import("wire_1_21_5");
const packed_wire = @import("wire_1_21_9");

pub const spawn = .{ spawnLegacy, spawnPacked };

fn spawnLegacy(packet: wire.play.toClient.packet_add_entity.Writer, registry: packets.Registry, id: i32, kind: u32, body: entities.Body) ![]u8 {
    const positioned = try (try (try (try (try (try packet.id(id)).uuid(body.uuid)).type(try registry.entityId(@intCast(kind)))).x(body.position[0])).y(body.position[1])).z(body.position[2]);
    const data = try (try (try (try positioned.xRot(angle(body.pitch))).yRot(angle(body.yaw))).yHeadRot(0)).data(0);
    return (try (try (try data.xa(shortVelocity(body.velocity[0]))).ya(shortVelocity(body.velocity[1]))).za(shortVelocity(body.velocity[2]))).finish();
}

/// ClientboundAddEntityPacket's shorts before 1.21.9: eighths of a thousandth of a block.
fn shortVelocity(value: f64) i16 {
    return @intFromFloat(std.math.clamp(value, -3.9, 3.9) * 8000);
}

fn spawnPacked(packet: packed_wire.play.toClient.packet_add_entity.Writer, registry: packets.Registry, id: i32, kind: u32, body: entities.Body) ![]u8 {
    const positioned = try (try (try (try (try (try packet.id(id)).uuid(body.uuid)).type(try registry.entityId(@intCast(kind)))).x(body.position[0])).y(body.position[1])).z(body.position[2]);
    const rotated = try (try (try (try positioned.movement(.{ .x = body.velocity[0], .y = body.velocity[1], .z = body.velocity[2] })).xRot(angle(body.pitch))).yRot(angle(body.yaw))).yHeadRot(0);
    return (try rotated.data(0)).finish();
}

fn angle(degrees: f32) i8 {
    return @bitCast(@as(u8, @intFromFloat(@mod(degrees, 360) * (256.0 / 360.0))));
}
