package lr;

import java.io.PrintStream;
import java.lang.reflect.Field;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.concurrent.atomic.AtomicLong;
import net.minecraft.core.BlockPos;
import net.minecraft.server.MinecraftServer;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.world.entity.EntityTypes;
import net.minecraft.world.entity.item.PrimedTnt;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.block.Blocks;

/**
 * The scene bench/tick --tnt-water or --tnt-chain runs, with --tnt-trace, run in vanilla: at the
 * start of each overworld tick, the commands that tick takes, then every primed TNT and the level's
 * random as the tick before left them, the same lines the bench prints.
 */
public final class Trace {
    static final boolean water = "water".equals(System.getProperty("lr.load"));
    static final boolean fire = "fire".equals(System.getProperty("lr.load"));
    static final int count = Integer.getInteger("lr.count");
    static final long seed = Long.getLong("lr.seed", 1);
    static final int ticks = Integer.getInteger("lr.ticks");
    /** Ticks to let the forced chunks load before the scene starts. */
    static final int settle = 100;
    static int tick = 0;
    static PrintStream out;
    static int[] low;
    static int[] size;
    static int side;

    public static void tick(Object object) {
        ServerLevel level = (ServerLevel) object;
        if (level.dimension() != Level.OVERWORLD) return;
        try {
            step(level);
        } catch (Throwable failure) {
            failure.printStackTrace();
            System.exit(3);
        }
    }

    static void command(MinecraftServer server, String line) {
        server.getCommands().performPrefixedCommand(server.createCommandSourceStack(), line);
    }

    static void step(ServerLevel level) throws Exception {
        MinecraftServer server = level.getServer();
        int scene = tick - settle;
        tick += 1;
        if (scene == -settle) {
            out = new PrintStream(System.getProperty("lr.out"));
            layout();
            for (String rule : new String[] { "random_tick_speed 0", "fire_spread_radius_around_player -1", "advance_weather false", "advance_time false", "spawn_mobs false", "spawn_patrols false", "spawn_phantoms false", "spawn_wandering_traders false" }) command(server, "gamerule " + rule);
            command(server, "forceload add " + (low[0] - 32) + " " + (low[2] - 32) + " " + (low[0] + size[0] + 32) + " " + (low[2] + size[2] + 32));
            return;
        }
        if (scene < 0) return;
        if (scene > 0) {
            if (fire) FireTrace.trace(level, out, scene - 1, state(level));
            else trace(level, scene - 1);
        }
        if (scene == ticks) {
            out.close();
            server.halt(false);
            return;
        }
        if (scene == 0) {
            level.getRandom().setSeed(seed);
            if (fire) {
                FireTrace.build(server);
                return;
            }
            int[] high = { low[0] + size[0] - 1, low[1] + size[1] - 1, low[2] + size[2] - 1 };
            fill(server, low[0] - 1, low[1] - 1, low[2] - 1, high[0] + 1, high[1] + 1, high[2] + 1, "minecraft:obsidian");
            fill(server, low[0], low[1], low[2], high[0], high[1], high[2], water ? "minecraft:water" : "minecraft:air");
        }
        if (!fire && scene % (water ? 20 : 200) == 0) feed(server);
    }

    static void fill(MinecraftServer server, int x0, int y0, int z0, int x1, int y1, int z1, String block) {
        command(server, "fill " + x0 + " " + y0 + " " + z0 + " " + x1 + " " + y1 + " " + z1 + " " + block);
    }

    /** bench/tick's TntBox.of. */
    static void layout() {
        if (fire) {
            low = FireTrace.low;
            size = new int[] { 16, 6, 16 };
            return;
        }
        if (water) {
            low = new int[] { 17, 66, 0 };
            size = new int[] { 16, 4, 16 };
            return;
        }
        side = 1;
        while (side * side * side < count) side += 1;
        int layers = (count + side * side - 1) / (side * side);
        int width = side + 4;
        low = new int[] { 17, 66, 8 - Math.floorDiv(width, 2) };
        size = new int[] { width, layers + 4, width };
    }

    static String number(double value) {
        return new java.math.BigDecimal(value).toPlainString();
    }

    /** bench/tick's TntBox.feed. */
    static void feed(MinecraftServer server) {
        if (water) {
            for (int index = 0; index < count; index++) {
                int cell = index % 256;
                int layer = index / 256;
                command(server, "summon minecraft:tnt " + number(low[0] + cell % 16 + 0.5) + " " + number(low[1] + 1 + layer % 3) + " " + number(low[2] + cell / 16 + 0.5));
            }
            return;
        }
        int[] cube = { low[0] + 2, low[1] + 2, low[2] + 2 };
        int area = side * side;
        int whole = count / area;
        int rows = count % area / side;
        int rest = count % area % side;
        int far = side - 1;
        if (whole > 0) fill(server, cube[0], cube[1], cube[2], cube[0] + far, cube[1] + whole - 1, cube[2] + far, "minecraft:tnt");
        if (rows > 0) fill(server, cube[0], cube[1] + whole, cube[2], cube[0] + far, cube[1] + whole, cube[2] + rows - 1, "minecraft:tnt");
        if (rest > 0) fill(server, cube[0], cube[1] + whole, cube[2] + rows, cube[0] + rest - 1, cube[1] + whole, cube[2] + rows, "minecraft:tnt");
        command(server, "summon minecraft:tnt " + number(cube[0] + Math.floorDiv(side, 2) + 0.5) + " " + (cube[1] + Math.floorDiv(Math.max(whole, 1) - 1, 2)) + " " + number(cube[2] + Math.floorDiv(side, 2) + 0.5));
    }

    static long state(ServerLevel level) throws Exception {
        Object random = level.getRandom();
        Field field = random.getClass().getDeclaredField("seed");
        field.setAccessible(true);
        return ((AtomicLong) field.get(random)).get();
    }

    static String bits(double value) {
        return Long.toHexString(Double.doubleToRawLongBits(value));
    }

    static void trace(ServerLevel level, int scene) throws Exception {
        long hash = 0xcbf29ce484222325L;
        BlockPos.MutableBlockPos at = new BlockPos.MutableBlockPos();
        for (int y = low[1]; y < low[1] + size[1]; y++)
            for (int z = low[2]; z < low[2] + size[2]; z++)
                for (int x = low[0]; x < low[0] + size[0]; x++) {
                    hash ^= level.getBlockState(at.set(x, y, z)).is(Blocks.TNT) ? 1 : 0;
                    hash *= 0x100000001b3L;
                }
        List<PrimedTnt> primed = new ArrayList<>(level.getEntities(EntityTypes.TNT, entity -> true));
        primed.sort(Comparator.comparingInt(PrimedTnt::getId));
        out.println("trace tick=" + scene + " random=" + Long.toHexString(state(level)) + " tnt=" + primed.size() + " blocks=" + Long.toHexString(hash));
        for (PrimedTnt entity : primed) {
            out.println(" " + bits(entity.getX()) + " " + bits(entity.getY()) + " " + bits(entity.getZ()) + " " + bits(entity.getDeltaMovement().x) + " " + bits(entity.getDeltaMovement().y) + " " + bits(entity.getDeltaMovement().z) + " " + entity.getFuse());
        }
    }
}
