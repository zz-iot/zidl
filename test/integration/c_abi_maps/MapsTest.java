// Java's C-ABI binding (-b java --generate-interfaces) round-trips
// maps.idl's maps through the Zig provider (provider.zig), as test.c does
// from C. Person has no equals(), so People are compared field by field.

import java.util.LinkedHashMap;
import java.util.Map;

public class MapsTest {
    static { System.loadLibrary("maps_jni"); }

    private static native long echoHandle();
    private static native boolean allocatorIsClean();

    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }

    static Maps.Mp.Person person(String name, int age) {
        return new Maps.Mp.Person(name, age);
    }

    static boolean samePeople(Map<Integer, Maps.Mp.Person> got, Map<Integer, Maps.Mp.Person> want) {
        if (!got.keySet().equals(want.keySet())) return false;
        for (Map.Entry<Integer, Maps.Mp.Person> e : want.entrySet()) {
            Maps.Mp.Person g = got.get(e.getKey());
            if (!g.get_name().equals(e.getValue().get_name()) || g.get_age() != e.getValue().get_age()) return false;
        }
        return true;
    }

    static boolean sameHolder(Maps.Mp.Holder got, Maps.Mp.Holder want) {
        return got.get_d().equals(want.get_d()) && samePeople(got.get_p(), want.get_p()) && got.get_counts().equals(want.get_counts());
    }

    static <K, V> Map<K, V> with(Map<K, V> m, K k, V v) {
        Map<K, V> out = new LinkedHashMap<>(m);
        out.put(k, v);
        return out;
    }

    public static void main(String[] args) {
        Maps.Mp.Echo echo = new EchoImpl(echoHandle());

        Map<String, String> some = new LinkedHashMap<>();
        some.put("one", "1");
        some.put("two", "2");
        some.put("", "empty key");
        for (Map<String, String> d : java.util.Arrays.asList(some, new LinkedHashMap<String, String>())) {
            Map<String, String> io = new LinkedHashMap<>(d);
            Map<String, String> out = new LinkedHashMap<>();
            out.put("stale", "replaced");
            check(echo.echo_dict(d, io, out).equals(d), "echo_dict result");
            check(out.equals(d), "echo_dict out");
            // The provider adds "added" => "yes".
            check(io.equals(with(d, "added", "yes")), "echo_dict inout");
        }

        Map<Integer, Maps.Mp.Person> people = new LinkedHashMap<>();
        people.put(1, person("one", 10));
        people.put(-2, person("minus two", 20));
        Map<Integer, Integer> counts = new LinkedHashMap<>();
        counts.put(3, 9);
        counts.put(4, 16);
        Maps.Mp.Holder h = new Maps.Mp.Holder(with(new LinkedHashMap<String, String>(), "k", "v"), people, counts);
        Maps.Mp.Holder io = new Maps.Mp.Holder(new LinkedHashMap<>(h.get_d()), new LinkedHashMap<>(h.get_p()), new LinkedHashMap<>(h.get_counts()));
        Maps.Mp.Holder out = new Maps.Mp.Holder();
        check(sameHolder(echo.echo_holder(h, io, out), h), "echo_holder result");
        check(sameHolder(out, h), "echo_holder out");
        check(sameHolder(io, new Maps.Mp.Holder(with(h.get_d(), "added", "yes"), with(h.get_p(), 99, person("new", 1)), with(h.get_counts(), 7, 49))), "echo_holder inout");
        Maps.Mp.Holder empty = new Maps.Mp.Holder();
        check(sameHolder(echo.echo_holder(empty, new Maps.Mp.Holder(), new Maps.Mp.Holder()), empty), "echo_holder empty");

        Maps.Mp.Choice c1 = new Maps.Mp.Choice();
        c1.set_d(with(new LinkedHashMap<String, String>(), "a", "b"));
        Maps.Mp.Choice c2 = new Maps.Mp.Choice();
        c2.set_scores(with(new LinkedHashMap<String, Integer>(), "x", -1));
        Maps.Mp.Choice c3 = new Maps.Mp.Choice();
        c3.set_n(41);
        for (Maps.Mp.Choice c : new Maps.Mp.Choice[] { c1, c2, c3 }) {
            Maps.Mp.Choice cio = new Maps.Mp.Choice();
            switch (c.get_discriminator()) {
                case 1: cio.set_d(new LinkedHashMap<>(c.get_d())); break;
                case 2: cio.set_scores(new LinkedHashMap<>(c.get_scores())); break;
                default: cio.set_n(c.get_n()); break;
            }
            Maps.Mp.Choice cout = new Maps.Mp.Choice();
            Maps.Mp.Choice got = echo.echo_choice(c, cio, cout);
            for (Maps.Mp.Choice g : new Maps.Mp.Choice[] { got, cout }) {
                check(g.get_discriminator() == c.get_discriminator(), "echo_choice discriminator");
                switch (c.get_discriminator()) {
                    case 1: check(g.get_d().equals(c.get_d()), "echo_choice d"); break;
                    case 2: check(g.get_scores().equals(c.get_scores()), "echo_choice scores"); break;
                    default: check(g.get_n() == c.get_n(), "echo_choice n"); break;
                }
            }
            switch (c.get_discriminator()) {
                case 1: check(cio.get_d().equals(with(c.get_d(), "added", "yes")), "echo_choice inout d"); break;
                case 2: check(cio.get_scores().equals(with(c.get_scores(), "added", 1)), "echo_choice inout scores"); break;
                default: check(cio.get_n() == 42, "echo_choice inout n"); break;
            }
        }

        // A null value fails the call, freeing what was converted.
        Map<String, String> bad = new LinkedHashMap<>();
        bad.put("fine", "x");
        bad.put("null", null);
        try {
            echo.echo_dict(bad, new LinkedHashMap<String, String>(), new LinkedHashMap<String, String>());
            throw new AssertionError("a null value converted");
        } catch (NullPointerException expected) {
        }

        check(allocatorIsClean(), "C values left allocated");
        // print, not println: the expected stdout ends in "\n" on Windows too.
        System.out.print("java c_abi_maps: all checks passed\n");
    }
}
