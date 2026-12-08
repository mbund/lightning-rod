package dev.lightningrod.registry.protocol;

import java.lang.reflect.Modifier;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.function.Function;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.tree.AbstractInsnNode;
import org.objectweb.asm.tree.IntInsnNode;
import org.objectweb.asm.tree.LdcInsnNode;
import org.objectweb.asm.tree.MethodNode;

/// Traces of what encoders write, turned into the wire types protocol_codegen reads:
/// writes become fields named after what they write, a boolean then a conditional becomes an option,
/// a count then a loop an array, branches on written values switches.
final class Lower {
    /// A field being built, open to change while later events show what it means.
    static final class Field {
        String name;
        Wire wire;
        final Expr value;
        final List<Values.Choice> domain;
        /// For flags made of booleans: the condition each bit is set under, by bit.
        List<Expr> bits;
        /// Masks tested on an integer, by mask, with their names: the integer is a bitfield.
        final TreeMap<Long, String> masks = new TreeMap<>();
        /// Taken as the count of a loop that writes only some elements.
        boolean counts;
        /// The path from the container's value to what the field writes, which names it.
        List<String> path;
        /// The field's place in `Lower.fields`, by which switches and counts refer to it.
        int id;
        /// For an integer packed from parts: each part by member name.
        LinkedHashMap<String, Part> parts;

        Field(String name, Wire wire, Expr value, List<Values.Choice> domain) {
            this.name = name;
            this.wire = wire;
            this.value = value;
            this.domain = domain;
        }
    }

    /// The fields of one container, in order, the container around it, and what is known true inside it.
    static final class Scope {
        final Scope parent;
        final List<Field> fields = new ArrayList<>();
        final Map<Expr, Boolean> facts = new HashMap<>();
        /// Values a choice showed to be a packed part, by the reference to that part.
        final Map<Expr, String> aliases = new HashMap<>();
        /// The value the container writes, that field names are relative to.
        final Expr base;

        Scope(Scope parent, Expr base) {
            this.parent = parent;
            this.base = base;
            if (parent != null) {
                facts.putAll(parent.facts);
                aliases.putAll(parent.aliases);
            }
        }
    }

    private final Values values;
    private final Interpreter interpreter;
    private final Classes classes;
    private final Function<String, List<Event>> described;
    private final Function<String, Wire> inline;
    final List<String> errors = new ArrayList<>();
    /// Element types named after their class, shared by every packet: set by the caller.
    Map<String, Wire> hoisted = new HashMap<>();
    /// Every field made, by id.
    private final List<Field> made = new ArrayList<>();
    /// The field each container entry was made from.
    private final java.util.IdentityHashMap<Wire.Field, Field> origin = new java.util.IdentityHashMap<>();

    /// `described` gives the events of a named type, `inline` its wire when it is a single native to inline.
    Lower(Values values, Interpreter interpreter, Classes classes, Function<String, List<Event>> described, Function<String, Wire> inline) {
        this.values = values;
        this.interpreter = interpreter;
        this.classes = classes;
        this.described = described;
        this.inline = inline;
    }

    /// The wire type of what these events write, relative to `base`: its one field's, or a container.
    Wire value(List<Event> events, Expr base, Scope parent, Map<Expr, Boolean> facts) {
        if (events.isEmpty()) return Wire.VOID;
        var scope = new Scope(parent, base);
        if (facts != null) scope.facts.putAll(facts);
        fields(scope, events, base);
        if (scope.fields.isEmpty()) return Wire.VOID;
        if (scope.fields.size() == 1) return finish(scope.fields.get(0));
        return container(scope);
    }

    /// A packet's fields: a record even of one, which keeps that field's name.
    Wire packet(List<Event> events) {
        var base = new Expr.Root();
        var scope = new Scope(null, base);
        fields(scope, events, base);
        if (scope.fields.isEmpty()) return new Wire.Container(List.of());
        return container(scope);
    }

    Wire.Container container(Scope scope) {
        shorten(scope.fields);
        var fields = new ArrayList<Wire.Field>();
        for (Field field : scope.fields) {
            var entry = new Wire.Field(display(field), finish(field));
            origin.put(entry, field);
            fields.add(entry);
        }
        return new Wire.Container(fields);
    }

    private static String display(Field field) { return field.name.isEmpty() ? "value" : field.name; }

    /// Names each field by the shortest end of its path no other field of the container shares.
    private static void shorten(List<Field> fields) {
        int[] take = new int[fields.size()];
        for (int i = 0; i < fields.size(); i++) take[i] = fields.get(i).path == null ? 0 : 1;
        while (true) {
            var named = new HashMap<String, List<Integer>>();
            for (int i = 0; i < fields.size(); i++) named.computeIfAbsent(candidate(fields.get(i), take[i]), k -> new ArrayList<>()).add(i);
            boolean longer = false;
            for (var group : named.values()) {
                if (group.size() < 2) continue;
                for (int i : group) {
                    var path = fields.get(i).path;
                    if (path != null && take[i] < path.size()) {
                        take[i]++;
                        longer = true;
                    }
                }
            }
            if (!longer) break;
        }
        var taken = new java.util.HashSet<String>();
        for (int i = 0; i < fields.size(); i++) {
            Field field = fields.get(i);
            String name = candidate(field, take[i]);
            String unique = name;
            for (int n = 2; !taken.add(display(unique)); n++) unique = (name.isEmpty() ? "value" : name) + n;
            field.name = unique;
        }
    }

    private static String display(String name) { return name.isEmpty() ? "value" : name; }

    private static String candidate(Field field, int take) {
        if (field.path == null || take == 0) return field.name;
        return camel(String.join("_", field.path.subList(field.path.size() - take, field.path.size())));
    }

    /// A reference to a field by a switch or a count, resolved to its final name by `resolve`.
    private static String marker(Field field, String member) {
        return "\u0001" + field.id + "\u0001" + (member == null ? "" : "/" + member);
    }

    record Frame(List<Wire.Field> fields, int position) {}

    /// The wire with every reference made its field's final name, checked to resolve to that field
    /// the way protocol_codegen resolves it: the innermost container with a field of the name.
    Wire resolve(Wire wire) { return resolve(wire, new java.util.ArrayDeque<>()); }

    private Wire resolve(Wire wire, java.util.ArrayDeque<Frame> frames) {
        return switch (wire) {
            case Wire.Container c -> {
                var fields = new ArrayList<Wire.Field>();
                for (int i = 0; i < c.fields().size(); i++) {
                    frames.push(new Frame(c.fields(), i));
                    Wire.Field entry = c.fields().get(i);
                    var resolved = new Wire.Field(entry.name(), resolve(entry.type(), frames));
                    if (origin.containsKey(entry)) origin.put(resolved, origin.get(entry));
                    fields.add(resolved);
                    frames.pop();
                }
                // Later references see the resolved entries.
                yield new Wire.Container(fields);
            }
            case Wire.Switch s -> {
                var cases = new LinkedHashMap<String, Wire>();
                s.cases().forEach((k, v) -> cases.put(k, resolve(v, frames)));
                yield new Wire.Switch(reference(s.compareTo(), frames), cases, s.fallback() == null ? null : resolve(s.fallback(), frames));
            }
            case Wire.Array a -> new Wire.Array(a.count() instanceof Wire.CountField f ? new Wire.CountField(reference(f.path(), frames)) : a.count(), resolve(a.element(), frames));
            case Wire.Option o -> new Wire.Option(resolve(o.element(), frames));
            case Wire.Sentinel s -> new Wire.Sentinel(s.end(), resolve(s.element(), frames));
            case Wire.TopBitTerminated t -> new Wire.TopBitTerminated(resolve(t.element(), frames));
            case Wire.Holder h -> new Wire.Holder(h.base(), h.otherName(), resolve(h.otherwise(), frames));
            case Wire.HolderSet h -> new Wire.HolderSet(h.baseName(), resolve(h.base(), frames), h.otherName(), resolve(h.otherwise(), frames));
            default -> wire;
        };
    }

    private String reference(String marker, java.util.ArrayDeque<Frame> frames) {
        if (!marker.startsWith("\u0001")) return marker;
        int end = marker.indexOf('\u0001', 1);
        Field target = made.get(Integer.parseInt(marker.substring(1, end)));
        String name = display(target);
        String member = marker.substring(end + 1);
        for (Frame frame : frames) {
            for (int i = 0; i < frame.fields().size(); i++) {
                Wire.Field entry = frame.fields().get(i);
                if (!entry.name().equals(name)) continue;
                if (i >= frame.position() || origin.get(entry) != target) errors.add("reference to " + name + " resolves to another field");
                return name + member;
            }
        }
        errors.add("reference to " + name + " outside its containers");
        return name + member;
    }

    /// The field's wire with the bits tested on it made a bitfield.
    private Wire finish(Field field) {
        if (field.masks.isEmpty()) return field.wire;
        if (!(field.wire instanceof Wire.Native n)) {
            errors.add("bits tested on " + field.wire);
            return field.wire;
        }
        int width = width(n.name());
        if (width == 0 || n.name().equals("varint") || n.name().equals("varlong")) {
            errors.add("bits tested on a " + n.name());
            return field.wire;
        }
        var names = new String[width];
        for (var entry : field.masks.entrySet()) {
            long mask = entry.getKey();
            for (int bit = 0; bit < width; bit++) if ((mask >> bit & 1) != 0) names[bit] = entry.getValue();
        }
        // Bits the encoder never tests, named by the constants the game sets them with.
        for (int bit = 0; bit < width; bit++) {
            if (names[bit] != null) continue;
            String name = constant(field.value, 1L << bit);
            if (name != null && !field.masks.containsValue(name)) names[bit] = name;
        }
        var members = new ArrayList<Wire.Member>();
        int unused = 0;
        for (int bit = width - 1; bit >= 0; ) {
            String name = names[bit];
            int size = 0;
            while (bit >= 0 && java.util.Objects.equals(names[bit], name)) {
                size++;
                bit--;
            }
            if (name == null) name = unused++ == 0 ? "unused" : "unused" + unused;
            members.add(new Wire.Member(name, size, false));
        }
        return new Wire.Bitfield(members);
    }

    void fields(Scope scope, List<Event> events, Expr base) {
        for (int i = 0; i < events.size(); i++) {
            Event event = events.get(i);
            switch (event) {
                case Event.Write write -> i = write(scope, events, i, base);
                case Event.Loop loop -> i = loop(scope, events, i, base);
                case Event.Cond cond -> {
                    // A condition, then its opposite: one branch.
                    if (i + 1 < events.size() && events.get(i + 1) instanceof Event.Cond next && next.condition().equals(Expr.not(cond.condition()))) {
                        cond(scope, cond.condition(), cond.body(), next.body(), base);
                        i++;
                    } else cond(scope, cond.condition(), cond.body(), null, base);
                }
                case Event.Fork fork -> cond(scope, fork.condition(), fork.then(), fork.otherwise(), base);
                case Event.Select select -> select(scope, select, base);
                case Event.Unknown unknown -> errors.add("unknown: " + unknown.what());
            }
        }
    }

    // Writes.

    private int write(Scope scope, List<Event> events, int index, Expr base) {
        var write = (Event.Write) events.get(index);
        Expr value = Expr.bare(write.value());
        Wire wire = write.type();
        if (wire instanceof Wire.Ref ref) {
            Wire primitive = inline.apply(ref.name());
            if (primitive != null) wire = primitive;
        }
        if (wire.equals(Primitives.BYTES)) {
            bytes(scope, value, base, index == events.size() - 1);
            return index;
        }
        if (isVarint(wire) && value instanceof Expr.Ite ite && index + 1 < events.size() && holder(scope, ite, events.get(index + 1), base)) return index + 1;
        Field field = add(scope, name(value, base), wire, value, write.domain());
        List<Expr> bits = bits(wire, value);
        if (bits != null) {
            field.bits = bits;
            var names = new ArrayList<String>();
            var taken = new LinkedHashSet<String>();
            for (int bit = 0; bit < bits.size(); bit++) {
                String name = bits.get(bit) == null ? "" : name(bits.get(bit), base);
                if (name.isEmpty() || !taken.add(name)) name = "bit" + bit;
                names.add(name);
            }
            String type = ((Wire.Native) wire).name();
            field.wire = new Wire.Bitflags(type.equals("i8") ? "u8" : type, names);
            return index;
        }
        List<Part> parts = packed(wire, value);
        if (parts != null) {
            field.parts = new LinkedHashMap<>();
            // Named after what its parts are members of, as a codec of that value names it, else flags.
            List<String> shared = null;
            for (Part part : parts) {
                var path = path(part.value(), base);
                if (path == null || path.size() < 2) { shared = null; break; }
                var owner = path.subList(0, path.size() - 1);
                if (shared == null) shared = new ArrayList<>(owner);
                int common = 0;
                while (common < shared.size() && common < owner.size() && shared.get(common).equals(owner.get(common))) common++;
                shared = new ArrayList<>(shared.subList(0, common));
                if (shared.isEmpty()) break;
            }
            field.name = rename(scope, field, shared == null || shared.isEmpty() ? "flags" : camel(shared.get(shared.size() - 1)));
            field.path = null;
            var members = new ArrayList<Wire.Member>();
            for (int i = parts.size() - 1; i >= 0; i--) {
                Part part = parts.get(i);
                var path = path(part.value(), base);
                String name = path != null && !path.isEmpty() ? camel(path.get(path.size() - 1)) : name(part.value(), base);
                if (name.isEmpty() || field.parts.containsKey(name)) name = "part" + part.shift();
                field.parts.put(name, part);
                // Java integers are signed, as a chunk or section coordinate packed into a long is: a part
                // wider than a flag unpacks with its sign.
                members.add(new Wire.Member(name, part.width(), !part.bit() && part.width() > 1));
            }
            int low = parts.get(0).shift();
            if (low > 0) members.add(new Wire.Member("unused", low, false));
            field.wire = new Wire.Bitfield(((Wire.Native) wire).name(), members);
            return index;
        }
        Wire.Mapper mapper = enumeration(wire, value, write.domain());
        if (mapper != null) field.wire = mapper;
        return index;
    }

    /// Bytes: after their count, of a length the class holding them checks, or the rest of the packet.
    private void bytes(Scope scope, Expr value, Expr base, boolean last) {
        Field previous = scope.fields.isEmpty() ? null : scope.fields.get(scope.fields.size() - 1);
        if (previous != null && isInteger(previous.wire) && previous.value instanceof Expr.Op count && count.op().equals("count") && collection(count.args().get(0)).equals(collection(value))) {
            previous.wire = new Wire.Buffer(new Wire.CountType(((Wire.Native) previous.wire).name()));
            previous.name = rename(scope, previous, name(value, base));
            return;
        }
        if (value instanceof Expr.Get get) {
            Integer length = checkedLength(get.owner());
            if (length != null) {
                add(scope, name(value, base), new Wire.Buffer(new Wire.Fixed(length)), value, null);
                return;
            }
        }
        if (last && scope.parent == null) {
            add(scope, name(value, base), new Wire.Native("restBuffer"), value, null);
            return;
        }
        errors.add("bytes of unknown length: " + value);
    }

    /// The one array length a class's constructors check, as `bytes.length == 256`.
    private Integer checkedLength(String owner) {
        var node = classes.node(owner);
        if (node == null) return null;
        var lengths = new LinkedHashSet<Integer>();
        for (MethodNode method : node.methods) {
            if (!method.name.equals("<init>")) continue;
            for (AbstractInsnNode insn = method.instructions.getFirst(); insn != null; insn = insn.getNext()) {
                if (insn.getOpcode() != Opcodes.ARRAYLENGTH) continue;
                AbstractInsnNode constant = insn.getNext();
                AbstractInsnNode jump = constant == null ? null : constant.getNext();
                if (jump == null || jump.getOpcode() != Opcodes.IF_ICMPNE && jump.getOpcode() != Opcodes.IF_ICMPEQ) continue;
                Integer length = intConstant(constant);
                if (length != null) lengths.add(length);
            }
        }
        return lengths.size() == 1 ? lengths.iterator().next() : null;
    }

    private static Integer intConstant(AbstractInsnNode insn) {
        int op = insn.getOpcode();
        if (op >= Opcodes.ICONST_M1 && op <= Opcodes.ICONST_5) return op - Opcodes.ICONST_0;
        if (insn instanceof IntInsnNode push && (op == Opcodes.BIPUSH || op == Opcodes.SIPUSH)) return push.operand;
        if (insn instanceof LdcInsnNode ldc && ldc.cst instanceof Integer i) return i;
        return null;
    }

    /// A holder written as a registry id plus one, or zero and the value inline;
    /// or a holder set, as a tag after zero or ids after their count plus one.
    private boolean holder(Scope scope, Expr.Ite ite, Event next, Expr base) {
        boolean zeroWhenTrue;
        Expr other;
        if (isZero(ite.then())) {
            zeroWhenTrue = true;
            other = ite.otherwise();
        } else if (isZero(ite.otherwise())) {
            zeroWhenTrue = false;
            other = ite.then();
        } else return false;
        if (!(other instanceof Expr.Op add) || !add.op().equals("add") || !isOne(add.args().get(1))) return false;
        Expr c = ite.condition();
        List<Event> whenTrue, whenFalse;
        if (next instanceof Event.Cond cond && cond.condition().equals(c)) {
            whenTrue = cond.body();
            whenFalse = List.of();
        } else if (next instanceof Event.Cond cond && cond.condition().equals(Expr.not(c))) {
            whenTrue = List.of();
            whenFalse = cond.body();
        } else if (next instanceof Event.Fork fork && fork.condition().equals(c)) {
            whenTrue = fork.then();
            whenFalse = fork.otherwise();
        } else if (next instanceof Event.Fork fork && fork.condition().equals(Expr.not(c))) {
            whenTrue = fork.otherwise();
            whenFalse = fork.then();
        } else return false;
        List<Event> whenZero = zeroWhenTrue ? whenTrue : whenFalse;
        List<Event> whenId = zeroWhenTrue ? whenFalse : whenTrue;
        Expr id = Expr.bare(add.args().get(0));
        if (whenId.isEmpty() && !whenZero.isEmpty()) {
            Wire inline = value(whenZero, commonBase(whenZero, base), scope, null);
            add(scope, name(holderOf(id), base), new Wire.Holder("id", "value", inline), ite, null);
            return true;
        }
        if (whenId.size() == 1 && whenId.get(0) instanceof Event.Loop ids && whenZero.size() == 1 && whenZero.get(0) instanceof Event.Write tag) {
            Wire element = value(ids.body(), ids.collection() == null ? base : new Expr.Elem(ids.collection()), scope, null);
            Wire tagType = tag.type() instanceof Wire.Ref ref && inline.apply(ref.name()) != null ? inline.apply(ref.name()) : tag.type();
            add(scope, name(ids.collection() == null ? id : ids.collection(), base), new Wire.HolderSet("name", tagType, "ids", element), ite, null);
            return true;
        }
        return false;
    }

    /// What a holder's id is the id of: the holder.
    private static Expr holderOf(Expr id) {
        Expr e = id;
        while (e instanceof Expr.Call c && !c.args().isEmpty()) e = Expr.bare(c.args().get(0));
        while (e instanceof Expr.Call c && c.args().isEmpty() && c.receiver() != null && (c.name().equals("value") || c.name().equals("get"))) e = Expr.bare(c.receiver());
        return e;
    }

    private Field add(Scope scope, String name, Wire wire, Expr value, List<Values.Choice> domain) {
        var field = new Field(unique(scope.fields, name), wire, value, domain);
        field.id = made.size();
        made.add(field);
        // Named after what it writes: the path names it, shortened when the container is done.
        if (value != null) {
            var path = path(value, scope.base);
            if (path != null && !path.isEmpty() && camel(String.join("_", path)).equals(name)) field.path = path;
        }
        scope.fields.add(field);
        return field;
    }

    private static String rename(Scope scope, Field field, String name) {
        var others = new ArrayList<>(scope.fields);
        others.remove(field);
        return unique(others, name);
    }

    private static String unique(List<Field> fields, String name) {
        if (name.isEmpty() && fields.stream().noneMatch(f -> f.name.isEmpty())) return name;
        if (name.isEmpty()) name = "value";
        String result = name;
        for (int i = 2; ; i++) {
            final String candidate = result;
            if (fields.stream().noneMatch(f -> f.name.equals(candidate))) return result;
            result = name + i;
        }
    }

    // Loops.

    private int loop(Scope scope, List<Event> events, int index, Expr base) {
        var loop = (Event.Loop) events.get(index);
        if (!writes(loop.body())) return index;
        Expr element = loop.collection() == null ? base : new Expr.Elem(loop.collection());
        Field previous = scope.fields.isEmpty() ? null : scope.fields.get(scope.fields.size() - 1);
        Expr count = collection(loop.count());
        String name = loop.collection() == null ? name(count, base) : name(loop.collection(), base);
        // A set of enum constants as flags, then something for each one present.
        if (loop.collection() != null && loop.body().size() == 1 && loop.body().get(0) instanceof Event.Select select && Expr.bare(select.key()).equals(new Expr.Elem(loop.collection()))) {
            Field set = find(scope, Expr.bare(loop.collection()));
            if (set != null && set.wire instanceof Wire.Bitflags) {
                for (var entry : select.cases().entrySet()) {
                    if (entry.getValue().isEmpty()) continue;
                    String flag = values.name(entry.getKey());
                    var cases = new LinkedHashMap<String, Wire>();
                    cases.put("true", value(entry.getValue(), commonBase(entry.getValue(), base), scope, null));
                    add(scope, camel(flag), new Wire.Switch(marker(set, flag), cases, null), null, null);
                }
                return index;
            }
        }
        if (previous != null && isInteger(previous.wire) && previous.value != null && collection(previous.value).equals(count)) {
            previous.wire = new Wire.Array(new Wire.CountType(((Wire.Native) previous.wire).name()), value(loop.body(), element, scope, null));
            previous.name = rename(scope, previous, name.isEmpty() ? "values" : name);
            return index;
        }
        // Elements whose first byte has its top bit set while more follow.
        if (loop.body().get(0) instanceof Event.Write first && Expr.bare(first.value()) instanceof Expr.Ite ite && ite.otherwise() instanceof Expr.Op or && or.op().equals("or") && or.args().get(0).equals(ite.then())) {
            var body = new ArrayList<Event>(loop.body());
            body.set(0, new Event.Write(first.type(), ite.then(), first.domain()));
            add(scope, name, new Wire.TopBitTerminated(value(body, element, scope, null)), loop.collection(), null);
            return index;
        }
        // Elements until a byte no element starts with.
        if (index + 1 < events.size() && events.get(index + 1) instanceof Event.Write end && Expr.bare(end.value()) instanceof Expr.Const c && c.value() instanceof Number n && end.type() instanceof Wire.Native nat && (nat.name().equals("i8") || nat.name().equals("u8"))) {
            add(scope, name, new Wire.Sentinel(n.intValue() & 0xFF, hoist(value(loop.body(), element, scope, null), loop.body(), element)), loop.collection(), null);
            return index + 1;
        }
        String part = alias(scope, count);
        if (part != null) {
            add(scope, name, new Wire.Array(new Wire.CountField(part), value(loop.body(), element, scope, null)), loop.collection(), null);
            return index;
        }
        Field counted = find(scope, count);
        if (counted != null) {
            add(scope, name, new Wire.Array(new Wire.CountField(marker(counted, null)), value(loop.body(), element, scope, null)), loop.collection(), null);
            return index;
        }
        if (count instanceof Expr.Const c && c.value() instanceof Number n) {
            add(scope, name, new Wire.Array(new Wire.Fixed(n.intValue()), value(loop.body(), element, scope, null)), loop.collection(), null);
            return index;
        }
        // Only the elements passing a test, after a count of them worked out beforehand.
        if (loop.body().size() == 1 && loop.body().get(0) instanceof Event.Cond filter) {
            for (Field field : scope.fields) {
                if (field.counts || !isInteger(field.wire) || !worked(field.value)) continue;
                field.counts = true;
                Field array = add(scope, name, new Wire.Array(new Wire.CountField(marker(field, null)), value(filter.body(), element, scope, Map.of(filter.condition(), true))), loop.collection(), null);
                field.name = rename(scope, field, array.name + "Count");
                field.path = null;
                return index;
            }
        }
        errors.add("loop without a count on the wire: " + loop.count());
        return index;
    }

    /// One part of an integer packed from parts: a value shifted into place, or one bit set by a condition.
    record Part(Expr value, int shift, int width, boolean bit) {}

    /// An integer written as values shifted into place and bits set by conditions, with at least one
    /// value above the lowest bit: each part a member, from the top bit down. Null when it is not.
    private static List<Part> packed(Wire wire, Expr value) {
        if (!(wire instanceof Wire.Native n) || width(n.name()) == 0) return null;
        var parts = new ArrayList<Part>();
        if (!parts(Expr.bare(value), 0, parts) || parts.size() < 2) return null;
        parts.sort(Comparator.comparingInt(Part::shift));
        int width = width(n.name());
        var result = new ArrayList<Part>();
        for (int i = 0; i < parts.size(); i++) {
            Part part = parts.get(i);
            int next = i + 1 < parts.size() ? parts.get(i + 1).shift() : width;
            int size = part.bit() ? 1 : next - part.shift();
            if (size <= 0 || part.shift() + size > next) return null;
            result.add(new Part(part.value(), part.shift(), size, part.bit()));
        }
        if (result.stream().noneMatch(p -> !p.bit() && p.shift() > 0)) return null;
        return result;
    }

    private static boolean parts(Expr e, int shift, List<Part> out) {
        if (isZero(e)) return true;
        if (e instanceof Expr.Op or && or.op().equals("or") && or.args().size() == 2)
            return parts(Expr.bare(or.args().get(0)), shift, out) && parts(Expr.bare(or.args().get(1)), shift, out);
        if (e instanceof Expr.Op shl && shl.op().equals("shl") && shl.args().get(1) instanceof Expr.Const c && c.value() instanceof Number k)
            return parts(Expr.bare(shl.args().get(0)), shift + k.intValue(), out);
        if (e instanceof Expr.Ite ite) {
            // The same parts either way but one bit: that bit says the condition.
            Object[] then = lowest(ite.then()), otherwise = lowest(ite.otherwise());
            long a = (Long) then[0], b = (Long) otherwise[0], set = a ^ b;
            if (!then[1].equals(otherwise[1]) || Long.bitCount(set) != 1 || (a & b) != 0) return false;
            out.add(new Part((a & set) != 0 ? ite.condition() : Expr.not(ite.condition()), shift + Long.numberOfTrailingZeros(set), 1, true));
            return parts((Expr) then[1], shift, out);
        }
        if (e instanceof Expr.Const) return false;
        out.add(new Part(e, shift, 0, false));
        return true;
    }

    /// A value as its constant low bits and the rest.
    private static Object[] lowest(Expr e) {
        e = Expr.bare(e);
        if (e instanceof Expr.Const c && c.value() instanceof Number n) return new Object[] { n.longValue(), new Expr.Const(0) };
        if (e instanceof Expr.Op or && or.op().equals("or") && or.args().size() == 2) {
            if (or.args().get(0) instanceof Expr.Const c && c.value() instanceof Number n) return new Object[] { n.longValue(), Expr.bare(or.args().get(1)) };
            if (or.args().get(1) instanceof Expr.Const c && c.value() instanceof Number n) return new Object[] { n.longValue(), Expr.bare(or.args().get(0)) };
        }
        return new Object[] { 0L, e };
    }

    /// A choice by a class that a packed part says: the part's value for each class labels its case,
    /// and at most one class, whose value is not a constant, takes the rest. That value, as a loop count
    /// inside the case, is the part.
    private boolean packedChoice(Scope scope, Expr key, Map<Object, List<Event>> cases, List<Event> other, Expr base) {
        for (Scope s = scope; s != null; s = s.parent) {
            for (Field field : s.fields) {
                if (field.parts == null) continue;
                for (var entry : field.parts.entrySet()) {
                    Part part = entry.getValue();
                    if (part.bit() || !Expr.contains(Expr.bare(part.value()), key)) continue;
                    var labels = new LinkedHashMap<Object, String>();
                    Object open = null;
                    Expr opened = null;
                    boolean usable = true;
                    for (Object k : cases.keySet()) {
                        Expr evaluated = evaluate(part.value(), key, k);
                        Long number = evaluated == null ? null : number(evaluated, null);
                        if (number != null && !labels.containsValue(Long.toString(number))) labels.put(k, Long.toString(number));
                        else if (number == null && evaluated != null && open == null && other == null) {
                            open = k;
                            opened = evaluated;
                        } else usable = false;
                    }
                    if (!usable || labels.isEmpty()) continue;
                    String reference = marker(field, entry.getKey());
                    if (opened != null) scope.aliases.put(collection(opened), reference);
                    var wires = new LinkedHashMap<String, Wire>();
                    labels.forEach((k, label) -> wires.put(label, value(cases.get(k), commonBase(cases.get(k), base), scope, null)));
                    Wire fallback = open != null ? value(cases.get(open), commonBase(cases.get(open), base), scope, null) : other == null ? null : value(other, base, scope, null);
                    add(scope, contentName(all(cases), base), new Wire.Switch(reference, wires, fallback), null, null);
                    return true;
                }
            }
        }
        return false;
    }

    /// An element type made a named type after the class whose fields it writes, as the entries of a
    /// sentinel loop are: one type for every packet that writes them.
    private Wire hoist(Wire wire, List<Event> body, Expr element) {
        if (!(wire instanceof Wire.Container)) return wire;
        String owner = null;
        for (Event event : body) if (event instanceof Event.Write w && Expr.bare(w.value()) instanceof Expr.Get g && Expr.bare(g.object()).equals(element)) {
            owner = g.owner();
            break;
        }
        if (owner == null) return wire;
        String name = owner.substring(owner.lastIndexOf('$') + 1);
        name = name.substring(name.lastIndexOf('/') + 1);
        Wire resolved = resolve(wire);
        Wire previous = hoisted.putIfAbsent(name, resolved);
        if (previous != null && !previous.equals(resolved)) errors.add("element type " + name + " written two ways");
        return new Wire.Ref(name);
    }

    /// The packed part a value is, where a choice said so.
    private static String alias(Scope scope, Expr value) {
        Expr wanted = collection(value);
        for (Scope s = scope; s != null; s = s.parent) if (s.aliases.containsKey(wanted)) return s.aliases.get(wanted);
        return null;
    }

    /// Whether a value was worked out by the encoder, as a count of some elements, and not read from the value.
    private static boolean worked(Expr value) {
        Expr e = Expr.bare(value);
        if (e instanceof Expr.Fresh) return true;
        return e instanceof Expr.Ite ite && (worked(ite.then()) && isZero(ite.otherwise()) || worked(ite.otherwise()) && isZero(ite.then()));
    }

    /// A collection with the views of it that have the same elements and count taken away.
    static Expr collection(Expr expr) {
        Expr e = Expr.bare(expr);
        while (true) {
            if (e instanceof Expr.Op op && op.op().equals("count") && op.args().size() == 1) return new Expr.Op("count", List.of(collection(op.args().get(0))));
            if (e instanceof Expr.Call c && c.args().isEmpty() && c.receiver() != null && Set.of("values", "keySet", "entrySet", "stream", "iterator", "toList").contains(c.name())) {
                e = Expr.bare(c.receiver());
                continue;
            }
            if (e instanceof Expr.Call c && c.receiver() == null && c.args().size() == 1 && Set.of("fastIterable", "unmodifiableList", "unmodifiableCollection", "copyOf").contains(c.name())) {
                e = Expr.bare(c.args().get(0));
                continue;
            }
            return e;
        }
    }

    private static boolean writes(List<Event> events) {
        for (Event event : events) {
            boolean writes = switch (event) {
                case Event.Write w -> true;
                case Event.Unknown u -> true;
                case Event.Loop l -> writes(l.body());
                case Event.Cond c -> writes(c.body());
                case Event.Fork f -> writes(f.then()) || writes(f.otherwise());
                case Event.Select s -> s.cases().values().stream().anyMatch(Lower::writes);
            };
            if (writes) return true;
        }
        return false;
    }

    // Conditions.

    private void cond(Scope scope, Expr condition, List<Event> then, List<Event> otherwise, Expr base) {
        condition = rewrite(condition);
        if (!writes(then) && (otherwise == null || !writes(otherwise))) return;
        Field previous = scope.fields.isEmpty() ? null : scope.fields.get(scope.fields.size() - 1);
        // A boolean, then the value when it is true.
        if (otherwise == null && previous != null && previous.wire.equals(new Wire.Native("bool")) && Expr.bare(previous.value).equals(condition)) {
            Expr inner = condition instanceof Expr.Not not && not.value() instanceof Expr.IsNull isNull ? Expr.bare(isNull.value()) : commonBase(then, base);
            if (inner instanceof Expr.Op op && op.op().equals("unwrap")) inner = Expr.bare(op.args().get(0));
            previous.wire = new Wire.Option(value(then, inner, scope, Map.of(condition, true)));
            previous.name = rename(scope, previous, name(inner, base));
            return;
        }
        // Loops over a collection only when it has elements: they write nothing when it has none.
        Expr nonempty = nonempty(condition);
        if (otherwise == null && nonempty != null && then.stream().allMatch(e -> e instanceof Event.Loop l && l.collection() != null && collection(l.collection()).equals(nonempty) || !writes(List.of(e)))) {
            fields(scope, then, base);
            return;
        }
        // Conditions inside conditions: all of them, tested together.
        var chain = new ArrayList<Expr>();
        chain.add(condition);
        List<Event> body = then;
        while (otherwise == null && body.size() == 1 && body.get(0) instanceof Event.Cond inner) {
            chain.add(rewrite(inner.condition()));
            body = inner.body();
        }
        if (otherwise == null && chain.size() > 1) {
            Selector zero = zero(scope, chain);
            if (zero != null) {
                var facts = new HashMap<Expr, Boolean>();
                for (Expr c : chain) facts.put(c, true);
                var cases = new LinkedHashMap<String, Wire>();
                cases.put(zero.label(), Wire.VOID);
                add(scope, contentName(body, base), new Wire.Switch(zero.path(), cases, value(body, commonBase(body, base), scope, facts)), null, null);
                return;
            }
        }
        Selector selector = selector(scope, condition);
        // Branches that each write their own tag first.
        if (selector == null && otherwise != null && union(scope, name(condition, base), List.of(new Case("true", then), new Case("false", otherwise)), base)) return;
        if (selector == null) {
            errors.add("branch on something not on the wire: " + condition);
            return;
        }
        var cases = new LinkedHashMap<String, Wire>();
        Wire whenTrue = value(then, commonBase(then, base), scope, Map.of(condition, true));
        Wire whenFalse = otherwise == null ? Wire.VOID : value(otherwise, commonBase(otherwise, base), scope, Map.of(condition, false));
        Wire fallback;
        if (selector.negated()) {
            cases.put(selector.label(), whenFalse);
            fallback = whenTrue;
        } else {
            cases.put(selector.label(), whenTrue);
            fallback = whenFalse;
        }
        // A switch on the same thing in the fallback is one switch.
        if (fallback instanceof Wire.Switch inner && inner.compareTo().equals(selector.path()) && inner.fallback() == null) {
            inner.cases().forEach(cases::putIfAbsent);
            fallback = null;
        } else if (fallback == Wire.VOID || fallback != null && fallback.equals(Wire.VOID)) fallback = Wire.VOID;
        add(scope, contentName(otherwise == null || selector.negated() ? then : otherwise, base), new Wire.Switch(selector.path(), cases, fallback), null, null);
    }

    /// The collection a condition says has elements, or null.
    private static Expr nonempty(Expr condition) {
        if (condition instanceof Expr.Not not && not.value() instanceof Expr.Op eq && eq.op().equals("eq") && eq.args().get(0) instanceof Expr.Op count && count.op().equals("count") && isZero(eq.args().get(1)))
            return collection(count.args().get(0));
        return null;
    }

    record Selector(String path, String label, boolean negated) {}

    /// The written field a condition tests, and the value it tests for.
    private Selector selector(Scope scope, Expr condition) {
        boolean negated = false;
        Expr c = condition;
        if (c instanceof Expr.Not not) {
            negated = true;
            c = not.value();
        }
        for (Scope s = scope; s != null; s = s.parent) {
            for (int i = s.fields.size() - 1; i >= 0; i--) {
                Field field = s.fields.get(i);
                if (field.value == null) continue;
                Expr written = Expr.bare(field.value);
                if (field.bits != null) {
                    var flags = (Wire.Bitflags) field.wire;
                    for (int bit = 0; bit < field.bits.size(); bit++) {
                        Expr set = field.bits.get(bit);
                        if (set == null) continue;
                        if (set.equals(condition)) return new Selector(marker(field, flags.flags().get(bit)), "true", false);
                        if (Expr.not(set).equals(condition)) return new Selector(marker(field, flags.flags().get(bit)), "true", true);
                    }
                }
                if (written.equals(c) && isBool(field.wire)) return new Selector(marker(field, null), negated ? "false" : "true", false);
                if (c instanceof Expr.Op op && (op.op().equals("eq") || op.op().equals("equals")) && op.args().size() == 2) {
                    Expr left = Expr.bare(op.args().get(0)), right = Expr.bare(op.args().get(1));
                    if (left instanceof Expr.Const) {
                        Expr swap = left;
                        left = right;
                        right = swap;
                    }
                    if (right instanceof Expr.Const k) {
                        if (written.equals(left)) return new Selector(marker(field, null), label(field, k.value()), negated);
                        // An id written plus one.
                        if (written instanceof Expr.Op add && add.op().equals("add") && Expr.bare(add.args().get(0)).equals(left) && add.args().get(1) instanceof Expr.Const j && j.value() instanceof Number jn && k.value() instanceof Number kn)
                            return new Selector(marker(field, null), Long.toString(kn.longValue() + jn.longValue()), negated);
                        // Bits of an integer.
                        if (left instanceof Expr.Op and && and.op().equals("and") && Expr.bare(and.args().get(0)).equals(written) && and.args().get(1) instanceof Expr.Const mask && mask.value() instanceof Number m && k.value() instanceof Number kn && isInteger(field.wire)) {
                            String member = member(field, m.longValue());
                            return new Selector(marker(field, member), Long.toString(kn.longValue() >> Long.numberOfTrailingZeros(m.longValue())), negated);
                        }
                    }
                }
            }
        }
        return zero(scope, List.of(condition));
    }

    /// A field that holds a constant whenever the conditions fail, and something else when they hold:
    /// a count or width written as zero for nothing.
    private Selector zero(Scope scope, List<Expr> chain) {
        for (Scope s = scope; s != null; s = s.parent) {
            for (int i = s.fields.size() - 1; i >= 0; i--) {
                Field field = s.fields.get(i);
                if (field.value == null || !isInteger(field.wire) && !(field.wire instanceof Wire.Mapper)) continue;
                Expr written = Expr.bare(field.value);
                if (!(written instanceof Expr.Ite)) continue;
                Long constant = null;
                boolean holds = true;
                var facts = new HashMap<>(scope.facts);
                for (Expr c : chain) {
                    var failing = new HashMap<>(facts);
                    failing.put(c, false);
                    Expr reduced = reduce(written, failing);
                    if (!(reduced instanceof Expr.Const k) || !(k.value() instanceof Number n) || constant != null && constant != n.longValue()) {
                        holds = false;
                        break;
                    }
                    constant = n.longValue();
                    facts.put(c, true);
                }
                if (!holds || constant == null || reduce(written, facts) instanceof Expr.Const) continue;
                return new Selector(marker(field, null), Long.toString(constant), true);
            }
        }
        return null;
    }

    /// A value with the branches decided by these facts taken.
    private static Expr reduce(Expr value, Map<Expr, Boolean> facts) {
        if (!(value instanceof Expr.Ite ite)) return value;
        Boolean truth = truth(ite.condition(), facts);
        if (truth != null) return reduce(truth ? ite.then() : ite.otherwise(), facts);
        Expr then = reduce(ite.then(), facts), otherwise = reduce(ite.otherwise(), facts);
        return then.equals(otherwise) ? then : new Expr.Ite(ite.condition(), then, otherwise);
    }

    private static Boolean truth(Expr condition, Map<Expr, Boolean> facts) {
        Boolean known = facts.get(condition);
        if (known != null) return known;
        known = facts.get(Expr.not(condition));
        if (known != null) return !known;
        return null;
    }

    /// The name of the bits `mask` picks out of an integer, from the constant the game names them by.
    private String member(Field field, long mask) {
        String name = field.masks.get(mask);
        if (name != null) return name;
        name = constant(field.value, mask);
        if (name == null || field.masks.containsValue(name)) name = "bit" + Long.numberOfTrailingZeros(mask);
        field.masks.put(mask, name);
        return name;
    }

    /// A static constant of the class a value is read from, or a class around it, that equals the mask.
    private String constant(Expr value, long mask) {
        Expr e = Expr.bare(value);
        if (!(e instanceof Expr.Get get)) return null;
        String owner = get.owner();
        var found = new LinkedHashSet<String>();
        while (owner != null) {
            Class<?> type = values.type(owner);
            if (type != null) {
                for (var f : type.getDeclaredFields()) {
                    if (!Modifier.isStatic(f.getModifiers()) || !Modifier.isFinal(f.getModifiers())) continue;
                    if (f.getType() != int.class && f.getType() != byte.class && f.getType() != short.class) continue;
                    if (!f.getName().startsWith("FLAG_") && !f.getName().startsWith("MASK_") && !f.getName().startsWith("BIT_")) continue;
                    try {
                        f.setAccessible(true);
                        if (((Number) f.get(null)).longValue() == mask) found.add(camel(f.getName().substring(f.getName().indexOf('_') + 1).toLowerCase(Locale.ROOT)));
                    } catch (ReflectiveOperationException error) {
                        // not readable
                    }
                }
            }
            if (!found.isEmpty()) break;
            int dollar = owner.lastIndexOf('$');
            owner = dollar < 0 ? null : owner.substring(0, dollar);
        }
        return found.size() == 1 ? found.iterator().next() : null;
    }

    private String label(Field field, Object constant) {
        if (field.wire instanceof Wire.Mapper mapper && constant instanceof Number n && mapper.names().containsKey(n.longValue())) return mapper.names().get(n.longValue());
        Values.Choice choice = choose(field, constant);
        if (choice != null) {
            upgrade(field);
            return choice.name();
        }
        if (constant instanceof Number n) return Long.toString(n.longValue());
        return values.name(constant);
    }

    private Values.Choice choose(Field field, Object constant) {
        var domain = field.domain != null ? field.domain : values.domain(Expr.bare(field.value));
        if (domain == null) return null;
        for (Values.Choice choice : domain) if (choice.value() == constant || choice.value().equals(constant)) return choice;
        return null;
    }

    /// Makes a written key a mapper, so switches can name its values.
    private void upgrade(Field field) {
        if (field.wire instanceof Wire.Mapper) return;
        var domain = field.domain != null ? field.domain : values.domain(Expr.bare(field.value));
        if (domain == null || !(field.wire instanceof Wire.Native n)) return;
        field.wire = Primitives.mapper(n.name(), domain);
    }

    // Choices.

    private void select(Scope scope, Event.Select select, Expr base) {
        select = rewrite(select);
        Expr key = Expr.bare(select.key());
        var cases = new LinkedHashMap<Object, List<Event>>();
        List<Event> other = null;
        for (var entry : select.cases().entrySet()) {
            if ("default".equals(entry.getKey())) other = entry.getValue();
            else cases.put(entry.getKey(), entry.getValue());
        }
        if (other != null && !writes(other)) other = null;
        if (holder(scope, key, cases, base)) return;

        // Bits of an integer.
        if (key instanceof Expr.Op and && and.op().equals("and") && and.args().get(1) instanceof Expr.Const mask && mask.value() instanceof Number m) {
            Field field = find(scope, Expr.bare(and.args().get(0)));
            if (field != null && isInteger(field.wire)) {
                String member = member(field, m.longValue());
                var wires = new LinkedHashMap<String, Wire>();
                int shift = Long.numberOfTrailingZeros(m.longValue());
                cases.forEach((k, events) -> wires.put(Long.toString(((Number) k).longValue() >> shift), value(events, commonBase(events, base), scope, null)));
                add(scope, contentName(all(cases), base), new Wire.Switch(marker(field, member), wires, other == null ? null : value(other, base, scope, null)), null, null);
                return;
            }
        }

        Field field = find(scope, key);
        if (field != null && (field.wire instanceof Wire.Native || field.wire instanceof Wire.Mapper)) {
            var wires = new LinkedHashMap<String, Wire>();
            for (var entry : cases.entrySet()) wires.put(label(field, entry.getKey()), value(entry.getValue(), commonBase(entry.getValue(), base), scope, null));
            add(scope, contentName(all(cases), base), new Wire.Switch(marker(field, null), wires, other == null ? null : value(other, base, scope, null)), null, null);
            return;
        }
        // A key written by a named type: its writes for each value move into the cases.
        if (field != null && field.wire instanceof Wire.Ref ref && described.apply(ref.name()) != null && cases.keySet().stream().noneMatch(k -> k instanceof String)) {
            var events = described.apply(ref.name());
            var unions = new ArrayList<Case>();
            for (var entry : cases.entrySet()) {
                var all = new ArrayList<>(instantiate(events, new Expr.Root(), new Expr.Const(entry.getKey())));
                all.addAll(entry.getValue());
                unions.add(new Case(values.name(entry.getKey()), all));
            }
            scope.fields.remove(field);
            if (union(scope, field.name, unions, base)) return;
            scope.fields.add(field);
        }
        if (packedChoice(scope, key, cases, other, base)) return;
        // A written value worked out from the key: its value for each case names the case.
        Field decided = decided(scope, key, cases.keySet());
        if (decided != null) {
            var numbers = new TreeMap<Long, String>();
            var wires = new LinkedHashMap<String, Wire>();
            for (var entry : cases.entrySet()) {
                Expr evaluated = evaluate(decided.value, key, entry.getKey());
                long number = number(evaluated, decided.domain);
                // A class named by the constant it writes, as an anonymous class is by its enum constant.
                String label = entry.getKey() instanceof String && evaluated instanceof Expr.Const c && c.value() instanceof Enum<?> constant ? values.name(constant) : caseName(entry.getKey());
                numbers.put(number, label);
                wires.put(label, value(entry.getValue(), commonBase(entry.getValue(), base), scope, null));
            }
            if (decided.wire instanceof Wire.Mapper mapper) {
                // Only some values have cases: the rest keep their names.
                var all = new TreeMap<>(mapper.names());
                all.putAll(numbers);
                decided.wire = new Wire.Mapper(mapper.type(), all);
            } else {
                var domain = decided.domain != null ? decided.domain : values.domain(Expr.bare(decided.value));
                var names = domain == null ? new TreeMap<Long, String>() : new TreeMap<>(Primitives.mapper("varint", domain).names());
                names.putAll(numbers);
                decided.wire = new Wire.Mapper(((Wire.Native) decided.wire).name(), names);
            }
            add(scope, contentName(all(cases), base), new Wire.Switch(marker(decided, null), wires, other == null ? null : value(other, base, scope, null)), null, null);
            return;
        }
        // Cases that each write their own tag first.
        var unions = new ArrayList<Case>();
        cases.forEach((k, events) -> unions.add(new Case(caseName(k), events)));
        if (union(scope, "type", unions, base)) return;
        // Cases that all write alike: no choice on the wire.
        if (other == null && !cases.isEmpty()) {
            int before = errors.size();
            var wires = new java.util.HashSet<Wire>();
            for (var events : cases.values()) wires.add(resolve(value(events, base, scope, null)));
            boolean alike = wires.size() == 1 && errors.size() == before;
            while (errors.size() > before) errors.remove(errors.size() - 1);
            if (alike) {
                fields(scope, cases.values().iterator().next(), base);
                return;
            }
        }
        errors.add("choice by something not on the wire: " + key);
    }

    record Case(String label, List<Event> events) {}

    private static List<Event> all(Map<Object, List<Event>> cases) {
        var all = new ArrayList<Event>();
        cases.values().forEach(all::addAll);
        return all;
    }

    /// A holder chosen by its kind: a registry id plus one, or zero and the value inline.
    private boolean holder(Scope scope, Expr key, Map<Object, List<Event>> cases, Expr base) {
        if (cases.size() != 2) return false;
        List<Event> reference = null, direct = null;
        for (var events : cases.values()) {
            if (events.size() == 1 && events.get(0) instanceof Event.Write w && isVarint(w.type()) && Expr.bare(w.value()) instanceof Expr.Op add && add.op().equals("add") && isOne(add.args().get(1))) reference = events;
            else if (!events.isEmpty() && events.get(0) instanceof Event.Write w && isVarint(w.type()) && isZero(Expr.bare(w.value()))) direct = events;
        }
        if (reference == null || direct == null) return false;
        var rest = direct.subList(1, direct.size());
        Expr holder = key instanceof Expr.Call c && c.receiver() != null ? Expr.bare(c.receiver()) : key;
        add(scope, name(holder, base), new Wire.Holder("id", "value", value(rest, commonBase(rest, base), scope, null)), null, null);
        return true;
    }

    /// Cases told apart by the constants each writes first: a tag, or tags nested.
    private boolean union(Scope scope, String name, List<Case> cases, Expr base) {
        Wire type = null;
        var groups = new LinkedHashMap<Long, List<Case>>();
        for (Case c : cases) {
            if (c.events().isEmpty() || !(c.events().get(0) instanceof Event.Write first)) return false;
            Long number = constant(first);
            Wire wire = first.type();
            if (wire instanceof Wire.Ref ref && inline.apply(ref.name()) != null) wire = inline.apply(ref.name());
            if (number == null || type != null && !type.equals(wire) || !(isInteger(wire) || isBool(wire))) return false;
            type = wire;
            groups.computeIfAbsent(number, k -> new ArrayList<>()).add(new Case(c.label(), c.events().subList(1, c.events().size())));
        }
        if (type == null) return false;
        boolean single = groups.values().stream().allMatch(g -> g.size() == 1);
        Field tag = add(scope, name, type, null, null);
        if (single && isInteger(type)) {
            var names = new TreeMap<Long, String>();
            groups.forEach((n, g) -> names.put(n, g.get(0).label()));
            tag.wire = new Wire.Mapper(((Wire.Native) type).name(), names);
        }
        var wires = new LinkedHashMap<String, Wire>();
        for (var group : groups.entrySet()) {
            String label = isBool(type) ? (group.getKey() != 0 ? "true" : "false") : single ? group.getValue().get(0).label() : Long.toString(group.getKey());
            Wire body;
            if (group.getValue().size() == 1) body = value(group.getValue().get(0).events(), base, scope, null);
            else {
                var inner = new Scope(scope, base);
                if (!union(inner, "id", group.getValue(), base)) {
                    scope.fields.remove(tag);
                    return false;
                }
                body = inner.fields.size() == 1 ? finish(inner.fields.get(0)) : container(inner);
            }
            if (!body.equals(Wire.VOID)) wires.put(label, body);
        }
        if (!wires.isEmpty()) add(scope, "data", new Wire.Switch(marker(tag, null), wires, null), null, null);
        return true;
    }

    /// The number a write of a constant puts on the wire.
    private static Long constant(Event.Write write) {
        if (!(Expr.bare(write.value()) instanceof Expr.Const c)) return null;
        return number(c, write.domain());
    }

    private static Long number(Expr value, List<Values.Choice> domain) {
        if (!(value instanceof Expr.Const c) || c.value() == null) return null;
        if (c.value() instanceof Number n) return n.longValue();
        if (domain != null) for (Values.Choice choice : domain) if (choice.value() == c.value() || choice.value().equals(c.value())) return choice.id();
        if (c.value() instanceof Enum<?> e) return (long) e.ordinal();
        return null;
    }

    /// A field whose value is worked out from the key, telling every case apart.
    private Field decided(Scope scope, Expr key, Set<Object> keys) {
        for (Scope s = scope; s != null; s = s.parent) {
            for (int i = s.fields.size() - 1; i >= 0; i--) {
                Field field = s.fields.get(i);
                if (field.value == null || !(field.wire instanceof Wire.Native || field.wire instanceof Wire.Mapper) || !Expr.contains(Expr.bare(field.value), key)) continue;
                var seen = new LinkedHashSet<Long>();
                boolean distinct = true;
                for (Object k : keys) {
                    Long number = number(evaluate(field.value, key, k), field.domain);
                    if (number == null || !seen.add(number)) {
                        distinct = false;
                        break;
                    }
                }
                if (distinct) return field;
            }
        }
        return null;
    }

    /// A value with the key known: a constant, or for a class, what that class's getter returns or its constructors set.
    private Expr evaluate(Expr value, Expr key, Object k) {
        Expr e = Expr.bare(value);
        if (k instanceof String type) {
            if (e instanceof Expr.Call c && c.receiver() != null && Expr.bare(c.receiver()).equals(key) && c.args().isEmpty()) return interpreter.returned(type, c.name(), c.descriptor(), key);
            if (e instanceof Expr.Get g && Expr.bare(g.object()).equals(key)) return interpreter.constructed(type, g.field());
            if (e instanceof Expr.Op op && op.args().size() == 1) {
                Expr inner = evaluate(op.args().get(0), key, k);
                return inner == null ? null : interpreter.simplify(new Expr.Op(op.op(), List.of(inner)));
            }
            return null;
        }
        return interpreter.simplify(Expr.replace(e, key, new Expr.Const(k)));
    }

    /// Events with a value known: what they write for it, branches on it taken.
    private List<Event> instantiate(List<Event> events, Expr from, Expr to) {
        var result = new ArrayList<Event>();
        for (Event event : events) {
            switch (event) {
                case Event.Write w -> result.add(new Event.Write(w.type(), interpreter.simplify(Expr.replace(w.value(), from, to)), w.domain()));
                case Event.Cond c -> {
                    Expr condition = interpreter.simplify(Expr.replace(c.condition(), from, to));
                    var body = instantiate(c.body(), from, to);
                    if (condition instanceof Expr.Const k) {
                        if (truthy(k)) result.addAll(body);
                    } else result.add(new Event.Cond(condition, body));
                }
                case Event.Fork f -> {
                    Expr condition = interpreter.simplify(Expr.replace(f.condition(), from, to));
                    var then = instantiate(f.then(), from, to);
                    var otherwise = instantiate(f.otherwise(), from, to);
                    if (condition instanceof Expr.Const k) result.addAll(truthy(k) ? then : otherwise);
                    else result.add(new Event.Fork(condition, then, otherwise));
                }
                case Event.Select s -> {
                    Expr key = interpreter.simplify(Expr.replace(s.key(), from, to));
                    if (key instanceof Expr.Const k) {
                        List<Event> chosen = null;
                        for (var entry : s.cases().entrySet()) if (entry.getKey() == k.value() || entry.getKey().equals(k.value())) chosen = entry.getValue();
                        if (chosen == null) chosen = s.cases().get("default");
                        if (chosen != null) result.addAll(instantiate(chosen, from, to));
                    } else {
                        var cases = new LinkedHashMap<Object, List<Event>>();
                        s.cases().forEach((k, v) -> cases.put(k, instantiate(v, from, to)));
                        result.add(new Event.Select(key, cases));
                    }
                }
                case Event.Loop l -> result.add(new Event.Loop(interpreter.simplify(Expr.replace(l.count(), from, to)), l.collection() == null ? null : Expr.replace(l.collection(), from, to), instantiate(l.body(), from, to)));
                case Event.Unknown u -> result.add(u);
            }
        }
        return result;
    }

    private static boolean truthy(Expr.Const k) {
        return k.value() instanceof Number n ? n.longValue() != 0 : k.value() != null;
    }

    private String caseName(Object key) {
        if (key instanceof String type && type.contains("/")) {
            String simple = type.substring(type.lastIndexOf('/') + 1);
            return snake(simple.substring(simple.lastIndexOf('$') + 1));
        }
        return values.name(key);
    }

    private static String snake(String name) {
        var result = new StringBuilder();
        for (int i = 0; i < name.length(); i++) {
            char c = name.charAt(i);
            if (Character.isUpperCase(c) && i > 0) result.append('_');
            result.append(Character.toLowerCase(c));
        }
        return result.toString();
    }

    /// The field written with exactly this value, in this container or one around it.
    private static Field find(Scope scope, Expr value) {
        Expr wanted = collection(value);
        for (Scope s = scope; s != null; s = s.parent)
            for (int i = s.fields.size() - 1; i >= 0; i--)
                if (s.fields.get(i).value != null && collection(s.fields.get(i).value).equals(wanted)) return s.fields.get(i);
        return null;
    }

    // What the encoders do not say.

    private static final String PACKED = "net/minecraft/network/chat/MessageSignature$Packed";
    private static final String ENTRY = "net/minecraft/network/protocol/game/ClientboundCommandsPacket$Entry";

    /// Facts the decoders hold and the encoders do not test, read by hand from the decoders:
    /// a packed message signature is in full exactly when its id is -1 (MessageSignature.Packed.read),
    /// and a command node's stub is decided by its type bits and its suggestions by a flag (ClientboundCommandsPacket.read).
    private static Expr rewrite(Expr condition) {
        return switch (condition) {
            case Expr.Not not -> Expr.not(rewrite(not.value()));
            case Expr.IsNull isNull when Expr.bare(isNull.value()) instanceof Expr.Get get && get.owner().equals(PACKED) && get.field().equals("fullSignature") ->
                Expr.not(new Expr.Op("eq", List.of(new Expr.Get(get.object(), PACKED, "id", "I"), new Expr.Const(-1))));
            case Expr.IsNull isNull when Expr.bare(isNull.value()) instanceof Expr.Get get && get.owner().equals(ENTRY) && get.field().equals("stub") ->
                new Expr.Op("eq", List.of(new Expr.Op("and", List.of(new Expr.Get(get.object(), ENTRY, "flags", "I"), new Expr.Const(3))), new Expr.Const(0)));
            case Expr.IsNull isNull when Expr.bare(isNull.value()) instanceof Expr.Get get && get.field().equals("suggestionId") && Expr.bare(get.object()) instanceof Expr.Get stub && stub.owner().equals(ENTRY) && stub.field().equals("stub") ->
                new Expr.Op("eq", List.of(new Expr.Op("and", List.of(new Expr.Get(stub.object(), ENTRY, "flags", "I"), new Expr.Const(16))), new Expr.Const(0)));
            default -> condition;
        };
    }

    private static Event.Select rewrite(Event.Select select) {
        if (Expr.bare(select.key()) instanceof Expr.Get get && get.owner().equals(ENTRY) && get.field().equals("stub")) {
            var types = Map.of(
                "net/minecraft/network/protocol/game/ClientboundCommandsPacket$LiteralNodeStub", 1,
                "net/minecraft/network/protocol/game/ClientboundCommandsPacket$ArgumentNodeStub", 2);
            var cases = new LinkedHashMap<Object, List<Event>>();
            for (var entry : select.cases().entrySet()) {
                Integer type = types.get(entry.getKey());
                if (type == null) throw new IllegalStateException("Command node stub " + entry.getKey());
                cases.put(type, entry.getValue());
            }
            return new Event.Select(new Expr.Op("and", List.of(new Expr.Get(get.object(), ENTRY, "flags", "I"), new Expr.Const(3))), cases);
        }
        return select;
    }

    // Flags.

    /// Flags: an integer made of booleans, each one bit. The condition each bit is set under, or null.
    private static List<Expr> bits(Wire wire, Expr value) {
        if (!isInteger(wire) || !(value instanceof Expr.Ite)) return null;
        var atoms = new ArrayList<Expr>();
        atoms(value, atoms);
        if (atoms.isEmpty() || atoms.size() > 16) return null;
        long base = evaluate(value, atoms, 0);
        if (base < 0) return null;
        var deltas = new long[atoms.size()];
        for (int i = 0; i < atoms.size(); i++) {
            long set = evaluate(value, atoms, 1L << i);
            if (set < 0) return null;
            deltas[i] = set ^ base;
            if (Long.bitCount(deltas[i]) != 1) return null;
        }
        for (long mask = 0; mask < (1L << atoms.size()); mask++) {
            long expected = base;
            for (int i = 0; i < atoms.size(); i++) if ((mask & (1L << i)) != 0) expected ^= deltas[i];
            if (evaluate(value, atoms, mask) != expected) return null;
        }
        int width = 0;
        for (long delta : deltas) width = Math.max(width, 64 - Long.numberOfLeadingZeros(delta));
        var result = new ArrayList<Expr>();
        for (int i = 0; i < width; i++) result.add(null);
        for (int i = 0; i < atoms.size(); i++) {
            boolean inverted = (base & deltas[i]) != 0;
            result.set(Long.numberOfTrailingZeros(deltas[i]), inverted ? Expr.not(atoms.get(i)) : atoms.get(i));
        }
        return result;
    }

    private static void atoms(Expr value, List<Expr> atoms) {
        if (value instanceof Expr.Ite ite) {
            Expr condition = ite.condition() instanceof Expr.Not not ? not.value() : ite.condition();
            if (!atoms.contains(condition)) atoms.add(condition);
            atoms(ite.then(), atoms);
            atoms(ite.otherwise(), atoms);
        } else if (value instanceof Expr.Op op) {
            for (Expr arg : op.args()) atoms(arg, atoms);
        }
    }

    /// The value with each atom true where its bit in `mask` is set, or -1 when it depends on more.
    private static long evaluate(Expr value, List<Expr> atoms, long mask) {
        return switch (value) {
            case Expr.Const c when c.value() instanceof Number n -> n.longValue();
            case Expr.Ite ite -> {
                boolean negated = ite.condition() instanceof Expr.Not;
                Expr condition = negated ? ((Expr.Not) ite.condition()).value() : ite.condition();
                int index = atoms.indexOf(condition);
                boolean truth = ((mask >> index) & 1) != 0;
                yield evaluate(truth != negated ? ite.then() : ite.otherwise(), atoms, mask);
            }
            case Expr.Op op when op.op().equals("or") && op.args().size() == 2 -> {
                long a = evaluate(op.args().get(0), atoms, mask), b = evaluate(op.args().get(1), atoms, mask);
                yield a < 0 || b < 0 ? -1 : a | b;
            }
            case Expr.Op op when op.op().equals("toB") || op.op().equals("toI") -> {
                long a = evaluate(op.args().get(0), atoms, mask);
                yield a < 0 ? -1 : a & 0xFF;
            }
            default -> -1;
        };
    }

    /// An integer written from an enum: a mapper naming each constant by its number.
    private Wire.Mapper enumeration(Wire wire, Expr value, List<Values.Choice> domain) {
        if (!isInteger(wire)) return null;
        String type = ((Wire.Native) wire).name();
        if (domain != null && !domain.isEmpty() && domain.get(0).value() instanceof Enum<?>) return Primitives.mapper(type, domain);
        var own = values.domain(value);
        if (own != null) return Primitives.mapper(type, own);
        if (value instanceof Expr.Op op && op.op().equals("ordinal")) {
            var constants = values.domain(Expr.bare(op.args().get(0)));
            if (constants != null) return Primitives.mapper(type, constants);
        }
        // A number each constant carries: evaluated for every constant.
        Expr variable = null;
        for (Expr part : parts(value)) if (!(part instanceof Expr.Const) && values.domain(part) != null) {
            variable = part;
            break;
        }
        if (variable == null) return null;
        var names = new TreeMap<Long, String>();
        for (Values.Choice choice : values.domain(variable)) {
            Expr result = interpreter.simplify(Expr.replace(value, variable, new Expr.Const(choice.value())));
            if (!(result instanceof Expr.Const c) || !(c.value() instanceof Number n) || names.containsKey(n.longValue())) return null;
            names.put(n.longValue(), choice.name());
        }
        return new Wire.Mapper(type, names);
    }

    private static List<Expr> parts(Expr value) {
        var result = new ArrayList<Expr>();
        result.add(value);
        switch (value) {
            case Expr.Get g -> result.addAll(parts(g.object()));
            case Expr.Call c -> {
                if (c.receiver() != null) result.addAll(parts(c.receiver()));
                c.args().forEach(a -> result.addAll(parts(a)));
            }
            case Expr.Op o -> o.args().forEach(a -> result.addAll(parts(a)));
            case Expr.Cast c -> result.addAll(parts(c.value()));
            default -> {}
        }
        return result;
    }

    static int width(String type) {
        return switch (type) {
            case "i8", "u8" -> 8;
            case "i16", "u16" -> 16;
            case "i32", "u32", "varint" -> 32;
            case "i64", "u64", "varlong" -> 64;
            default -> 0;
        };
    }

    static boolean isInteger(Wire wire) { return wire instanceof Wire.Native n && width(n.name()) > 0; }

    private static boolean isBool(Wire wire) { return wire instanceof Wire.Native n && n.name().equals("bool"); }

    private static boolean isVarint(Wire wire) { return wire instanceof Wire.Native n && n.name().equals("varint"); }

    private static boolean isZero(Expr e) { return e instanceof Expr.Const c && c.value() instanceof Number n && n.longValue() == 0; }

    private static boolean isOne(Expr e) { return e instanceof Expr.Const c && c.value() instanceof Number n && n.longValue() == 1; }

    // Names.

    /// What the values written by these events have in common, to name fields relative to it.
    private static Expr commonBase(List<Event> events, Expr base) {
        if (events.size() == 1 && events.get(0) instanceof Event.Write write) return Expr.bare(write.value());
        return base;
    }

    /// A name for what a branch writes: its only field's, else what all its writes are parts of, or "data".
    private String contentName(List<Event> events, Expr base) {
        var names = new LinkedHashSet<String>();
        List<String> common = null;
        for (Event event : events) if (event instanceof Event.Write write) {
            names.add(name(Expr.bare(write.value()), base));
            var path = path(Expr.bare(write.value()), base);
            if (path == null) common = List.of();
            else if (common == null) common = path;
            else {
                int same = 0;
                while (same < common.size() && same < path.size() && common.get(same).equals(path.get(same))) same++;
                common = common.subList(0, same);
            }
        }
        if (names.size() > 1 && common != null && !common.isEmpty()) return camel(String.join("_", common));
        if (names.size() == 1) {
            String name = names.iterator().next();
            if (!name.isEmpty()) return name;
        }
        return "data";
    }

    /// A field's name: the path from the container's value to what it writes, in camel case.
    String name(Expr value, Expr base) {
        var path = path(value, base);
        if (path == null) return fallback(value);
        return camel(String.join("_", path));
    }

    private String fallback(Expr value) {
        var names = new LinkedHashSet<String>();
        collect(value, names);
        if (names.isEmpty()) return "value";
        return camel(String.join("_", names));
    }

    private void collect(Expr value, Set<String> names) {
        switch (value) {
            case Expr.Get g -> names.add(g.field());
            case Expr.Call c when c.args().isEmpty() && c.receiver() != null -> names.add(accessor(c.name()));
            case Expr.Op o -> o.args().forEach(a -> collect(a, names));
            case Expr.Cast c -> collect(c.value(), names);
            case Expr.Ite i -> {
                collect(i.then(), names);
                collect(i.otherwise(), names);
            }
            case Expr.Elem e -> collect(e.collection(), names);
            case Expr.Not n -> collect(n.value(), names);
            case Expr.IsNull n -> collect(n.value(), names);
            default -> {}
        }
    }

    /// Classes whose parts are one value on the wire: a key is named by what holds it, not its namespace and path.
    private static final Set<String> WHOLE = Set.of(
        "net/minecraft/resources/ResourceKey", "net/minecraft/resources/Identifier", "net/minecraft/resources/ResourceLocation", "net/minecraft/tags/TagKey");

    private boolean sole(String owner, String component) {
        Class<?> type = values.type(owner);
        if (type == null || !type.isRecord()) return false;
        var components = type.getRecordComponents();
        return components.length == 1 && components[0].getName().equals(component);
    }

    private List<String> path(Expr value, Expr base) {
        Expr e = Expr.bare(value);
        if (e.equals(base)) return new ArrayList<>();
        return switch (e) {
            case Expr.Get g when WHOLE.contains(g.owner()) -> path(g.object(), base);
            // An item written by its holder is named after the item, as the holder's accessor call is.
            case Expr.Get g when g.field().equals("builtInRegistryHolder") -> path(g.object(), base);
            // An enum written by its id is named after the enum value.
            case Expr.Get g when g.field().equals("id") && values.type(g.owner()) instanceof Class<?> owner && owner.isEnum() -> path(g.object(), base);
            // A record of one component is that component on the wire: named by what holds it, as its codec is.
            case Expr.Get g when sole(g.owner(), g.field()) && !Expr.bare(g.object()).equals(base) -> path(g.object(), base);
            case Expr.Call c when c.args().isEmpty() && c.receiver() != null && sole(c.owner(), c.name()) && !Expr.bare(c.receiver()).equals(base) -> path(c.receiver(), base);
            case Expr.Call c when c.args().isEmpty() && c.receiver() != null && WHOLE.contains(c.owner()) -> path(c.receiver(), base);
            case Expr.Get g -> append(path(g.object(), base), g.field());
            case Expr.Call c when c.args().isEmpty() && c.receiver() != null -> {
                if (c.name().equals("getKey")) yield append(path(c.receiver(), base), "key");
                // An enum written by its id is named after the enum value.
                if (c.name().equals("getId") && values.type(c.owner()) instanceof Class<?> owner && owner.isEnum()) yield path(c.receiver(), base);
                if (c.name().equals("getValue")) yield append(path(c.receiver(), base), "value");
                // Conversions to the written form keep the name of what they convert.
                if (Set.of("iterator", "entrySet", "values", "keySet", "stream", "value", "get", "toEpochMilli", "getEncoded").contains(c.name())) yield path(c.receiver(), base);
                yield append(path(c.receiver(), base), accessor(c.name()));
            }
            // A conversion taking arguments, as an encoding of a value to text, is named after the one
            // value it converts.
            // A lookup by an enum constant, as a map of settings by kind, is named after the constant.
            case Expr.Call c when (c.name().equals("get") || c.name().equals("getOrDefault")) && c.receiver() != null && !c.args().isEmpty() && c.args().get(0) instanceof Expr.Const k && k.value() instanceof Enum<?> constant ->
                append(path(c.receiver(), base), constant.name().toLowerCase(java.util.Locale.ROOT));
            case Expr.Call c when !c.args().isEmpty() -> {
                var parts = new ArrayList<Expr>(c.args());
                if (c.receiver() != null) parts.add(c.receiver());
                List<String> found = null;
                for (Expr part : parts) {
                    if (part instanceof Expr.Const) continue;
                    var p = path(part, base);
                    if (p == null) continue;
                    if (found != null && !found.equals(p)) yield null;
                    found = p;
                }
                yield found;
            }
            case Expr.Op o when o.args().size() == 1 -> path(o.args().get(0), base);
            case Expr.Op o -> {
                List<String> found = null;
                for (Expr arg : o.args()) {
                    if (arg instanceof Expr.Const) continue;
                    var p = path(arg, base);
                    if (p == null) continue;
                    if (found != null && !found.equals(p)) yield null;
                    found = p;
                }
                yield found;
            }
            case Expr.Ite i -> {
                var a = path(i.then(), base);
                var b = path(i.otherwise(), base);
                if (a != null && (b == null || a.equals(b) || i.otherwise() instanceof Expr.Const)) yield a;
                if (b != null && i.then() instanceof Expr.Const) yield b;
                yield null;
            }
            case Expr.Not n -> path(n.value(), base);
            case Expr.IsNull n -> path(n.value(), base);
            case Expr.Call c when c.receiver() == null && c.args().size() == 1 -> path(c.args().get(0), base);
            // A lookup in a constant table: named after the key.
            case Expr.Call c when c.receiver() instanceof Expr.Const && c.args().size() == 1 -> path(c.args().get(0), base);
            default -> null;
        };
    }

    private static List<String> append(List<String> path, String name) {
        if (path == null) return null;
        path.add(name);
        return path;
    }

    private static String accessor(String method) {
        for (String prefix : new String[] { "get", "is" })
            if (method.startsWith(prefix) && method.length() > prefix.length() && Character.isUpperCase(method.charAt(prefix.length())))
                return Character.toLowerCase(method.charAt(prefix.length())) + method.substring(prefix.length() + 1);
        return method;
    }

    static String camel(String name) {
        var result = new StringBuilder();
        boolean upper = false;
        for (char c : name.toCharArray()) {
            if (c == '_' || c == '/' || c == ':' || c == '.' || c == '-') {
                upper = result.length() > 0;
                continue;
            }
            result.append(upper ? Character.toUpperCase(c) : c);
            upper = false;
        }
        return result.toString();
    }
}

