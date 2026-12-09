package dev.lightningrod.registry.mixin;

import net.minecraft.world.level.block.FireBlock;
import net.minecraft.world.level.block.state.BlockState;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Invoker;

/// Fire's own odds for a state, which are zero for waterlogged states, as fire reads them.
@Mixin(FireBlock.class)
public interface FireOdds {
    @Invoker("getIgniteOdds")
    int lightningRod$igniteOdds(BlockState state);

    @Invoker("getBurnOdds")
    int lightningRod$burnOdds(BlockState state);
}
