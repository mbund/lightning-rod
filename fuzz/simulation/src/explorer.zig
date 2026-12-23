//! What the harness hands an explorer: the simulation, the source every decision is drawn from,
//! and the fuzz players, who act as clients do, by the packets a client sends, so every check
//! the server makes of a client runs.

const std = @import("std");
const lightning_rod = @import("lightning_rod");
const sessions = @import("sessions");
const protocols = @import("protocols");
const entities = @import("entities");
const game_data = @import("game_data");
const vanilla = @import("vanilla");
const server = @import("server.zig");
const Tape = @import("tape.zig").Tape;
const assert = std.debug.assert;

pub const Simulation = server.Simulation;
pub const Protocol = server.Protocol;
/// The release the fuzz players speak, whose ids they send.
pub const Release = protocols.implementations[0];

/// A package's explorer: what it does before each tick, drawn from the source alone. Bytes are
/// drawn the same whatever the world holds, so a run that follows meets the same decisions: a
/// target among what is there may be picked from the world, by a drawn number.
pub const Explorer = struct {
    name: []const u8,
    context: *anyopaque,
    /// Once a run, before its first tick with events: the explorer starts afresh, as each run
    /// that follows the straight run, a replay or a fresh start, meets it from its start.
    begin: *const fn (context: *anyopaque, world: *World) anyerror!void,
    /// Before each tick with events.
    step: *const fn (context: *anyopaque, world: *World) anyerror!void,
    /// Coverage guided inputs that once failed, kept: the coverage target runs them with its
    /// corpus, under `--fuzz` before it mutates.
    inputs: []const []const u8 = &.{},
};

/// An item's id on the fuzz players' wire, by its name.
pub fn wireItem(name: []const u8) !i32 {
    for (game_data.registry.item_names, 0..) |known, canonical| {
        if (!std.mem.eql(u8, known, name)) continue;
        const wire = Release.Registry.canonical_item_to_wire[canonical];
        if (wire < 0) return error.UnknownItem;
        return @intCast(wire);
    }
    return error.UnknownItem;
}

/// The ground explorers act on, around home at 8, 8, on the flat world's grass at 64.
pub const home: [3]f64 = .{ 8, 65, 8 };
pub const ground = 64;
/// How far from home the ground reaches each way.
pub const reach = 32;

/// A fuzz player: the first is always here, the second comes and goes.
pub const Player = struct {
    /// A tick's packets at the most: a teleport confirmed, the registry explorer's four (a stack
    /// taken and held, an entity used and the arm swung), a package explorer's ten (the players'
    /// inventory filled), and the place, last.
    pub const packets_max = 16;
    pub const packet_bytes = 512;

    handle: sessions.Handle,
    present: bool,
    /// Where it says it is, sent each tick after the explorers' packets.
    position: [3]f64 = home,
    yaw: f32 = 0,
    pitch: f32 = 0,
    on_ground: bool = true,
    buffers: [packets_max][packet_bytes]u8 = undefined,
    packets: [packets_max][]const u8 = undefined,
    count: usize = 0,

    /// Room for the next packet this tick, sent once it is finished. The last is the place's.
    fn next(self: *Player) !*[packet_bytes]u8 {
        if (self.count == packets_max - 1) return error.FuzzPacketsFull;
        return &self.buffers[self.count];
    }

    fn sent(self: *Player, bytes: []const u8) void {
        self.packets[self.count] = bytes;
        self.count += 1;
    }

    /// The teleport the server waits on confirmed, as a client does when it is sent one.
    pub fn acceptTeleport(self: *Player, id: i32) !void {
        self.sent((try (try Protocol.play.toServer.write(try self.next()).accept_teleportation()).id(id)).finish());
    }

    /// The tick's packets, its place last.
    pub fn finish(self: *Player) ![]const []const u8 {
        assert(self.count < packets_max);
        const packet = try Protocol.play.toServer.write(&self.buffers[self.count]).move_player_pos_rot();
        const x = try packet.x(self.position[0]);
        const y = try x.y(self.position[1]);
        const z = try y.z(self.position[2]);
        const yaw = try z.yRot(self.yaw);
        const pitch = try yaw.xRot(self.pitch);
        self.sent((try pitch.value(.{ .onGround = self.on_ground, .horizontalCollision = false })).finish());
        defer self.count = 0;
        return self.packets[0..self.count];
    }

    /// A creative client's stack put in a slot of its inventory menu, by the item's id on the wire:
    /// none at a count of zero.
    pub fn creativeSlot(self: *Player, slot: i16, item: i32, count: i32) !void {
        const packet = try Protocol.play.toServer.write(try self.next()).set_creative_mode_slot();
        const counted = try (try packet.slotNum(slot)).count(count);
        var choice = try counted.data();
        const branch = try choice.begin();
        if (count == 0) return self.sent((try choice.advance(try branch.case_0())).finish());
        var contents = try branch.case_default();
        const counts = try (try (try (try contents.begin()).item(item)).mapCount(0)).map2Count(0);
        var added = try counts.map();
        var removed = try (try added.finish()).map2();
        self.sent((try choice.advance(try contents.advance(try removed.finish()))).finish());
    }

    /// The hotbar slot held, 0 to 8.
    pub fn carry(self: *Player, slot: i16) !void {
        self.sent((try (try Protocol.play.toServer.write(try self.next()).set_carried_item()).slot(slot)).finish());
    }

    /// What is held used on a block's face, at a point of it.
    pub fn useOn(self: *Player, hand: i32, position: [3]i32, face: i32, cursor: [3]f32, sequence: i32) !void {
        const packet = try Protocol.play.toServer.write(try self.next()).use_item_on();
        const a = try packet.hand(hand);
        const b = try a.blockPos(.{ .x = position[0], .y = @intCast(position[1]), .z = position[2] });
        const c = try b.direction(face);
        const d = try c.x(cursor[0]);
        const e = try d.y(cursor[1]);
        const f = try e.z(cursor[2]);
        const g = try f.inside(false);
        const h = try g.worldBorderHit(false);
        self.sent((try h.sequence(sequence)).finish());
    }

    /// What is held used on nothing, looking as given.
    pub fn use(self: *Player, hand: i32, sequence: i32) !void {
        const packet = try Protocol.play.toServer.write(try self.next()).use_item();
        const a = try packet.hand(hand);
        const b = try a.sequence(sequence);
        const c = try b.yRot(self.yaw);
        self.sent((try c.xRot(self.pitch)).finish());
    }

    /// An action on a block or on what is held, as ServerboundPlayerActionPacket.Action numbers it:
    /// digging begun, given up and done, stacks dropped, use let go, hands swapped.
    pub fn action(self: *Player, kind: i32, position: [3]i32, face: i32, sequence: i32) !void {
        const packet = try Protocol.play.toServer.write(try self.next()).player_action();
        const a = try packet.action(kind);
        const b = try a.pos(.{ .x = position[0], .y = @intCast(position[1]), .z = position[2] });
        const c = try b.data3d(@intCast(face));
        self.sent((try c.sequence(sequence)).finish());
    }

    /// An entity used, attacked or used at a point, by the id clients know it by.
    pub fn interact(self: *Player, target: i32, kind: enum(i32) { use = 0, attack = 1 }, hand: i32) !void {
        const packet = try Protocol.play.toServer.write(try self.next()).interact();
        var data = try (try (try packet.entityId(target)).type(@backingInt(kind))).action();
        const branch = try data.begin();
        const done = switch (kind) {
            .use => try branch.case_interact(hand),
            .attack => try branch.case_attack(),
        };
        self.sent((try (try data.advance(done)).usingSecondaryAction(false)).finish());
    }

    /// The arm swung, as a client does with each use and attack.
    pub fn swing(self: *Player, hand: i32) !void {
        self.sent((try (try Protocol.play.toServer.write(try self.next()).swing()).hand(hand)).finish());
    }

    /// A click in a menu, as a client sends it: its window, the state it last saw, the slot (-999
    /// outside, -1 none), the button and the kind, 0 pickup to 6 pickup all. What the client
    /// thinks changed is left out: the server works it out and says so.
    pub fn click(self: *Player, window: i32, state: i32, slot: i16, button: i8, kind: i32) !void {
        const packet = try Protocol.play.toServer.write(try self.next()).container_click();
        const a = try packet.containerId(window);
        const b = try a.stateId(state);
        const c = try b.slotNum(slot);
        const d = try c.buttonNum(button);
        const e = try d.clickType(kind);
        var changed = try e.changedSlots(0);
        var carried = try (try changed.finish()).carriedItem();
        // Nothing carried, as the hashed stack of none is: its presence byte alone.
        var none = (try carried.begin())._cursor;
        if (none.rest.len == 0) return error.FuzzPacketsFull;
        none.rest[0] = 0;
        none.rest = none.rest[1..];
        self.sent((try carried.advance(.{ ._cursor = none })).finish());
    }

    /// A menu closed, as a client does on escape.
    pub fn closeMenu(self: *Player, window: i32) !void {
        self.sent((try (try Protocol.play.toServer.write(try self.next()).container_close()).containerId(window)).finish());
    }

    /// Respawn asked for, 0, or statistics, 1.
    pub fn command(self: *Player, which: i32) !void {
        self.sent((try (try Protocol.play.toServer.write(try self.next()).client_command()).action(which)).finish());
    }
};

pub const Presence = enum { join, leave };

pub const World = struct {
    simulation: *Simulation,
    /// Every decision's bytes.
    source: std.Random,
    tape: *Tape,
    /// The tick the events come before.
    tick: u64,
    /// The world the players spawn in.
    world: u32,
    players: *[2]Player,
    /// The guest comes, or goes, before the tick.
    presence: ?Presence = null,
    explorer: []const u8 = "",
    /// Sequence numbers of block interactions, as a client counts them.
    sequence: i32 = 0,

    pub fn note(self: *World, what: []const u8) !void {
        try self.tape.note(self.tick, self.explorer, what);
    }

    pub fn host(self: *World) *Player {
        return &self.players[0];
    }

    /// The guest, while it is here.
    pub fn guest(self: *World) ?*Player {
        return if (self.players[1].present) &self.players[1] else null;
    }

    /// The guest comes: false if it is here, or its last slot is not free yet.
    pub fn join(self: *World) bool {
        if (self.players[1].present or self.presence != null) return false;
        self.presence = .join;
        return true;
    }

    pub fn leave(self: *World) bool {
        if (!self.players[1].present or self.presence != null) return false;
        self.presence = .leave;
        return true;
    }

    /// The menu the host has open, the state it was last sent and its slots: its own inventory,
    /// window 0, while it has none open.
    pub fn menu(self: *World) struct { window: i32, state: i32, slots: usize } {
        const view = self.simulation.get(vanilla.Containers).views[0];
        // The player's own: crafting, armour, its 36 and the offhand.
        if (!view.opened) return .{ .window = 0, .state = 0, .slots = 46 };
        return .{ .window = view.window, .state = view.revision, .slots = view.container_slots + 36 };
    }

    /// The next block interaction's sequence.
    pub fn nextSequence(self: *World) i32 {
        self.sequence += 1;
        return self.sequence;
    }

    /// True `percent` times in a hundred.
    pub fn chance(self: *World, percent: f64) bool {
        return self.source.float(f64) * 100 < percent;
    }

    /// A number below `bound`, from the same bytes whatever the bound.
    pub fn below(self: *World, bound: usize) usize {
        const drawn = self.source.int(u32);
        return if (bound == 0) 0 else drawn % bound;
    }

    /// A block on the ground near a player, within its reach.
    pub fn near(self: *World, player: *const Player, up: i32) [3]i32 {
        const dx: i32 = @intCast(self.below(7));
        const dz: i32 = @intCast(self.below(7));
        const dy: i32 = @intCast(self.below(3));
        return .{ @as(i32, @intFromFloat(@floor(player.position[0]))) + dx - 3, ground + up + dy - 1, @as(i32, @intFromFloat(@floor(player.position[2]))) + dz - 3 };
    }

    /// A cell of the ground, anywhere on it.
    pub fn cell(self: *World) [2]i32 {
        return .{ @as(i32, @intCast(self.below(2 * reach + 1))) - reach + 8, @as(i32, @intCast(self.below(2 * reach + 1))) - reach + 8 };
    }

    /// A place over the ground, `from` to `to` blocks up.
    pub fn spot(self: *World, from: f64, to: f64) [3]f64 {
        const at = self.cell();
        return .{ @as(f64, @floatFromInt(at[0])) + self.source.float(f64), ground + from + self.source.float(f64) * (to - from), @as(f64, @floatFromInt(at[1])) + self.source.float(f64) };
    }

    /// An entity within `radius` blocks of a player, as clients know it, drawn among those there:
    /// none where there is none.
    pub fn entityNear(self: *World, player: *const Player, radius: f64) ?i32 {
        const drawn = self.below(std.math.maxInt(u32));
        const all = self.simulation.get(entities.Entities);
        var count: usize = 0;
        for (0..all.directory.high()) |slot| count += @intFromBool(within(all, @intCast(slot), player, radius));
        if (count == 0) return null;
        var left = drawn % count;
        for (0..all.directory.high()) |slot| {
            if (!within(all, @intCast(slot), player, radius)) continue;
            if (left == 0) return entities.Entities.networkOfSlot(@intCast(slot));
            left -= 1;
        }
        unreachable;
    }

    fn within(all: *entities.Entities, slot: u32, player: *const Player, radius: f64) bool {
        const body = all.body(slot) orelse return false;
        var distance: f64 = 0;
        for (body.position, player.position) |one, two| distance += (one - two) * (one - two);
        return distance <= radius * radius;
    }

    /// An entity's id as clients know it, drawn among the slots the world has: none where there is
    /// none.
    pub fn entityTarget(self: *World) ?i32 {
        const all = self.simulation.get(entities.Entities);
        const drawn = self.below(std.math.maxInt(u32));
        const high = all.directory.high();
        if (high == 0) return null;
        const slot: u32 = @intCast(drawn % high);
        if (all.directory.entry(slot).id == 0) return null;
        return entities.Entities.networkOfSlot(slot);
    }
};
