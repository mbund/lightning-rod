//! What is struck answers for itself: the kinds that are not living, as boats and primed TNT, say
//! what players' hits and projectiles do to them, living kinds how they are hurt by what is not an
//! attack, as a falling anvil, and blocks what a projectile does that hits them.
//! Those who strike, melee, interactions and projectiles, ask here and name none of them.

const std = @import("std");
const game_data = @import("game_data");
const entities = @import("entities");
const chunks = @import("chunks");
const body = @import("body.zig");
const state_names = @import("vanilla_content").state_names;
const DamageType = @import("damage_types.zig").DamageType;

/// Who struck: the world, or a player, whose creative mode some kinds heed.
pub const Attacker = union(enum) { world, player: struct { slot: usize, creative: bool } };

/// A kind that is not living, as those who strike it ask of it, by its entities' slots.
pub const Struck = struct {
    context: *anyopaque,
    /// Entity.isPickable for one in the world: whether it is there to be struck.
    solid: *const fn (context: *anyopaque, slot: u32) bool,
    /// Its box where it stands.
    box: *const fn (context: *anyopaque, slot: u32) body.Box,
    /// Entity.onGround.
    on_ground: *const fn (context: *anyopaque, slot: u32) bool,
    /// Entity.hurtServer: whether it took the hit.
    hurt: *const fn (context: *anyopaque, slot: u32, amount: f32, attacker: Attacker) anyerror!bool,
    /// Entity.push, for those a hit pushes.
    push: ?*const fn (context: *anyopaque, slot: u32, by: [3]f64) void = null,
    /// Entity.igniteForSeconds, for those that burn.
    ignite: ?*const fn (context: *anyopaque, slot: u32, seconds: f32) void = null,
    /// ClientboundAnimatePacket, for those whose viewers see a hit.
    animate: ?*const fn (context: *anyopaque, slot: u32, animation: u8) void = null,
    /// Entity.interact by a player, and whether players' attacks reach it at all: Player.attack
    /// of a kind that is not attackable does nothing.
    interact: ?*const fn (context: *anyopaque, player: usize, slot: u32) anyerror!void = null,
    attackable: bool = true,
};

/// A DamageSource that is not an attack, as falling blocks deal it.
pub const Damage = struct {
    type: DamageType,
    /// Network ids plus one of what caused it and what dealt it, zero for none.
    cause_id: i32 = 0,
    direct_id: i32 = 0,
    /// DamageSource.getSourcePosition, which knockback pushes away from.
    position: ?[3]f64 = null,
};

/// LivingEntity.hurtServer of a living kind, by its entities' slots: whether it took the damage.
/// The dead, and those a damage type does not touch, as players in creative, take none.
pub const Hurt = struct {
    context: *anyopaque,
    hurt: *const fn (context: *anyopaque, slot: u32, damage: Damage, amount: f32) anyerror!bool,
};

/// A projectile that hit a block, as BlockBehaviour.onProjectileHit reads it.
pub const BlockHit = struct {
    world: u32,
    position: chunks.Position,
    state: u16,
    /// Projectile.isOnFire.
    burning: bool,
    /// Projectile.mayInteract: its owner may change blocks there.
    may_interact: bool,
    /// Its owner, a player, for what credits them.
    owner: ?u128,
};

/// BlockBehaviour.onProjectileHit for a block's states.
pub const ProjectileHit = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, hit: BlockHit) anyerror!void,
};

pub const Hits = struct {
    pub const id = "minecraft:hits";
    pub const Configuration = struct {};
    pub const Dependencies = struct {};

    struck: [entities.Kinds.max_kinds]?Struck = @splat(null),
    /// By kind, how the living are hurt.
    hurts: [entities.Kinds.max_kinds]?Hurt = @splat(null),
    /// The kinds that registered.
    kinds: entities.Kinds = .{},
    /// By state, what a projectile that hits it does.
    blocks: []?ProjectileHit,

    pub fn init(allocator: std.mem.Allocator, _: Dependencies) !*Hits {
        const self = try allocator.create(Hits);
        self.* = .{ .blocks = try allocator.alloc(?ProjectileHit, game_data.registry.block_state_names.len) };
        @memset(self.blocks, null);
        return self;
    }

    /// Startup only: what kinds do when struck, one answer for each kind.
    pub fn registerStruck(self: *Hits, kinds: entities.Kinds, struck: Struck) !void {
        var each = kinds.bits.iterator(.{});
        while (each.next()) |kind| {
            if (self.struck[kind] != null) return error.StruckTaken;
            self.struck[kind] = struck;
        }
        self.kinds = self.kinds.with(kinds);
    }

    /// What a kind does when struck, none for the living and what did not register.
    pub fn of(self: *const Hits, kind: u32) ?Struck {
        return self.struck[kind];
    }

    /// Startup only: how living kinds are hurt, one answer for each kind.
    pub fn registerHurt(self: *Hits, kinds: entities.Kinds, hurt: Hurt) !void {
        var each = kinds.bits.iterator(.{});
        while (each.next()) |kind| {
            if (self.hurts[kind] != null) return error.HurtTaken;
            self.hurts[kind] = hurt;
        }
    }

    /// How a living kind is hurt, none for what is not living or did not register.
    pub fn hurtOf(self: *const Hits, kind: u32) ?Hurt {
        return self.hurts[kind];
    }

    /// Startup only: what a projectile that hits blocks does, by name.
    pub fn registerProjectileHit(self: *Hits, names: []const []const u8, hit: ProjectileHit) !void {
        for (names) |name| for (state_names.statesOf(name) orelse return error.UnknownBlock) |state| {
            if (self.blocks[state] != null) return error.ProjectileHitTaken;
            self.blocks[state] = hit;
        };
    }

    /// What a projectile that hits a state does, none where nothing happens.
    pub fn projectileHitOf(self: *const Hits, state: u16) ?ProjectileHit {
        return self.blocks[state];
    }
};
