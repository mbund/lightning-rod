// Prints vanilla's local difficulty for random days, inhabited times and moons, for
// local_difficulty.zig: DifficultyInstance's effective difficulty and special multiplier, and the
// moon phase by day time. Run with the Mojang mapped 1.21.8 jar and its libraries:
//   java -cp <jar and libraries> DifficultyOracle.java difficulties.txt
import java.io.PrintWriter;
import java.util.Random;
import net.minecraft.world.Difficulty;
import net.minecraft.world.DifficultyInstance;

public final class DifficultyOracle {
    // DimensionType.MOON_BRIGHTNESS_PER_PHASE, as its static initializer fills it.
    private static final float[] MOON = { 1.0F, 0.75F, 0.5F, 0.25F, 0.0F, 0.25F, 0.5F, 0.75F };

    public static void main(String[] args) throws Exception {
        Random random = new Random(42);
        long[] edges = { 0L, 71999L, 72000L, 72001L, 1512000L, 1512001L, 3600000L, 3600001L, -24000L, -1L, Long.MAX_VALUE, Long.MIN_VALUE };
        try (PrintWriter out = new PrintWriter(args[0])) {
            for (int i = 0; i < 4000; i++) {
                Difficulty base = Difficulty.byId(random.nextInt(4));
                long day = i < edges.length ? edges[i] : random.nextInt(4) == 0 ? random.nextLong() : (long) random.nextInt(3_000_000) - 100_000;
                long inhabited = i < edges.length ? edges[edges.length - 1 - i] & Long.MAX_VALUE : random.nextInt(4) == 0 ? random.nextLong() & Long.MAX_VALUE : random.nextInt(5_000_000);
                int phase = (int) (day / 24000L % 8L + 8L) % 8;
                float moon = MOON[phase];
                DifficultyInstance instance = new DifficultyInstance(base, day, inhabited, moon);
                out.println(base.getId() + " " + day + " " + inhabited + " " + Float.floatToRawIntBits(moon) + " " + Float.floatToRawIntBits(instance.getEffectiveDifficulty()) + " " + Float.floatToRawIntBits(instance.getSpecialMultiplier()));
            }
        }
    }
}
