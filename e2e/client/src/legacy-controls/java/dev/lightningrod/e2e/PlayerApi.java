package dev.lightningrod.e2e;

import net.minecraft.client.Minecraft;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.entity.LivingEntity;

/// The local player's hands as fixtures drive them: before 26.3.
public final class PlayerApi {
    private PlayerApi() {}

    public static void swing(Minecraft game, InteractionHand hand) { game.player.swing(hand); }
    /// The drop key: one item, or the whole stack with `full`.
    public static void drop(Minecraft game, boolean full) { game.player.drop(full); }
    public static boolean swinging(LivingEntity entity) { return entity.swinging; }
}
