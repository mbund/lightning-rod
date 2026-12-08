package dev.lightningrod.registry;

import net.minecraft.util.valueproviders.IntProvider;

final class PhysicsApi {
    static boolean blocksMotion(net.minecraft.world.level.block.state.BlockState state) { return state.blocksMotion(); }
    static int minimum(IntProvider provider) { return provider.getMinValue(); }
    static int maximum(IntProvider provider) { return provider.getMaxValue(); }
    // Releases before 26.1 name the tag directly.
    static String resistedTag(net.minecraft.world.item.component.DamageResistant resistant) { return resistant.types().location().toString(); }
    static String bypassedTag(net.minecraft.world.item.component.BlocksAttacks blocks) { return blocks.bypassedBy().map(tag -> tag.location().toString()).orElse(""); }
    // Releases before 26.1 keep a whole stack, which for vanilla items is one plain item.
    static boolean instantaneous(net.minecraft.world.effect.MobEffect effect) { return effect.isInstantenous(); }
    static net.minecraft.world.item.Item remainderItem(net.minecraft.world.item.component.UseRemainder remainder) {
        var stack = remainder.convertInto();
        if (stack.getCount() != 1 || !stack.getComponentsPatch().isEmpty()) throw new IllegalStateException("Unsupported use remainder");
        return stack.getItem();
    }
}
