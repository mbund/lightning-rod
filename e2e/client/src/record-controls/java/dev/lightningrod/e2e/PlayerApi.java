package dev.lightningrod.e2e;

import net.minecraft.client.Minecraft;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.entity.LivingEntity;

/// The local player's hands as fixtures drive them: 26.3 on, where a swing takes the held item's
/// attack animation as Minecraft.startAttack passes it, and the drop key goes through the game mode.
public final class PlayerApi {
    private PlayerApi() {}

    public static void swing(Minecraft game, InteractionHand hand) { game.player.swing(hand, game.player.getItemInHand(hand).getAttackAnimation(), false); }
    /// The drop key: one item, or the whole stack with `full`.
    public static void drop(Minecraft game, boolean full) { game.gameMode.dropItem(game.player, full); }
    public static boolean swinging(LivingEntity entity) { return entity.isSwinging(); }
}
