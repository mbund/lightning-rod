package dev.lightningrod.registry.protocol;

import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/// The packets of every protocol the game built, recorded as each builder finishes.
public final class Packets {
    /// A packet's name without the minecraft namespace and the codec vanilla writes it with.
    public record Packet(String name, Object codec) {}

    /// Phase and direction, as vanilla names them: "play" and "clientbound".
    public record Key(String phase, String flow) {}

    private static final Map<Key, List<Packet>> BUILT = new LinkedHashMap<>();

    private Packets() {}

    public static synchronized void built(String phase, String flow, List<?> entries) {
        var packets = new ArrayList<Packet>();
        try {
            for (Object entry : entries) {
                Method type = entry.getClass().getDeclaredMethod("type");
                Method serializer = entry.getClass().getDeclaredMethod("serializer");
                type.setAccessible(true);
                serializer.setAccessible(true);
                Object packetType = type.invoke(entry);
                Method id = packetType.getClass().getMethod("id");
                String name = id.invoke(packetType).toString();
                if (!name.startsWith("minecraft:")) throw new IllegalStateException("Packet outside the minecraft namespace: " + name);
                packets.add(new Packet(name.substring("minecraft:".length()), serializer.invoke(entry)));
            }
        } catch (ReflectiveOperationException error) {
            throw new IllegalStateException("Cannot read the packets of " + phase + " " + flow, error);
        }
        var key = new Key(phase, flow);
        var previous = BUILT.putIfAbsent(key, packets);
        if (previous != null && !samePackets(previous, packets)) throw new IllegalStateException("Two different builds of " + key);
    }

    private static boolean samePackets(List<Packet> a, List<Packet> b) {
        if (a.size() != b.size()) return false;
        for (int i = 0; i < a.size(); i++) if (!a.get(i).name().equals(b.get(i).name()) || a.get(i).codec() != b.get(i).codec()) return false;
        return true;
    }

    public static synchronized Map<Key, List<Packet>> all() { return new LinkedHashMap<>(BUILT); }
}
