package lr;

import java.io.PrintStream;
import net.minecraft.core.BlockPos;
import net.minecraft.server.MinecraftServer;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.FireBlock;
import net.minecraft.world.level.block.state.BlockState;

/** bench/tick --fire-trace's room in vanilla: the same cells, lit the same way, traced alike. */
final class FireTrace {
    static final int[] low = { 17, 66, 0 };
    static final int cells = 16 * 6 * 16;
    static final int[] codes = new int[cells];

    static void command(MinecraftServer server, String line) {
        server.getCommands().performPrefixedCommand(server.createCommandSourceStack(), line);
    }

    static void fill(MinecraftServer server, int x0, int y0, int z0, int x1, int y1, int z1, String block) {
        command(server, "fill " + x0 + " " + y0 + " " + z0 + " " + x1 + " " + y1 + " " + z1 + " " + block);
    }

    static void build(MinecraftServer server) {
        int[] high = { low[0] + 15, low[1] + 5, low[2] + 15 };
        fill(server, low[0] - 1, low[1] - 1, low[2] - 1, high[0] + 1, high[1] + 1, high[2] + 1, "minecraft:obsidian");
        fill(server, low[0], low[1], low[2], high[0], high[1], high[2], "minecraft:air");
        fill(server, low[0], low[1], low[2], low[0] + 15, low[1], low[2] + 15, "minecraft:oak_planks");
        for (int x = 2; x < 16; x += 4) for (int z = 2; z < 16; z += 4) fill(server, low[0] + x, low[1] + 1, low[2] + z, low[0] + x, low[1] + 3, low[2] + z, "minecraft:white_wool");
        command(server, "setblock 25 67 8 minecraft:fire");
    }

    static int code(BlockState state) {
        if (state.is(Blocks.AIR)) return 0;
        if (!state.is(Blocks.FIRE)) return 1;
        return 2 + state.getValue(FireBlock.AGE) * 32 + (state.getValue(FireBlock.NORTH) ? 1 : 0) + (state.getValue(FireBlock.EAST) ? 2 : 0)
            + (state.getValue(FireBlock.SOUTH) ? 4 : 0) + (state.getValue(FireBlock.WEST) ? 8 : 0) + (state.getValue(FireBlock.UP) ? 16 : 0);
    }

    static void trace(ServerLevel level, PrintStream out, int scene, long random) {
        BlockPos.MutableBlockPos at = new BlockPos.MutableBlockPos();
        int fires = 0;
        StringBuilder changed = new StringBuilder();
        for (int index = 0; index < cells; index++) {
            int x = low[0] + index % 16, y = low[1] + index / 256, z = low[2] + index / 16 % 16;
            int now = code(level.getBlockState(at.set(x, y, z)));
            if (now >= 2) fires += 1;
            if (now == codes[index]) continue;
            codes[index] = now;
            changed.append(' ').append(x).append(' ').append(y).append(' ').append(z).append(' ').append(now).append('\n');
        }
        out.print("trace tick=" + scene + " random=" + Long.toHexString(random) + " fires=" + fires + "\n" + changed);
    }
}
