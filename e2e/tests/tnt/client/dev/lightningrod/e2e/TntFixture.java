package dev.lightningrod.e2e;

import net.minecraft.client.Minecraft;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.entity.item.PrimedTnt;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.Items;
import net.minecraft.world.level.GameType;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.phys.AABB;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;

/**
 * TNT end to end: placed in creative, lit with flint and steel in survival, which wears it by
 * one, it primes into an entity the server sends. The player steps back out of its blast and is
 * hurt by it, not killed, and the ground under it is blown away. A chest beside it, holding
 * diamonds the player put in, is blown away too, and drops them.
 */
final class TntFixture extends Fixture {
    private enum Phase { SETUP, PLACE, PLACED, CHEST, OPEN, DEPOSIT, LIGHT, LIT, EXPLODED }
    private Phase phase = Phase.SETUP;
    private long waitUntil;
    private long phaseStart;
    private static final BlockPos ground = new BlockPos(8, 64, 8);
    private static final BlockPos tnt = ground.above();
    private static final BlockPos chest = tnt.east();

    TntFixture(Recorder r) { super(r); }

    private void next(Phase next, int delay) {
        phase = next;
        phaseStart = r.tick;
        waitUntil = r.tick + delay;
    }

    private boolean timedOut(int ticks) {
        return r.tick - phaseStart > ticks;
    }

    private static boolean diamondsDropped(Minecraft game) {
        for (var entity : game.level.getEntities((Entity) null, new AABB(-32, 0, -32, 48, 128, 48)))
            if (entity instanceof ItemEntity item && item.getItem().is(Items.DIAMOND)) return true;
        return false;
    }

    private static PrimedTnt primed(Minecraft game) {
        for (var entity : game.level.getEntities((Entity) null, new AABB(-32, 0, -32, 48, 128, 48)))
            if (entity instanceof PrimedTnt found) return found;
        return null;
    }

    @Override void tick(Minecraft game, int loaded, int missing) {
        if (r.terrainTick < 0 || game.player == null || missingChunks(game, 1) != 0) return;
        if (r.tick - r.terrainTick > 2000) { client.fail("tnt_timeout_" + phase); return; }
        if (r.tick < waitUntil) return;
        var handler = game.getConnection();
        if (handler.getCommands().getRoot().getChild("gamemode") == null) return;
        var player = game.player;
        switch (phase) {
            case SETUP -> {
                // Beside where it goes, a while before it is placed, so the server has it in reach.
                player.setPos(tnt.getX() + 0.5, 65, tnt.getZ() - 2.5);
                var block = new ItemStack(Items.TNT);
                player.getInventory().setItem(0, block);
                game.gameMode.handleCreativeModeItemAdd(block, 36);
                var lighter = new ItemStack(Items.FLINT_AND_STEEL);
                player.getInventory().setItem(1, lighter);
                game.gameMode.handleCreativeModeItemAdd(lighter, 37);
                var box = new ItemStack(Items.CHEST);
                player.getInventory().setItem(2, box);
                game.gameMode.handleCreativeModeItemAdd(box, 38);
                var diamonds = new ItemStack(Items.DIAMOND, 5);
                player.getInventory().setItem(3, diamonds);
                game.gameMode.handleCreativeModeItemAdd(diamonds, 39);
                player.getInventory().setSelectedSlot(0);
                next(Phase.PLACE, 20);
            }
            case PLACE -> {
                game.gameMode.useItemOn(player, InteractionHand.MAIN_HAND, new BlockHitResult(Vec3.atCenterOf(ground).add(0, 0.5, 0), Direction.UP, ground, false));
                next(Phase.PLACED, 5);
            }
            case PLACED -> {
                if (game.level.getBlockState(tnt).is(Blocks.TNT)) {
                    client.event("tnt_placed");
                    player.getInventory().setSelectedSlot(2);
                    game.gameMode.useItemOn(player, InteractionHand.MAIN_HAND, new BlockHitResult(Vec3.atCenterOf(chest.below()).add(0, 0.5, 0), Direction.UP, chest.below(), false));
                    next(Phase.CHEST, 5);
                    return;
                }
                if (timedOut(100)) client.fail("tnt_not_placed_" + game.level.getBlockState(tnt));
            }
            case CHEST -> {
                if (game.level.getBlockState(chest).is(Blocks.CHEST)) {
                    player.getInventory().setSelectedSlot(3);
                    game.gameMode.useItemOn(player, InteractionHand.MAIN_HAND, new BlockHitResult(Vec3.atCenterOf(chest).add(0, 0, -0.5), Direction.NORTH, chest, false));
                    next(Phase.OPEN, 0);
                    return;
                }
                if (timedOut(100)) client.fail("chest_not_placed_" + game.level.getBlockState(chest));
            }
            case OPEN -> {
                // A single chest's menu: its 27 slots, then the inventory's 27 and the hotbar's 9.
                if (player.containerMenu.slots.size() == 63) {
                    GameApi.inventoryClick(game, 54 + 3, 0, ClickType.QUICK_MOVE);
                    client.fence("deposit");
                    next(Phase.DEPOSIT, 0);
                    return;
                }
                if (timedOut(100)) client.fail("chest_not_open_" + player.containerMenu.slots.size());
            }
            case DEPOSIT -> {
                if (client.fenced("deposit")) {
                    if (!player.getInventory().getItem(3).isEmpty()) { client.fail("diamonds_not_deposited"); return; }
                    player.closeContainer();
                    handler.sendCommand("gamemode survival");
                    next(Phase.LIGHT, 0);
                    return;
                }
                if (timedOut(100)) client.fail("deposit_not_fenced");
            }
            case LIGHT -> {
                if (game.gameMode.getPlayerMode() != GameType.SURVIVAL) {
                    if (timedOut(100)) client.fail("not_survival_" + game.gameMode.getPlayerMode());
                    return;
                }
                player.getInventory().setSelectedSlot(1);
                game.gameMode.useItemOn(player, InteractionHand.MAIN_HAND, new BlockHitResult(Vec3.atCenterOf(tnt).add(0, 0, -0.5), Direction.NORTH, tnt, false));
                next(Phase.LIT, 0);
            }
            case LIT -> {
                // The client takes the block away itself, so only the server's entity and the wear it
                // sends show the server lit it.
                var lit = primed(game);
                var lighter = player.getInventory().getItem(1);
                if (lit != null && lighter.is(Items.FLINT_AND_STEEL) && lighter.getDamageValue() == 1) {
                    client.event("tnt_primed_fuse_" + lit.getFuse());
                    // Six and a half blocks from it: hurt, as vanilla's blast falls off, not killed.
                    player.setPos(tnt.getX() + 0.5, 65, tnt.getZ() - 6.0);
                    next(Phase.EXPLODED, 0);
                    return;
                }
                if (timedOut(100)) client.fail("not_primed_entity_" + (lit != null) + "_wear_" + lighter.getDamageValue());
            }
            case EXPLODED -> {
                if (primed(game) == null && game.level.getBlockState(ground).isAir() && game.level.getBlockState(chest).isAir() && diamondsDropped(game)) {
                    var health = player.getHealth();
                    if (!(health < 20 && health > 0)) { client.fail("health_after_blast_" + health); return; }
                    if (!client.screenshot("tnt_exploded").done()) return;
                    client.pass("tnt_lit_explodes_hurts_and_spills_chest");
                    return;
                }
                if (timedOut(200)) client.fail("not_exploded_primed_" + (primed(game) != null) + "_ground_" + game.level.getBlockState(ground) + "_chest_" + game.level.getBlockState(chest) + "_diamonds_" + diamondsDropped(game));
            }
        }
    }
}
