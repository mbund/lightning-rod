package dev.lightningrod.e2e;

import dev.lightningrod.e2e.mixin.MouseHandlerAccessor;
import net.minecraft.client.Minecraft;
import org.lwjgl.sdl.SDLEvents;
import org.lwjgl.sdl.SDLVideo;
import org.lwjgl.sdl.SDL_Event;
import org.lwjgl.system.MemoryStack;

/// The cursor and focus as the window callbacks drive them: 26.3 on, where the window is SDL's.
public final class MouseApi {
    private MouseApi() {}

    /// Focuses the window and grabs the mouse, which needs the window active. Xvfb has no window
    /// manager to grant the focus SDL_RaiseWindow asks for, so this posts the focus event one would
    /// cause. The window reads it on its next poll, and a later call grabs.
    public static void grab(Minecraft game) {
        if (game.isWindowActive()) {
            game.mouseHandler.grabMouse();
            return;
        }
        try (var stack = MemoryStack.stackPush()) {
            var event = SDL_Event.calloc(stack);
            event.window().type(SDLEvents.SDL_EVENT_WINDOW_FOCUS_GAINED).windowID(SDLVideo.SDL_GetWindowID(game.getWindow().handle()));
            SDLEvents.SDL_PushEvent(event);
        }
    }

    /// Puts the cursor over a point of the open screen, scaled back as MouseHandler.getScaledXPos does.
    /// The callback's raw deltas only turn a grabbed camera, and fixtures hover open screens.
    public static void hover(Minecraft game, double x, double y) {
        var screen = GuiApi.screen(game);
        var window = game.getWindow();
        ((MouseHandlerAccessor)game.mouseHandler).lightningRod$move(window.handle(), x * window.getScreenWidth() / screen.width, y * window.getScreenHeight() / screen.height, 0, 0);
    }
}
