package dev.lightningrod.registry.protocol;

import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.AbstractInsnNode;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.IincInsnNode;
import org.objectweb.asm.tree.JumpInsnNode;
import org.objectweb.asm.tree.LookupSwitchInsnNode;
import org.objectweb.asm.tree.MethodNode;
import org.objectweb.asm.tree.TableSwitchInsnNode;
import org.objectweb.asm.tree.VarInsnNode;

/// Bytecode of the game's classes and of the lambda proxies the JVM dumped while the game ran.
final class Classes {
    /// A loop: the instructions from `start` to `end`, the back edge at `end`, and the locals its body stores.
    record Loop(int start, int end, boolean[] stored) {
        boolean contains(int index) { return index >= start && index <= end; }
    }

    record Method(ClassNode owner, MethodNode node, AbstractInsnNode[] code, Map<AbstractInsnNode, Integer> index, List<Loop> loops) {}

    private static final Path DUMPS = Path.of("DUMP_LAMBDA_PROXY_CLASS_FILES");
    private final ClassLoader loader;
    private final Map<String, ClassNode> nodes = new HashMap<>();
    private final Map<MethodNode, Method> methods = new HashMap<>();

    Classes(ClassLoader loader) { this.loader = loader; }

    /// The class's bytecode, or null for the JDK and libraries, which are never read.
    ClassNode node(String internal) {
        if (!readable(internal)) return null;
        if (nodes.containsKey(internal)) return nodes.get(internal);
        ClassNode node = null;
        try {
            byte[] bytes = bytes(internal);
            if (bytes != null) {
                node = new ClassNode();
                new ClassReader(bytes).accept(node, ClassReader.SKIP_FRAMES);
            }
        } catch (IOException error) {
            throw new IllegalStateException("Cannot read " + internal, error);
        }
        nodes.put(internal, node);
        return node;
    }

    static boolean readable(String internal) {
        return internal.startsWith("net/minecraft/");
    }

    private byte[] bytes(String internal) throws IOException {
        int hidden = internal.indexOf("$$Lambda/");
        if (hidden >= 0) {
            // A hidden class: its name ends in /0x..., the dump replaces the slash with a dot.
            Path path = DUMPS.resolve(internal.replace("$$Lambda/", "$$Lambda.") + ".class");
            if (!Files.exists(path)) throw new IllegalStateException("No dumped lambda proxy " + path.toAbsolutePath() + ", run with -Djdk.invoke.LambdaMetafactory.dumpProxyClassFiles=true");
            return Files.readAllBytes(path);
        }
        try (InputStream stream = loader.getResourceAsStream(internal + ".class")) {
            return stream == null ? null : stream.readAllBytes();
        }
    }

    Method method(ClassNode owner, MethodNode node) {
        return methods.computeIfAbsent(node, n -> {
            var code = n.instructions.toArray();
            var index = new HashMap<AbstractInsnNode, Integer>();
            for (int i = 0; i < code.length; i++) index.put(code[i], i);
            return new Method(owner, n, code, index, loops(n, code, index));
        });
    }

    private static List<Loop> loops(MethodNode node, AbstractInsnNode[] code, Map<AbstractInsnNode, Integer> index) {
        var loops = new ArrayList<Loop>();
        for (int i = 0; i < code.length; i++) {
            var targets = new ArrayList<Integer>();
            switch (code[i]) {
                case JumpInsnNode jump -> targets.add(index.get(jump.label));
                case TableSwitchInsnNode table -> {
                    targets.add(index.get(table.dflt));
                    table.labels.forEach(l -> targets.add(index.get(l)));
                }
                case LookupSwitchInsnNode lookup -> {
                    targets.add(index.get(lookup.dflt));
                    lookup.labels.forEach(l -> targets.add(index.get(l)));
                }
                default -> {}
            }
            for (int target : targets) {
                if (target > i) continue;
                var stored = new boolean[node.maxLocals];
                for (int j = target; j <= i; j++) {
                    if (code[j] instanceof VarInsnNode variable && variable.getOpcode() >= Opcodes.ISTORE && variable.getOpcode() <= Opcodes.ASTORE) stored[variable.var] = true;
                    if (code[j] instanceof IincInsnNode increment) stored[increment.var] = true;
                }
                loops.add(new Loop(target, i, stored));
            }
        }
        return loops;
    }

    /// The method a call reaches: declared in `owner` or the nearest superclass, then default methods.
    Method resolve(String owner, String name, String descriptor) {
        for (String current = owner; current != null; ) {
            ClassNode node = node(current);
            if (node == null) break;
            for (MethodNode method : node.methods)
                if (method.name.equals(name) && method.desc.equals(descriptor)) return method(node, method);
            current = node.superName;
        }
        return resolveDefault(owner, name, descriptor);
    }

    private Method resolveDefault(String owner, String name, String descriptor) {
        ClassNode node = node(owner);
        if (node == null) return null;
        for (String parent : node.interfaces) {
            ClassNode face = node(parent);
            if (face == null) continue;
            for (MethodNode method : face.methods)
                if (method.name.equals(name) && method.desc.equals(descriptor) && (method.access & Opcodes.ACC_ABSTRACT) == 0) return method(face, method);
            Method inherited = resolveDefault(parent, name, descriptor);
            if (inherited != null) return inherited;
        }
        if (node.superName != null) return resolveDefault(node.superName, name, descriptor);
        return null;
    }

    static String internal(Class<?> type) { return type.getName().replace('.', '/'); }

    private Map<String, List<String>> subclasses;
    private final List<String> all = new ArrayList<>();

    /// Every game class in the jar.
    List<String> all() {
        if (subclasses == null) subclasses = hierarchy();
        return all;
    }

    /// Whether a class below `type` declares the method with a body of its own.
    boolean overridden(String type, String name, String descriptor) {
        if (subclasses == null) subclasses = hierarchy();
        var pending = new ArrayList<>(subclasses.getOrDefault(type, List.of()));
        var seen = new java.util.HashSet<String>();
        while (!pending.isEmpty()) {
            String sub = pending.remove(pending.size() - 1);
            if (!seen.add(sub)) continue;
            ClassNode node = node(sub);
            if (node == null) return true;
            for (MethodNode method : node.methods)
                if (method.name.equals(name) && method.desc.equals(descriptor) && (method.access & Opcodes.ACC_ABSTRACT) == 0) return true;
            pending.addAll(subclasses.getOrDefault(sub, List.of()));
        }
        return false;
    }

    /// The concrete classes at or below `type`, or null when the game has none it can read.
    List<String> implementations(String type) {
        if (subclasses == null) subclasses = hierarchy();
        var result = new ArrayList<String>();
        var pending = new ArrayList<String>(List.of(type));
        var seen = new java.util.HashSet<String>();
        while (!pending.isEmpty()) {
            String current = pending.remove(0);
            if (!seen.add(current)) continue;
            ClassNode node = node(current);
            if (node == null) return null;
            if ((node.access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_INTERFACE)) == 0) result.add(current);
            pending.addAll(subclasses.getOrDefault(current, List.of()));
        }
        return result;
    }

    /// Every game class's direct subclasses and implementations, from the game's jar.
    private Map<String, List<String>> hierarchy() {
        var result = new HashMap<String, List<String>>();
        var url = loader.getResource("net/minecraft/network/FriendlyByteBuf.class");
        if (url == null || !url.getProtocol().equals("jar")) throw new IllegalStateException("The game's classes are not in a jar: " + url);
        String spec = url.getPath();
        // As a URI: a plus in the path is a plus, not a space.
        Path path = Path.of(java.net.URI.create(spec.substring(0, spec.indexOf("!/"))));
        try (var zip = new java.util.zip.ZipFile(path.toFile())) {
            var entries = zip.entries();
            while (entries.hasMoreElements()) {
                var entry = entries.nextElement();
                if (!entry.getName().startsWith("net/minecraft/") || !entry.getName().endsWith(".class")) continue;
                try (var stream = zip.getInputStream(entry)) {
                    var reader = new ClassReader(stream);
                    String name = reader.getClassName();
                    all.add(name);
                    if (reader.getSuperName() != null) result.computeIfAbsent(reader.getSuperName(), k -> new ArrayList<>()).add(name);
                    for (String face : reader.getInterfaces()) result.computeIfAbsent(face, k -> new ArrayList<>()).add(name);
                }
            }
        } catch (IOException error) {
            throw new IllegalStateException("Cannot read " + path, error);
        }
        return result;
    }
}
