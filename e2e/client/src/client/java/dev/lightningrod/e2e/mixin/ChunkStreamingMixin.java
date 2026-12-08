package dev.lightningrod.e2e.mixin;

import dev.lightningrod.e2e.PacketApi;
import dev.lightningrod.e2e.Recorder;
import net.minecraft.client.multiplayer.ClientPacketListener;
import net.minecraft.network.protocol.game.ClientboundAddEntityPacket;
import net.minecraft.network.protocol.game.ClientboundChunkBatchFinishedPacket;
import net.minecraft.network.protocol.game.ClientboundChunkBatchStartPacket;
import net.minecraft.network.protocol.game.ClientboundGameEventPacket;
import net.minecraft.network.protocol.game.ClientboundLevelChunkWithLightPacket;
import net.minecraft.network.protocol.game.ClientboundLoginPacket;
import net.minecraft.network.protocol.game.ClientboundSetChunkCacheCenterPacket;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(ClientPacketListener.class)
abstract class ChunkStreamingMixin {
    @Inject(method = "handleParticleEvent", at = @At("TAIL"))
    private void particles(net.minecraft.network.protocol.game.ClientboundLevelParticlesPacket packet, CallbackInfo info) {
        Recorder.instance().particles(packet);
    }

    @Inject(method = "handleSystemChat", at = @At("TAIL"))
    private void overlay(net.minecraft.network.protocol.game.ClientboundSystemChatPacket packet, CallbackInfo info) {
        if (packet.overlay()) Recorder.instance().overlay(packet.content().getString());
    }

    @Inject(method = "handleMovePlayer", at = @At("TAIL"))
    private void positioned(net.minecraft.network.protocol.game.ClientboundPlayerPositionPacket packet, CallbackInfo info) {
        Recorder.instance().positioned();
    }

    @Inject(method = "handleSetChunkCacheCenter", at = @At("TAIL"))
    private void viewCenter(ClientboundSetChunkCacheCenterPacket packet, CallbackInfo info) {
        Recorder.instance().viewCenter(packet.getX(), packet.getZ());
    }

    @Inject(method = "handleAddEntity", at = @At("RETURN"))
    private void entitySpawned(ClientboundAddEntityPacket packet, CallbackInfo info) {
        Recorder.instance().entitySpawned(packet);
    }

    @Inject(method = "handleContainerContent", at = @At("TAIL"))
    private void inventory(net.minecraft.network.protocol.game.ClientboundContainerSetContentPacket packet, CallbackInfo info) {
        Recorder.instance().inventorySynced(packet.containerId());
    }

    @Inject(method = "handleBlockDestruction", at = @At("TAIL"))
    private void breaking(net.minecraft.network.protocol.game.ClientboundBlockDestructionPacket packet, CallbackInfo info) {
        Recorder.instance().blockBreaking(packet.getPos(), packet.getProgress());
    }

    @Inject(method = "handleLogin", at = @At("TAIL"))
    private void gameJoin(ClientboundLoginPacket packet, CallbackInfo info) {
        Recorder.instance().gameJoin();
    }

    @Inject(method = "handleGameEvent", at = @At("TAIL"))
    private void gameStateChange(ClientboundGameEventPacket packet, CallbackInfo info) {
        Recorder.instance().gameStateChange(((GameStateChangeReasonAccessor) (Object) packet.getEvent()).lightningRod$id(), packet.getParam());
    }

    // HEAD runs both when scheduling and when handling the packet on the client thread.
    // TAIL counts only successfully handled packets.
    @Inject(method = "handleLevelChunkWithLight", at = @At("TAIL"))
    private void chunkData(ClientboundLevelChunkWithLightPacket packet, CallbackInfo info) {
        var light = PacketApi.light(packet);
        Recorder.instance().chunkData(
            PacketApi.chunkX(packet), PacketApi.chunkZ(packet),
            PacketApi.skySections(light), PacketApi.blockSections(light),
            PacketApi.skyUpdates(light), PacketApi.blockUpdates(light)
        );
    }

    @Inject(method = "handleChunkBatchStart", at = @At("TAIL"))
    private void chunkBatchStart(ClientboundChunkBatchStartPacket packet, CallbackInfo info) {
        Recorder.instance().chunkBatchStart();
    }

    @Inject(method = "handleChunkBatchFinished", at = @At("TAIL"))
    private void chunkBatchFinished(ClientboundChunkBatchFinishedPacket packet, CallbackInfo info) {
        Recorder.instance().chunkBatchFinished(packet.batchSize());
    }
}
