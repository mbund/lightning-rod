package dev.lightningrod.registry.protocol;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.objectweb.asm.Handle;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.Type;
import org.objectweb.asm.tree.AbstractInsnNode;
import org.objectweb.asm.tree.ClassNode;
import org.objectweb.asm.tree.FieldInsnNode;
import org.objectweb.asm.tree.IincInsnNode;
import org.objectweb.asm.tree.IntInsnNode;
import org.objectweb.asm.tree.InvokeDynamicInsnNode;
import org.objectweb.asm.tree.JumpInsnNode;
import org.objectweb.asm.tree.LdcInsnNode;
import org.objectweb.asm.tree.LookupSwitchInsnNode;
import org.objectweb.asm.tree.MethodInsnNode;
import org.objectweb.asm.tree.MethodNode;
import org.objectweb.asm.tree.MultiANewArrayInsnNode;
import org.objectweb.asm.tree.TableSwitchInsnNode;
import org.objectweb.asm.tree.TypeInsnNode;
import org.objectweb.asm.tree.VarInsnNode;

/// Runs an encoder's bytecode with the encoded value unknown and the encoder itself known,
/// following every path, and records what each path writes.
final class Interpreter {
    /// What to write for a codec the caller describes on its own, a shared named type, or null to read through it.
    interface Codecs {
        Named named(Object codec);
    }

    /// A codec's wire type, and the values the encoded value takes when the type names them.
    record Named(Wire wire, List<Values.Choice> domain) {}

    private static final int STEPS = 4_000_000;
    private static final int DEPTH = 96;
    private static final Object DEFAULT = new Object() { @Override public String toString() { return "default"; } };
    private static final List<Event> CONTINUE = new ArrayList<>();

    private final Classes classes;
    final Values values;
    private final Codecs codecs;
    private int ids;
    private int steps;
    private Object root;

    Interpreter(Classes classes, Values values, Codecs codecs) {
        this.classes = classes;
        this.values = values;
        this.codecs = codecs;
    }

    static final class Frame {
        final Classes.Method method;
        int pc;
        final Expr[] locals;
        final ArrayList<Expr> stack;
        final ArrayList<Boolean> wide;
        final Set<Classes.Loop> inside;
        final Map<Classes.Loop, Entry> entries;
        final Map<Classes.Loop, Integer> widened;

        Frame(Classes.Method method, Expr[] locals) {
            this.method = method;
            this.locals = locals;
            this.stack = new ArrayList<>();
            this.wide = new ArrayList<>();
            this.inside = new HashSet<>();
            this.entries = new HashMap<>();
            this.widened = new HashMap<>();
        }

        Frame(Frame other) {
            this.method = other.method;
            this.pc = other.pc;
            this.locals = other.locals.clone();
            this.stack = new ArrayList<>(other.stack);
            this.wide = new ArrayList<>(other.wide);
            this.inside = new HashSet<>(other.inside);
            this.entries = new HashMap<>(other.entries);
            this.widened = new HashMap<>(other.widened);
        }

        void push(Expr value, boolean isWide) {
            stack.add(value);
            wide.add(isWide);
        }

        Expr pop() {
            wide.remove(wide.size() - 1);
            return stack.remove(stack.size() - 1);
        }

        boolean topWide() { return wide.get(wide.size() - 1); }

        void replace(Expr from, Expr to) {
            for (int i = 0; i < locals.length; i++) locals[i] = Expr.replace(locals[i], from, to);
            stack.replaceAll(e -> Expr.replace(e, from, to));
        }
    }

    /// A frame as it was when its loop was entered, for reading the loop again with what it changes unknown.
    record Entry(Frame frame, int events, int run) {}

    static final class State {
        final ArrayList<Frame> frames = new ArrayList<>();
        final HashMap<Expr, Boolean> facts = new HashMap<>();
        final HashMap<Expr, List<Values.Choice>> domains = new HashMap<>();
        final HashMap<Expr, String> splits = new HashMap<>();
        final HashMap<Integer, HashMap<String, Expr>> objects = new HashMap<>();
        int stopDepth = -1;
        int stopPc = -1;
        int floor = 0;

        State copy() {
            var copy = new State();
            for (Frame frame : frames) copy.frames.add(new Frame(frame));
            copy.facts.putAll(facts);
            copy.domains.putAll(domains);
            copy.splits.putAll(splits);
            objects.forEach((k, v) -> copy.objects.put(k, new HashMap<>(v)));
            copy.stopDepth = stopDepth;
            copy.stopPc = stopPc;
            copy.floor = floor;
            return copy;
        }

        Frame top() { return frames.get(frames.size() - 1); }

        void replace(Expr from, Expr to) {
            for (Frame frame : frames) frame.replace(from, to);
            var facts = new HashMap<>(this.facts);
            this.facts.clear();
            facts.forEach((k, v) -> this.facts.put(Expr.replace(k, from, to), v));
            var domains = new HashMap<>(this.domains);
            this.domains.clear();
            domains.forEach((k, v) -> this.domains.put(Expr.replace(k, from, to), v));
        }
    }

    private int runs;

    /// What `codec.encode(buffer, value)` writes, with the value unknown.
    List<Event> describe(Object codec) {
        steps = 0;
        root = codec;
        Primitives.Codec primitive = Primitives.payload(codec, classes);
        if (primitive == null) primitive = Primitives.codec(codec, classes, values);
        if (primitive != null) return new ArrayList<>(List.of(new Event.Write(primitive.wire(), new Expr.Root(), primitive.domain())));
        Classes.Method method = classes.resolve(Classes.internal(codec.getClass()), "encode", "(Ljava/lang/Object;Ljava/lang/Object;)V");
        if (method == null) throw new IllegalStateException("No encode on " + codec.getClass());
        var state = new State();
        var locals = new Expr[Math.max(3, method.node().maxLocals)];
        locals[0] = new Expr.Const(codec);
        locals[1] = new Expr.Buf();
        locals[2] = new Expr.Root();
        state.frames.add(new Frame(method, locals));
        state.floor = 1;
        var events = run(state);
        if (events == null) throw new IllegalStateException("Every path of " + codec.getClass().getName() + " throws");
        return events;
    }

    /// Called with what a path returns when it leaves the method it was started in.
    private java.util.function.BiConsumer<State, Expr> exit;

    /// What a method returns for a receiver of one known class: the same on every path, or null.
    Expr returned(String type, String name, String descriptor, Expr receiver) {
        Classes.Method method = classes.resolve(type, name, descriptor);
        if (method == null || !readable(method) || Type.getArgumentTypes(descriptor).length != 0) return null;
        var state = new State();
        state.splits.put(Expr.bare(receiver), type);
        var locals = new Expr[Math.max(1, method.node().maxLocals)];
        locals[0] = new Expr.Cast(Expr.bare(receiver), type);
        state.frames.add(new Frame(method, locals));
        state.floor = 1;
        return single(state, (s, value) -> value);
    }

    /// A final field of an abstract class that every constructor sets to the same codec, read on an unknown
    /// object of the class: that value, with the object for `this`. Codecs built per instance from the
    /// constructor's arguments are read the same way whatever the arguments are.
    private Expr settled(State s, Expr object, FieldInsnNode insn) {
        if (object instanceof Expr.New || object instanceof Expr.Buf || object instanceof Expr.Lambda || !insn.desc.equals("Lnet/minecraft/network/codec/StreamCodec;")) return null;
        ClassNode node = classes.node(insn.owner);
        if (node == null || (node.access & Opcodes.ACC_ABSTRACT) == 0) return null;
        boolean fixed = node.fields.stream().anyMatch(x -> x.name.equals(insn.name) && (x.access & (Opcodes.ACC_FINAL | Opcodes.ACC_STATIC)) == Opcodes.ACC_FINAL);
        if (!fixed) return null;
        var self = new Expr[1];
        var objects = new HashMap<Integer, HashMap<String, Expr>>();
        Expr value = constructed(insn.owner, insn.name, self, objects);
        if (value == null) return null;
        // The objects the constructor made, for the codec's own fields.
        objects.forEach((id, fields) -> {
            var copy = new HashMap<String, Expr>();
            fields.forEach((name, v) -> copy.put(name, Expr.replace(v, self[0], Expr.bare(object))));
            s.objects.put(id, copy);
        });
        return Expr.replace(value, self[0], Expr.bare(object));
    }

    /// The value every constructor of a class gives one of its fields, or null when they differ.
    Expr constructed(String type, String field) { return constructed(type, field, new Expr[1], new HashMap<>()); }

    /// As above, with the object made for `this` given in `self` and the fields of the objects made in `objects`.
    private Expr constructed(String type, String field, Expr[] self, HashMap<Integer, HashMap<String, Expr>> objects) {
        ClassNode node = classes.node(type);
        if (node == null) return null;
        var results = new LinkedHashSet<Expr>();
        for (MethodNode m : node.methods) {
            if (!m.name.equals("<init>")) continue;
            Type[] parameters = Type.getArgumentTypes(m.desc);
            var args = new ArrayList<Expr>();
            for (int i = 0; i < parameters.length; i++) args.add(new Expr.Fresh(-1000 - i));
            var made = new Expr.New(++ids, type, m.desc, List.copyOf(args));
            self[0] = made;
            var state = new State();
            var locals = new Expr[Math.max(1 + parameters.length * 2, m.maxLocals)];
            locals[0] = made;
            int slot = 1;
            for (int i = 0; i < parameters.length; i++) {
                locals[slot] = args.get(i);
                slot += parameters[i].getSize();
            }
            state.frames.add(new Frame(classes.method(node, m), locals));
            state.floor = 1;
            Expr value = single(state, (s, returned) -> {
                var fields = s.objects.get(made.id());
                s.objects.forEach((id, v) -> { if (id != made.id()) objects.put(id, new HashMap<>(v)); });
                return fields == null ? null : fields.get(field);
            });
            if (value == null) return null;
            results.add(value);
        }
        return results.size() == 1 ? results.iterator().next() : null;
    }

    private Expr single(State state, java.util.function.BiFunction<State, Expr, Expr> read) {
        var results = new LinkedHashSet<Expr>();
        var nulls = new boolean[1];
        var previous = exit;
        exit = (s, value) -> {
            Expr result = read.apply(s, value);
            if (result == null) nulls[0] = true;
            else results.add(simplify(result));
        };
        try {
            run(state);
        } catch (RuntimeException error) {
            return null;
        } finally {
            exit = previous;
        }
        return !nulls[0] && results.size() == 1 ? results.iterator().next() : null;
    }

    private List<Event> run(State s) {
        int run = ++runs;
        var events = new ArrayList<Event>();
        while (true) {
            if (s.frames.size() < s.floor) return events;
            if (++steps > STEPS) throw new IllegalStateException("Too many steps describing " + root.getClass().getName());
            Frame f = s.top();
            if (s.frames.size() == s.stopDepth && f.pc == s.stopPc) return events;
            enter(f, events.size(), run);
            List<Event> rest;
            try {
                rest = step(s, f, f.method.code()[f.pc], events, run);
            } catch (RuntimeException error) {
                throw new IllegalStateException("At " + f.method.owner().name + "." + f.method.node().name + f.method.node().desc + " #" + f.pc + " " + text(f.method.code()[f.pc]), error);
            }
            if (rest == CONTINUE) continue;
            if (rest == null) return null;
            events.addAll(rest);
            return events;
        }
    }

    private static String text(AbstractInsnNode insn) {
        return switch (insn) {
            case MethodInsnNode m -> "invoke " + m.owner + "." + m.name + m.desc;
            case FieldInsnNode m -> "field " + m.owner + "." + m.name;
            default -> "opcode " + insn.getOpcode();
        };
    }

    private void enter(Frame f, int events, int run) {
        for (Classes.Loop loop : f.method.loops()) {
            boolean in = loop.contains(f.pc);
            if (in && !f.inside.contains(loop)) {
                f.inside.add(loop);
                var snapshot = new Frame(f);
                f.entries.put(loop, new Entry(snapshot, events, run));
            } else if (!in) {
                f.inside.remove(loop);
            }
        }
    }

    private List<Event> step(State s, Frame f, AbstractInsnNode insn, List<Event> events, int run) {
        int op = insn.getOpcode();
        if (op < 0) {
            f.pc++;
            return CONTINUE;
        }
        switch (op) {
            case Opcodes.NOP -> {}
            case Opcodes.ACONST_NULL -> f.push(new Expr.Const(null), false);
            case Opcodes.ICONST_M1, Opcodes.ICONST_0, Opcodes.ICONST_1, Opcodes.ICONST_2, Opcodes.ICONST_3, Opcodes.ICONST_4, Opcodes.ICONST_5 -> f.push(new Expr.Const(op - Opcodes.ICONST_0), false);
            case Opcodes.LCONST_0, Opcodes.LCONST_1 -> f.push(new Expr.Const((long) (op - Opcodes.LCONST_0)), true);
            case Opcodes.FCONST_0, Opcodes.FCONST_1, Opcodes.FCONST_2 -> f.push(new Expr.Const((float) (op - Opcodes.FCONST_0)), false);
            case Opcodes.DCONST_0, Opcodes.DCONST_1 -> f.push(new Expr.Const((double) (op - Opcodes.DCONST_0)), true);
            case Opcodes.BIPUSH, Opcodes.SIPUSH -> f.push(new Expr.Const(((IntInsnNode) insn).operand), false);
            case Opcodes.LDC -> {
                Object constant = ((LdcInsnNode) insn).cst;
                if (constant instanceof Type type) constant = type.getSort() == Type.OBJECT || type.getSort() == Type.ARRAY ? values.type(type.getSort() == Type.ARRAY ? type.getDescriptor() : type.getInternalName()) : constant;
                f.push(new Expr.Const(constant), constant instanceof Long || constant instanceof Double);
            }
            case Opcodes.ILOAD, Opcodes.FLOAD, Opcodes.ALOAD -> f.push(f.locals[((VarInsnNode) insn).var], false);
            case Opcodes.LLOAD, Opcodes.DLOAD -> f.push(f.locals[((VarInsnNode) insn).var], true);
            case Opcodes.ISTORE, Opcodes.FSTORE, Opcodes.ASTORE, Opcodes.LSTORE, Opcodes.DSTORE -> f.locals[((VarInsnNode) insn).var] = f.pop();
            case Opcodes.IINC -> {
                var increment = (IincInsnNode) insn;
                f.locals[increment.var] = arithmetic("add", f.locals[increment.var], new Expr.Const(increment.incr));
            }
            case Opcodes.IALOAD, Opcodes.FALOAD, Opcodes.AALOAD, Opcodes.BALOAD, Opcodes.CALOAD, Opcodes.SALOAD, Opcodes.LALOAD, Opcodes.DALOAD -> {
                Expr index = f.pop(), array = f.pop();
                Expr result;
                if (array instanceof Expr.Const a && index instanceof Expr.Const i && a.value() != null) result = new Expr.Const(Values.arrayGet(a.value(), ((Number) i.value()).intValue()));
                else if (index instanceof Expr.Fresh) result = new Expr.Elem(array);
                else result = new Expr.Op("index", List.of(array, index));
                f.push(result, op == Opcodes.LALOAD || op == Opcodes.DALOAD);
            }
            case Opcodes.IASTORE, Opcodes.FASTORE, Opcodes.AASTORE, Opcodes.BASTORE, Opcodes.CASTORE, Opcodes.SASTORE, Opcodes.LASTORE, Opcodes.DASTORE -> {
                f.pop();
                f.pop();
                f.pop();
            }
            case Opcodes.ARRAYLENGTH -> {
                Expr array = f.pop();
                if (array instanceof Expr.Const a && a.value() != null) f.push(new Expr.Const(java.lang.reflect.Array.getLength(a.value())), false);
                else f.push(new Expr.Op("count", List.of(array)), false);
            }
            case Opcodes.NEWARRAY, Opcodes.ANEWARRAY -> f.push(new Expr.New(++ids, "[", null, List.of(f.pop())), false);
            case Opcodes.MULTIANEWARRAY -> {
                for (int i = 0; i < ((MultiANewArrayInsnNode) insn).dims; i++) f.pop();
                f.push(new Expr.New(++ids, "[", null, List.of()), false);
            }
            case Opcodes.POP -> f.pop();
            case Opcodes.POP2 -> {
                if (!f.topWide()) f.pop();
                f.pop();
            }
            case Opcodes.DUP -> {
                Expr a = f.pop();
                f.push(a, false);
                f.push(a, false);
            }
            case Opcodes.DUP_X1 -> {
                Expr a = f.pop(), b = f.pop();
                f.push(a, false);
                f.push(b, false);
                f.push(a, false);
            }
            case Opcodes.DUP_X2 -> {
                Expr a = f.pop();
                if (f.topWide()) {
                    Expr b = f.pop();
                    f.push(a, false);
                    f.push(b, true);
                    f.push(a, false);
                } else {
                    Expr b = f.pop(), c = f.pop();
                    f.push(a, false);
                    f.push(c, false);
                    f.push(b, false);
                    f.push(a, false);
                }
            }
            case Opcodes.DUP2 -> {
                if (f.topWide()) {
                    Expr a = f.pop();
                    f.push(a, true);
                    f.push(a, true);
                } else {
                    Expr a = f.pop(), b = f.pop();
                    f.push(b, false);
                    f.push(a, false);
                    f.push(b, false);
                    f.push(a, false);
                }
            }
            case Opcodes.DUP2_X1 -> {
                if (f.topWide()) {
                    Expr a = f.pop(), b = f.pop();
                    f.push(a, true);
                    f.push(b, false);
                    f.push(a, true);
                } else {
                    Expr a = f.pop(), b = f.pop(), c = f.pop();
                    f.push(b, false);
                    f.push(a, false);
                    f.push(c, false);
                    f.push(b, false);
                    f.push(a, false);
                }
            }
            case Opcodes.DUP2_X2 -> {
                boolean aWide = f.topWide();
                Expr a = f.pop();
                boolean bWide = f.topWide();
                Expr b = f.pop();
                if (aWide && bWide) {
                    f.push(a, true);
                    f.push(b, true);
                    f.push(a, true);
                } else throw new IllegalStateException("Unsupported dup2_x2");
            }
            case Opcodes.SWAP -> {
                Expr a = f.pop(), b = f.pop();
                f.push(a, false);
                f.push(b, false);
            }
            case Opcodes.IADD, Opcodes.LADD, Opcodes.FADD, Opcodes.DADD -> binary(f, "add", op == Opcodes.LADD || op == Opcodes.DADD);
            case Opcodes.ISUB, Opcodes.LSUB, Opcodes.FSUB, Opcodes.DSUB -> binary(f, "sub", op == Opcodes.LSUB || op == Opcodes.DSUB);
            case Opcodes.IMUL, Opcodes.LMUL, Opcodes.FMUL, Opcodes.DMUL -> binary(f, "mul", op == Opcodes.LMUL || op == Opcodes.DMUL);
            case Opcodes.IDIV, Opcodes.LDIV, Opcodes.FDIV, Opcodes.DDIV -> binary(f, "div", op == Opcodes.LDIV || op == Opcodes.DDIV);
            case Opcodes.IREM, Opcodes.LREM, Opcodes.FREM, Opcodes.DREM -> binary(f, "rem", op == Opcodes.LREM || op == Opcodes.DREM);
            case Opcodes.ISHL, Opcodes.LSHL -> binary(f, "shl", op == Opcodes.LSHL);
            case Opcodes.ISHR, Opcodes.LSHR -> binary(f, "shr", op == Opcodes.LSHR);
            case Opcodes.IUSHR, Opcodes.LUSHR -> binary(f, "ushr", op == Opcodes.LUSHR);
            case Opcodes.IAND, Opcodes.LAND -> binary(f, "and", op == Opcodes.LAND);
            case Opcodes.IOR, Opcodes.LOR -> binary(f, "or", op == Opcodes.LOR);
            case Opcodes.IXOR, Opcodes.LXOR -> binary(f, "xor", op == Opcodes.LXOR);
            case Opcodes.INEG, Opcodes.LNEG, Opcodes.FNEG, Opcodes.DNEG -> {
                boolean isWide = f.topWide();
                f.push(arithmetic("neg", f.pop(), null), isWide);
            }
            case Opcodes.I2L, Opcodes.F2L, Opcodes.D2L -> f.push(convert(f.pop(), "J"), true);
            case Opcodes.I2D, Opcodes.F2D, Opcodes.L2D -> f.push(convert(f.pop(), "D"), true);
            case Opcodes.L2I, Opcodes.F2I, Opcodes.D2I -> f.push(convert(f.pop(), "I"), false);
            case Opcodes.I2F, Opcodes.L2F, Opcodes.D2F -> f.push(convert(f.pop(), "F"), false);
            case Opcodes.I2B -> f.push(convert(f.pop(), "B"), false);
            case Opcodes.I2C -> f.push(convert(f.pop(), "C"), false);
            case Opcodes.I2S -> f.push(convert(f.pop(), "S"), false);
            case Opcodes.LCMP, Opcodes.FCMPL, Opcodes.FCMPG, Opcodes.DCMPL, Opcodes.DCMPG -> {
                Expr b = f.pop(), a = f.pop();
                if (a instanceof Expr.Const x && b instanceof Expr.Const y) {
                    double l = ((Number) x.value()).doubleValue(), r = ((Number) y.value()).doubleValue();
                    if (x.value() instanceof Long xl && y.value() instanceof Long yl) f.push(new Expr.Const(Long.compare(xl, yl)), false);
                    else f.push(new Expr.Const(Double.isNaN(l) || Double.isNaN(r) ? (op == Opcodes.FCMPG || op == Opcodes.DCMPG ? 1 : -1) : Double.compare(l, r) < 0 ? -1 : l == r ? 0 : 1), false);
                } else f.push(new Expr.Op("cmp", List.of(a, b)), false);
            }
            case Opcodes.IFEQ, Opcodes.IFNE, Opcodes.IFLT, Opcodes.IFGE, Opcodes.IFGT, Opcodes.IFLE -> {
                Expr a = f.pop();
                return branch(s, f, compare(op - Opcodes.IFEQ, a, new Expr.Const(0)), ((JumpInsnNode) insn).label, events, run);
            }
            case Opcodes.IF_ICMPEQ, Opcodes.IF_ICMPNE, Opcodes.IF_ICMPLT, Opcodes.IF_ICMPGE, Opcodes.IF_ICMPGT, Opcodes.IF_ICMPLE -> {
                Expr b = f.pop(), a = f.pop();
                return branch(s, f, compare(op - Opcodes.IF_ICMPEQ, a, b), ((JumpInsnNode) insn).label, events, run);
            }
            case Opcodes.IF_ACMPEQ, Opcodes.IF_ACMPNE -> {
                Expr b = f.pop(), a = f.pop();
                Expr same = same(a, b);
                return branch(s, f, op == Opcodes.IF_ACMPEQ ? same : Expr.not(same), ((JumpInsnNode) insn).label, events, run);
            }
            case Opcodes.IFNULL, Opcodes.IFNONNULL -> {
                Expr a = f.pop();
                Expr isNull = a instanceof Expr.Const c ? new Expr.Const(c.value() == null ? 1 : 0) : nonNull(a) ? new Expr.Const(0) : new Expr.IsNull(Expr.bare(a));
                return branch(s, f, op == Opcodes.IFNULL ? isNull : Expr.not(isNull), ((JumpInsnNode) insn).label, events, run);
            }
            case Opcodes.GOTO -> {
                f.pc = f.method.index().get(((JumpInsnNode) insn).label);
                return CONTINUE;
            }
            case Opcodes.TABLESWITCH, Opcodes.LOOKUPSWITCH -> {
                return choose(s, f, insn, events, run);
            }
            case Opcodes.IRETURN, Opcodes.FRETURN, Opcodes.ARETURN, Opcodes.LRETURN, Opcodes.DRETURN, Opcodes.RETURN -> {
                Expr value = op == Opcodes.RETURN ? null : f.pop();
                s.frames.remove(s.frames.size() - 1);
                if (s.frames.size() < s.floor) {
                    if (exit != null) exit.accept(s, value);
                    return List.of();
                }
                if (value != null) s.top().push(value, op == Opcodes.LRETURN || op == Opcodes.DRETURN);
                s.top().pc++;
                return CONTINUE;
            }
            case Opcodes.GETSTATIC -> {
                var field = (FieldInsnNode) insn;
                f.push(new Expr.Const(values.read(null, field.owner, field.name)), wide(field.desc));
            }
            case Opcodes.PUTSTATIC -> f.pop();
            case Opcodes.GETFIELD -> {
                var field = (FieldInsnNode) insn;
                Expr object = f.pop();
                Expr result;
                if (object instanceof Expr.Buf && field.name.equals("source")) result = object;
                else if (object instanceof Expr.New made && s.objects.containsKey(made.id()) && s.objects.get(made.id()).containsKey(field.name)) result = s.objects.get(made.id()).get(field.name);
                else if (object instanceof Expr.Const c && c.value() != null) result = new Expr.Const(values.read(c.value(), field.owner, field.name));
                else if ((result = settled(s, object, field)) == null) result = new Expr.Get(Expr.bare(object), field.owner, field.name, field.desc);
                f.push(result, wide(field.desc));
            }
            case Opcodes.PUTFIELD -> {
                Expr value = f.pop();
                Expr object = f.pop();
                if (object instanceof Expr.New made) s.objects.computeIfAbsent(made.id(), k -> new HashMap<>()).put(((FieldInsnNode) insn).name, value);
            }
            case Opcodes.INVOKEVIRTUAL, Opcodes.INVOKESPECIAL, Opcodes.INVOKESTATIC, Opcodes.INVOKEINTERFACE -> {
                return invoke(s, f, (MethodInsnNode) insn, events);
            }
            case Opcodes.INVOKEDYNAMIC -> dynamic(f, (InvokeDynamicInsnNode) insn);
            case Opcodes.NEW -> f.push(new Expr.New(++ids, ((TypeInsnNode) insn).desc, null, null), false);
            case Opcodes.CHECKCAST -> {
                Expr a = f.pop();
                String type = ((TypeInsnNode) insn).desc;
                f.push(a instanceof Expr.Const || a instanceof Expr.Buf || a instanceof Expr.Lambda || a instanceof Expr.New ? a : new Expr.Cast(Expr.bare(a), type), false);
            }
            case Opcodes.INSTANCEOF -> {
                Expr a = f.pop();
                String type = ((TypeInsnNode) insn).desc;
                if (a instanceof Expr.Const c) {
                    Class<?> target = values.type(type);
                    f.push(new Expr.Const(c.value() != null && target.isInstance(c.value()) ? 1 : 0), false);
                } else if (a instanceof Expr.Buf) {
                    f.push(new Expr.Const(1), false);
                } else f.push(new Expr.InstanceOf(Expr.bare(a), type), false);
            }
            case Opcodes.ATHROW -> {
                return null;
            }
            case Opcodes.MONITORENTER, Opcodes.MONITOREXIT -> f.pop();
            default -> throw new IllegalStateException("Unsupported opcode " + op);
        }
        f.pc++;
        return CONTINUE;
    }

    private static boolean wide(String descriptor) { return descriptor.equals("J") || descriptor.equals("D"); }

    private static boolean nonNull(Expr a) {
        return a instanceof Expr.Buf || a instanceof Expr.New || a instanceof Expr.Lambda;
    }

    private void binary(Frame f, String op, boolean isWide) {
        Expr b = f.pop(), a = f.pop();
        f.push(arithmetic(op, a, b), isWide);
    }

    static Expr arithmetic(String op, Expr a, Expr b) {
        if (a instanceof Expr.Const x && (b == null || b instanceof Expr.Const) && x.value() instanceof Number l) {
            Number r = b == null ? null : (Number) ((Expr.Const) b).value();
            Object result = switch (l) {
                case Integer i -> {
                    int y = r == null ? 0 : r.intValue();
                    yield switch (op) {
                        case "add" -> i + y; case "sub" -> i - y; case "mul" -> i * y; case "div" -> y == 0 ? null : i / y; case "rem" -> y == 0 ? null : i % y;
                        case "shl" -> i << y; case "shr" -> i >> y; case "ushr" -> i >>> y; case "and" -> i & y; case "or" -> i | y; case "xor" -> i ^ y; case "neg" -> -i;
                        default -> null;
                    };
                }
                case Long i -> {
                    long y = r == null ? 0 : r.longValue();
                    yield switch (op) {
                        case "add" -> i + y; case "sub" -> i - y; case "mul" -> i * y; case "div" -> y == 0 ? null : i / y; case "rem" -> y == 0 ? null : i % y;
                        case "shl" -> i << y; case "shr" -> i >> y; case "ushr" -> i >>> y; case "and" -> i & y; case "or" -> i | y; case "xor" -> i ^ y; case "neg" -> -i;
                        default -> null;
                    };
                }
                case Float i -> {
                    float y = r == null ? 0 : r.floatValue();
                    yield switch (op) { case "add" -> i + y; case "sub" -> i - y; case "mul" -> i * y; case "div" -> i / y; case "rem" -> i % y; case "neg" -> -i; default -> null; };
                }
                case Double i -> {
                    double y = r == null ? 0 : r.doubleValue();
                    yield switch (op) { case "add" -> i + y; case "sub" -> i - y; case "mul" -> i * y; case "div" -> i / y; case "rem" -> i % y; case "neg" -> -i; default -> null; };
                }
                default -> null;
            };
            if (result != null) return new Expr.Const(result);
        }
        if (b instanceof Expr.Const y && y.value() instanceof Number n && n.longValue() == 0 && n.doubleValue() == 0 && (op.equals("add") || op.equals("or") || op.equals("xor") || op.equals("sub") || op.equals("shl") || op.equals("shr") || op.equals("ushr"))) return a;
        return new Expr.Op(op, b == null ? List.of(a) : List.of(a, b));
    }

    private static Expr convert(Expr a, String to) {
        if (a instanceof Expr.Const c && c.value() instanceof Number n) {
            return new Expr.Const(switch (to) {
                case "J" -> n.longValue();
                case "D" -> n.doubleValue();
                case "F" -> n.floatValue();
                case "I" -> n.intValue();
                case "B" -> (int) n.byteValue();
                case "C" -> (int) (char) n.intValue();
                case "S" -> (int) n.shortValue();
                default -> throw new IllegalStateException(to);
            });
        }
        return new Expr.Op("to" + to, List.of(a));
    }

    private static final String[] COMPARISONS = { "eq", "ne", "lt", "ge", "gt", "le" };

    /// A comparison of two values, `kind` in the order of ifeq through ifle.
    private Expr compare(int kind, Expr a, Expr b) {
        if (a instanceof Expr.Op cmp && cmp.op().equals("cmp") && b instanceof Expr.Const zero && zero.value() instanceof Integer z && z == 0) {
            a = cmp.args().get(0);
            b = cmp.args().get(1);
        }
        if (a instanceof Expr.Const x && b instanceof Expr.Const y && x.value() instanceof Number l && y.value() instanceof Number r) {
            int c = l instanceof Long || r instanceof Long ? Long.compare(l.longValue(), r.longValue()) : Double.compare(l.doubleValue(), r.doubleValue());
            boolean result = switch (kind) { case 0 -> c == 0; case 1 -> c != 0; case 2 -> c < 0; case 3 -> c >= 0; case 4 -> c > 0; default -> c <= 0; };
            return new Expr.Const(result ? 1 : 0);
        }
        if (b instanceof Expr.Const y && y.value() instanceof Integer z && z == 0 && truth(a)) {
            if (kind == 0) return Expr.not(a);
            if (kind == 1) return a;
        }
        if (kind == 1) return Expr.not(new Expr.Op("eq", List.of(a, b)));
        if (kind == 3) return Expr.not(new Expr.Op("lt", List.of(a, b)));
        if (kind == 5) return Expr.not(new Expr.Op("gt", List.of(a, b)));
        return new Expr.Op(COMPARISONS[kind], List.of(a, b));
    }

    /// Whether a value is a truth value, so `!= 0` adds nothing.
    private boolean truth(Expr a) {
        return switch (a) {
            case Expr.Not n -> true;
            case Expr.IsNull n -> true;
            case Expr.InstanceOf n -> true;
            case Expr.Op o -> Set.of("eq", "lt", "gt", "equals").contains(o.op());
            case Expr.Get g -> g.descriptor().equals("Z");
            case Expr.Call c -> c.descriptor().endsWith(")Z");
            case Expr.Ite i -> truth(i.then()) || truth(i.otherwise());
            default -> false;
        };
    }

    private static Expr same(Expr a, Expr b) {
        if (a instanceof Expr.Const x && b instanceof Expr.Const y) return new Expr.Const(x.value() == y.value() ? 1 : 0);
        if (b instanceof Expr.Const y && y.value() == null) return new Expr.IsNull(Expr.bare(a));
        if (a instanceof Expr.Const x && x.value() == null) return new Expr.IsNull(Expr.bare(b));
        return new Expr.Op("eq", List.of(Expr.bare(a), Expr.bare(b)));
    }

    private Boolean known(State s, Expr condition) {
        if (condition instanceof Expr.Const c) return ((Number) c.value()).intValue() != 0;
        if (condition instanceof Expr.Not n) {
            Boolean inner = known(s, n.value());
            return inner == null ? null : !inner;
        }
        return s.facts.get(condition);
    }

    private static void assume(State s, Expr condition, boolean value) {
        if (condition instanceof Expr.Not n) assume(s, n.value(), !value);
        else if (!(condition instanceof Expr.Const)) s.facts.put(condition, value);
    }

    private List<Event> branch(State s, Frame f, Expr condition, org.objectweb.asm.tree.LabelNode label, List<Event> events, int run) {
        int target = f.method.index().get(label);
        Boolean decided = known(s, condition);
        if (decided != null) {
            f.pc = decided ? target : f.pc + 1;
            return CONTINUE;
        }
        Classes.Loop loop = exitTest(f, target);
        if (loop != null) {
            Integer test = f.widened.get(loop);
            if (test == null) {
                Entry entry = f.entries.get(loop);
                if (entry == null || entry.run() != run) throw new IllegalStateException("Loop entered on another path");
                while (events.size() > entry.events()) events.remove(events.size() - 1);
                var restored = new Frame(entry.frame());
                for (int i = 0; i < Math.min(restored.locals.length, loop.stored().length); i++) if (loop.stored()[i]) restored.locals[i] = new Expr.Fresh(++ids);
                restored.widened.put(loop, f.pc);
                restored.inside.add(loop);
                s.frames.set(s.frames.size() - 1, restored);
                return CONTINUE;
            }
            if (test == f.pc) {
                int inside = loop.contains(target) ? target : f.pc + 1;
                int outside = inside == target ? f.pc + 1 : target;
                Expr stay = inside == target ? condition : Expr.not(condition);
                State body = s.copy();
                body.top().pc = inside;
                body.stopDepth = body.frames.size();
                body.stopPc = f.pc;
                body.floor = body.frames.size();
                assume(body, stay, true);
                List<Event> iteration = run(body);
                events.add(loopEvent(stay, iteration == null ? List.of() : iteration));
                f.pc = outside;
                return CONTINUE;
            }
        }
        State taken = s.copy();
        taken.top().pc = target;
        assume(taken, condition, true);
        f.pc++;
        assume(s, condition, false);
        List<Event> then = run(taken);
        List<Event> otherwise = run(s);
        if (then == null && otherwise == null) return null;
        return Event.merge(condition, then, otherwise);
    }

    private static Classes.Loop exitTest(Frame f, int target) {
        Classes.Loop best = null;
        for (Classes.Loop loop : f.method.loops()) {
            if (!loop.contains(f.pc)) continue;
            if (loop.contains(target) == loop.contains(f.pc + 1)) continue;
            if (best == null || loop.end() - loop.start() < best.end() - best.start()) best = loop;
        }
        return best;
    }

    private Event loopEvent(Expr stay, List<Event> body) {
        Expr condition = Expr.bare(stay);
        if (condition instanceof Expr.Call call && call.name().equals("hasNext") && call.receiver() instanceof Expr.Call iterator && iterator.name().equals("iterator"))
            return new Event.Loop(count(iterator.receiver()), iterator.receiver(), body);
        if (condition instanceof Expr.Op op && op.op().equals("lt") && op.args().get(0) instanceof Expr.Fresh) {
            Expr bound = op.args().get(1);
            Expr collection = bound instanceof Expr.Op count && count.op().equals("count") ? count.args().get(0) : null;
            return new Event.Loop(bound, collection, body);
        }
        if (condition instanceof Expr.Not not && not.value() instanceof Expr.Op op && op.op().equals("lt") && op.args().get(1) instanceof Expr.Fresh) {
            Expr bound = op.args().get(0);
            Expr collection = bound instanceof Expr.Op count && count.op().equals("count") ? count.args().get(0) : null;
            return new Event.Loop(bound, collection, body);
        }
        return new Event.Loop(stay, null, body);
    }

    private static Expr count(Expr collection) { return new Expr.Op("count", List.of(collection)); }

    private List<Event> choose(State s, Frame f, AbstractInsnNode insn, List<Event> events, int run) {
        Expr key = f.pop();
        List<Integer> keys = new ArrayList<>();
        List<org.objectweb.asm.tree.LabelNode> labels;
        org.objectweb.asm.tree.LabelNode fallback;
        if (insn instanceof TableSwitchInsnNode table) {
            for (int k = table.min; k <= table.max; k++) keys.add(k);
            labels = table.labels;
            fallback = table.dflt;
        } else {
            var lookup = (LookupSwitchInsnNode) insn;
            keys.addAll(lookup.keys);
            labels = lookup.labels;
            fallback = lookup.dflt;
        }
        if (key instanceof Expr.Const c) {
            int k = ((Number) c.value()).intValue();
            int at = keys.indexOf(k);
            f.pc = f.method.index().get(at < 0 ? fallback : labels.get(at));
            return CONTINUE;
        }
        Expr variable = domainVariable(s, key);
        if (variable != null) {
            f.push(key, false);
            return split(s, variable, events);
        }
        if (key instanceof Expr.Op type && type.op().startsWith("typeSwitch")) {
            var cases = new LinkedHashMap<Object, List<Event>>();
            Expr subject = type.args().get(0);
            @SuppressWarnings("unchecked")
            List<Object> options = (List<Object>) ((Expr.Const) type.args().get(2)).value();
            for (int i = 0; i < keys.size(); i++) {
                int k = keys.get(i);
                if (k < 0 || k >= options.size()) continue;
                State branch = s.copy();
                branch.top().pc = f.method.index().get(labels.get(i));
                Object option = options.get(k);
                if (option instanceof Type t) assume(branch, new Expr.InstanceOf(subject, t.getInternalName()), true);
                cases.put(option instanceof Type t ? t.getInternalName() : option, run(branch));
            }
            f.pc = f.method.index().get(fallback);
            cases.put(DEFAULT, run(s));
            return Event.select(subject, cases);
        }
        var cases = new LinkedHashMap<Object, List<Event>>();
        for (int i = 0; i < keys.size(); i++) {
            State branch = s.copy();
            branch.top().pc = f.method.index().get(labels.get(i));
            assume(branch, new Expr.Op("eq", List.of(key, new Expr.Const(keys.get(i)))), true);
            cases.put(keys.get(i), run(branch));
        }
        f.pc = f.method.index().get(fallback);
        cases.put(DEFAULT, run(s));
        return Event.select(key, cases);
    }

    /// A part of `expr` that takes finitely many values, to try each.
    private Expr domainVariable(State s, Expr expr) {
        for (Expr candidate : parts(expr)) {
            if (candidate instanceof Expr.Const || candidate instanceof Expr.Buf) continue;
            if (s.domains.containsKey(candidate) || values.domain(candidate) != null) return candidate;
        }
        return null;
    }

    private static List<Expr> parts(Expr expr) {
        var result = new ArrayList<Expr>();
        result.add(expr);
        switch (expr) {
            case Expr.Call c -> {
                if (c.receiver() != null) result.addAll(parts(c.receiver()));
                c.args().forEach(a -> result.addAll(parts(a)));
            }
            case Expr.Op o -> o.args().forEach(a -> result.addAll(parts(a)));
            case Expr.Cast c -> result.addAll(parts(c.value()));
            case Expr.Get g -> result.addAll(parts(g.object()));
            case Expr.Elem e -> result.addAll(parts(e.collection()));
            case Expr.New n -> { if (n.args() != null) n.args().forEach(a -> result.addAll(parts(a))); }
            case Expr.Lambda l -> l.captured().forEach(a -> result.addAll(parts(a)));
            case Expr.Not n -> result.addAll(parts(n.value()));
            default -> {}
        }
        return result;
    }

    private List<Values.Choice> domainOf(State s, Expr variable) {
        var explicit = s.domains.get(variable);
        return explicit != null ? explicit : values.domain(variable);
    }

    /// Runs the current instruction again once per value `variable` takes.
    private List<Event> split(State s, Expr variable, List<Event> events) {
        var cases = new LinkedHashMap<Object, List<Event>>();
        for (Values.Choice choice : domainOf(s, variable)) {
            State branch = s.copy();
            branch.replace(variable, new Expr.Const(choice.value()));
            simplify(branch);
            cases.put(choice.value(), run(branch));
        }
        return Event.select(variable, cases);
    }

    /// Runs the current instruction again once per class the receiver can be.
    private List<Event> splitClasses(State s, Expr variable, List<String> types) {
        var cases = new LinkedHashMap<Object, List<Event>>();
        for (String type : types) {
            State branch = s.copy();
            branch.replace(variable, new Expr.Cast(variable, type));
            branch.splits.put(variable, type);
            assume(branch, new Expr.InstanceOf(variable, type), true);
            cases.put(type, run(branch));
        }
        return Event.select(variable, cases);
    }

    /// Every value in the state worked out again where what it depends on became known.
    private void simplify(State s) {
        for (Frame frame : s.frames) {
            for (int i = 0; i < frame.locals.length; i++) frame.locals[i] = simplify(frame.locals[i]);
            frame.stack.replaceAll(this::simplify);
        }
    }

    Expr simplify(Expr e) {
        if (e == null) return null;
        return switch (e) {
            case Expr.Get g -> {
                Expr object = simplify(g.object());
                if (object instanceof Expr.Const c && c.value() != null) {
                    try {
                        yield new Expr.Const(values.read(c.value(), g.owner(), g.field()));
                    } catch (RuntimeException error) {
                        yield new Expr.Get(object, g.owner(), g.field(), g.descriptor());
                    }
                }
                yield object == g.object() ? g : new Expr.Get(object, g.owner(), g.field(), g.descriptor());
            }
            case Expr.Call c -> {
                Expr receiver = simplify(c.receiver());
                var args = c.args().stream().map(this::simplify).toList();
                boolean known = (receiver == null || receiver instanceof Expr.Const r && r.value() != null) && args.stream().allMatch(a -> a instanceof Expr.Const);
                if (known && (Classes.readable(c.owner()) || c.owner().startsWith("java/util/"))) {
                    try {
                        var concrete = new ArrayList<Object>();
                        for (Expr a : args) concrete.add(((Expr.Const) a).value());
                        yield new Expr.Const(values.call(c.owner(), c.name(), c.descriptor(), receiver == null ? null : ((Expr.Const) receiver).value(), concrete));
                    } catch (Throwable error) {
                        // left as it is
                    }
                }
                yield new Expr.Call(receiver, c.owner(), c.name(), c.descriptor(), args);
            }
            case Expr.Cast c -> {
                Expr value = simplify(c.value());
                yield value instanceof Expr.Const ? value : new Expr.Cast(value, c.type());
            }
            case Expr.Op o -> {
                var args = o.args().stream().map(this::simplify).toList();
                if (args.stream().allMatch(a -> a instanceof Expr.Const)) {
                    Object a = ((Expr.Const) args.get(0)).value();
                    Expr folded = switch (o.op()) {
                        case "ordinal" -> a instanceof Enum<?> x ? new Expr.Const(x.ordinal()) : null;
                        case "index" -> a != null && a.getClass().isArray() && args.get(1) instanceof Expr.Const i && i.value() instanceof Number n ? new Expr.Const(Values.arrayGet(a, n.intValue())) : null;
                        case "name" -> a instanceof Enum<?> x ? new Expr.Const(x.name()) : null;
                        case "count" -> a instanceof java.util.Collection<?> x ? new Expr.Const(x.size())
                            : a instanceof java.util.Map<?, ?> x ? new Expr.Const(x.size())
                            : a != null && a.getClass().isArray() ? new Expr.Const(java.lang.reflect.Array.getLength(a)) : null;
                        case "unwrap" -> a instanceof java.util.Optional<?> x ? new Expr.Const(Values.normalize(x.orElse(null))) : null;
                        case "equals" -> new Expr.Const(java.util.Objects.equals(a, ((Expr.Const) args.get(1)).value()) ? 1 : 0);
                        case "eq" -> new Expr.Const(a == ((Expr.Const) args.get(1)).value() || a instanceof Number && a.equals(((Expr.Const) args.get(1)).value()) ? 1 : 0);
                        default -> {
                            if (args.size() > 2) yield null;
                            Expr result = arithmetic(o.op(), args.get(0), args.size() > 1 ? args.get(1) : null);
                            yield result instanceof Expr.Const ? result : null;
                        }
                    };
                    if (folded != null) yield folded;
                }
                yield new Expr.Op(o.op(), args);
            }
            case Expr.IsNull n -> {
                Expr value = simplify(n.value());
                yield value instanceof Expr.Const c ? new Expr.Const(c.value() == null ? 1 : 0) : new Expr.IsNull(value);
            }
            case Expr.Not n -> Expr.not(simplify(n.value()));
            case Expr.InstanceOf i -> {
                Expr value = simplify(i.value());
                if (value instanceof Expr.Const c) {
                    Class<?> type = values.type(i.type());
                    yield new Expr.Const(c.value() != null && type != null && type.isInstance(c.value()) ? 1 : 0);
                }
                yield new Expr.InstanceOf(value, i.type());
            }
            case Expr.Ite i -> {
                Expr condition = simplify(i.condition());
                if (condition instanceof Expr.Const c) yield simplify(((Number) c.value()).intValue() != 0 ? i.then() : i.otherwise());
                yield Expr.ite(condition, simplify(i.then()), simplify(i.otherwise()));
            }
            case Expr.New n -> {
                if (n.args() == null || n.descriptor() == null || n.type().startsWith("[")) yield n;
                var args = n.args().stream().map(this::simplify).toList();
                if (args.stream().allMatch(a -> a instanceof Expr.Const)) {
                    try {
                        var concrete = new ArrayList<Object>();
                        for (Expr a : args) concrete.add(((Expr.Const) a).value());
                        yield new Expr.Const(values.construct(n.type(), n.descriptor(), concrete));
                    } catch (Throwable error) {
                        // left as it is
                    }
                }
                yield new Expr.New(n.id(), n.type(), n.descriptor(), args);
            }
            case Expr.Lambda l -> new Expr.Lambda(l.sam(), l.owner(), l.name(), l.descriptor(), l.tag(), l.captured().stream().map(this::simplify).toList());
            default -> e;
        };
    }

    private void dynamic(Frame f, InvokeDynamicInsnNode insn) {
        Type[] arguments = Type.getArgumentTypes(insn.desc);
        var args = new Expr[arguments.length];
        for (int i = arguments.length - 1; i >= 0; i--) args[i] = f.pop();
        String bootstrap = insn.bsm.getOwner() + "." + insn.bsm.getName();
        switch (bootstrap) {
            case "java/lang/invoke/LambdaMetafactory.metafactory", "java/lang/invoke/LambdaMetafactory.altMetafactory" -> {
                Handle handle = (Handle) insn.bsmArgs[1];
                f.push(new Expr.Lambda(insn.name, handle.getOwner(), handle.getName(), handle.getDesc(), handle.getTag(), List.of(args)), false);
            }
            case "java/lang/invoke/StringConcatFactory.makeConcatWithConstants" -> f.push(new Expr.Op("concat", List.of(args)), false);
            case "java/lang/runtime/SwitchBootstraps.typeSwitch", "java/lang/runtime/SwitchBootstraps.enumSwitch" -> {
                List<Object> options = Arrays.asList(insn.bsmArgs);
                Expr subject = args[0];
                if (subject instanceof Expr.Const c && args[1] instanceof Expr.Const restart) {
                    int start = ((Number) restart.value()).intValue();
                    int result = -1;
                    if (c.value() != null) {
                        result = options.size();
                        for (int i = start; i < options.size(); i++) {
                            Object option = options.get(i);
                            boolean match = option instanceof Type t ? values.type(t.getInternalName()).isInstance(c.value())
                                : option instanceof String name && c.value() instanceof Enum<?> e ? e.name().equals(name)
                                : option instanceof Integer n && c.value() instanceof Number v ? v.intValue() == n
                                : java.util.Objects.equals(option, c.value());
                            if (match) {
                                result = i;
                                break;
                            }
                        }
                    }
                    f.push(new Expr.Const(result), false);
                } else {
                    f.push(new Expr.Op("typeSwitch", List.of(subject, args[1], new Expr.Const(options))), false);
                }
            }
            case "java/lang/runtime/ObjectMethods.bootstrap" -> {
                Type returned = Type.getReturnType(insn.desc);
                f.push(new Expr.Call(args.length > 0 ? args[0] : null, "java/lang/Object", insn.name, insn.desc, List.of(args).subList(Math.min(1, args.length), args.length)), wide(returned.getDescriptor()));
            }
            default -> throw new IllegalStateException("Unsupported invokedynamic " + bootstrap);
        }
    }

    private List<Event> invoke(State s, Frame f, MethodInsnNode insn, List<Event> events) {
        Type[] arguments = Type.getArgumentTypes(insn.desc);
        Type returned = Type.getReturnType(insn.desc);
        var args = new ArrayList<Expr>(arguments.length);
        for (int i = 0; i < arguments.length; i++) args.add(null);
        for (int i = arguments.length - 1; i >= 0; i--) args.set(i, f.pop());
        Expr receiver = insn.getOpcode() == Opcodes.INVOKESTATIC ? null : f.pop();
        Outcome outcome = call(s, f, insn.getOpcode(), insn.owner, insn.name, insn.desc, receiver, args, events);
        switch (outcome) {
            case Outcome.Value v -> {
                if (returned.getSort() != Type.VOID) f.push(v.value(), returned.getSize() == 2);
                f.pc++;
                return CONTINUE;
            }
            case Outcome.Entered e -> {
                return CONTINUE;
            }
            case Outcome.Rest r -> {
                return r.events();
            }
            case Outcome.Retry r -> {
                if (receiver != null) f.push(receiver, false);
                for (int i = 0; i < args.size(); i++) f.push(args.get(i), arguments[i].getSize() == 2);
                return r.types() != null ? splitClasses(s, r.variable(), r.types()) : split(s, r.variable(), events);
            }
        }
    }

    sealed interface Outcome {
        record Value(Expr value) implements Outcome {}
        record Entered() implements Outcome {}
        record Rest(List<Event> events) implements Outcome {}
        record Retry(Expr variable, List<String> types) implements Outcome {}
    }

    private static final Outcome NONE = new Outcome.Value(null);

    private Outcome call(State s, Frame f, int opcode, String owner, String name, String descriptor, Expr receiver, List<Expr> args, List<Event> events) {
        Type returned = Type.getReturnType(descriptor);
        boolean buffer = receiver instanceof Expr.Buf || (opcode == Opcodes.INVOKESTATIC && args.stream().anyMatch(a -> a instanceof Expr.Buf));

        // A call on null throws: the path never finishes.
        if (receiver instanceof Expr.Const c0 && c0.value() == null && opcode != Opcodes.INVOKESTATIC) return new Outcome.Rest(null);

        if (receiver instanceof Expr.Lambda lambda && name.equals(lambda.sam())) {
            var all = new ArrayList<Expr>(lambda.captured());
            all.addAll(args);
            return switch (lambda.tag()) {
                case Opcodes.H_INVOKESTATIC -> call(s, f, Opcodes.INVOKESTATIC, lambda.owner(), lambda.name(), lambda.descriptor(), null, all, events);
                case Opcodes.H_INVOKEVIRTUAL, Opcodes.H_INVOKEINTERFACE, Opcodes.H_INVOKESPECIAL ->
                    call(s, f, lambda.tag() == Opcodes.H_INVOKEINTERFACE ? Opcodes.INVOKEINTERFACE : lambda.tag() == Opcodes.H_INVOKESPECIAL ? Opcodes.INVOKESPECIAL : Opcodes.INVOKEVIRTUAL, lambda.owner(), lambda.name(), lambda.descriptor(), all.get(0), all.subList(1, all.size()), events);
                case Opcodes.H_NEWINVOKESPECIAL -> new Outcome.Value(new Expr.New(++ids, lambda.owner(), lambda.descriptor(), List.copyOf(all)));
                default -> throw new IllegalStateException("Lambda tag " + lambda.tag());
            };
        }

        if (name.equals("<init>")) return construct(s, f, owner, descriptor, receiver, args);

        if (buffer) {
            Wire wire = Primitives.write(owner, name, descriptor, args, values);
            if (wire != null) {
                Expr value = Primitives.written(name, descriptor, receiver, args);
                events.add(new Event.Write(wire, value));
                return returned.getSort() == Type.VOID ? NONE : new Outcome.Value(receiver);
            }
        }

        if (name.equals("encode") && receiver instanceof Expr.Const c && c.value() != null && args.size() == 2 && args.get(0) instanceof Expr.Buf && (c.value() != root || s.frames.size() > 1)) {
            Primitives.Codec codec = Primitives.payload(c.value(), classes);
            if (codec == null) codec = Primitives.codec(c.value(), classes, values);
            if (codec != null) {
                events.add(new Event.Write(codec.wire(), args.get(1), codec.domain()));
                if (codec.domain() != null) s.domains.put(Expr.bare(args.get(1)), codec.domain());
                return NONE;
            }
            Named named = codecs.named(c.value());
            if (named != null) {
                events.add(new Event.Write(named.wire(), args.get(1), named.domain()));
                if (named.domain() != null) s.domains.put(Expr.bare(args.get(1)), named.domain());
                return NONE;
            }
        }

        // A lookup in a table of ids with an unknown key: the id stays symbolic and the key takes the table's entries,
        // split on only when something the key decides is read.
        if ((name.equals("getId") || name.equals("getInt")) && args.size() == 1 && !(args.get(0) instanceof Expr.Const) && receiver instanceof Expr.Const table && table.value() != null) {
            Expr key = Expr.bare(args.get(0));
            var domain = s.domains.containsKey(key) ? null : values.table(table.value(), f.method.owner().name);
            if (domain != null || s.domains.containsKey(key)) {
                if (domain != null) s.domains.put(key, domain);
                return new Outcome.Value(new Expr.Call(receiver, owner, name, descriptor, List.of(key)));
            }
        }

        Outcome builtin = Builtins.call(this, s, f, opcode, owner, name, descriptor, receiver, args, events);
        if (builtin != null) return builtin;

        boolean known = (receiver == null || receiver instanceof Expr.Const) && args.stream().allMatch(a -> a instanceof Expr.Const);
        if (known) {
            Object target = receiver == null ? null : ((Expr.Const) receiver).value();
            var concrete = new ArrayList<Object>();
            for (Expr a : args) concrete.add(((Expr.Const) a).value());
            if (opcode == Opcodes.INVOKESPECIAL || target == null && opcode != Opcodes.INVOKESTATIC) {
                // super calls and calls on null are read, not run
            } else {
                try {
                    Object result = values.call(owner, name, descriptor, target, concrete);
                    return new Outcome.Value(returned.getSort() == Type.VOID ? null : new Expr.Const(result));
                } catch (Throwable error) {
                    return new Outcome.Rest(null);
                }
            }
        }

        if (receiver instanceof Expr.Buf && !Classes.readable(owner)) {
            events.add(new Event.Unknown("buffer call " + owner + "." + name + descriptor));
            return returned.getSort() == Type.VOID ? NONE : new Outcome.Value(new Expr.Call(receiver, owner, name, descriptor, List.copyOf(args)));
        }

        Classes.Method method = target(s, opcode, owner, name, descriptor, receiver);
        if (receiver != null && !(receiver instanceof Expr.Const) && Primitives.EXTENSIONS.contains(staticType(s, owner, receiver)) && args.stream().anyMatch(a -> a instanceof Expr.Buf)) {
            events.add(new Event.Write(new Wire.Native("restBuffer"), Expr.bare(receiver)));
            return NONE;
        }
        if (method == null) {
            Expr variable = receiver == null ? null : domainVariable(s, Expr.bare(receiver));
            if (variable != null && opcode != Opcodes.INVOKESTATIC && opcode != Opcodes.INVOKESPECIAL) return new Outcome.Retry(variable, null);
            if (receiver != null && !(receiver instanceof Expr.Const) && !(receiver instanceof Expr.Buf) && !(receiver instanceof Expr.Lambda) && !s.splits.containsKey(Expr.bare(receiver)) && opcode != Opcodes.INVOKESTATIC && opcode != Opcodes.INVOKESPECIAL && (args.stream().anyMatch(a -> a instanceof Expr.Buf) || getters(staticType(s, owner, receiver), name, descriptor))) {
                String type = staticType(s, owner, receiver);
                var types = Classes.readable(type) && !Primitives.EXTENSIONS.contains(type) ? classes.implementations(type) : null;
                if (types != null && !types.isEmpty() && types.size() <= 24) return new Outcome.Retry(Expr.bare(receiver), types);
            }
            if (args.stream().anyMatch(a -> a instanceof Expr.Buf) || receiver instanceof Expr.Buf) events.add(new Event.Unknown("unread call " + owner + "." + name + descriptor + " on " + receiver));
            return returned.getSort() == Type.VOID ? NONE : new Outcome.Value(new Expr.Call(receiver == null ? null : Expr.bare(receiver), owner, name, descriptor, List.copyOf(args)));
        }
        return enter(s, method, receiver, args, descriptor);
    }

    private Outcome enter(State s, Classes.Method method, Expr receiver, List<Expr> args, String descriptor) {
        if (s.frames.size() >= DEPTH) throw new IllegalStateException("Too deep at " + method.owner().name + "." + method.node().name);
        var locals = new Expr[Math.max(method.node().maxLocals, 1 + args.size() * 2)];
        int slot = 0;
        if (receiver != null) locals[slot++] = receiver;
        Type[] parameters = Type.getArgumentTypes(descriptor);
        for (int i = 0; i < args.size(); i++) {
            locals[slot] = args.get(i);
            slot += parameters[i].getSize();
        }
        s.frames.add(new Frame(method, locals));
        return new Outcome.Entered();
    }

    /// Whether every implementation of a type answers a codec getter with one of its final fields: then the
    /// receiver is split by implementation, and `settled` reads each field.
    private boolean getters(String type, String name, String descriptor) {
        if (!descriptor.equals("()Lnet/minecraft/network/codec/StreamCodec;") || !Classes.readable(type)) return false;
        var types = classes.implementations(type);
        if (types.isEmpty() || types.size() > 24) return false;
        for (String implementation : types) {
            Classes.Method method = classes.resolve(implementation, name, descriptor);
            if (method == null || !readable(method)) return false;
            var code = new ArrayList<org.objectweb.asm.tree.AbstractInsnNode>();
            for (var insn : method.node().instructions) if (insn.getOpcode() >= 0) code.add(insn);
            if (code.size() != 3 || code.get(0).getOpcode() != Opcodes.ALOAD || code.get(1).getOpcode() != Opcodes.GETFIELD || code.get(2).getOpcode() != Opcodes.ARETURN) return false;
        }
        return true;
    }

    /// The method a call runs, or null when it cannot be known or read.
    private Classes.Method target(State s, int opcode, String owner, String name, String descriptor, Expr receiver) {
        if (opcode == Opcodes.INVOKESTATIC || opcode == Opcodes.INVOKESPECIAL) {
            Classes.Method method = classes.resolve(owner, name, descriptor);
            return method != null && readable(method) ? method : null;
        }
        if (receiver instanceof Expr.Const c && c.value() != null) {
            Classes.Method method = classes.resolve(Classes.internal(c.value().getClass()), name, descriptor);
            return method != null && readable(method) ? method : null;
        }
        if (receiver instanceof Expr.Lambda) return null;
        String type = staticType(s, owner, receiver);
        Classes.Method method = classes.resolve(type, name, descriptor);
        if (method == null || !readable(method)) return null;
        // A method a subclass might override is only certain when nothing can override it.
        boolean fixed = (method.node().access & (Opcodes.ACC_FINAL | Opcodes.ACC_PRIVATE)) != 0 || (method.owner().access & Opcodes.ACC_FINAL) != 0;
        if (!fixed && classes.overridden(type, name, descriptor)) return null;
        return method;
    }

    /// The most specific class the receiver is known to be: a cast, a field type or the call owner.
    private String staticType(State s, String owner, Expr receiver) {
        String split = s.splits.get(Expr.bare(receiver));
        if (split != null) return split;
        if (receiver instanceof Expr.New made) return made.type();
        if (receiver instanceof Expr.Cast) {
            Class<?> best = null;
            for (Expr e = receiver; e instanceof Expr.Cast cast; e = cast.value()) {
                Class<?> type = values.type(cast.type());
                if (type != null && (best == null || best.isAssignableFrom(type))) best = type;
            }
            if (best != null) return Classes.internal(best);
        }
        Class<?> type = Values.raw(values.typeOf(receiver));
        Class<?> declared = values.type(owner);
        if (type != null && declared != null && declared.isAssignableFrom(type) && type != declared) return Classes.internal(type);
        return owner;
    }

    private boolean readable(Classes.Method method) { return (method.node().access & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE)) == 0; }

    private Outcome construct(State s, Frame f, String owner, String descriptor, Expr receiver, List<Expr> args) {
        if (!(receiver instanceof Expr.New made)) return NONE;
        Expr result;
        if (!owner.equals(made.type())) {
            // A constructor calling its superclass's: read it when it is the game's, it may set fields.
            Classes.Method method = classes.resolve(owner, "<init>", descriptor);
            if (method == null || !Classes.readable(owner)) return NONE;
            return enter(s, method, receiver, args, descriptor);
        }
        if (args.size() >= 1 && args.get(0) instanceof Expr.Buf && (owner.equals("net/minecraft/network/FriendlyByteBuf") || owner.equals("net/minecraft/network/RegistryFriendlyByteBuf"))) {
            result = args.get(0);
        } else if (!(args.stream().allMatch(a -> a instanceof Expr.Const) && values.type(owner) != null) && Classes.readable(owner)) {
            // Built from values only known symbolically: its constructor is read, its fields kept per path.
            Classes.Method method = classes.resolve(owner, "<init>", descriptor);
            if (method == null) return NONE;
            return enter(s, method, receiver, args, descriptor);
        } else if (args.stream().allMatch(a -> a instanceof Expr.Const) && values.type(owner) != null && !owner.startsWith("[")) {
            try {
                var concrete = new ArrayList<Object>();
                for (Expr a : args) concrete.add(((Expr.Const) a).value());
                result = new Expr.Const(values.construct(owner, descriptor, concrete));
            } catch (Throwable error) {
                return new Outcome.Rest(null);
            }
        } else {
            result = new Expr.New(made.id(), owner, descriptor, List.copyOf(args));
        }
        for (Frame frame : s.frames) frame.replace(made, result);
        return NONE;
    }

    /// Runs a lambda or other functional value inside the current path as a body of its own,
    /// for loops written as forEach.
    List<Event> body(State s, Expr function, String sam, String descriptor, List<Expr> args, Expr condition) {
        State body = s.copy();
        Frame top = body.top();
        body.floor = body.frames.size() + 1;
        body.stopDepth = -1;
        body.stopPc = -1;
        if (condition != null) assume(body, condition, true);
        var events = new ArrayList<Event>();
        Outcome outcome = call(body, top, Opcodes.INVOKEINTERFACE, "", sam, descriptor, function, args, events);
        switch (outcome) {
            case Outcome.Entered e -> {
                List<Event> rest = run(body);
                if (rest == null) return null;
                events.addAll(rest);
                return events;
            }
            case Outcome.Value v -> {
                return events;
            }
            case Outcome.Rest r -> {
                if (r.events() == null) return null;
                events.addAll(r.events());
                return events;
            }
            case Outcome.Retry r -> throw new IllegalStateException("Cannot split inside a forEach body");
        }
    }

    int fresh() { return ++ids; }

    /// Runs the rest of a path twice, once with the condition true and once false.
    List<Event> fork(State s, Expr condition, java.util.function.Consumer<State> then, java.util.function.Consumer<State> otherwise) {
        Boolean decided = known(s, condition);
        if (decided != null) {
            (decided ? then : otherwise).accept(s);
            return run(s);
        }
        State taken = s.copy();
        assume(taken, condition, true);
        then.accept(taken);
        assume(s, condition, false);
        otherwise.accept(s);
        List<Event> a = run(taken);
        List<Event> b = run(s);
        if (a == null && b == null) return null;
        return Event.merge(condition, a, b);
    }

    static void advance(State s) { s.top().pc++; }
}
