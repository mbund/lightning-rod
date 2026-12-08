package dev.lightningrod.registry;

import com.google.gson.stream.JsonWriter;
import java.io.BufferedWriter;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import net.minecraft.SharedConstants;
import net.minecraft.core.BlockPos;
import net.minecraft.core.component.DataComponents;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.world.item.Item;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.Property;
import net.minecraft.world.phys.AABB;

/// What the generated registry tables hold for one release: blocks with their states, hardness,
/// tools and collision, items with their stack sizes, and the protocol number. Every registry's
/// names come from the registry snapshot.
final class DataSnapshot {
    static void write(Path destination) throws Exception {
        Files.createDirectories(destination.toAbsolutePath().getParent());
        var temporary = destination.resolveSibling(destination.getFileName() + ".partial");
        var tools = new ArrayList<Item>();
        for (var item : BuiltInRegistries.ITEM) if (item.components().get(DataComponents.TOOL) != null) tools.add(item);
        var shapes = new LinkedHashMap<List<AABB>, Integer>();
        try (BufferedWriter file = Files.newBufferedWriter(temporary, StandardCharsets.UTF_8); var json = new JsonWriter(file)) {
            json.beginObject();
            json.name("name").value(versionName());
            json.name("protocol").value(SharedConstants.getProtocolVersion());
            json.name("blocks").beginArray();
            for (var block : BuiltInRegistries.BLOCK) block(json, block, tools, shapes);
            json.endArray();
            json.name("shapes").beginArray();
            for (var boxes : shapes.keySet()) {
                json.beginArray();
                for (var box : boxes) {
                    json.beginArray();
                    for (double value : new double[] { box.minX, box.minY, box.minZ, box.maxX, box.maxY, box.maxZ }) json.value(value);
                    json.endArray();
                }
                json.endArray();
            }
            json.endArray();
            json.name("items").beginArray();
            for (var item : BuiltInRegistries.ITEM) {
                json.beginObject();
                json.name("name").value(BuiltInRegistries.ITEM.getKey(item).toString());
                json.name("stack_size").value(item.components().getOrDefault(DataComponents.MAX_STACK_SIZE, 1));
                json.name("max_damage").value(item.components().getOrDefault(DataComponents.MAX_DAMAGE, 0));
                json.endObject();
            }
            json.endArray();
            json.endObject();
        }
        Files.move(temporary, destination, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
    }

    /// The release's name: `getName()` before 1.21.6, `name()` after.
    private static String versionName() throws ReflectiveOperationException {
        Object version = SharedConstants.getCurrentVersion();
        for (String method : new String[] { "name", "getName" }) {
            try {
                return (String) version.getClass().getMethod(method).invoke(version);
            } catch (NoSuchMethodException error) {
                // the other release's name
            }
        }
        throw new NoSuchMethodException("No version name on " + version.getClass());
    }

    private static void block(JsonWriter json, Block block, List<Item> tools, LinkedHashMap<List<AABB>, Integer> shapes) throws Exception {
        var states = block.getStateDefinition().getPossibleStates();
        var properties = List.copyOf(block.getStateDefinition().getProperties());
        int minimum = Block.getId(states.get(0));
        // The generated tables decode a state's offset with the first property most significant.
        for (int offset = 0; offset < states.size(); offset++) {
            var state = states.get(offset);
            if (Block.getId(state) != minimum + offset) throw new IllegalStateException("Sparse states for " + block);
            int stride = 1;
            for (int index = properties.size() - 1; index >= 0; index--) {
                var property = properties.get(index);
                var values = List.copyOf(property.getPossibleValues());
                if (values.indexOf(state.getValue(property)) != (offset / stride) % values.size())
                    throw new IllegalStateException("Unexpected state order for " + block);
                stride *= values.size();
            }
        }
        var initial = block.defaultBlockState();
        json.beginObject();
        json.name("name").value(BuiltInRegistries.BLOCK.getKey(block).toString());
        json.name("minimum").value(minimum);
        json.name("maximum").value(minimum + states.size() - 1);
        json.name("default").value(Block.getId(initial));
        json.name("properties").beginArray();
        for (var property : properties) {
            json.beginObject();
            json.name("name").value(property.getName());
            json.name("values").beginArray();
            for (var value : property.getPossibleValues()) json.value(valueName(property, value));
            json.endArray();
            json.endObject();
        }
        json.endArray();
        float hardness = initial.getDestroySpeed(EmptyBlockGetter.INSTANCE, BlockPos.ZERO);
        json.name("hardness").value(hardness);
        json.name("resistance").value(block.getExplosionResistance());
        // Air is never dug, and a negative hardness is a block nothing breaks.
        json.name("diggable").value(!initial.isAir() && hardness >= 0);
        json.name("occludes").value(initial.canOcclude());
        json.name("requires_tool").value(initial.requiresCorrectToolForDrops());
        // Player.getDestroySpeed: the held item's Tool speed, one without a tool, and whether the
        // tool is correct for the drops of a block that needs one.
        json.name("tools").beginArray();
        for (var item : tools) {
            var tool = item.components().get(DataComponents.TOOL);
            float speed = tool.getMiningSpeed(initial);
            boolean harvest = initial.requiresCorrectToolForDrops() && tool.isCorrectForDrops(initial);
            if (speed == 1.0f && !harvest) continue;
            json.beginArray();
            json.value(BuiltInRegistries.ITEM.getId(item));
            json.value(speed);
            json.value(harvest);
            json.endArray();
        }
        json.endArray();
        json.name("collision").beginArray();
        for (var state : states) json.value(shapes.computeIfAbsent(List.copyOf(state.getCollisionShape(EmptyBlockGetter.INSTANCE, BlockPos.ZERO).toAabbs()), key -> shapes.size()));
        json.endArray();
        json.endObject();
    }

    @SuppressWarnings({ "unchecked", "rawtypes" })
    private static String valueName(Property property, Object value) {
        return property.getName((Comparable) value);
    }
}
