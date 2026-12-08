package dev.lightningrod.registry.protocol;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/// What an encoder does to the buffer, path by path, with paths merged where they agree.
sealed interface Event {
    record Write(Wire type, Expr value, List<Values.Choice> domain) implements Event {
        Write(Wire type, Expr value) { this(type, value, null); }
    }

    /// Events only when the condition holds.
    record Cond(Expr condition, List<Event> body) implements Event {}

    record Fork(Expr condition, List<Event> then, List<Event> otherwise) implements Event {}

    /// Events by the concrete value a symbolic key takes, in the order of its domain.
    record Select(Expr key, LinkedHashMap<Object, List<Event>> cases) implements Event {}

    /// A body run once per element. `count` is the number of elements, `collection` what they come from.
    record Loop(Expr count, Expr collection, List<Event> body) implements Event {}

    /// Something the reader could not follow.
    record Unknown(String what) implements Event {}

    /// The two paths of a branch on `condition`, aligned where they write the same shapes.
    /// A null path never finishes, it throws.
    static List<Event> merge(Expr condition, List<Event> then, List<Event> otherwise) {
        if (then == null) return otherwise;
        if (otherwise == null) return then;
        int n = then.size(), m = otherwise.size();
        int[][] common = new int[n + 1][m + 1];
        for (int i = n - 1; i >= 0; i--)
            for (int j = m - 1; j >= 0; j--)
                common[i][j] = same(then.get(i), otherwise.get(j)) ? common[i + 1][j + 1] + 1 : Math.max(common[i + 1][j], common[i][j + 1]);
        var result = new ArrayList<Event>();
        int i = 0, j = 0;
        var onlyThen = new ArrayList<Event>();
        var onlyOtherwise = new ArrayList<Event>();
        while (i < n || j < m) {
            if (i < n && j < m && same(then.get(i), otherwise.get(j)) && common[i][j] == common[i + 1][j + 1] + 1) {
                flush(result, condition, onlyThen, onlyOtherwise);
                result.add(combine(condition, then.get(i), otherwise.get(j)));
                i++;
                j++;
            } else if (j >= m || (i < n && common[i + 1][j] >= common[i][j + 1])) {
                onlyThen.add(then.get(i++));
            } else {
                onlyOtherwise.add(otherwise.get(j++));
            }
        }
        flush(result, condition, onlyThen, onlyOtherwise);
        return result;
    }

    private static void flush(List<Event> result, Expr condition, List<Event> then, List<Event> otherwise) {
        if (!then.isEmpty() && !otherwise.isEmpty()) result.add(new Fork(condition, List.copyOf(then), List.copyOf(otherwise)));
        else if (!then.isEmpty()) result.add(new Cond(condition, List.copyOf(then)));
        else if (!otherwise.isEmpty()) result.add(new Cond(Expr.not(condition), List.copyOf(otherwise)));
        then.clear();
        otherwise.clear();
    }

    /// Whether two events write the same shapes, whatever the values.
    static boolean same(Event a, Event b) {
        return switch (a) {
            case Write x when b instanceof Write y -> x.type().equals(y.type());
            case Cond x when b instanceof Cond y -> x.condition().equals(y.condition()) && same(x.body(), y.body());
            case Fork x when b instanceof Fork y -> x.condition().equals(y.condition()) && same(x.then(), y.then()) && same(x.otherwise(), y.otherwise());
            case Select x when b instanceof Select y -> {
                if (!x.key().equals(y.key()) || !x.cases().keySet().equals(y.cases().keySet())) yield false;
                for (var key : x.cases().keySet()) if (!same(x.cases().get(key), y.cases().get(key))) yield false;
                yield true;
            }
            case Loop x when b instanceof Loop y -> x.count().equals(y.count()) && java.util.Objects.equals(x.collection(), y.collection()) && same(x.body(), y.body());
            case Unknown x when b instanceof Unknown y -> x.equals(y);
            default -> false;
        };
    }

    static boolean same(List<Event> a, List<Event> b) {
        if (a.size() != b.size()) return false;
        for (int i = 0; i < a.size(); i++) if (!same(a.get(i), b.get(i))) return false;
        return true;
    }

    private static Event combine(Expr condition, Event a, Event b) {
        return switch (a) {
            case Write x -> new Write(x.type(), Expr.ite(condition, x.value(), ((Write) b).value()), x.domain());
            case Cond x -> new Cond(x.condition(), combine(condition, x.body(), ((Cond) b).body()));
            case Fork x -> new Fork(x.condition(), combine(condition, x.then(), ((Fork) b).then()), combine(condition, x.otherwise(), ((Fork) b).otherwise()));
            case Select x -> {
                var cases = new LinkedHashMap<Object, List<Event>>();
                for (var entry : x.cases().entrySet()) cases.put(entry.getKey(), combine(condition, entry.getValue(), ((Select) b).cases().get(entry.getKey())));
                yield new Select(x.key(), cases);
            }
            case Loop x -> new Loop(x.count(), x.collection(), combine(condition, x.body(), ((Loop) b).body()));
            case Unknown x -> x;
        };
    }

    private static List<Event> combine(Expr condition, List<Event> a, List<Event> b) {
        var result = new ArrayList<Event>(a.size());
        for (int i = 0; i < a.size(); i++) result.add(combine(condition, a.get(i), b.get(i)));
        return result;
    }

    /// The paths a key's values take, with what every path does first and last pulled out.
    static List<Event> select(Expr key, LinkedHashMap<Object, List<Event>> cases) {
        cases.values().removeIf(java.util.Objects::isNull);
        if (cases.isEmpty()) return null;
        var paths = new ArrayList<>(cases.values());
        int prefix = 0;
        outer:
        while (true) {
            if (prefix >= paths.get(0).size()) break;
            for (var path : paths) if (prefix >= path.size() || !path.get(prefix).equals(paths.get(0).get(prefix))) break outer;
            prefix++;
        }
        int suffix = 0;
        outer:
        while (true) {
            if (suffix >= paths.get(0).size() - prefix) break;
            var last = paths.get(0).get(paths.get(0).size() - 1 - suffix);
            for (var path : paths) if (suffix >= path.size() - prefix || !path.get(path.size() - 1 - suffix).equals(last)) break outer;
            suffix++;
        }
        var result = new ArrayList<Event>(paths.get(0).subList(0, prefix));
        var middle = new LinkedHashMap<Object, List<Event>>();
        boolean differ = false;
        for (Map.Entry<Object, List<Event>> entry : cases.entrySet()) {
            var path = entry.getValue();
            var part = List.copyOf(path.subList(prefix, path.size() - suffix));
            middle.put(entry.getKey(), part);
            if (!part.isEmpty()) differ = true;
        }
        if (differ) result.add(new Select(key, middle));
        result.addAll(paths.get(0).subList(paths.get(0).size() - suffix, paths.get(0).size()));
        return result;
    }
}
