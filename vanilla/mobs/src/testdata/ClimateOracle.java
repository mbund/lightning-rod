// Prints vanilla's biome noises at random places, for climate.zig: Biome's TEMPERATURE_NOISE,
// FROZEN_TEMPERATURE_NOISE and BIOME_INFO_NOISE, each a PerlinSimplexNoise seeded as Biome seeds
// it. Run with the Mojang mapped 1.21.8 jar and its libraries:
//   java -cp <jar and libraries> ClimateOracle.java climate_noise.txt
import com.google.common.collect.ImmutableList;
import java.io.PrintWriter;
import java.util.Random;
import net.minecraft.world.level.levelgen.LegacyRandomSource;
import net.minecraft.world.level.levelgen.WorldgenRandom;
import net.minecraft.world.level.levelgen.synth.PerlinSimplexNoise;

public final class ClimateOracle {
    public static void main(String[] args) throws Exception {
        PerlinSimplexNoise[] noises = {
            new PerlinSimplexNoise(new WorldgenRandom(new LegacyRandomSource(1234L)), ImmutableList.of(0)),
            new PerlinSimplexNoise(new WorldgenRandom(new LegacyRandomSource(3456L)), ImmutableList.of(-2, -1, 0)),
            new PerlinSimplexNoise(new WorldgenRandom(new LegacyRandomSource(2345L)), ImmutableList.of(0)),
        };
        Random random = new Random(42);
        try (PrintWriter out = new PrintWriter(args[0])) {
            for (int which = 0; which < 3; which++) {
                for (int i = 0; i < 1000; i++) {
                    double x = (random.nextDouble() - 0.5) * (i % 3 == 0 ? 60000.0 : 600.0);
                    double z = (random.nextDouble() - 0.5) * (i % 3 == 0 ? 60000.0 : 600.0);
                    double value = noises[which].getValue(x, z, false);
                    out.println(which + " " + Long.toUnsignedString(Double.doubleToRawLongBits(x)) + " " + Long.toUnsignedString(Double.doubleToRawLongBits(z)) + " " + Long.toUnsignedString(Double.doubleToRawLongBits(value)));
                }
            }
        }
    }
}
