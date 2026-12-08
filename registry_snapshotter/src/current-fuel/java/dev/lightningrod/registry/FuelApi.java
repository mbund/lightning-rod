package dev.lightningrod.registry;

import net.minecraft.core.RegistryAccess;
import net.minecraft.world.item.Item;
import net.minecraft.world.item.ItemStack;

final class FuelApi {
    // FuelValues is gone in 26.3, where fuel is an item component: the fuel snapshot is only for releases that have it.
    static void burnTimes(RegistryAccess lookup, net.minecraft.world.flag.FeatureFlagSet flags) throws ReflectiveOperationException {
        Class.forName("net.minecraft.world.level.block.entity.FuelValues").getMethod("vanillaBurnTimes", net.minecraft.core.HolderLookup.Provider.class, net.minecraft.world.flag.FeatureFlagSet.class).invoke(null, lookup, flags);
    }
    static ItemStack remainder(Item item) {
        var remainder = item.getCraftingRemainder();
        return remainder == null ? ItemStack.EMPTY : remainder.create();
    }
}
