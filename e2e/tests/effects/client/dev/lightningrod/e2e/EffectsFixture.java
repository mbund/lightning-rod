package dev.lightningrod.e2e;

import net.minecraft.client.Minecraft;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.effect.MobEffectInstance;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.Items;
import net.minecraft.world.phys.AABB;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;

/**
 * Status effects end to end: /effect gives the player speed II and absorption II, whose eight
 * points its client shows, then clears both. A cow from a spawn egg is made to glow and turn
 * invisible through @e, which its client shows in its flags, then dies of instant damage IV.
 */
final class EffectsFixture extends Fixture {
    private enum Phase { GIVE, GIVEN, CLEARED, EGG, PLACE, PLACED, SHOWN, HARMED }
    private Phase phase = Phase.GIVE;
    private long waitUntil;
    private long phaseStart;

    EffectsFixture(Recorder r) { super(r); }

    private void next(Phase next, int delay) {
        phase = next;
        phaseStart = r.tick;
        waitUntil = r.tick + delay;
    }

    private boolean timedOut(int ticks) {
        return r.tick - phaseStart > ticks;
    }

    /** The amplifier of an effect the entity has, by its registry path, or -1. */
    private static int amplifier(LivingEntity entity, String path) {
        for (MobEffectInstance instance : entity.getActiveEffects())
            if (BuiltInRegistries.MOB_EFFECT.getKey(instance.getEffect().value()).getPath().equals(path)) return instance.getAmplifier();
        return -1;
    }

    private static LivingEntity cow(Minecraft game) {
        for (var entity : game.level.getEntities((Entity) null, new AABB(-32, 0, -32, 48, 128, 48)))
            if (BuiltInRegistries.ENTITY_TYPE.getKey(entity.getType()).getPath().equals("cow") && entity instanceof LivingEntity living) return living;
        return null;
    }

    @Override void tick(Minecraft game, int loaded, int missing) {
        if (r.terrainTick < 0 || game.player == null || missingChunks(game, 1) != 0) return;
        if (r.tick - r.terrainTick > 2000) { client.fail("effects_timeout_" + phase); return; }
        if (r.tick < waitUntil) return;
        var handler = game.getConnection();
        if (handler.getCommands().getRoot().getChild("effect") == null) return;
        var player = game.player;
        switch (phase) {
            case GIVE -> {
                handler.sendCommand("effect give @s minecraft:speed 30 1");
                handler.sendCommand("effect give @s minecraft:absorption 30 1");
                next(Phase.GIVEN, 0);
            }
            case GIVEN -> {
                // Absorption II fills to eight, which the player's own data tells its client.
                if (amplifier(player, "speed") == 1 && amplifier(player, "absorption") == 1 && close(player.getAbsorptionAmount(), 8, 0.01)) {
                    client.event("effects_given");
                    handler.sendCommand("effect clear @s");
                    next(Phase.CLEARED, 0);
                    return;
                }
                if (timedOut(100)) client.fail("not_given_speed_" + amplifier(player, "speed") + "_absorption_" + player.getAbsorptionAmount());
            }
            case CLEARED -> {
                if (player.getActiveEffects().isEmpty() && player.getAbsorptionAmount() == 0) {
                    client.event("effects_cleared");
                    next(Phase.EGG, 0);
                    return;
                }
                if (timedOut(100)) client.fail("not_cleared_" + player.getActiveEffects().size() + "_absorption_" + player.getAbsorptionAmount());
            }
            case EGG -> {
                // Beside where the egg goes, a while before it is used, so the server has it in reach.
                player.setPos(8.5, 65, 5.5);
                var egg = new ItemStack(Items.COW_SPAWN_EGG);
                player.getInventory().setItem(0, egg);
                game.gameMode.handleCreativeModeItemAdd(egg, 36);
                player.getInventory().setSelectedSlot(0);
                next(Phase.PLACE, 20);
            }
            case PLACE -> {
                var on = new BlockPos(8, 64, 8);
                player.setPos(on.getX() + 0.5, 65, on.getZ() - 2.5);
                game.gameMode.useItemOn(player, InteractionHand.MAIN_HAND, new BlockHitResult(Vec3.atCenterOf(on).add(0, 0.5, 0), Direction.UP, on, false));
                next(Phase.PLACED, 5);
            }
            case PLACED -> {
                if (cow(game) != null) {
                    handler.sendCommand("effect give @e minecraft:glowing 30");
                    handler.sendCommand("effect give @e minecraft:invisibility 30");
                    next(Phase.SHOWN, 0);
                    return;
                }
                if (timedOut(200)) client.fail("cow_never_came");
            }
            case SHOWN -> {
                var cow = cow(game);
                if (cow == null) { client.fail("cow_gone"); return; }
                if (cow.isCurrentlyGlowing() && cow.isInvisible()) {
                    client.event("cow_glowing_and_invisible");
                    handler.sendCommand("effect give @e minecraft:instant_damage 1 3");
                    next(Phase.HARMED, 0);
                    return;
                }
                if (timedOut(100)) client.fail("cow_not_shown_glowing_" + cow.isCurrentlyGlowing() + "_invisible_" + cow.isInvisible());
            }
            case HARMED -> {
                var cow = cow(game);
                if (cow == null || cow.isDeadOrDying()) {
                    if (!client.screenshot("cow_killed_by_instant_damage").done()) return;
                    client.pass("effects_on_players_and_mobs");
                    return;
                }
                if (timedOut(100)) client.fail("cow_survived_" + cow.getHealth());
            }
        }
    }
}
