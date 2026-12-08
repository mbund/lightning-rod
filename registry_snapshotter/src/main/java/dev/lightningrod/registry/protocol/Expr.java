package dev.lightningrod.registry.protocol;

import java.util.List;

/// What a symbolic value is, in terms of the value being encoded.
sealed interface Expr {
    /// The value an encoder writes.
    record Root() implements Expr {}

    /// The buffer an encoder writes to.
    record Buf() implements Expr {}

    /// A known value. Primitives are boxed as Integer, Long, Float or Double. Objects compare by identity.
    record Const(Object value) implements Expr {
        @Override public boolean equals(Object other) {
            if (!(other instanceof Const that)) return false;
            if (value == that.value) return true;
            if (value == null || that.value == null) return false;
            if (boxed(value)) return value.equals(that.value);
            return false;
        }

        @Override public int hashCode() {
            if (value == null) return 0;
            if (boxed(value)) return value.hashCode();
            return System.identityHashCode(value);
        }

        private static boolean boxed(Object value) { return value instanceof Number || value instanceof String; }
    }

    /// A field of a symbolic object, `owner` the class declaring it and `descriptor` its type.
    record Get(Expr object, String owner, String field, String descriptor) implements Expr {}

    /// A call nothing here could see into: its receiver, if any, and arguments.
    record Call(Expr receiver, String owner, String name, String descriptor, List<Expr> args) implements Expr {}

    /// An element of a collection or array a loop walks.
    record Elem(Expr collection) implements Expr {}

    /// Arithmetic, comparisons and conversions.
    record Op(String op, List<Expr> args) implements Expr {}

    record IsNull(Expr value) implements Expr {}

    record Not(Expr value) implements Expr {}

    record InstanceOf(Expr value, String type) implements Expr {}

    record Cast(Expr value, String type) implements Expr {}

    /// One of two values by a condition.
    record Ite(Expr condition, Expr then, Expr otherwise) implements Expr {}

    /// A value a loop changes, unknown inside its body.
    record Fresh(int id) implements Expr {}

    /// An object made while reading, with the arguments of its constructor.
    record New(int id, String type, String descriptor, List<Expr> args) implements Expr {}

    /// A lambda made while reading: the interface method it implements, the method it calls and what it captured.
    record Lambda(String sam, String owner, String name, String descriptor, int tag, List<Expr> captured) implements Expr {}

    static Expr not(Expr value) {
        if (value instanceof Not not) return not.value();
        if (value instanceof Const c && c.value() instanceof Integer i) return new Const(i == 0 ? 1 : 0);
        return new Not(value);
    }

    static Expr ite(Expr condition, Expr then, Expr otherwise) {
        if (then.equals(otherwise)) return then;
        if (then instanceof Const a && otherwise instanceof Const b && a.value() instanceof Integer x && b.value() instanceof Integer y) {
            if (x == 1 && y == 0) return condition;
            if (x == 0 && y == 1) return not(condition);
        }
        return new Ite(condition, then, otherwise);
    }

    static boolean contains(Expr expr, Expr part) {
        if (expr == null) return false;
        if (expr.equals(part)) return true;
        return switch (expr) {
            case Get g -> contains(g.object(), part);
            case Call c -> contains(c.receiver(), part) || c.args().stream().anyMatch(a -> contains(a, part));
            case Elem e -> contains(e.collection(), part);
            case Op o -> o.args().stream().anyMatch(a -> contains(a, part));
            case IsNull n -> contains(n.value(), part);
            case Not n -> contains(n.value(), part);
            case InstanceOf i -> contains(i.value(), part);
            case Cast c -> contains(c.value(), part);
            case Ite i -> contains(i.condition(), part) || contains(i.then(), part) || contains(i.otherwise(), part);
            case New n -> n.args() != null && n.args().stream().anyMatch(a -> contains(a, part));
            case Lambda l -> l.captured().stream().anyMatch(a -> contains(a, part));
            default -> false;
        };
    }

    static Expr replace(Expr expr, Expr from, Expr to) {
        if (expr == null) return null;
        if (expr.equals(from)) return to;
        return switch (expr) {
            case Get g -> new Get(replace(g.object(), from, to), g.owner(), g.field(), g.descriptor());
            case Call c -> new Call(replace(c.receiver(), from, to), c.owner(), c.name(), c.descriptor(), c.args().stream().map(a -> replace(a, from, to)).toList());
            case Elem e -> new Elem(replace(e.collection(), from, to));
            case Op o -> new Op(o.op(), o.args().stream().map(a -> replace(a, from, to)).toList());
            case IsNull n -> new IsNull(replace(n.value(), from, to));
            case Not n -> not(replace(n.value(), from, to));
            case InstanceOf i -> new InstanceOf(replace(i.value(), from, to), i.type());
            case Cast c -> new Cast(replace(c.value(), from, to), c.type());
            case Ite i -> ite(replace(i.condition(), from, to), replace(i.then(), from, to), replace(i.otherwise(), from, to));
            case New n -> n.args() == null ? n : new New(n.id(), n.type(), n.descriptor(), n.args().stream().map(a -> replace(a, from, to)).toList());
            case Lambda l -> new Lambda(l.sam(), l.owner(), l.name(), l.descriptor(), l.tag(), l.captured().stream().map(a -> replace(a, from, to)).toList());
            default -> expr;
        };
    }

    /// The value without casts, which change nothing on the wire.
    static Expr bare(Expr expr) {
        while (expr instanceof Cast cast) expr = cast.value();
        return expr;
    }
}
