package dev.lightningrod.registry.protocol;

import java.lang.reflect.Array;
import java.lang.reflect.Field;
import java.lang.reflect.GenericArrayType;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.lang.reflect.ParameterizedType;
import java.lang.reflect.Type;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;

/// Reflection on the running game: classes, fields, concrete calls, the types of symbolic values,
/// and the finite sets of values some symbolic values come from.
final class Values {
    /// One value a symbolic value can take, with its number on the wire and its name.
    record Choice(Object value, long id, String name) {}

    private final ClassLoader loader;
    private final Map<String, Class<?>> types = new HashMap<>();
    private final Map<Object, Choice> registered = new IdentityHashMap<>();
    private boolean registries;
    private final Map<Object, String> named = new IdentityHashMap<>();

    /// Names a value of a domain that is neither an enum constant nor in a registry.
    void remember(Object value, String name) { named.putIfAbsent(value, name); }

    Values(ClassLoader loader) { this.loader = loader; }

    Class<?> type(String internal) {
        return types.computeIfAbsent(internal, name -> {
            try {
                if (name.startsWith("[")) return Class.forName(name.replace('/', '.'), false, loader);
                return Class.forName(name.replace('/', '.'), false, loader);
            } catch (ClassNotFoundException error) {
                return null;
            }
        });
    }

    Class<?> descriptorType(org.objectweb.asm.Type type) {
        return switch (type.getSort()) {
            case org.objectweb.asm.Type.BOOLEAN -> boolean.class;
            case org.objectweb.asm.Type.BYTE -> byte.class;
            case org.objectweb.asm.Type.CHAR -> char.class;
            case org.objectweb.asm.Type.SHORT -> short.class;
            case org.objectweb.asm.Type.INT -> int.class;
            case org.objectweb.asm.Type.LONG -> long.class;
            case org.objectweb.asm.Type.FLOAT -> float.class;
            case org.objectweb.asm.Type.DOUBLE -> double.class;
            case org.objectweb.asm.Type.VOID -> void.class;
            case org.objectweb.asm.Type.ARRAY -> type(type.getDescriptor());
            default -> type(type.getInternalName());
        };
    }

    static Field field(Class<?> owner, String name) {
        for (Class<?> current = owner; current != null; current = current.getSuperclass()) {
            try {
                Field field = current.getDeclaredField(name);
                field.setAccessible(true);
                return field;
            } catch (NoSuchFieldException ignored) {
            }
        }
        for (Class<?> face : owner.getInterfaces()) {
            Field field = field(face, name);
            if (field != null) return field;
        }
        return null;
    }

    Object read(Object object, String owner, String name) {
        Class<?> type = object != null ? object.getClass() : type(owner);
        Field field = field(type, name);
        if (field == null && object != null) field = field(type(owner), name);
        if (field == null) throw new IllegalStateException("No field " + owner + "." + name);
        try {
            return normalize(field.get(Modifier.isStatic(field.getModifiers()) ? null : object));
        } catch (IllegalAccessException error) {
            throw new IllegalStateException("Cannot read " + owner + "." + name, error);
        }
    }

    Method method(Class<?> owner, String name, String descriptor) {
        var arguments = org.objectweb.asm.Type.getArgumentTypes(descriptor);
        var parameters = new Class<?>[arguments.length];
        for (int i = 0; i < arguments.length; i++) {
            parameters[i] = descriptorType(arguments[i]);
            if (parameters[i] == null) return null;
        }
        for (Class<?> current = owner; current != null; current = current.getSuperclass()) {
            try {
                Method method = current.getDeclaredMethod(name, parameters);
                method.setAccessible(true);
                return method;
            } catch (NoSuchMethodException | RuntimeException ignored) {
            }
        }
        for (Class<?> face : allInterfaces(owner)) {
            try {
                Method method = face.getDeclaredMethod(name, parameters);
                method.setAccessible(true);
                return method;
            } catch (NoSuchMethodException | RuntimeException ignored) {
            }
        }
        return null;
    }

    private static List<Class<?>> allInterfaces(Class<?> type) {
        var result = new ArrayList<Class<?>>();
        for (Class<?> current = type; current != null; current = current.getSuperclass())
            for (Class<?> face : current.getInterfaces()) {
                result.add(face);
                result.addAll(allInterfaces(face));
            }
        return result;
    }

    /// A call with every argument known, run for real. Throws what the call throws.
    Object call(String owner, String name, String descriptor, Object receiver, List<Object> args) throws Throwable {
        Class<?> type = receiver != null ? receiver.getClass() : type(owner);
        Method method = method(type, name, descriptor);
        if (method == null && receiver != null) method = method(type(owner), name, descriptor);
        if (method == null) throw new IllegalStateException("No method " + owner + "." + name + descriptor);
        var arguments = org.objectweb.asm.Type.getArgumentTypes(descriptor);
        var converted = new Object[args.size()];
        for (int i = 0; i < converted.length; i++) converted[i] = convert(args.get(i), arguments[i]);
        try {
            return normalize(method.invoke(Modifier.isStatic(method.getModifiers()) ? null : receiver, converted));
        } catch (java.lang.reflect.InvocationTargetException error) {
            throw error.getCause();
        }
    }

    Object construct(String owner, String descriptor, List<Object> args) throws Throwable {
        Class<?> type = type(owner);
        var arguments = org.objectweb.asm.Type.getArgumentTypes(descriptor);
        var parameters = new Class<?>[arguments.length];
        var converted = new Object[args.size()];
        for (int i = 0; i < arguments.length; i++) {
            parameters[i] = descriptorType(arguments[i]);
            converted[i] = convert(args.get(i), arguments[i]);
        }
        var constructor = type.getDeclaredConstructor(parameters);
        constructor.setAccessible(true);
        try {
            return constructor.newInstance(converted);
        } catch (java.lang.reflect.InvocationTargetException error) {
            throw error.getCause();
        }
    }

    static Object convert(Object value, org.objectweb.asm.Type type) {
        if (value == null) return null;
        return switch (type.getSort()) {
            case org.objectweb.asm.Type.BOOLEAN -> ((Number) value).intValue() != 0;
            case org.objectweb.asm.Type.BYTE -> ((Number) value).byteValue();
            case org.objectweb.asm.Type.CHAR -> (char) ((Number) value).intValue();
            case org.objectweb.asm.Type.SHORT -> ((Number) value).shortValue();
            case org.objectweb.asm.Type.INT -> ((Number) value).intValue();
            case org.objectweb.asm.Type.LONG -> ((Number) value).longValue();
            case org.objectweb.asm.Type.FLOAT -> ((Number) value).floatValue();
            case org.objectweb.asm.Type.DOUBLE -> ((Number) value).doubleValue();
            default -> value;
        };
    }

    /// Booleans, chars, bytes and shorts as the JVM holds them: ints.
    static Object normalize(Object value) {
        return switch (value) {
            case Boolean b -> b ? 1 : 0;
            case Character c -> (int) c;
            case Byte b -> (int) b;
            case Short s -> (int) s;
            case null, default -> value;
        };
    }

    /// The generic type of a symbolic value, as far as declarations say.
    Type typeOf(Expr expr) {
        return switch (expr) {
            case Expr.Const c -> c.value() == null ? null : c.value().getClass();
            case Expr.Cast c -> type(c.type());
            case Expr.Get g -> {
                Class<?> owner = type(g.owner());
                Field field = owner == null ? null : field(owner, g.field());
                yield field == null ? descriptorType(org.objectweb.asm.Type.getType(g.descriptor())) : field.getGenericType();
            }
            case Expr.Call c -> {
                Class<?> owner = type(c.owner());
                Method method = owner == null ? null : method(owner, c.name(), c.descriptor());
                yield method == null ? descriptorType(org.objectweb.asm.Type.getReturnType(c.descriptor())) : method.getGenericReturnType();
            }
            case Expr.Elem e -> element(typeOf(e.collection()));
            case Expr.Op o when o.op().equals("unwrap") -> element(typeOf(o.args().get(0)));
            default -> null;
        };
    }

    private static Type element(Type container) {
        if (container instanceof ParameterizedType parameterized && parameterized.getActualTypeArguments().length > 0) return parameterized.getActualTypeArguments()[0];
        if (container instanceof GenericArrayType array) return array.getGenericComponentType();
        if (container instanceof Class<?> type && type.isArray()) return type.getComponentType();
        return null;
    }

    static Class<?> raw(Type type) {
        if (type instanceof Class<?> c) return c;
        if (type instanceof ParameterizedType p) return raw(p.getRawType());
        return null;
    }

    /// The values a symbolic value of this type can take, when there are finitely many: enum constants.
    List<Choice> domain(Expr expr) {
        Class<?> type = raw(typeOf(expr));
        if (type == null || !type.isEnum()) return null;
        var result = new ArrayList<Choice>();
        for (Object constant : type.getEnumConstants()) result.add(new Choice(constant, ((Enum<?>) constant).ordinal(), name(constant)));
        return result;
    }

    /// A name for a concrete value a key takes: enum constants by their name, registry entries by their path.
    String name(Object value) {
        if (value instanceof Enum<?> constant) return constant.name().toLowerCase(Locale.ROOT);
        if (named.containsKey(value)) return named.get(value);
        Choice choice = registered(value);
        if (choice != null) return choice.name();
        if (value instanceof Number || value instanceof String) return value.toString();
        throw new IllegalStateException("No name for " + value + " of " + value.getClass());
    }

    Choice registered(Object value) {
        if (!registries) {
            registries = true;
            for (var registry : net.minecraft.core.registries.BuiltInRegistries.REGISTRY) {
                for (Object entry : registry) {
                    @SuppressWarnings({"unchecked", "rawtypes"})
                    var key = ((net.minecraft.core.Registry) registry).getKey(entry);
                    @SuppressWarnings({"unchecked", "rawtypes"})
                    int id = ((net.minecraft.core.Registry) registry).getId(entry);
                    registered.putIfAbsent(entry, new Choice(entry, id, path(key)));
                }
            }
        }
        return registered.get(value);
    }

    static String path(Object identifier) {
        String text = identifier.toString();
        return text.startsWith("minecraft:") ? text.substring("minecraft:".length()) : text;
    }

    /// The entries of the built-in registry with this key, in id order.
    List<Choice> registry(Object key) {
        for (var registry : net.minecraft.core.registries.BuiltInRegistries.REGISTRY) {
            if (!registry.key().equals(key)) continue;
            var result = new ArrayList<Choice>();
            for (Object entry : registry) {
                @SuppressWarnings({"unchecked", "rawtypes"})
                int id = ((net.minecraft.core.Registry) registry).getId(entry);
                @SuppressWarnings({"unchecked", "rawtypes"})
                var name = ((net.minecraft.core.Registry) registry).getKey(entry);
                result.add(new Choice(entry, id, path(name)));
            }
            result.sort((a, b) -> Long.compare(a.id(), b.id()));
            return result;
        }
        return null;
    }

    /// The entries of a table from values to ids, in id order: an id map, or a map to ints.
    /// Entries not in a registry are named after the static field of `owner` holding them.
    List<Choice> table(Object table, String owner) {
        var result = new ArrayList<Choice>();
        if (table instanceof net.minecraft.core.IdMap<?> ids) {
            for (Object entry : ids) {
                @SuppressWarnings({"unchecked", "rawtypes"})
                int id = ((net.minecraft.core.IdMap) ids).getId(entry);
                result.add(new Choice(entry, id, null));
            }
        } else if (table instanceof it.unimi.dsi.fastutil.objects.Object2IntMap<?> map) {
            for (var entry : map.object2IntEntrySet()) result.add(new Choice(entry.getKey(), entry.getIntValue(), null));
        } else return null;
        result.sort((a, b) -> Long.compare(a.id(), b.id()));
        Class<?> holder = type(owner);
        for (int i = 0; i < result.size(); i++) {
            Choice choice = result.get(i);
            Object value = choice.value();
            String name = null;
            Choice registry = registered(value);
            if (registry != null) name = registry.name();
            else if (holder != null) {
                for (Field field : holder.getDeclaredFields()) {
                    if (!Modifier.isStatic(field.getModifiers())) continue;
                    try {
                        field.setAccessible(true);
                        if (field.get(null) == value) name = field.getName().toLowerCase(Locale.ROOT);
                    } catch (ReflectiveOperationException | RuntimeException error) {
                        // not readable, not a name
                    }
                }
            }
            if (name == null) return null;
            named.putIfAbsent(value, name);
            result.set(i, new Choice(Values.normalize(value), choice.id(), name));
        }
        return result;
    }

    static Object arrayGet(Object array, int index) { return normalize(Array.get(array, index)); }

    static Optional<Object> constant(Expr expr) {
        return expr instanceof Expr.Const c ? Optional.ofNullable(c.value()).or(() -> Optional.of(NULL)) : Optional.empty();
    }

    static final Object NULL = new Object();
}
