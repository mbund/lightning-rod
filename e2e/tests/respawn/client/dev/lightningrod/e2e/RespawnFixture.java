package dev.lightningrod.e2e;

import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.screens.DeathScreen;

final class RespawnFixture extends Fixture {
    private net.minecraft.client.player.LocalPlayer deadPlayer;
    private boolean held;

    RespawnFixture(Recorder r) { super(r); }

    @Override public void tick(Minecraft game, int loaded, int missing) {
        if (deadPlayer == null && game.player.getHealth() > 0 && !game.player.getInventory().isEmpty()) held = true;
        if (deadPlayer == null && game.player.getHealth() == 0) {
            // The death screen, the fall told to everyone, and the stone thrown out of the inventory.
            if (!held || !(GuiApi.screen(game) instanceof DeathScreen)) return;
            if (!r.receivedChat.contains(r.peer + " fell from a high place")) return;
            if (!game.player.getInventory().isEmpty()) return;
            if (!client.screenshot("before_respawn").done()) return;
            deadPlayer = game.player;
            game.player.respawn();
            GuiApi.screen(game, null);
        } else if (deadPlayer != null && game.player != deadPlayer && game.player.getHealth() == 20
            && game.player.getFoodData().getFoodLevel() == 20 && game.player.getLastDeathLocation().isPresent()
            && game.player.onGround() && loaded >= 9 && close(game.player.getY(), 65, 0.01)) {
            if (!client.screenshot("after_respawn").done()) return;
            client.pass("respawn_restored_player_and_terrain");
        }
    }
}
