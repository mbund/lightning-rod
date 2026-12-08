package dev.lightningrod.registry.protocol;

import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.Type;

/// Library calls the reader knows by meaning: collections, optionals, boxing, checks and enum ordinals.
final class Builtins {
    private Builtins() {}

    private static final Set<String> BOXES = Set.of("java/lang/Integer", "java/lang/Long", "java/lang/Float", "java/lang/Double", "java/lang/Boolean", "java/lang/Byte", "java/lang/Short", "java/lang/Character", "java/lang/Number");

    static Interpreter.Outcome call(Interpreter in, Interpreter.State s, Interpreter.Frame f, int opcode, String owner, String name, String descriptor, Expr receiver, List<Expr> args, List<Event> events) {
        boolean symbolic = receiver != null && !(receiver instanceof Expr.Const) || args.stream().anyMatch(a -> !(a instanceof Expr.Const));
        if (receiver instanceof Expr.Const c && c.value() != null && name.equals("forEach") && args.size() == 1 && c.value() instanceof Iterable<?> iterable && !(args.get(0) instanceof Expr.Const)) {
            for (Object element : iterable) {
                var body = in.body(s, args.get(0), "accept", "(Ljava/lang/Object;)V", List.of(new Expr.Const(Values.normalize(element))), null);
                if (body == null) return new Interpreter.Outcome.Rest(null);
                events.addAll(body);
            }
            return value(null);
        }
        if (!symbolic) return null;
        Expr self = receiver == null ? null : Expr.bare(receiver);

        if (opcode != Opcodes.INVOKESTATIC && receiver != null && !(receiver instanceof Expr.Const)) {
            switch (name + descriptor) {
                case "ordinal()I" -> { return value(new Expr.Op("ordinal", List.of(self))); }
                case "name()Ljava/lang/String;" -> {
                    // An enum constant's name: a record's `name` is its field.
                    Class<?> type = in.values.type(owner);
                    if (owner.equals("java/lang/Enum") || type != null && Enum.class.isAssignableFrom(type)) return value(new Expr.Op("name", List.of(self)));
                }
                case "equals(Ljava/lang/Object;)Z" -> { return value(new Expr.Op("equals", List.of(self, Expr.bare(args.get(0))))); }
                default -> {}
            }
        }
        if (Classes.readable(owner)) return null;

        if (BOXES.contains(owner) && (name.equals("valueOf") && args.size() == 1 || name.endsWith("Value") && args.isEmpty())) return value(args.isEmpty() ? receiver : args.get(0));

        switch (owner) {
            case "java/util/Objects" -> {
                switch (name) {
                    case "requireNonNull", "requireNonNullElse" -> { return value(args.get(0)); }
                    case "equals" -> { return value(new Expr.Op("equals", List.of(Expr.bare(args.get(0)), Expr.bare(args.get(1))))); }
                    case "isNull" -> { return value(new Expr.IsNull(Expr.bare(args.get(0)))); }
                    case "nonNull" -> { return value(Expr.not(new Expr.IsNull(Expr.bare(args.get(0))))); }
                    default -> {}
                }
            }
            case "com/google/common/base/Preconditions", "org/apache/commons/lang3/Validate" -> {
                switch (name) {
                    case "checkArgument", "checkState", "isTrue" -> { return value(null); }
                    case "checkNotNull", "notNull" -> { return value(args.get(0)); }
                    default -> {}
                }
            }
            case "java/lang/Math", "java/lang/StrictMath" -> { return value(new Expr.Op(name, args.stream().map(Expr::bare).toList())); }
            case "java/lang/Float", "java/lang/Double" -> {
                if (args.size() == 1) return value(new Expr.Op(name, List.of(args.get(0))));
            }
            default -> {}
        }

        if (owner.equals("java/util/Optional") && opcode == Opcodes.INVOKESTATIC && args.size() == 1) {
            if (name.equals("of")) return value(new Expr.Op("some", List.of(Expr.bare(args.get(0)))));
            if (name.equals("ofNullable")) return value(new Expr.Op("nullable", List.of(Expr.bare(args.get(0)))));
        }
        if (owner.equals("com/mojang/datafixers/util/Either")) {
            if (opcode == Opcodes.INVOKESTATIC && args.size() == 1 && (name.equals("left") || name.equals("right"))) return value(new Expr.Op(name, List.of(Expr.bare(args.get(0)))));
            if ((name.equals("ifLeft") || name.equals("ifRight")) && args.size() == 1 && receiver != null) {
                String side = name.equals("ifLeft") ? "left" : "right";
                Expr either = Expr.bare(receiver);
                Expr inside;
                Expr condition = null;
                if (either instanceof Expr.Op op && (op.op().equals("left") || op.op().equals("right"))) {
                    if (!op.op().equals(side)) return value(receiver);
                    inside = op.args().get(0);
                } else if (either instanceof Expr.Const c && c.value() instanceof com.mojang.datafixers.util.Either<?, ?> concrete) {
                    var held = side.equals("left") ? concrete.left() : concrete.right();
                    if (held.isEmpty()) return value(receiver);
                    inside = new Expr.Const(Values.normalize(held.get()));
                } else {
                    condition = side.equals("left") ? new Expr.Op("isleft", List.of(either)) : Expr.not(new Expr.Op("isleft", List.of(either)));
                    inside = new Expr.Op(side + "Value", List.of(either));
                }
                var body = in.body(s, args.get(0), "accept", "(Ljava/lang/Object;)V", List.of(inside), condition);
                if (body == null) return new Interpreter.Outcome.Rest(null);
                if (condition == null) events.addAll(body);
                else if (!body.isEmpty()) events.add(new Event.Cond(condition, body));
                return value(receiver);
            }
        }

        if (receiver == null || receiver instanceof Expr.Const) return null;
        String call = name + descriptor;
        switch (call) {
            case "hasNext()Z" -> { return value(new Expr.Call(self, "java/util/Iterator", "hasNext", "()Z", List.of())); }
            case "next()Ljava/lang/Object;" -> {
                if (self instanceof Expr.Call iterator && (iterator.name().equals("iterator") || iterator.name().equals("listIterator"))) return value(new Expr.Elem(iterator.receiver()));
                return value(new Expr.Elem(self));
            }
            case "iterator()Ljava/util/Iterator;", "listIterator()Ljava/util/ListIterator;" -> { return value(new Expr.Call(self, owner, "iterator", "()Ljava/util/Iterator;", List.of())); }
            case "size()I" -> { return value(new Expr.Op("count", List.of(self))); }
            case "isEmpty()Z" -> {
                if (owner.equals("java/util/Optional")) return value(Expr.not(present(self)));
                return value(new Expr.Op("eq", List.of(new Expr.Op("count", List.of(self)), new Expr.Const(0))));
            }
            case "get(I)Ljava/lang/Object;", "getInt(I)I", "getLong(I)J" -> {
                if (args.get(0) instanceof Expr.Fresh) return value(new Expr.Elem(self));
                return null;
            }
            case "forEach(Ljava/util/function/Consumer;)V", "forEach(Lit/unimi/dsi/fastutil/ints/IntConsumer;)V", "forEach(Ljava/util/function/IntConsumer;)V", "forEach(Lit/unimi/dsi/fastutil/longs/LongConsumer;)V", "forEach(Ljava/util/function/LongConsumer;)V" -> {
                String sam = descriptor.contains("IntConsumer") ? "(I)V" : descriptor.contains("LongConsumer") ? "(J)V" : "(Ljava/lang/Object;)V";
                var body = in.body(s, args.get(0), "accept", sam, List.of(new Expr.Elem(self)), null);
                events.add(new Event.Loop(new Expr.Op("count", List.of(self)), self, body == null ? List.of() : body));
                return value(null);
            }
            case "forEach(Ljava/util/function/BiConsumer;)V" -> {
                Expr entries = new Expr.Call(self, "java/util/Map", "entrySet", "()Ljava/util/Set;", List.of());
                Expr entry = new Expr.Elem(entries);
                var body = in.body(s, args.get(0), "accept", "(Ljava/lang/Object;Ljava/lang/Object;)V", List.of(key(entry), entryValue(entry)), null);
                events.add(new Event.Loop(new Expr.Op("count", List.of(self)), entries, body == null ? List.of() : body));
                return value(null);
            }
            case "getKey()Ljava/lang/Object;" -> { return value(key(self)); }
            case "getValue()Ljava/lang/Object;" -> { return value(entryValue(self)); }
            default -> {}
        }

        if (owner.startsWith("java/util/Optional")) {
            Expr present = present(self);
            switch (name) {
                case "isPresent" -> { return value(present); }
                case "get", "orElseThrow", "getAsInt", "getAsLong", "getAsDouble" -> { return value(unwrap(self)); }
                case "orElse" -> {
                    if (args.get(0) instanceof Expr.Const c && c.value() == null) return value(unwrap(self));
                    return value(Expr.ite(present, unwrap(self), args.get(0)));
                }
                case "ifPresent" -> {
                    var body = in.body(s, args.get(0), "accept", "(Ljava/lang/Object;)V", List.of(unwrap(self)), present instanceof Expr.Const ? null : present);
                    if (body != null && present instanceof Expr.Const) events.addAll(body);
                    else if (body != null && !body.isEmpty()) events.add(new Event.Cond(present, body));
                    return value(null);
                }
                default -> {}
            }
        }
        return null;
    }

    /// What an optional holds: `of` and `ofNullable` hold their argument.
    static Expr unwrap(Expr optional) {
        if (optional instanceof Expr.Op op && (op.op().equals("some") || op.op().equals("nullable"))) return op.args().get(0);
        return new Expr.Op("unwrap", List.of(optional));
    }

    /// Whether an optional holds a value: `of` always does, `map` does when what it maps does.
    static Expr present(Expr optional) {
        while (optional instanceof Expr.Call c && c.owner().equals("java/util/Optional") && c.name().equals("map") && c.receiver() != null) optional = Expr.bare(c.receiver());
        if (optional instanceof Expr.Op op && op.op().equals("some")) return new Expr.Const(1);
        return Expr.not(new Expr.IsNull(unwrap(optional)));
    }

    private static Expr key(Expr entry) { return new Expr.Call(entry, "java/util/Map$Entry", "getKey", "()Ljava/lang/Object;", List.of()); }

    private static Expr entryValue(Expr entry) { return new Expr.Call(entry, "java/util/Map$Entry", "getValue", "()Ljava/lang/Object;", List.of()); }

    private static Interpreter.Outcome value(Expr value) { return new Interpreter.Outcome.Value(value); }
}
