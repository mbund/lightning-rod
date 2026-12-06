//! World events and sounds at a place, sent to the players vanilla sends them to: world events
//! to those within 64 blocks (ServerWorld.syncWorldEvent), sounds to those within 16 blocks per
//! unit of volume but the one who made them, whose own client plays them (World.playSound).

const std = @import("std");
const chunks = @import("chunks");
const minecraft = @import("minecraft_model");
const packets = @import("minecraft_packets");
const game_data = @import("game_data");
const sessions = @import("sessions");
const wire_1_21_5 = @import("wire_1_21_5");
const wire_1_21_9 = @import("wire_1_21_9");
const wire_26_1 = @import("wire_26_1");
const wire_26_2 = @import("wire_26_2");
const Players = @import("players").players.Players;

/// SoundCategory, in vanilla's order.
pub const Category = enum(u8) { master, music, records, weather, blocks, hostile, neutral, players, ambient, voice, ui };

pub const Effects = struct {
    players: *Players,
    targets: []sessions.Service.Target,
    deliveries: []sessions.Service.Delivery,

    pub fn init(allocator: std.mem.Allocator, players: *Players) !Effects {
        return .{
            .players = players,
            .targets = try allocator.alloc(sessions.Service.Target, players.records.len),
            .deliveries = try allocator.alloc(sessions.Service.Delivery, players.records.len),
        };
    }

    /// The ready players in `world` closer than `range` to `at`, but `except`.
    fn gather(self: *Effects, world: u32, at: minecraft.Position, range: f64, except: ?usize) usize {
        const players = self.players;
        var candidates = players.nearby(world, at, @intFromFloat(@ceil(range / 16) + 1));
        var count: usize = 0;
        while (candidates.next()) |index| {
            if (except == index) continue;
            const player = players.records[index];
            const recipient = player.handle orelse continue;
            if (player.world != world or player.stage != .ready) continue;
            const dx = player.position.x - at.x;
            const dy = player.position.y - at.y;
            const dz = player.position.z - at.z;
            if (dx * dx + dy * dy + dz * dz >= range * range) continue;
            self.targets[count] = .{ .handle = recipient, .protocol = player.protocol };
            count += 1;
        }
        return count;
    }

    /// ClientboundBlockEventPacket, to the players within 64 blocks.
    pub fn blockEvent(self: *Effects, world: u32, position: chunks.Position, block: u16, a: u8, b: u8) void {
        const at: minecraft.Position = .{ .x = @floatFromInt(position.x), .y = @floatFromInt(position.y), .z = @floatFromInt(position.z) };
        const count = self.gather(world, at, 64, null);
        if (count == 0) return;
        self.players.deps.packets.fanout(writeBlockEvent, self.targets[0..count], .{ position, block, a, b }, 64, self.deliveries[0..count]) catch |err|
            std.debug.panic("invalid server packet: {s}", .{@errorName(err)});
    }

    pub fn worldEvent(self: *Effects, world: u32, position: chunks.Position, event: i32, data: i32) void {
        self.worldEventExcept(world, position, event, data, null);
    }

    /// Level.levelEvent with a player: everyone near but that player, whose client shows it.
    pub fn worldEventExcept(self: *Effects, world: u32, position: chunks.Position, event: i32, data: i32, except: ?usize) void {
        const at: minecraft.Position = .{ .x = @floatFromInt(position.x), .y = @floatFromInt(position.y), .z = @floatFromInt(position.z) };
        const count = self.gather(world, at, 64, except);
        if (count == 0) return;
        self.players.deps.packets.fanout(writeWorldEvent, self.targets[0..count], .{ position, event, data }, 64, self.deliveries[0..count]) catch |err|
            std.debug.panic("invalid server packet: {s}", .{@errorName(err)});
    }

    /// A sound at a point, for everyone near it but `except`.
    pub fn sound(self: *Effects, world: u32, at: minecraft.Position, name: []const u8, category: Category, volume: f32, pitch: f32, seed: i64, except: ?usize) void {
        const count = self.gather(world, at, if (volume > 1) 16 * @as(f64, volume) else 16, except);
        if (count == 0) return;
        self.players.deps.packets.fanout(writeSound, self.targets[0..count], .{ name, @backingInt(category), at, volume, pitch, seed }, 256, self.deliveries[0..count]) catch |err|
            std.debug.panic("invalid server packet: {s}", .{@errorName(err)});
    }

    /// A sound that follows an entity, Level.playSound with an entity, for everyone near it but
    /// `except`: those a sound at its place would reach, each client playing it where the entity
    /// is as it moves.
    pub fn entitySound(self: *Effects, world: u32, at: minecraft.Position, entity: i32, name: []const u8, category: Category, volume: f32, pitch: f32, seed: i64, except: ?usize) void {
        const count = self.gather(world, at, if (volume > 1) 16 * @as(f64, volume) else 16, except);
        if (count == 0) return;
        self.players.deps.packets.fanout(writeEntitySound, self.targets[0..count], .{ name, @backingInt(category), entity, volume, pitch, seed }, 256, self.deliveries[0..count]) catch |err|
            std.debug.panic("invalid server packet: {s}", .{@errorName(err)});
    }

    /// A sound at the middle of a block, as World.playSound with a BlockPos places it.
    pub fn blockSound(self: *Effects, world: u32, position: chunks.Position, name: []const u8, category: Category, volume: f32, pitch: f32, seed: i64, except: ?usize) void {
        const at: minecraft.Position = .{ .x = @as(f64, @floatFromInt(position.x)) + 0.5, .y = @as(f64, @floatFromInt(position.y)) + 0.5, .z = @as(f64, @floatFromInt(position.z)) + 0.5 };
        self.sound(world, at, name, category, volume, pitch, seed, except);
    }

    pub const Particles = struct {
        particle: packets.Particle,
        at: minecraft.Position,
        count: i32,
        offset: [3]f32 = @splat(0),
        speed: f32 = 0,
    };

    /// Particles for one player alone, as a debugging view shows what only it asked to see.
    pub fn particlesTo(self: *Effects, player: *const @import("players").player_state.Player, request: Particles) void {
        std.debug.assert(request.count >= 0);
        const recipient = player.handle orelse return;
        if (player.stage != .ready) return;
        self.targets[0] = .{ .handle = recipient, .protocol = player.protocol };
        self.players.deps.packets.fanout(writeParticles, self.targets[0..1], .{request}, 64, self.deliveries[0..1]) catch |err|
            std.debug.panic("invalid server packet: {s}", .{@errorName(err)});
    }

    /// ServerLevel.sendParticles without forcing: for the players within 32 blocks.
    /// What ClientboundExplodePacket says of an explosion beside the push each player took: where,
    /// how large, how many blocks it reached, air among them, and whether its particle is the large
    /// one, as ServerExplosion.isSmall has it not.
    pub const Blast = struct { center: [3]f64, radius: f32, block_count: i32, large: bool };

    /// A player an explosion pushed, by slot, and the push its client is told to take.
    pub const Knock = struct { player: usize, push: [3]f64 };

    /// ServerLevel.explode's packets: to each player in the world within 64 blocks of the centre,
    /// with its own push if the explosion pushed it.
    pub fn explosion(self: *Effects, world: u32, blast: Blast, knocks: []const Knock) void {
        const at: minecraft.Position = .{ .x = blast.center[0], .y = blast.center[1], .z = blast.center[2] };
        const count = self.gather(world, at, 64, null);
        if (count == 0) return;
        // Those it pushed go one at a time, each with its push: the rest together, with none.
        var shared: usize = 0;
        for (self.targets[0..count]) |target| {
            const pushed = for (knocks) |knock| {
                if (knock.player == target.handle.index) break knock.push;
            } else null;
            if (pushed) |push| {
                self.players.deps.packets.fanout(.{ writeExplosion, writeExplosionPacked }, &.{target}, .{ blast, @as(?[3]f64, push) }, 512, self.deliveries[0..1]) catch |err|
                    std.debug.panic("invalid server packet: {s}", .{@errorName(err)});
                continue;
            }
            self.targets[shared] = target;
            shared += 1;
        }
        if (shared == 0) return;
        self.players.deps.packets.fanout(.{ writeExplosion, writeExplosionPacked }, self.targets[0..shared], .{ blast, @as(?[3]f64, null) }, 512, self.deliveries[0..shared]) catch |err|
            std.debug.panic("invalid server packet: {s}", .{@errorName(err)});
    }

    pub fn particles(self: *Effects, world: u32, request: Particles) void {
        std.debug.assert(request.count >= 0);
        const count = self.gather(world, request.at, 32, null);
        if (count == 0) return;
        self.players.deps.packets.fanout(writeParticles, self.targets[0..count], .{request}, 64, self.deliveries[0..count]) catch |err|
            std.debug.panic("invalid server packet: {s}", .{@errorName(err)});
    }
};

fn writeParticles(packet: wire_1_21_5.play.toClient.packet_world_particles.Writer, mapping: packets.Registry, request: Effects.Particles) ![]u8 {
    const placed = try (try (try (try (try packet.longDistance(false)).alwaysShow(false)).x(request.at.x)).y(request.at.y)).z(request.at.z);
    const spread = try (try (try (try placed.offsetX(request.offset[0])).offsetY(request.offset[1])).offsetZ(request.offset[2])).velocityOffset(request.speed);
    var particle = try (try spread.amount(request.count)).particle();
    return (try particle.advance(try packets.nested(.{ writeParticle, writeParticlePacked, writeParticleModern, writeParticleLatest }).write(try particle.begin(), try mapping.particleId(request.particle)))).finish();
}

/// A particle with no data of its own.
fn writeParticle(packet: wire_1_21_5.Particle.Writer, id: i32) !wire_1_21_5.Particle.Writer.Done {
    var data = try (try packet.type(id)).data();
    return data.advance(try (try data.begin()).case_default());
}

/// The same from 1.21.9, whose particles carry other data.
fn writeParticlePacked(packet: wire_1_21_9.Particle.Writer, id: i32) !wire_1_21_9.Particle.Writer.Done {
    var data = try (try packet.type(id)).data();
    return data.advance(try (try data.begin()).case_default());
}

/// And from 26.1.
fn writeParticleModern(packet: wire_26_1.Particle.Writer, id: i32) !wire_26_1.Particle.Writer.Done {
    var data = try (try packet.type(id)).data();
    return data.advance(try (try data.begin()).case_default());
}

/// And from 26.2.
fn writeParticleLatest(packet: wire_26_2.Particle.Writer, id: i32) !wire_26_2.Particle.Writer.Done {
    var data = try (try packet.type(id)).data();
    return data.advance(try (try data.begin()).case_default());
}

const explode_sound: SoundName = .{ .name = "minecraft:entity.generic.explode", .id = null };

fn explosionParticle(mapping: packets.Registry, blast: Effects.Blast) !i32 {
    return mapping.particleId(if (blast.large) .explosion_emitter else .explosion);
}

/// ClientboundExplodePacket until 1.21.9: the centre, the push, the particle and the sound.
fn writeExplosion(packet: wire_1_21_5.play.toClient.packet_explosion.Writer, mapping: packets.Registry, blast: Effects.Blast, push: ?[3]f64) ![]u8 {
    var knock = try (try (try (try packet.x(blast.center[0])).y(blast.center[1])).z(blast.center[2])).playerKnockback();
    const knocked = if (push) |value| knocked: {
        var present = try (try knock.begin()).some();
        break :knocked try present.advance(try packets.nested(.{writeVec3}).write(try present.begin(), value));
    } else try (try knock.begin()).none();
    var particle = try (try knock.advance(knocked)).explosionParticle();
    var sound = try (try particle.advance(try packets.nested(particle_writers).write(try particle.begin(), try explosionParticle(mapping, blast)))).sound();
    return (try sound.advance(try packets.nested(.{writeSoundHolder}).write(try sound.begin(), SoundName{ .name = explode_sound.name, .id = soundIdOf(mapping, explode_sound.name) }))).finish();
}

/// From 1.21.9: its radius and how many blocks it reached too, and the particles the client
/// spreads over those blocks, Level.DEFAULT_EXPLOSION_BLOCK_PARTICLES: poof and smoke, alike.
fn writeExplosionPacked(packet: wire_1_21_9.play.toClient.packet_explosion.Writer, mapping: packets.Registry, blast: Effects.Blast, push: ?[3]f64) ![]u8 {
    var center = try packet.center();
    const placed = try center.advance(try packets.nested(.{writeVec3}).write(try center.begin(), blast.center));
    var knock = try (try (try placed.radius(blast.radius)).blockCount(blast.block_count)).playerKnockback();
    const knocked = if (push) |value| knocked: {
        var present = try (try knock.begin()).some();
        break :knocked try present.advance(try packets.nested(.{writeVec3}).write(try present.begin(), value));
    } else try (try knock.begin()).none();
    var particle = try (try knock.advance(knocked)).explosionParticle();
    var sound = try (try particle.advance(try packets.nested(particle_writers).write(try particle.begin(), try explosionParticle(mapping, blast)))).sound();
    var entries = try (try sound.advance(try packets.nested(.{writeSoundHolder}).write(try sound.begin(), SoundName{ .name = explode_sound.name, .id = soundIdOf(mapping, explode_sound.name) }))).blockParticles(2);
    const spread = [_]struct { particle: packets.Particle, scaling: f32 }{ .{ .particle = .poof, .scaling = 0.5 }, .{ .particle = .smoke, .scaling = 1.0 } };
    for (spread) |kind| {
        var entry = (try entries.next()).?;
        _ = &entry;
        try entries.advance(try packets.nested(block_particle_writers).write(entry, BlockParticle{ .id = try mapping.particleId(kind.particle), .scaling = kind.scaling }));
    }
    return (try entries.finish()).finish();
}

const BlockParticle = struct { id: i32, scaling: f32 };

const particle_writers = .{ writeParticle, writeParticlePacked, writeParticleModern, writeParticleLatest };
const block_particle_writers = .{ writeBlockParticle, writeBlockParticleModern, writeBlockParticleLatest };
const block_particle_info_writers = .{ writeBlockParticleInfo, writeBlockParticleInfoModern, writeBlockParticleInfoLatest };

/// An entry of the explosion's block particles, ExplosionParticleInfo with its weight, from 1.21.9.
fn writeBlockParticle(packet: wire_1_21_9.play.toClient.ExplosionParticleEntry.Writer, value: BlockParticle) !wire_1_21_9.play.toClient.ExplosionParticleEntry.Writer.Done {
    var data = try packet.data();
    return (try data.advance(try packets.nested(block_particle_info_writers).write(try data.begin(), value))).weight(1);
}

fn writeBlockParticleModern(packet: wire_26_1.play.toClient.ExplosionParticleEntry.Writer, value: BlockParticle) !wire_26_1.play.toClient.ExplosionParticleEntry.Writer.Done {
    var data = try packet.data();
    return (try data.advance(try packets.nested(block_particle_info_writers).write(try data.begin(), value))).weight(1);
}

fn writeBlockParticleLatest(packet: wire_26_2.play.toClient.ExplosionParticleEntry.Writer, value: BlockParticle) !wire_26_2.play.toClient.ExplosionParticleEntry.Writer.Done {
    var data = try packet.data();
    return (try data.advance(try packets.nested(block_particle_info_writers).write(try data.begin(), value))).weight(1);
}

fn writeBlockParticleInfo(packet: wire_1_21_9.play.toClient.ExplosionParticleInfo.Writer, value: BlockParticle) !wire_1_21_9.play.toClient.ExplosionParticleInfo.Writer.Done {
    var particle = try packet.particle();
    return (try (try particle.advance(try packets.nested(particle_writers).write(try particle.begin(), value.id))).scaling(value.scaling)).speed(1.0);
}

fn writeBlockParticleInfoModern(packet: wire_26_1.play.toClient.ExplosionParticleInfo.Writer, value: BlockParticle) !wire_26_1.play.toClient.ExplosionParticleInfo.Writer.Done {
    var particle = try packet.particle();
    return (try (try particle.advance(try packets.nested(particle_writers).write(try particle.begin(), value.id))).scaling(value.scaling)).speed(1.0);
}

fn writeBlockParticleInfoLatest(packet: wire_26_2.play.toClient.ExplosionParticleInfo.Writer, value: BlockParticle) !wire_26_2.play.toClient.ExplosionParticleInfo.Writer.Done {
    var particle = try packet.particle();
    return (try (try particle.advance(try packets.nested(particle_writers).write(try particle.begin(), value.id))).scaling(value.scaling)).speed(1.0);
}

fn writeWorldEvent(cursor: wire_1_21_5.play.toClient.packet_world_event.Writer, _: packets.Registry, position: chunks.Position, event: i32, data: i32) ![]u8 {
    const packet = try cursor.effectId(event);
    const located = try packet.location(.{ .x = @intCast(position.x), .y = @intCast(position.y), .z = @intCast(position.z) });
    return (try (try located.data(data)).global(false)).finish();
}

fn writeBlockEvent(packet: wire_1_21_5.play.toClient.packet_block_action.Writer, registry: packets.Registry, position: chunks.Position, block: u16, a: u8, b: u8) ![]u8 {
    return (try (try (try (try packet.location(.{ .x = @intCast(position.x), .y = @intCast(position.y), .z = @intCast(position.z) })).byte1(a)).byte2(b)).blockId(try registry.blockId(block))).finish();
}

fn writeSound(packet: wire_1_21_5.play.toClient.packet_sound_effect.Writer, mapping: packets.Registry, name: []const u8, category: u8, at: minecraft.Position, volume: f32, pitch: f32, seed: i64) ![]u8 {
    var holder = try packet.sound();
    const selected = try packets.nested(.{writeSoundHolder}).write(try holder.begin(), SoundName{ .name = name, .id = soundIdOf(mapping, name) });
    const categorised = try (try holder.advance(selected)).soundCategory(category);
    const located = try (try (try categorised.x(@intFromFloat(at.x * 8))).y(@intFromFloat(at.y * 8))).z(@intFromFloat(at.z * 8));
    return (try (try (try located.volume(volume)).pitch(pitch)).seed(seed)).finish();
}

fn writeEntitySound(packet: wire_1_21_5.play.toClient.packet_entity_sound_effect.Writer, mapping: packets.Registry, name: []const u8, category: u8, entity: i32, volume: f32, pitch: f32, seed: i64) ![]u8 {
    var holder = try packet.sound();
    const selected = try packets.nested(.{writeSoundHolder}).write(try holder.begin(), SoundName{ .name = name, .id = soundIdOf(mapping, name) });
    const categorised = try (try holder.advance(selected)).soundCategory(category);
    return (try (try (try (try categorised.entityId(entity)).volume(volume)).pitch(pitch)).seed(seed)).finish();
}

/// A sound and the id a holder of it carries on the wire, where the release has it: three bytes or
/// fewer, in place of its name.
pub const SoundName = struct { name: []const u8, id: ?i32 };

pub fn soundIdOf(mapping: packets.Registry, name: []const u8) ?i32 {
    return mapping.soundId(game_data.registry.soundId(name) orelse return null) catch null;
}

pub fn writeSoundHolder(packet: wire_1_21_5.ItemSoundHolder.Writer, sound: SoundName) !wire_1_21_5.ItemSoundHolder.Writer.Done {
    if (sound.id) |id| return packet.soundId(id);
    var data = try packet.data();
    return data.advance(try packets.nested(.{writeSoundEvent}).write(try data.begin(), sound.name));
}

fn writeSoundEvent(packet: wire_1_21_5.ItemSoundEvent.Writer, name: []const u8) !wire_1_21_5.ItemSoundEvent.Writer.Done {
    var range = try (try packet.soundName(name)).fixedRange();
    return range.advance(try (try range.begin()).none());
}

test "every sound the server makes goes by its id, the release's own" {
    const names = [_][]const u8{ "minecraft:entity.player.levelup", "minecraft:entity.generic.burn", "minecraft:block.honey_block.slide", "minecraft:item.bucket.empty", "minecraft:entity.cow.ambient", "minecraft:ambient.cave" };
    for (names) |name| {
        const canonical = game_data.registry.soundId(name) orelse return error.UnknownSound;
        inline for (packets.protocols.implementations) |Version| {
            const mapping: packets.Registry = .forVersion(Version);
            const id = soundIdOf(mapping, name) orelse return error.SoundNotMapped;
            try std.testing.expect(id > 0);
            try std.testing.expectEqual(canonical, Version.Registry.wire_sound_to_canonical[@intCast(id)]);
        }
    }
    try std.testing.expectEqual(null, game_data.registry.soundId("minecraft:no.such.sound"));
}

fn writeVec3(packet: wire_1_21_5.vec3f64.Writer, at: [3]f64) !wire_1_21_5.vec3f64.Writer.Done {
    return (try (try packet.x(at[0])).y(at[1])).z(at[2]);
}
