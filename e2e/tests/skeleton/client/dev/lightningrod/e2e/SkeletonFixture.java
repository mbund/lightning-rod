package dev.lightningrod.e2e;

import net.minecraft.client.Minecraft;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.Items;
import net.minecraft.world.phys.AABB;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;

/**
 * Skeletons end to end: at midnight a spawn egg places one on the grass, which holds a bow. In
 * survival it notices the player, draws and shoots, and the player is hurt. Back in creative, at
 * noon, it catches fire in the sun.
 */
final class SkeletonFixture extends Fixture {
    private enum Phase { GIVE, PLACE, PLACED, SURVIVE, SHOT, NOON, BURNING, DONE }
    private Phase phase = Phase.GIVE;
    private long waitUntil;
    private long phaseStart;
    private boolean drew;
    private boolean arrowSeen;

    SkeletonFixture(Recorder r) { super(r); }

    private LivingEntity skeleton(Minecraft game) {
        for (var entity : game.level.getEntities((Entity) null, new AABB(-48, 0, -48, 64, 128, 64)))
            if (BuiltInRegistries.ENTITY_TYPE.getKey(entity.getType()).getPath().equals("skeleton") && entity instanceof LivingEntity living) return living;
        return null;
    }

    private boolean arrowNear(Minecraft game) {
        for (var entity : game.level.getEntities((Entity) null, game.player.getBoundingBox().inflate(24)))
            if (BuiltInRegistries.ENTITY_TYPE.getKey(entity.getType()).getPath().equals("arrow")) return true;
        return false;
    }

    private void next(Phase next, int delay) {
        phase = next;
        phaseStart = r.tick;
        waitUntil = r.tick + delay;
    }

    private boolean timedOut(int ticks) {
        return r.tick - phaseStart > ticks;
    }

    @Override void tick(Minecraft game, int loaded, int missing) {
        if (r.terrainTick < 0 || missingChunks(game, 1) != 0) return;
        if (r.tick - r.terrainTick > 6000) { client.fail("skeleton_timeout_" + phase); return; }
        if (r.tick < waitUntil) return;
        var skeleton = skeleton(game);
        switch (phase) {
            case GIVE -> {
                // Beside where the egg goes: the server judges reach from where it last heard the player was.
                game.player.setPos(14.5, 65, 5.5);
                var egg = new ItemStack(Items.SKELETON_SPAWN_EGG);
                game.player.getInventory().setItem(0, egg);
                game.gameMode.handleCreativeModeItemAdd(egg, 36);
                game.player.getInventory().setSelectedSlot(0);
                next(Phase.PLACE, 20);
            }
            case PLACE -> {
                // Placed from beside the block, within reach.
                var on = new BlockPos(14, 64, 8);
                game.player.setPos(on.getX() + 0.5, 65, on.getZ() - 2.5);
                game.gameMode.useItemOn(game.player, InteractionHand.MAIN_HAND, new BlockHitResult(Vec3.atCenterOf(on).add(0, 0.5, 0), Direction.UP, on, false));
                next(Phase.PLACED, 5);
            }
            case PLACED -> {
                if (skeleton != null && skeleton.getMainHandItem().is(Items.BOW)) {
                    // Ten blocks off, within its bow's reach of fifteen.
                    game.player.setPos(4.5, 65, 8.5);
                    client.event("skeleton_armed", "left_handed", Boolean.toString(skeleton.getMainArm().name().equals("LEFT")));
                    game.getConnection().sendCommand("gamemode survival");
                    next(Phase.SURVIVE, 0);
                    return;
                }
                if (timedOut(200)) client.fail("no_armed_skeleton_" + (skeleton != null));
            }
            case SURVIVE -> {
                if (skeleton == null) { client.fail("skeleton_gone"); return; }
                // Drawing shows as using an item, and the shot as an arrow flying.
                if (skeleton.isUsingItem()) drew = true;
                if (arrowNear(game)) arrowSeen = true;
                if (game.player.getHealth() < game.player.getMaxHealth()) {
                    if (!drew || !arrowSeen) { client.fail("hurt_unseen_draw_" + drew + "_arrow_" + arrowSeen); return; }
                    client.event("skeleton_shot", "health", Float.toString(game.player.getHealth()));
                    game.getConnection().sendCommand("gamemode creative");
                    next(Phase.SHOT, 20);
                    return;
                }
                if (timedOut(1200)) client.fail("never_shot_drew_" + drew + "_arrow_" + arrowSeen);
            }
            case SHOT -> {
                game.getConnection().sendCommand("time set noon");
                next(Phase.NOON, 0);
            }
            case NOON -> {
                if (skeleton == null) { client.fail("skeleton_gone_at_noon"); return; }
                if (skeleton.isOnFire()) { next(Phase.BURNING, 0); return; }
                if (timedOut(1200)) client.fail("skeleton_never_burned");
            }
            case BURNING -> {
                client.event("skeleton_burning");
                next(Phase.DONE, 0);
            }
            case DONE -> client.pass("skeleton");
        }
        if (r.tick % 100 == 0) client.event("skeleton_progress", "phase", phase.toString(), "here", Boolean.toString(skeleton != null));
    }
}
