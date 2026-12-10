package dev.lightningrod.e2e;

import net.minecraft.client.Minecraft;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.tags.BlockTags;
import net.minecraft.world.entity.item.FallingBlockEntity;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.item.Items;
import net.minecraft.world.level.block.Blocks;

// Sand placed six blocks up falls, and the client sees it fall as sand, then lands as sand on the
// floor. Gravel two blocks above a torch falls onto it, breaks, and drops as an item, the torch
// still there. A column of gravel over a gap comes down to the floor, each piece once the one below
// it has left. Concrete powder that falls into water lands as concrete. An anvil that falls on
// alice hurts her and lands where she stands.
final class FallingBlocksFixture extends Fixture {
    private static final BlockPos SAND_FROM = new BlockPos(4, 70, 4);
    private static final BlockPos SAND_TO = new BlockPos(4, 65, 4);
    private static final BlockPos GRAVEL_FROM = new BlockPos(8, 67, 4);
    private static final BlockPos TORCH = new BlockPos(8, 65, 4);
    // The gravel column, three high, with one air under it.
    private static final int COLUMN_X = 11;
    // Still water in a hole in the floor, which concrete powder falls into.
    private static final BlockPos POOL = new BlockPos(13, 64, 8);
    // Where alice stands, which an anvil falls on.
    private static final BlockPos ALICE = new BlockPos(6, 65, 8);
    private String phase = "waiting";
    private int readyJoin;
    private long started;
    private boolean sawFallingSand;

    FallingBlocksFixture(Recorder r) {
        super(r);
    }

    @Override void message(String text) {
        if (text.equals("setup")) phase = "falling";
        else client.fail("unexpected_falling_blocks_message_" + text);
    }

    @Override void tick(Minecraft game, int loaded, int missing) {
        if (game.player == null || game.level == null || r.terrainTick < 0) return;
        if (started == 0) started = System.nanoTime();
        if (System.nanoTime() - started > 120_000_000_000L) {
            client.fail("falling_blocks_timeout_" + phase + "_saw_falling_sand_" + sawFallingSand + "_sand_" + game.level.getBlockState(SAND_TO) + "_gravel_" + game.level.getBlockState(GRAVEL_FROM) + "_torch_" + game.level.getBlockState(TORCH) + "_column_down_" + columnDown(game) + "_pool_" + game.level.getBlockState(POOL) + "_alice_" + game.level.getBlockState(ALICE) + "_health_" + game.player.getHealth());
            return;
        }
        if (readyJoin != r.joins && game.level.hasChunkAt(SAND_FROM) && game.level.hasChunkAt(TORCH)) {
            readyJoin = r.joins;
            client.send("ready");
            return;
        }
        if (!phase.equals("falling")) return;
        for (var entity : game.level.entitiesForRendering())
            if (entity instanceof FallingBlockEntity falling && falling.getBlockState().is(Blocks.SAND)) sawFallingSand = true;
        boolean sandLanded = game.level.getBlockState(SAND_TO).is(Blocks.SAND) && game.level.getBlockState(SAND_FROM).isAir();
        boolean gravelBroke = game.level.getBlockState(GRAVEL_FROM).isAir() && game.level.getBlockState(TORCH).is(Blocks.TORCH) && gravelItem(game);
        boolean columnDown = columnDown(game);
        boolean hardened = BuiltInRegistries.BLOCK.getKey(game.level.getBlockState(POOL).getBlock()).getPath().equals("white_concrete");
        boolean anvilHurt = game.level.getBlockState(ALICE).is(BlockTags.ANVIL) && game.player.getHealth() < game.player.getMaxHealth();
        if (!sawFallingSand || !sandLanded || !gravelBroke || !columnDown || !hardened || !anvilHurt) return;
        if (!client.screenshot("sand_landed_gravel_broke").done()) return;
        client.pass("sand_fell_and_landed_gravel_broke_on_torch_column_came_down_powder_hardened_anvil_hurt");
        phase = "done";
    }

    private static boolean columnDown(Minecraft game) {
        for (int y = 65; y <= 67; y++) if (!game.level.getBlockState(new BlockPos(COLUMN_X, y, 4)).is(Blocks.GRAVEL)) return false;
        return game.level.getBlockState(new BlockPos(COLUMN_X, 68, 4)).isAir();
    }

    private static boolean gravelItem(Minecraft game) {
        for (var entity : game.level.entitiesForRendering()) if (entity instanceof ItemEntity item && item.getItem().is(Items.GRAVEL)) return true;
        return false;
    }
}
