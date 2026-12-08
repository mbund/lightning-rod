package dev.lightningrod.registry;

import net.minecraft.core.LayeredRegistryAccess;
import net.minecraft.core.RegistryAccess;
import net.minecraft.network.FriendlyByteBuf;
import net.minecraft.resources.RegistryDataLoader;
import net.minecraft.server.RegistryLayer;
import net.minecraft.server.packs.PackResources;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.tags.TagNetworkSerialization;

final class RegistryLoader {
    static PackResources vanilla() { return ServerPacksSource.createVanillaPackSource(); }
    static LayeredRegistryAccess<RegistryLayer> load(MultiPackResourceManager resources, RegistryAccess.Frozen builtin) {
        var worldgen = RegistryDataLoader.load(resources, builtin.listRegistries().toList(), RegistryDataLoader.WORLDGEN_REGISTRIES);
        return RegistryLayer.createRegistryAccess().replaceFrom(RegistryLayer.WORLDGEN, worldgen);
    }
    /// Components are fixed when items register before 26.1.
    static void bind(RegistryAccess lookup) {}
    static void write(TagNetworkSerialization.NetworkPayload payload, FriendlyByteBuf buffer) { payload.write(buffer); }
}
