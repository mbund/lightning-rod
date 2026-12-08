package dev.lightningrod.registry.protocol;

import java.lang.reflect.Modifier;
import java.util.ArrayList;
import java.util.List;
import java.util.TreeMap;
import java.util.function.IntFunction;
import java.util.function.ToIntFunction;
import org.objectweb.asm.Type;

/// The writes the wire is made of, and the codecs whose meaning is plainer than their bytecode.
final class Primitives {
    record Codec(Wire wire, List<Values.Choice> domain) {}

    static final Wire VARINT = new Wire.Native("varint");
    static final Wire BYTES = new Wire.Native("bytes");
    static final Wire POSITION = new Wire.Ref("position");

    private Primitives() {}

    /// The wire type a call on the buffer writes, or null when the call is to be read.
    static Wire write(String owner, String name, String descriptor, List<Expr> args, Values values) {
        Type[] arguments = Type.getArgumentTypes(descriptor);
        // Static helpers take the buffer first.
        int first = arguments.length > 0 && args.get(0) instanceof Expr.Buf ? 1 : 0;
        String value = arguments.length > first ? arguments[first].getDescriptor() : "";
        if (owner.equals("net/minecraft/network/VarInt") && name.equals("write")) return VARINT;
        if (owner.equals("net/minecraft/network/VarLong") && name.equals("write")) return new Wire.Native("varlong");
        if (owner.equals("net/minecraft/network/Utf8String") && name.equals("write")) return new Wire.Text();
        if (owner.equals("net/minecraft/network/LpVec3") && name.equals("write")) return new Wire.Native("lpVec3");
        return switch (name) {
            case "writeByte" -> new Wire.Native("i8");
            case "writeShort", "writeChar" -> new Wire.Native("i16");
            case "writeInt" -> new Wire.Native("i32");
            case "writeLong" -> new Wire.Native("i64");
            case "writeFloat" -> new Wire.Native("f32");
            case "writeDouble" -> new Wire.Native("f64");
            case "writeBoolean" -> new Wire.Native("bool");
            case "writeVarInt", "writeEnum" -> VARINT;
            case "writeVarLong" -> new Wire.Native("varlong");
            case "writeUUID" -> new Wire.Native("UUID");
            case "writeUtf" -> new Wire.Text();
            case "writeByteArray" -> new Wire.Buffer(new Wire.CountType("varint"));
            case "writeLongArray", "writeBitSet" -> new Wire.Array(new Wire.CountType("varint"), new Wire.Native("i64"));
            case "writeBlockPos" -> POSITION;
            case "writeNbt" -> new Wire.Native("anonOptionalNbt");
            case "writeWithCodec" -> new Wire.Native("anonymousNbt");
            case "writeJsonWithCodec" -> new Wire.Text();
            case "writeBytes" -> value.equals("[B") || value.equals("Lio/netty/buffer/ByteBuf;") ? BYTES : null;
            case "writeFixedBitSet" -> args.get(first + 1) instanceof Expr.Const c ? new Wire.Buffer(new Wire.Fixed((((Number) c.value()).intValue() + 7) / 8)) : null;
            case "writeEnumSet" -> enumSet(args.get(first + 1), values);
            default -> null;
        };
    }

    static boolean enumSet(String name) { return name.equals("writeEnumSet"); }

    private static Wire enumSet(Expr type, Values values) {
        if (!(type instanceof Expr.Const c) || !(c.value() instanceof Class<?> enumeration)) return null;
        Object[] constants = enumeration.getEnumConstants();
        var names = new ArrayList<String>();
        for (Object constant : constants) names.add(values.name(constant));
        if (constants.length <= 8) return new Wire.Bitflags("u8", names);
        return new Wire.Buffer(new Wire.Fixed((constants.length + 7) / 8));
    }

    /// The value a buffer call writes: its first argument that is not the buffer, or for an encoding
    /// with a codec its last, as the codec and its ops come first.
    static Expr written(String name, String descriptor, Expr receiver, List<Expr> args) {
        if ((name.equals("writeJsonWithCodec") || name.equals("writeWithCodec")) && !args.isEmpty()) return args.get(args.size() - 1);
        for (Expr arg : args) if (!(arg instanceof Expr.Buf)) return arg;
        return receiver;
    }

    /// Codecs made by ByteBufCodecs factories whose bytecode says less than their meaning.
    static Codec codec(Object codec, Classes classes, Values values) {
        var node = classes.node(Classes.internal(codec.getClass()));
        if (node == null || node.outerClass == null || node.outerMethod == null) return null;
        if (!node.outerClass.equals("net/minecraft/network/codec/ByteBufCodecs")) return null;
        // A codec operation encoding with a DynamicOps first: on the wire, what the codec it wraps writes.
        if (node.outerMethodDesc != null && node.outerMethodDesc.contains("Lcom/mojang/serialization/DynamicOps;")) {
            Object original = named(codec, "val$original");
            return original == null ? null : codec(original, classes, values);
        }
        return switch (node.outerMethod) {
            case "tagCodec" -> new Codec(new Wire.Native("anonymousNbt"), null);
            case "optionalTagCodec" -> new Codec(new Wire.Native("anonOptionalNbt"), null);
            case "fromCodec", "fromCodecWithRegistries", "fromCodecTrusted" -> new Codec(new Wire.Native("anonymousNbt"), null);
            case "lenientJson" -> new Codec(new Wire.Text(), null);
            case "lengthPrefixed" -> new Codec(new Wire.Buffer(new Wire.CountType("varint")), null);
            case "idMapper" -> new Codec(VARINT, idMapper(codec, values));
            case "registry" -> new Codec(VARINT, registry(codec, values));
            default -> null;
        };
    }

    /// The values a codec encodes when they are finitely many: a registry's or an id mapper's,
    /// carried through `map` by its decoding function and joined by `either`.
    @SuppressWarnings({"unchecked", "rawtypes"})
    static List<Values.Choice> domain(Object codec, Classes classes, Values values) {
        Codec primitive = codec(codec, classes, values);
        if (primitive != null) return primitive.domain();
        var node = classes.node(Classes.internal(codec.getClass()));
        if (node == null || node.outerClass == null || node.outerMethod == null) return null;
        if (node.outerClass.equals("net/minecraft/network/codec/StreamCodec") && node.outerMethod.equals("map")) {
            Object inner = named(codec, "this$0");
            var to = (java.util.function.Function<Object, Object>) named(codec, "val$to");
            var domain = inner == null || to == null ? null : domain(inner, classes, values);
            if (domain == null) return null;
            var result = new ArrayList<Values.Choice>();
            for (Values.Choice choice : domain) {
                Object value = Values.normalize(to.apply(choice.value()));
                values.remember(value, choice.name());
                result.add(new Values.Choice(value, choice.id(), choice.name()));
            }
            return result;
        }
        if (node.outerClass.equals("net/minecraft/network/codec/ByteBufCodecs") && node.outerMethod.equals("either")) {
            Object leftCodec = named(codec, "val$leftCodec"), rightCodec = named(codec, "val$rightCodec");
            var left = leftCodec == null ? null : domain(leftCodec, classes, values);
            var right = rightCodec == null ? null : domain(rightCodec, classes, values);
            if (left == null || right == null) return null;
            var result = new ArrayList<Values.Choice>();
            for (Values.Choice choice : left) {
                Object value = com.mojang.datafixers.util.Either.left(choice.value());
                values.remember(value, choice.name());
                result.add(new Values.Choice(value, choice.id(), choice.name()));
            }
            for (Values.Choice choice : right) {
                Object value = com.mojang.datafixers.util.Either.right(choice.value());
                values.remember(value, choice.name());
                result.add(new Values.Choice(value, choice.id(), choice.name()));
            }
            return result;
        }
        return null;
    }

    private static Object named(Object owner, String name) {
        try {
            var field = owner.getClass().getDeclaredField(name);
            field.setAccessible(true);
            return field.get(owner);
        } catch (ReflectiveOperationException error) {
            return null;
        }
    }

    /// Interfaces mods implement, whose content is the rest of the packet.
    static final java.util.Set<String> EXTENSIONS = java.util.Set.of(
        "net/minecraft/network/protocol/login/custom/CustomQueryPayload",
        "net/minecraft/network/protocol/login/custom/CustomQueryAnswerPayload");

    /// The channel and the bytes of a custom payload, the codec of every payload a mod may add.
    static Codec payload(Object codec, Classes classes) {
        var node = classes.node(Classes.internal(codec.getClass()));
        if (node == null || !"net/minecraft/network/protocol/common/custom/CustomPacketPayload".equals(node.outerClass)) return null;
        return new Codec(new Wire.Ref("CustomPayload"), null);
    }

    private static List<Values.Choice> idMapper(Object codec, Values values) {
        IntFunction<?> byId = field(codec, IntFunction.class);
        ToIntFunction<Object> toId = field(codec, ToIntFunction.class);
        if (byId == null || toId == null) return null;
        Object first = byId.apply(0);
        if (first == null) return null;
        Class<?> type = first.getClass();
        while (type != null && !type.isEnum()) type = type.getSuperclass();
        if (type == null) return null;
        var result = new ArrayList<Values.Choice>();
        for (Object constant : type.getEnumConstants()) result.add(new Values.Choice(constant, toId.applyAsInt(constant), values.name(constant)));
        result.sort((a, b) -> Long.compare(a.id(), b.id()));
        return result;
    }

    private static List<Values.Choice> registry(Object codec, Values values) {
        for (var field : codec.getClass().getDeclaredFields()) {
            if (Modifier.isStatic(field.getModifiers())) continue;
            field.setAccessible(true);
            try {
                Object value = field.get(codec);
                if (value != null && value.getClass().getSimpleName().equals("ResourceKey")) return values.registry(value);
            } catch (IllegalAccessException error) {
                throw new IllegalStateException(error);
            }
        }
        return null;
    }

    @SuppressWarnings("unchecked")
    private static <T> T field(Object owner, Class<?> type) {
        for (var field : owner.getClass().getDeclaredFields()) {
            if (Modifier.isStatic(field.getModifiers()) || !type.isAssignableFrom(field.getType())) continue;
            field.setAccessible(true);
            try {
                return (T) field.get(owner);
            } catch (IllegalAccessException error) {
                throw new IllegalStateException(error);
            }
        }
        return null;
    }

    /// A mapper naming every value of a domain by its number on the wire.
    static Wire.Mapper mapper(String type, List<Values.Choice> domain) {
        var names = new TreeMap<Long, String>();
        for (Values.Choice choice : domain) names.put(choice.id(), choice.name());
        return new Wire.Mapper(type, names);
    }
}
