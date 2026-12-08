package dev.lightningrod.e2e;

import it.unimi.dsi.fastutil.ints.IntList;
import net.minecraft.network.protocol.game.ClientboundLevelChunkWithLightPacket;
import net.minecraft.network.protocol.game.ClientboundLightUpdatePacketData;
import net.minecraft.network.protocol.game.ClientboundRemoveEntitiesPacket;
import net.minecraft.network.protocol.game.ServerboundUseItemOnPacket;
import net.minecraft.world.phys.BlockHitResult;

/// Packet accessors the recorder reads: 26.3 on, where these packets are records.
public final class PacketApi {
    private PacketApi() {}

    public static ClientboundLightUpdatePacketData light(ClientboundLevelChunkWithLightPacket packet) { return packet.lightData(); }
    public static int chunkX(ClientboundLevelChunkWithLightPacket packet) { return packet.x(); }
    public static int chunkZ(ClientboundLevelChunkWithLightPacket packet) { return packet.z(); }
    public static int skySections(ClientboundLightUpdatePacketData light) { return light.skyYMask().cardinality(); }
    public static int blockSections(ClientboundLightUpdatePacketData light) { return light.blockYMask().cardinality(); }
    public static int skyUpdates(ClientboundLightUpdatePacketData light) { return light.skyUpdates().size(); }
    public static int blockUpdates(ClientboundLightUpdatePacketData light) { return light.blockUpdates().size(); }
    public static IntList removedIds(ClientboundRemoveEntitiesPacket packet) { return packet.entityIds(); }
    public static BlockHitResult useTarget(ServerboundUseItemOnPacket packet) { return packet.hitResult(); }
    public static int useSequence(ServerboundUseItemOnPacket packet) { return packet.sequence(); }
}
