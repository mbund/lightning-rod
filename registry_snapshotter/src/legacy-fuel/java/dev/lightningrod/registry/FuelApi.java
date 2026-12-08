package dev.lightningrod.registry;

import net.minecraft.core.RegistryAccess;
import net.minecraft.world.item.Item;
import net.minecraft.world.item.ItemStack;

final class FuelApi {
    static void burnTimes(RegistryAccess lookup, net.minecraft.world.flag.FeatureFlagSet flags) { net.minecraft.world.level.block.entity.FuelValues.vanillaBurnTimes(lookup, flags); }
    static ItemStack remainder(Item item) { return item.getCraftingRemainder(); }
}
