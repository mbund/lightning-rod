package dev.lightningrod.e2e;

import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.chunk.CompiledSectionMesh;
import net.minecraft.util.Util;
import dev.lightningrod.e2e.mixin.LevelRendererAccessor;

final class TerrainApi {
    static boolean ready(Minecraft game) {
        var sections = ((LevelRendererAccessor)game.levelRenderer).lightningRod$visibleSections();
        if (sections.isEmpty()) return false;
        long now = Util.getMillis();
        // 26.3 passes the fade time from the options where 26.2 kept it on each section.
        long fade = Util.toMillis(game.options.chunkSectionFadeInTime().get());
        for (var section : sections) {
            if (!Terrain.renderable(game, section.getBoundingBox())) continue;
            if (section.getSectionMesh() == CompiledSectionMesh.UNCOMPILED || section.getVisibility(now, fade) < 1) return false;
        }
        return true;
    }
}
