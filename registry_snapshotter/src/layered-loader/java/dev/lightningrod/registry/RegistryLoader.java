package dev.lightningrod.registry;

import java.util.stream.Stream;
import net.minecraft.core.LayeredRegistryAccess;
import net.minecraft.core.RegistryAccess;
import net.minecraft.network.FriendlyByteBuf;
import net.minecraft.resources.RegistryDataLoader;
import net.minecraft.server.RegistryLayer;
import net.minecraft.server.packs.PackResources;
import net.minecraft.server.packs.repository.ServerPacksSource;
import net.minecraft.server.packs.resources.MultiPackResourceManager;
import net.minecraft.tags.TagNetworkSerialization;

/// Since 26.3 the world registries load first and the dimension registries load against them, as `WorldLoader` does.
final class RegistryLoader {
    static PackResources vanilla() { return ServerPacksSource.createVanillaPackSource().fullResources(); }
    static LayeredRegistryAccess<RegistryLayer> load(MultiPackResourceManager resources, RegistryAccess.Frozen builtin) {
        var world = RegistryDataLoader.load(resources, builtin.listRegistries().toList(), RegistryDataLoader.WORLD_REGISTRIES, Runnable::run).join();
        var lookups = Stream.concat(builtin.listRegistries(), world.listRegistries()).toList();
        var dimensions = RegistryDataLoader.load(resources, lookups, RegistryDataLoader.DIMENSION_REGISTRIES, Runnable::run).join();
        return RegistryLayer.createRegistryAccess().replaceFrom(RegistryLayer.WORLD, world, dimensions);
    }
    /// Items and other entries take their components from the loaded registries, as `ReloadableServerResources` gives them.
    static void bind(RegistryAccess lookup) {
        for (var components : net.minecraft.core.registries.BuiltInRegistries.DATA_COMPONENT_INITIALIZERS.build(lookup)) components.apply();
    }
    static void write(TagNetworkSerialization.NetworkPayload payload, FriendlyByteBuf buffer) { TagNetworkSerialization.NetworkPayload.STREAM_CODEC.encode(buffer, payload); }
}
