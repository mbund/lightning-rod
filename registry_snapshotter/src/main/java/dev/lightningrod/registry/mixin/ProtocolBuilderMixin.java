package dev.lightningrod.registry.mixin;

import dev.lightningrod.registry.protocol.Packets;
import java.util.List;
import net.minecraft.network.ConnectionProtocol;
import net.minecraft.network.protocol.PacketFlow;
import net.minecraft.network.protocol.ProtocolInfoBuilder;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/// Every protocol the game builds, with its packets in id order, as the builder holds them.
@Mixin(ProtocolInfoBuilder.class)
abstract class ProtocolBuilderMixin {
    @Shadow @Final ConnectionProtocol protocol;
    @Shadow @Final PacketFlow flow;
    @Shadow @Final private List<?> codecs;

    @Inject(method = "buildUnbound()Lnet/minecraft/network/protocol/UnboundProtocol;", at = @At("HEAD"))
    private void contextual(CallbackInfoReturnable<?> callback) { Packets.built(protocol.id(), flow.id(), codecs); }

    @Inject(method = "buildUnbound(Ljava/lang/Object;)Lnet/minecraft/network/protocol/SimpleUnboundProtocol;", at = @At("HEAD"))
    private void simple(Object context, CallbackInfoReturnable<?> callback) { Packets.built(protocol.id(), flow.id(), codecs); }
}
