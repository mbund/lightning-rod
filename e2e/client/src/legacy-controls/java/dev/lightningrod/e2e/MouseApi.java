package dev.lightningrod.e2e;

import dev.lightningrod.e2e.mixin.MouseHandlerAccessor;
import net.minecraft.client.Minecraft;
import org.lwjgl.glfw.GLFW;

/// The cursor and focus as the window callbacks drive them: before 26.3.
public final class MouseApi {
    private MouseApi() {}

    /// Focuses the window and grabs the mouse, which needs the window active.
    public static void grab(Minecraft game) {
        GLFW.glfwFocusWindow(ClientApi.window(game));
        game.mouseHandler.grabMouse();
    }

    /// Puts the cursor over a point of the open screen.
    public static void hover(Minecraft game, double x, double y) {
        var screen = GuiApi.screen(game);
        int[] width = new int[1], height = new int[1];
        GLFW.glfwGetWindowSize(ClientApi.window(game), width, height);
        ((MouseHandlerAccessor)game.mouseHandler).lightningRod$move(ClientApi.window(game), x * width[0] / screen.width, y * height[0] / screen.height);
    }
}
