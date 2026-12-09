package dev.lightningrod.e2e;

import net.minecraft.client.Minecraft;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.tags.BlockTags;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.Items;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.entity.CampfireBlockEntity;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.BlockStateProperties;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;

// Alice lights a candle and puts it out by hand, puts beef on a campfire, and lights the middle of
// a ring of wool with flint and steel. She passes once she has seen the fire spread, wool burn
// away and the campfire drop the beef cooked.
final class FireFixture extends Fixture {
    private static final BlockPos CANDLE = new BlockPos(5, 65, 5);
    private static final BlockPos CAMPFIRE = new BlockPos(3, 65, 3);
    private static final BlockPos LIT = new BlockPos(10, 65, 4);
    // The ring of wool round LIT, two high.
    private static final int[] RING_LOW = { 9, 65, 3 };
    private static final int[] RING_HIGH = { 11, 66, 5 };
    private String phase = "waiting";
    private int readyJoin;
    private long started;
    private boolean lit;
    private boolean spread;
    private boolean burned;

    FireFixture(Recorder r) {
        super(r);
    }

    @Override boolean prepare(Minecraft game) {
        game.getTutorial().setStep(net.minecraft.client.tutorial.TutorialSteps.NONE);
        return true;
    }

    @Override void message(String text) {
        if (text.equals("setup")) phase = "place_candle";
        else client.fail("unexpected_fire_message_" + text);
    }

    @Override void tick(Minecraft game, int loaded, int missing) {
        if (game.player == null || game.level == null || r.terrainTick < 0) return;
        if (started == 0) started = System.nanoTime();
        if (System.nanoTime() - started > 300_000_000_000L) {
            client.fail("fire_timeout_" + phase + "_lit_" + lit + "_spread_" + spread + "_burned_" + burned);
            return;
        }
        if (readyJoin != r.joins && game.level.hasChunkAt(LIT) && game.level.hasChunkAt(CAMPFIRE)) {
            readyJoin = r.joins;
            client.send("ready");
            return;
        }
        step(game);
    }

    private void step(Minecraft game) {
        BlockState candle = game.level.getBlockState(CANDLE);
        switch (phase) {
            case "place_candle" -> {
                // A use before the level screen closes is dropped: wait for it to close.
                if (GuiApi.screen(game) != null || !game.player.getInventory().getItem(1).is(Items.CANDLE)) return;
                use(game, 1, CANDLE.below());
                phase = "light_candle";
            }
            case "light_candle" -> {
                if (!candle.is(Blocks.CANDLE)) return;
                use(game, 0, CANDLE);
                phase = "put_out_candle";
            }
            case "put_out_candle" -> {
                if (!candle.getValue(BlockStateProperties.LIT)) return;
                use(game, 4, CANDLE);
                phase = "place_campfire";
            }
            case "place_campfire" -> {
                if (candle.getValue(BlockStateProperties.LIT)) return;
                use(game, 2, CAMPFIRE.below());
                phase = "feed";
            }
            case "feed" -> {
                if (!game.level.getBlockState(CAMPFIRE).is(Blocks.CAMPFIRE)) return;
                use(game, 3, CAMPFIRE);
                phase = "light";
            }
            case "light" -> {
                if (!cooking(game)) return;
                use(game, 0, LIT.below());
                phase = "burn";
            }
            case "burn" -> {
                watch(game);
                if (!lit || !spread || !burned || !cooked(game)) return;
                // Looking at what is left of the ring.
                game.player.setYRot(235);
                game.player.setXRot(20);
                if (!client.screenshot("fire_spread_beef_cooked").done()) return;
                client.pass("candle_lit_and_out_fire_spread_and_burned_campfire_cooked");
                phase = "done";
            }
            default -> {}
        }
    }

    // Fire where it was lit, fire anywhere else round the ring, and wool gone from the ring.
    private void watch(Minecraft game) {
        BlockPos.MutableBlockPos at = new BlockPos.MutableBlockPos();
        for (int x = RING_LOW[0] - 1; x <= RING_HIGH[0] + 1; x++)
            for (int y = RING_LOW[1]; y <= RING_HIGH[1] + 2; y++)
                for (int z = RING_LOW[2] - 1; z <= RING_HIGH[2] + 1; z++) {
                    BlockState state = game.level.getBlockState(at.set(x, y, z));
                    boolean fire = state.is(Blocks.FIRE);
                    if (fire && at.equals(LIT)) lit = true;
                    else if (fire) spread = true;
                    boolean ring = x >= RING_LOW[0] && x <= RING_HIGH[0] && y <= RING_HIGH[1] && z >= RING_LOW[2] && z <= RING_HIGH[2] && !(x == LIT.getX() && z == LIT.getZ());
                    if (ring && !state.is(BlockTags.WOOL)) burned = true;
                }
    }

    private boolean cooking(Minecraft game) {
        if (!(game.level.getBlockEntity(CAMPFIRE) instanceof CampfireBlockEntity fire)) return false;
        for (ItemStack stack : fire.getItems()) if (stack.is(Items.BEEF)) return true;
        return false;
    }

    private static boolean cooked(Minecraft game) {
        for (var entity : game.level.entitiesForRendering()) if (entity instanceof ItemEntity item && item.getItem().is(Items.COOKED_BEEF)) return true;
        return false;
    }

    // Uses what is in a hotbar slot on the top of a block, as a click there would.
    private void use(Minecraft game, int slot, BlockPos position) {
        game.player.getInventory().setSelectedSlot(slot);
        game.gameMode.useItemOn(game.player, InteractionHand.MAIN_HAND,
            new BlockHitResult(Vec3.atCenterOf(position).add(0, 0.5, 0), Direction.UP, position, false));
    }
}
