package dev.lightningrod.registry.protocol;

import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonPrimitive;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.TreeMap;

/// A wire type in the shape protocol_codegen reads: ProtoDef's natives and constructors.
public sealed interface Wire {
    /// A native type: varint, varlong, the fixed width integers and floats, bool, UUID, void,
    /// restBuffer, anonymousNbt, anonOptionalNbt or lpVec3.
    record Native(String name) implements Wire {}

    /// A UTF-8 string after its varint length.
    record Text() implements Wire {}

    record Buffer(Count count) implements Wire {}

    record Array(Count count, Wire element) implements Wire {}

    /// A boolean, then the value when it is true.
    record Option(Wire element) implements Wire {}

    record Field(String name, Wire type) {}

    record Container(List<Field> fields) implements Wire {}

    /// A number whose values have names.
    record Mapper(String type, TreeMap<Long, String> names) implements Wire {}

    /// A choice by the value of an earlier field, `compareTo` the path to it.
    record Switch(String compareTo, LinkedHashMap<String, Wire> cases, Wire fallback) implements Wire {}

    record Member(String name, int size, boolean signed) {}

    /// Signed or unsigned bit ranges packed into one integer, most significant first.
    /// Members from the top bit down: packed in as many bytes as they fill, or in an integer codec when `type` is set.
    record Bitfield(String type, List<Member> members) implements Wire {
        Bitfield(List<Member> members) { this(null, members); }
    }

    /// Named single bits of an integer, the lowest first.
    record Bitflags(String type, List<String> flags) implements Wire {}

    record Ref(String name) implements Wire {}

    /// Elements until a byte with this value.
    record Sentinel(int end, Wire element) implements Wire {}

    /// Elements until one whose first byte lacks its top bit.
    record TopBitTerminated(Wire element) implements Wire {}

    /// A registry id plus one, or zero and the value inline.
    record Holder(String base, String otherName, Wire otherwise) implements Wire {}

    /// A tag name after zero, or the ids after their count plus one.
    record HolderSet(String baseName, Wire base, String otherName, Wire otherwise) implements Wire {}

    sealed interface Count {}
    record CountType(String type) implements Count {}
    record Fixed(int count) implements Count {}
    record CountField(String path) implements Count {}

    Wire VOID = new Native("void");

    static JsonElement json(Wire wire) {
        return switch (wire) {
            case Native n -> new JsonPrimitive(n.name());
            case Text t -> pair("pstring", count(new JsonObject(), new CountType("varint")));
            case Buffer b -> pair("buffer", count(new JsonObject(), b.count()));
            case Array a -> {
                var options = count(new JsonObject(), a.count());
                options.add("type", json(a.element()));
                yield pair("array", options);
            }
            case Option o -> pair("option", json(o.element()));
            case Container c -> {
                var fields = new JsonArray();
                var names = new java.util.HashSet<String>();
                for (var field : c.fields()) {
                    var entry = new JsonObject();
                    if (!names.add(field.name())) throw new IllegalStateException("two fields named " + field.name());
                    entry.addProperty("name", field.name());
                    entry.add("type", json(field.type()));
                    fields.add(entry);
                }
                yield pair("container", fields);
            }
            case Mapper m -> {
                var options = new JsonObject();
                options.addProperty("type", m.type());
                var names = new JsonObject();
                for (var entry : m.names().entrySet()) names.addProperty(Long.toString(entry.getKey()), entry.getValue());
                options.add("mappings", names);
                yield pair("mapper", options);
            }
            case Switch s -> {
                var options = new JsonObject();
                options.addProperty("compareTo", s.compareTo());
                var fields = new JsonObject();
                // Cases in one order whatever order the encoder's classes were found in: by number, else by name.
                var keys = new java.util.ArrayList<>(s.cases().keySet());
                boolean numbers = keys.stream().allMatch(k -> k.matches("-?\\d+"));
                keys.sort(numbers ? java.util.Comparator.comparingLong(Long::parseLong) : java.util.Comparator.naturalOrder());
                for (String key : keys) fields.add(key, json(s.cases().get(key)));
                options.add("fields", fields);
                if (s.fallback() != null) options.add("default", json(s.fallback()));
                yield pair("switch", options);
            }
            case Bitfield b -> {
                var members = new JsonArray();
                for (var member : b.members()) {
                    var entry = new JsonObject();
                    entry.addProperty("name", member.name());
                    entry.addProperty("size", member.size());
                    entry.addProperty("signed", member.signed());
                    members.add(entry);
                }
                if (b.type() == null) yield pair("bitfield", members);
                var options = new JsonObject();
                options.addProperty("type", b.type());
                options.add("fields", members);
                yield pair("bitfield", options);
            }
            case Bitflags b -> {
                var options = new JsonObject();
                options.addProperty("type", b.type());
                var flags = new JsonArray();
                for (var flag : b.flags()) flags.add(flag);
                options.add("flags", flags);
                yield pair("bitflags", options);
            }
            case Ref r -> new JsonPrimitive(r.name());
            case Sentinel s -> {
                var options = new JsonObject();
                options.addProperty("endVal", s.end());
                options.add("type", json(s.element()));
                yield pair("entityMetadataLoop", options);
            }
            case TopBitTerminated t -> {
                var options = new JsonObject();
                options.add("type", json(t.element()));
                yield pair("topBitSetTerminatedArray", options);
            }
            case Holder h -> {
                var options = new JsonObject();
                options.addProperty("baseName", h.base());
                var otherwise = new JsonObject();
                otherwise.addProperty("name", h.otherName());
                otherwise.add("type", json(h.otherwise()));
                options.add("otherwise", otherwise);
                yield pair("registryEntryHolder", options);
            }
            case HolderSet h -> {
                var options = new JsonObject();
                var base = new JsonObject();
                base.addProperty("name", h.baseName());
                base.add("type", json(h.base()));
                options.add("base", base);
                var otherwise = new JsonObject();
                otherwise.addProperty("name", h.otherName());
                otherwise.add("type", json(h.otherwise()));
                options.add("otherwise", otherwise);
                yield pair("registryEntryHolderSet", options);
            }
        };
    }

    private static JsonObject count(JsonObject options, Count count) {
        switch (count) {
            case CountType t -> options.addProperty("countType", t.type());
            case Fixed f -> options.addProperty("count", f.count());
            case CountField f -> options.addProperty("count", f.path());
        }
        return options;
    }

    private static JsonArray pair(String constructor, JsonElement options) {
        var result = new JsonArray();
        result.add(constructor);
        result.add(options);
        return result;
    }

    /// The natives and constructors protocol_codegen knows, declared as "native" in every schema.
    List<String> NATIVES = List.of("varint", "varlong", "pstring", "buffer", "u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64", "bool", "f32", "f64", "UUID", "option", "entityMetadataLoop", "topBitSetTerminatedArray", "bitfield", "bitflags", "container", "switch", "void", "array", "restBuffer", "anonymousNbt", "anonOptionalNbt", "registryEntryHolder", "registryEntryHolderSet", "lpVec3");

    /// The wire with each reference replaced where `refs` gives a replacement.
    static Wire substitute(Wire wire, java.util.function.Function<String, Wire> refs) {
        return switch (wire) {
            case Ref r -> {
                Wire replacement = refs.apply(r.name());
                yield replacement == null ? r : replacement;
            }
            case Array a -> new Array(a.count(), substitute(a.element(), refs));
            case Option o -> new Option(substitute(o.element(), refs));
            case Container c -> new Container(c.fields().stream().map(f -> new Field(f.name(), substitute(f.type(), refs))).toList());
            case Switch s -> {
                var cases = new LinkedHashMap<String, Wire>();
                s.cases().forEach((k, v) -> cases.put(k, substitute(v, refs)));
                yield new Switch(s.compareTo(), cases, s.fallback() == null ? null : substitute(s.fallback(), refs));
            }
            case Sentinel s -> new Sentinel(s.end(), substitute(s.element(), refs));
            case TopBitTerminated t -> new TopBitTerminated(substitute(t.element(), refs));
            case Holder h -> new Holder(h.base(), h.otherName(), substitute(h.otherwise(), refs));
            case HolderSet h -> new HolderSet(h.baseName(), substitute(h.base(), refs), h.otherName(), substitute(h.otherwise(), refs));
            default -> wire;
        };
    }

    /// A wire's shape with its field names left out, references by position: two wires of one shape are written alike.
    static String shape(Wire wire) { return shape(wire, new java.util.ArrayDeque<>()); }

    private static String shape(Wire wire, java.util.ArrayDeque<List<String>> frames) {
        return switch (wire) {
            case Container c -> {
                frames.push(c.fields().stream().map(Field::name).toList());
                var text = new StringBuilder("{");
                for (Field field : c.fields()) text.append(shape(field.type(), frames)).append(';');
                frames.pop();
                yield text.append('}').toString();
            }
            case Switch s -> {
                var text = new StringBuilder("switch(").append(position(s.compareTo(), frames)).append(")[");
                new java.util.TreeMap<>(s.cases()).forEach((k, v) -> text.append(k).append('=').append(shape(v, frames)).append(','));
                if (s.fallback() != null) text.append("else=").append(shape(s.fallback(), frames));
                yield text.append(']').toString();
            }
            case Array a -> "array(" + (a.count() instanceof CountField f ? position(f.path(), frames) : a.count().toString()) + ")" + shape(a.element(), frames);
            case Option o -> "option " + shape(o.element(), frames);
            case Sentinel s -> "until " + s.end() + " " + shape(s.element(), frames);
            case TopBitTerminated t -> "topbit " + shape(t.element(), frames);
            case Holder h -> "holder " + shape(h.otherwise(), frames);
            case HolderSet h -> "holders " + shape(h.base(), frames) + " " + shape(h.otherwise(), frames);
            default -> json(wire).toString();
        };
    }

    /// A reference as how many containers out and which field, then any member.
    private static String position(String path, java.util.ArrayDeque<List<String>> frames) {
        int slash = path.indexOf('/');
        String name = slash < 0 ? path : path.substring(0, slash), member = slash < 0 ? "" : path.substring(slash);
        int depth = 0;
        for (List<String> names : frames) {
            int index = names.indexOf(name);
            if (index >= 0) return "@" + depth + "." + index + member;
            depth++;
        }
        return "?" + path;
    }

    /// The wire with `child` applied to each wire directly inside it.
    static Wire rebuild(Wire wire, java.util.function.UnaryOperator<Wire> child) {
        return switch (wire) {
            case Array a -> new Array(a.count(), child.apply(a.element()));
            case Option o -> new Option(child.apply(o.element()));
            case Container c -> new Container(c.fields().stream().map(f -> new Field(f.name(), child.apply(f.type()))).toList());
            case Switch s -> {
                var cases = new LinkedHashMap<String, Wire>();
                s.cases().forEach((k, v) -> cases.put(k, child.apply(v)));
                yield new Switch(s.compareTo(), cases, s.fallback() == null ? null : child.apply(s.fallback()));
            }
            case Sentinel s -> new Sentinel(s.end(), child.apply(s.element()));
            case TopBitTerminated t -> new TopBitTerminated(child.apply(t.element()));
            case Holder h -> new Holder(h.base(), h.otherName(), child.apply(h.otherwise()));
            case HolderSet h -> new HolderSet(h.baseName(), child.apply(h.base()), h.otherName(), child.apply(h.otherwise()));
            default -> wire;
        };
    }

    /// A tag and what it selects: two fields, the second a choice by the first.
    static boolean tagged(Wire wire) {
        return wire instanceof Container c && c.fields().size() == 2 && c.fields().get(1).type() instanceof Switch s && s.compareTo().equals(c.fields().get(0).name());
    }

    /// The wire with each container field written in its container's place: its fields join the
    /// parent's where no name collides and nothing beside it refers to it by name. Releases move
    /// fields into records and out of them without changing a byte, and this keeps one shape.
    static Wire flatten(Wire wire, java.util.function.Function<String, Wire> named) {
        Wire rebuilt = rebuild(wire, child -> flatten(child, named));
        if (!(rebuilt instanceof Container c)) return rebuilt;
        // The fields each record would bring, then the names all of them would take together: records
        // whose fields would clash, as a position and a movement, both keep their names.
        var candidates = new java.util.ArrayList<java.util.List<Field>>();
        var counts = new java.util.HashMap<String, Integer>();
        for (Field field : c.fields()) {
            // A named record joins only when fixed: one holding a choice keeps its name, so that what
            // changes between releases inside it is written once for every packet carrying it.
            Wire inner = field.type() instanceof Ref r ? named.apply(r.name()) : field.type();
            if (field.type() instanceof Ref && inner != null && chooses(inner, named, new java.util.HashSet<>())) inner = null;
            java.util.List<Field> spliced = inner instanceof Container nested ? ((Container) flatten(nested, named)).fields() : null;
            candidates.add(spliced);
            for (Field each : spliced == null ? java.util.List.of(field) : spliced) counts.merge(each.name(), 1, Integer::sum);
        }
        var fields = new java.util.ArrayList<Field>();
        for (int index = 0; index < c.fields().size(); index++) {
            Field field = c.fields().get(index);
            var spliced = candidates.get(index);
            if (spliced != null && spliced.stream().allMatch(each -> counts.get(each.name()) == 1) && !referred(c, field)) fields.addAll(spliced);
            else fields.add(field);
        }
        return new Container(fields);
    }

    /// Whether a sibling refers to the field by name, as a count or a choice does.
    private static boolean referred(Container parent, Field field) {
        var referred = new java.util.HashSet<String>();
        for (Field other : parent.fields()) if (other != field) references(other.type(), referred);
        return referred.contains(field.name());
    }

    /// Whether a wire holds a choice, in it or in a type it names.
    private static boolean chooses(Wire wire, java.util.function.Function<String, Wire> named, java.util.Set<String> seen) {
        if (wire instanceof Switch) return true;
        if (wire instanceof Ref r) {
            if (!seen.add(r.name())) return false;
            Wire target = named.apply(r.name());
            return target != null && chooses(target, named, seen);
        }
        boolean[] result = { false };
        rebuild(wire, child -> { if (chooses(child, named, seen)) result[0] = true; return child; });
        return result[0];
    }

    /// The first segment of every field path a wire refers to.
    private static void references(Wire wire, java.util.Set<String> out) {
        switch (wire) {
            case Switch s -> out.add(s.compareTo().split("/")[0]);
            case Array a when a.count() instanceof CountField f -> out.add(f.path().split("/")[0]);
            case Buffer b when b.count() instanceof CountField f -> out.add(f.path().split("/")[0]);
            default -> {}
        }
        rebuild(wire, child -> { references(child, out); return child; });
    }

    /// Whether a wire holds no container, choice or name: a value written alike wherever it is.
    static boolean plain(Wire wire) {
        if (wire instanceof Container || wire instanceof Switch || wire instanceof Ref || wire instanceof Holder || wire instanceof HolderSet || wire instanceof Bitfield) return false;
        boolean[] result = { true };
        rebuild(wire, child -> { if (!plain(child)) result[0] = false; return child; });
        return result[0];
    }
}
