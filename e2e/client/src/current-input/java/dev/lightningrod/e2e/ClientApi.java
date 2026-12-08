package dev.lightningrod.e2e;

import com.mojang.authlib.GameProfile;
import com.mojang.blaze3d.platform.InputConstants;
import net.minecraft.client.input.MouseButtonEvent;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.client.input.MouseButtonInfo;

final class ClientApi {
    static long window(net.minecraft.client.Minecraft client) { return client.getWindow().handle(); }
    static String profileName(GameProfile profile) { return profile.name(); }

    // The left button is 0 under GLFW and 1 under SDL (26.3).
    static void click(Screen screen, double x, double y) {
        var click = new MouseButtonEvent(x, y, new MouseButtonInfo(InputConstants.MOUSE_BUTTON_LEFT, 0));
        screen.mouseClicked(click, false);
        screen.mouseReleased(click);
    }
}
