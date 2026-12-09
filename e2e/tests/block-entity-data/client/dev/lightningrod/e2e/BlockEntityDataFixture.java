package dev.lightningrod.e2e;

import java.lang.reflect.Field;
import java.util.List;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.screens.inventory.AbstractSignEditScreen;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.network.chat.Component;
import net.minecraft.network.protocol.game.ServerboundMovePlayerPacket;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.item.DyeColor;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.item.Items;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.entity.CampfireBlockEntity;
import net.minecraft.world.level.block.entity.SignBlockEntity;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;

// Alice places a sign, writes on it in the editor the server opens, dyes it, and puts beef on a
// campfire. Bob, on another release when mixed, sees each from the block entity data he is sent.
final class BlockEntityDataFixture extends Fixture {
    private static final BlockPos SIGN = new BlockPos(4, 65, 2);
    private static final BlockPos CAMPFIRE = new BlockPos(6, 65, 2);
    private static final String[] LINES = { "Hello", "from", "alice", "" };
    private final boolean alice;
    private String phase = "waiting";
    private int readyJoin;
    private long started;

    BlockEntityDataFixture(Recorder r) {
        super(r);
        alice = r.peer.equals("alice");
    }

    @Override boolean prepare(Minecraft game) {
        game.getTutorial().setStep(net.minecraft.client.tutorial.TutorialSteps.NONE);
        return true;
    }

    @Override void message(String text) {
        switch (text) {
            case "setup" -> { if (alice) phase = "place_sign"; }
            case "check_sign" -> { if (!alice) phase = "check_sign"; }
            case "dye" -> { if (alice) phase = "dye"; }
            case "check_dye" -> { if (!alice) phase = "check_dye"; }
            case "campfire" -> { if (alice) phase = "place_campfire"; }
            case "check_campfire" -> { if (!alice) phase = "check_campfire"; }
            case "complete" -> client.pass("sign_text_dye_and_campfire_food_seen_by_another_client");
            default -> client.fail("unexpected_block_entity_message_" + text);
        }
    }

    @Override void tick(Minecraft game, int loaded, int missing) {
        if (game.player == null || game.level == null || r.terrainTick < 0) return;
        if (started == 0) started = System.nanoTime();
        if (System.nanoTime() - started > 120_000_000_000L) {
            client.fail("block_entity_data_timeout_" + phase);
            return;
        }
        if (readyJoin != r.joins && game.level.hasChunkAt(SIGN) && game.level.hasChunkAt(CAMPFIRE)) {
            readyJoin = r.joins;
            client.send("ready");
            return;
        }
        try {
            step(game);
        } catch (ReflectiveOperationException e) {
            client.fail("block_entity_reflection_" + e);
        }
    }

    private void step(Minecraft game) throws ReflectiveOperationException {
        switch (phase) {
            case "place_sign" -> {
                // A use before the level screen closes is dropped: wait for it to close.
                if (GuiApi.screen(game) != null) return;
                if (!game.player.getInventory().getItem(0).is(Items.OAK_SIGN) || !close(game.player.getZ(), 4.5, 0.01)) return;
                place(game, SIGN, 0, 180);
                phase = "edit";
            }
            case "edit" -> {
                // The editor the server opens on the front, written as if typed, then closed,
                // which sends the lines.
                if (!(GuiApi.screen(game) instanceof AbstractSignEditScreen screen)) return;
                Field field = AbstractSignEditScreen.class.getDeclaredField("messages");
                field.setAccessible(true);
                String[] messages = (String[]) field.get(screen);
                System.arraycopy(LINES, 0, messages, 0, LINES.length);
                screen.onClose();
                phase = "signed";
            }
            // Each waits for what it did to come back from the server, as alice is sent it too.
            case "signed" -> {
                if (GuiApi.screen(game) != null || !written(game)) return;
                client.send("signed");
                phase = "waiting";
            }
            case "check_sign" -> {
                if (!written(game)) return;
                client.send("sign_seen");
                phase = "waiting";
            }
            case "dye" -> {
                game.player.getInventory().setSelectedSlot(1);
                use(game, SIGN);
                phase = "dyed";
            }
            case "dyed" -> {
                if (!red(game)) return;
                client.send("dyed");
                phase = "waiting";
            }
            case "check_dye" -> {
                if (!red(game)) return;
                client.send("dye_seen");
                phase = "waiting";
            }
            case "place_campfire" -> {
                place(game, CAMPFIRE, 2, 180);
                phase = "feed";
            }
            case "feed" -> {
                if (!game.level.getBlockState(CAMPFIRE).is(Blocks.CAMPFIRE)) return;
                game.player.getInventory().setSelectedSlot(3);
                use(game, CAMPFIRE);
                phase = "fed";
            }
            case "fed" -> {
                if (!cooking(game)) return;
                client.send("fed");
                phase = "waiting";
            }
            case "check_campfire" -> {
                if (!cooking(game)) return;
                // Looking at both from beside alice.
                game.player.setYRot(150);
                game.player.setXRot(20);
                if (!client.screenshot("sign_dyed_campfire_fed").done()) return;
                client.send("campfire_seen");
                phase = "waiting";
            }
            default -> {}
        }
    }

    private static boolean written(Minecraft game) throws ReflectiveOperationException {
        if (!(game.level.getBlockEntity(SIGN) instanceof SignBlockEntity sign)) return false;
        Object front = front(sign);
        for (int line = 0; line < LINES.length; line++) if (!line(front, line).equals(LINES[line])) return false;
        return true;
    }

    private static boolean red(Minecraft game) throws ReflectiveOperationException {
        if (!(game.level.getBlockEntity(SIGN) instanceof SignBlockEntity sign)) return false;
        Object front = front(sign);
        return front.getClass().getMethod("getColor").invoke(front) == DyeColor.RED;
    }

    private static boolean cooking(Minecraft game) {
        if (!(game.level.getBlockEntity(CAMPFIRE) instanceof CampfireBlockEntity fire)) return false;
        for (ItemStack stack : fire.getItems()) if (stack.is(Items.BEEF)) return true;
        return false;
    }

    // SignBlockEntity.getFrontText, or getText(SignTextSlot.FRONT) from 26.3.
    private static Object front(SignBlockEntity sign) throws ReflectiveOperationException {
        try {
            return sign.getClass().getMethod("getFrontText").invoke(sign);
        } catch (NoSuchMethodException newer) {
            Class<?> slot = Class.forName("net.minecraft.world.level.block.entity.SignTextSlot");
            return sign.getClass().getMethod("getText", slot).invoke(sign, slot.getField("FRONT").get(null));
        }
    }

    // SignText.getMessage, or getMessages as a list from 26.3, unfiltered.
    private static String line(Object text, int index) throws ReflectiveOperationException {
        try {
            return ((Component) text.getClass().getMethod("getMessage", int.class, boolean.class).invoke(text, index, false)).getString();
        } catch (NoSuchMethodException newer) {
            return ((List<?>) text.getClass().getMethod("getMessages", boolean.class).invoke(text, false)).get(index) instanceof Component line ? line.getString() : "";
        }
    }

    private void place(Minecraft game, BlockPos position, int slot, float yaw) {
        game.player.getInventory().setSelectedSlot(slot);
        game.player.setYRot(yaw);
        game.getConnection().send(new ServerboundMovePlayerPacket.Rot(yaw, 0, true, false));
        game.gameMode.useItemOn(game.player, InteractionHand.MAIN_HAND,
            new BlockHitResult(Vec3.atBottomCenterOf(position), Direction.UP, position.below(), false));
    }

    private void use(Minecraft game, BlockPos position) {
        game.gameMode.useItemOn(game.player, InteractionHand.MAIN_HAND,
            new BlockHitResult(Vec3.atCenterOf(position), Direction.UP, position, false));
    }
}
