package dev.lightningrod.registry.protocol;

import java.io.IOException;
import java.io.PrintWriter;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.FieldInsnNode;
import org.objectweb.asm.tree.FieldNode;
import org.objectweb.asm.tree.MethodNode;

/// The packets of every protocol, described from the game's own encoders.
public final class ProtocolSnapshot implements Interpreter.Codecs {
    private static final List<String> HOLDERS = List.of(
        "net.minecraft.network.protocol.handshake.HandshakeProtocols",
        "net.minecraft.network.protocol.status.StatusProtocols",
        "net.minecraft.network.protocol.login.LoginProtocols",
        "net.minecraft.network.protocol.configuration.ConfigurationProtocols",
        "net.minecraft.network.protocol.game.GameProtocols");
    /// A custom payload as the game writes it: its channel, then the rest of the packet.
    private static final Wire CUSTOM_PAYLOAD = new Wire.Container(List.of(new Wire.Field("channel", new Wire.Text()), new Wire.Field("data", new Wire.Native("restBuffer"))));
    private static final Set<String> CODEC_TYPES = Set.of(
        "Lnet/minecraft/network/codec/StreamCodec;",
        "Lnet/minecraft/network/codec/StreamEncoder;");

    private final ClassLoader loader = ProtocolSnapshot.class.getClassLoader();
    private final Classes classes = new Classes(loader);
    private final Values values = new Values(loader);
    private final Map<Object, String> names = new IdentityHashMap<>();
    private final Map<Object, String[]> candidates = new IdentityHashMap<>();
    private final Set<String> indexed = new HashSet<>();
    private boolean complete;
    private final Map<Object, Interpreter.Named> resolved = new IdentityHashMap<>();
    private final Set<Object> active = java.util.Collections.newSetFromMap(new IdentityHashMap<>());
    final Map<String, String> failures = new LinkedHashMap<>();
    final Map<String, List<Event>> described = new LinkedHashMap<>();
    /// Element types named after their class by `Lower`, shared by every packet.
    final Map<String, Wire> hoisted = new java.util.TreeMap<>();

    private static final Map<String, String> PHASES = Map.of(
        "handshake", "handshaking", "status", "status", "login", "login", "configuration", "configuration", "play", "play");
    private static final Map<String, String> FLOWS = Map.of("clientbound", "toClient", "serverbound", "toServer");

    /// Writes the schema of every packet as protocol_codegen reads it, and with `trace` set, what each encoder was read to write.
    public static void write(Path output, Path trace, int protocol) throws IOException {
        var snapshot = new ProtocolSnapshot();
        for (String holder : HOLDERS) {
            try {
                Class.forName(holder, true, snapshot.loader);
            } catch (ClassNotFoundException error) {
                throw new IllegalStateException(error);
            }
            snapshot.index(holder.replace('.', '/'));
        }
        var errors = new ArrayList<String>();
        var traces = new LinkedHashMap<String, List<Event>>();
        var described = new LinkedHashMap<Packets.Key, LinkedHashMap<String, List<Event>>>();
        for (var entry : Packets.all().entrySet()) {
            var events = new LinkedHashMap<String, List<Event>>();
            for (var packet : entry.getValue()) {
                String where = entry.getKey().phase() + " " + entry.getKey().flow() + " " + packet.name();
                try {
                    var trace1 = new Interpreter(snapshot.classes, snapshot.values, snapshot).describe(packet.codec());
                    traces.put(where, trace1);
                    events.put(packet.name(), trace1);
                } catch (RuntimeException | StackOverflowError error) {
                    errors.add(where + ": " + chain(error));
                }
            }
            described.put(entry.getKey(), events);
        }
        for (var entry : snapshot.described.entrySet()) {
            traces.put("type " + entry.getKey(), entry.getValue());
            if (snapshot.failures.containsKey(entry.getKey())) errors.add("type " + entry.getKey() + ": " + snapshot.failures.get(entry.getKey()));
        }

        // Named types, lowered when first used: those that are one native are written in place.
        var types = new LinkedHashMap<String, Wire>();
        var lowering = new java.util.HashSet<String>();
        var inline = new java.util.function.Function<String, Wire>() {
            @Override public Wire apply(String name) {
                Wire wire = type(name);
                return wire instanceof Wire.Native || wire instanceof Wire.Text || wire instanceof Wire.Mapper ? wire : null;
            }

            Wire type(String name) {
                if (types.containsKey(name)) return types.get(name);
                var events = snapshot.described.get(name);
                if (events == null || !lowering.add(name)) return null;
                var lower = snapshot.lower(this);
                Wire wire = lower.value(events, new Expr.Root(), null, null);
                wire = lower.resolve(wire);
                lowering.remove(name);
                for (String error : lower.errors) errors.add("type " + name + ": " + error);
                types.put(name, wire);
                return wire;
            }
        };
        var packets = new LinkedHashMap<Packets.Key, LinkedHashMap<String, Wire>>();
        for (var entry : described.entrySet()) {
            var wires = new LinkedHashMap<String, Wire>();
            for (var packet : entry.getValue().entrySet()) {
                String where = entry.getKey().phase() + " " + entry.getKey().flow() + " " + packet.getKey();
                try {
                    var lower = snapshot.lower(inline);
                    Wire wire = lower.packet(packet.getValue());
                    wire = lower.resolve(wire);
                    for (String error : lower.errors) errors.add(where + ": " + error);
                    wires.put(packet.getKey(), wire);
                } catch (RuntimeException | StackOverflowError error) {
                    errors.add(where + ": " + chain(error));
                }
            }
            packets.put(entry.getKey(), wires);
        }
        for (String name : snapshot.described.keySet()) inline.type(name);
        var shared = new LinkedHashMap<String, Wire>();
        types.forEach((name, wire) -> {
            if (inline.apply(name) == null) shared.put(name, wire);
        });
        // A tag and what it selects, written in place as a named type writes it, is that type.
        var byShape = new java.util.HashMap<String, String>();
        var clashes = new java.util.HashSet<String>();
        shared.forEach((name, wire) -> {
            if (!Wire.tagged(wire)) return;
            String shape = Wire.shape(wire);
            if (byShape.putIfAbsent(shape, name) != null) clashes.add(shape);
        });
        clashes.forEach(byShape::remove);
        var share = new java.util.function.UnaryOperator<Wire>() {
            @Override public Wire apply(Wire wire) {
                if (Wire.tagged(wire) && byShape.containsKey(Wire.shape(wire))) return new Wire.Ref(byShape.get(Wire.shape(wire)));
                return Wire.rebuild(wire, this);
            }
        };
        packets.values().forEach(wires -> wires.replaceAll((name, wire) -> Wire.rebuild(wire, share)));
        shared.replaceAll((name, wire) -> Wire.rebuild(wire, share));
        snapshot.hoisted.replaceAll((name, wire) -> Wire.rebuild(wire, share));
        // A type used in one place is written there: a name is for a value several packets share.
        // Element types hoisted by name and types in a cycle keep their names.
        var uses = new java.util.HashMap<String, Integer>();
        var refers = new java.util.HashMap<String, Set<String>>();
        java.util.function.BiConsumer<String, Wire> count = (from, wire) -> Wire.substitute(wire, name -> {
            uses.merge(name, 1, Integer::sum);
            if (from != null) refers.computeIfAbsent(from, k -> new java.util.HashSet<>()).add(name);
            return null;
        });
        packets.values().forEach(wires -> wires.values().forEach(wire -> count.accept(null, wire)));
        shared.forEach(count::accept);
        snapshot.hoisted.forEach(count::accept);
        var once = new java.util.HashSet<String>();
        for (String name : shared.keySet()) if (uses.getOrDefault(name, 0) == 1 && !cyclic(name, refers)) once.add(name);
        // And a type holding no record or choice is written where it is used, however often.
        for (var entry : shared.entrySet()) if (Wire.plain(entry.getValue())) once.add(entry.getKey());
        // And a type that only names another, as 26.3 BlockPos names position, is that type.
        for (var entry : shared.entrySet()) if (entry.getValue() instanceof Wire.Ref) once.add(entry.getKey());
        java.util.function.Function<String, Wire> resolve = new java.util.function.Function<>() {
            @Override public Wire apply(String name) {
                Wire wire = inline.apply(name);
                if (wire == null && once.contains(name)) wire = shared.get(name);
                return wire == null ? null : Wire.substitute(wire, this);
            }
        };

        java.util.function.Function<String, Wire> named = name -> {
            Wire wire = name.equals("CustomPayload") ? CUSTOM_PAYLOAD : shared.containsKey(name) ? shared.get(name) : snapshot.hoisted.get(name);
            return wire == null ? null : Wire.substitute(wire, resolve);
        };

        if (trace != null) {
            try (var out = new PrintWriter(Files.newBufferedWriter(trace, StandardCharsets.UTF_8))) {
                for (var entry : traces.entrySet()) {
                    out.println("== " + entry.getKey());
                    print(out, entry.getValue(), "  ");
                }
                for (String error : errors) out.println("ERROR " + error);
            }
        }
        if (!errors.isEmpty()) {
            for (String error : errors) System.err.println("protocol: " + error);
            throw new IllegalStateException(errors.size() + " packets or types could not be described");
        }

        var document = new com.google.gson.JsonObject();
        document.addProperty("version", protocol);
        var json = new com.google.gson.JsonObject();
        for (String name : Wire.NATIVES) json.addProperty(name, "native");
        json.add("position", Wire.json(new Wire.Bitfield(List.of(new Wire.Member("x", 26, true), new Wire.Member("z", 26, true), new Wire.Member("y", 12, true)))));
        json.add("CustomPayload", Wire.json(CUSTOM_PAYLOAD));
        for (var entry : shared.entrySet()) if (!once.contains(entry.getKey())) json.add(entry.getKey(), Wire.json(Wire.flatten(Wire.substitute(entry.getValue(), resolve), named)));
        for (var entry : snapshot.hoisted.entrySet()) json.add(entry.getKey(), Wire.json(Wire.flatten(Wire.substitute(entry.getValue(), resolve), named)));
        document.add("types", json);
        for (String phase : List.of("handshake", "status", "login", "configuration", "play")) {
            var directions = new com.google.gson.JsonObject();
            for (String flow : List.of("clientbound", "serverbound")) {
                var scope = new com.google.gson.JsonObject();
                var wires = packets.get(new Packets.Key(phase, flow));
                if (wires != null && !wires.isEmpty()) {
                    var names = new java.util.TreeMap<Long, String>();
                    var cases = new LinkedHashMap<String, Wire>();
                    long id = 0;
                    for (var packet : wires.entrySet()) {
                        names.put(id++, packet.getKey());
                        cases.put(packet.getKey(), new Wire.Ref("packet_" + packet.getKey()));
                        scope.add("packet_" + packet.getKey(), Wire.json(Wire.flatten(Wire.substitute(packet.getValue(), resolve), named)));
                    }
                    var header = new Wire.Container(List.of(
                        new Wire.Field("name", new Wire.Mapper("varint", names)),
                        new Wire.Field("params", new Wire.Switch("name", cases, null))));
                    var packet = Wire.json(header);
                    // Packet ids as protocol_codegen expects them: hexadecimal.
                    var mappings = packet.getAsJsonArray().get(1).getAsJsonArray().get(0).getAsJsonObject().getAsJsonArray("type").get(1).getAsJsonObject().getAsJsonObject("mappings");
                    var hex = new com.google.gson.JsonObject();
                    for (var mapping : mappings.entrySet()) hex.add(String.format("0x%02x", Long.parseLong(mapping.getKey())), mapping.getValue());
                    packet.getAsJsonArray().get(1).getAsJsonArray().get(0).getAsJsonObject().getAsJsonArray("type").get(1).getAsJsonObject().add("mappings", hex);
                    scope.add("packet", packet);
                }
                var holder = new com.google.gson.JsonObject();
                holder.add("types", scope);
                directions.add(FLOWS.get(flow), holder);
            }
            document.add(PHASES.get(phase), directions);
        }
        Files.createDirectories(output.toAbsolutePath().getParent());
        try (var writer = Files.newBufferedWriter(output, StandardCharsets.UTF_8)) {
            new com.google.gson.GsonBuilder().setPrettyPrinting().disableHtmlEscaping().create().toJson(document, writer);
        }
    }

    /// Whether a type reaches itself through the types it refers to.
    private static boolean cyclic(String start, Map<String, Set<String>> refers) {
        var pending = new ArrayList<>(refers.getOrDefault(start, Set.of()));
        var seen = new HashSet<String>();
        while (!pending.isEmpty()) {
            String name = pending.remove(pending.size() - 1);
            if (name.equals(start)) return true;
            if (seen.add(name)) pending.addAll(refers.getOrDefault(name, Set.of()));
        }
        return false;
    }

    private Lower lower(java.util.function.Function<String, Wire> inline) {
        var lower = new Lower(values, new Interpreter(classes, values, this), classes, described::get, inline);
        lower.hoisted = hoisted;
        return lower;
    }

    private static String chain(Throwable error) {
        var text = new StringBuilder();
        for (Throwable t = error; t != null; t = t.getCause()) text.append(t.getClass().getSimpleName()).append(": ").append(t.getMessage()).append(" <- ");
        return text.toString();
    }

    static void print(PrintWriter out, List<Event> events, String indent) {
        if (events == null) {
            out.println(indent + "(throws)");
            return;
        }
        for (Event event : events) {
            switch (event) {
                case Event.Write w -> out.println(indent + "write " + w.type() + " " + w.value());
                case Event.Cond c -> {
                    out.println(indent + "if " + c.condition());
                    print(out, c.body(), indent + "  ");
                }
                case Event.Fork c -> {
                    out.println(indent + "if " + c.condition());
                    print(out, c.then(), indent + "  ");
                    out.println(indent + "else");
                    print(out, c.otherwise(), indent + "  ");
                }
                case Event.Select c -> {
                    out.println(indent + "select " + c.key());
                    for (var e : c.cases().entrySet()) {
                        out.println(indent + "  case " + e.getKey());
                        print(out, e.getValue(), indent + "    ");
                    }
                }
                case Event.Loop l -> {
                    out.println(indent + "loop count=" + l.count() + " over=" + l.collection());
                    print(out, l.body(), indent + "  ");
                }
                case Event.Unknown u -> out.println(indent + "UNKNOWN " + u.what());
            }
        }
    }

    /// Names every codec held in a static field of this class or read from one by its code.
    void index(String internal) {
        if (!indexed.add(internal)) return;
        var node = classes.node(internal);
        if (node == null) return;
        for (FieldNode field : node.fields)
            if ((field.access & Opcodes.ACC_STATIC) != 0 && CODEC_TYPES.contains(field.desc)) name(internal, field.name);
        for (MethodNode method : node.methods)
            for (var insn : method.instructions)
                if (insn.getOpcode() == Opcodes.GETSTATIC && insn instanceof FieldInsnNode field && CODEC_TYPES.contains(field.desc)) {
                    name(field.owner, field.name);
                    index(field.owner);
                }
    }

    private void name(String owner, String field) {
        Object codec;
        try {
            codec = values.read(null, owner, field);
        } catch (RuntimeException | LinkageError error) {
            return;
        }
        if (codec == null || candidates.containsKey(codec)) return;
        candidates.put(codec, new String[] { owner, field });
    }

    /// Names every codec once all are known, the same whatever order they were found in: by its class and
    /// field, and where two would share a name, each nested class qualified by the classes around it.
    private void settle() {
        for (String type : classes.all()) index(type);
        var groups = new java.util.TreeMap<String, List<Object>>();
        candidates.forEach((codec, place) -> groups.computeIfAbsent(typeName(place[0], place[1]), k -> new ArrayList<>()).add(codec));
        var wanted = new IdentityHashMap<Object, String>();
        groups.forEach((name, codecs) -> {
            for (Object codec : codecs) wanted.put(codec, codecs.size() == 1 ? name : qualified(candidates.get(codec)[0], name));
        });
        var claims = new java.util.TreeMap<String, List<Object>>();
        wanted.forEach((codec, name) -> claims.computeIfAbsent(name, k -> new ArrayList<>()).add(codec));
        claims.forEach((name, codecs) -> {
            codecs.sort(java.util.Comparator.comparing(codec -> String.join(".", candidates.get(codec))));
            for (int i = 0; i < codecs.size(); i++) names.put(codecs.get(i), i == 0 ? name : name + (i + 1));
        });
        complete = true;
    }

    /// A name with the classes the owner is nested in before it, without their direction and Packet.
    static String qualified(String owner, String name) {
        String simple = owner.substring(owner.lastIndexOf('/') + 1);
        String[] nested = simple.split("\\$");
        var prefix = new StringBuilder();
        for (int i = 0; i < nested.length - 1; i++) {
            String outer = nested[i].replaceFirst("^(Clientbound|Serverbound)", "").replaceFirst("Packet$", "");
            if (!outer.chars().allMatch(Character::isDigit) && !name.startsWith(outer)) prefix.append(outer);
        }
        return prefix + name;
    }

    static String typeName(String owner, String field) {
        String simple = owner.substring(owner.lastIndexOf('/') + 1);
        String[] nested = simple.split("\\$");
        String base = nested[nested.length - 1];
        for (int i = nested.length - 1; i > 0 && base.chars().allMatch(Character::isDigit); i--) base = nested[i - 1];
        // A packet's own types are named without its direction and Packet.
        if (base.matches("^(Clientbound|Serverbound).*")) base = base.replaceFirst("^(Clientbound|Serverbound)", "").replaceFirst("Packet", "");
        String rest = field.replaceAll("_?STREAM_CODEC$", "").replaceAll("_?CODEC$", "");
        var words = new StringBuilder();
        for (String word : rest.split("_")) if (!word.isEmpty()) words.append(word.charAt(0)).append(word.substring(1).toLowerCase(java.util.Locale.ROOT));
        if (base.endsWith("Codecs") && words.length() > 0) return words.toString();
        return words + base;
    }

    @Override public Interpreter.Named named(Object codec) {
        if (!complete) settle();
        String name = names.get(codec);
        if (name == null) return null;
        var known = resolved.get(codec);
        if (known != null) return known;
        if (active.contains(codec)) return new Interpreter.Named(new Wire.Ref(name), null);
        active.add(codec);
        List<Event> events = null;
        try {
            events = new Interpreter(classes, values, this).describe(codec);
        } catch (RuntimeException | StackOverflowError error) {
            failures.put(name, chain(error));
        } finally {
            active.remove(codec);
        }
        described.put(name, events);
        List<Values.Choice> domain = null;
        if (events != null && events.size() == 1 && events.get(0) instanceof Event.Write write && Expr.bare(write.value()) instanceof Expr.Root) domain = write.domain();
        if (domain == null) domain = Primitives.domain(codec, classes, values);
        var result = new Interpreter.Named(new Wire.Ref(name), domain);
        resolved.put(codec, result);
        return result;
    }
}
