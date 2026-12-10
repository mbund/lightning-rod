package dev.lightningrod.e2e;

import net.minecraft.client.Minecraft;

/// A server without campfires or furnaces plays: the player joins, falls eight blocks onto the
/// flat world and takes the fall's damage.
final class IndependentPluginsFixture extends Fixture {

    IndependentPluginsFixture(Recorder r) { super(r); }

    public void tick(Minecraft game, int loaded, int missing) {
        if (r.terrainTick < 0 || !game.player.onGround() || game.player.getHealth() == 20) return;
        if (!close(game.player.getY(), 65, 0.01) || !close(game.player.getHealth(), 15, 0.01)) {
            client.fail("incorrect_fall_y_" + game.player.getY() + "_health_" + game.player.getHealth());
            return;
        }
        client.pass("joined_and_fell_without_campfires_or_furnaces");
    }

}
