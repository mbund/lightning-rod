package dev.lightningrod.registry;

import net.minecraft.util.valueproviders.IntProvider;

final class PhysicsApi {
    // Gone in 26.3: the physics snapshot is only for releases that have it.
    private static java.lang.reflect.Method blocksMotion;
    static boolean blocksMotion(net.minecraft.world.level.block.state.BlockState state) {
        try {
            if (blocksMotion == null) blocksMotion = net.minecraft.world.level.block.state.BlockBehaviour.BlockStateBase.class.getMethod("blocksMotion");
            return (boolean) blocksMotion.invoke(state);
        } catch (ReflectiveOperationException failed) {
            throw new IllegalStateException("No blocksMotion on this release", failed);
        }
    }
    static int minimum(IntProvider provider) { return provider.minInclusive(); }
    static int maximum(IntProvider provider) { return provider.maxInclusive(); }
    // Since 26.1 a holder set, which every vanilla item fills from a tag.
    static String resistedTag(net.minecraft.world.item.component.DamageResistant resistant) {
        return resistant.types().unwrapKey().orElseThrow(() -> new IllegalStateException("Damage resistance without a tag")).location().toString();
    }
    static String bypassedTag(net.minecraft.world.item.component.BlocksAttacks blocks) {
        return blocks.bypassedBy().flatMap(set -> set.unwrapKey()).map(tag -> tag.location().toString()).orElse("");
    }
    // Renamed in 26.2, so found by either name.
    static boolean instantaneous(net.minecraft.world.effect.MobEffect effect) {
        for (String name : new String[] { "isInstantaneous", "isInstantenous" }) {
            try { return (boolean) net.minecraft.world.effect.MobEffect.class.getMethod(name).invoke(effect); }
            catch (NoSuchMethodException missing) { continue; }
            catch (ReflectiveOperationException failed) { throw new IllegalStateException(failed); }
        }
        throw new IllegalStateException("No instantaneous flag on MobEffect");
    }
    // Since 26.1 a template, which for vanilla items is one plain item.
    static net.minecraft.world.item.Item remainderItem(net.minecraft.world.item.component.UseRemainder remainder) {
        var template = remainder.convertInto();
        if (template.count() != 1 || !template.components().isEmpty()) throw new IllegalStateException("Unsupported use remainder");
        return template.item().value();
    }
}
