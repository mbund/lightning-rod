package dev.lightningrod.e2e;

import it.unimi.dsi.fastutil.ints.IntList;
import net.minecraft.network.protocol.game.ClientboundLevelChunkWithLightPacket;
import net.minecraft.network.protocol.game.ClientboundLightUpdatePacketData;
import net.minecraft.network.protocol.game.ClientboundRemoveEntitiesPacket;
import net.minecraft.network.protocol.game.ServerboundUseItemOnPacket;
import net.minecraft.world.phys.BlockHitResult;

/// Packet accessors the recorder reads, before 26.3 made these packets records.
public final class PacketApi {
    private PacketApi() {}

    public static ClientboundLightUpdatePacketData light(ClientboundLevelChunkWithLightPacket packet) { return packet.getLightData(); }
    public static int chunkX(ClientboundLevelChunkWithLightPacket packet) { return packet.getX(); }
    public static int chunkZ(ClientboundLevelChunkWithLightPacket packet) { return packet.getZ(); }
    public static int skySections(ClientboundLightUpdatePacketData light) { return light.getSkyYMask().cardinality(); }
    public static int blockSections(ClientboundLightUpdatePacketData light) { return light.getBlockYMask().cardinality(); }
    public static int skyUpdates(ClientboundLightUpdatePacketData light) { return light.getSkyUpdates().size(); }
    public static int blockUpdates(ClientboundLightUpdatePacketData light) { return light.getBlockUpdates().size(); }
    public static IntList removedIds(ClientboundRemoveEntitiesPacket packet) { return packet.getEntityIds(); }
    public static BlockHitResult useTarget(ServerboundUseItemOnPacket packet) { return packet.getHitResult(); }
    public static int useSequence(ServerboundUseItemOnPacket packet) { return packet.getSequence(); }
}
