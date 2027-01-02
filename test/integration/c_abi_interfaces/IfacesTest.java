// Java's C-ABI binding (-b java --generate-interfaces) round-trips
// ifaces.idl's values through the Zig provider (provider.zig), as test.c
// does from C: an entity inside a value comes back as the same object (the
// bridge's identity cache), and null as null.

import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

public class IfacesTest {
    static { System.loadLibrary("ifaces_jni"); }

    private static native long registryHandle();
    private static native int nilsSeen();
    private static native boolean allocatorIsClean();

    static void check(boolean ok, String what) {
        if (!ok) throw new AssertionError(what);
    }

    static Map<String, Ifaces.Ci.Node> named(Ifaces.Ci.Node a, Ifaces.Ci.Node b) {
        Map<String, Ifaces.Ci.Node> m = new LinkedHashMap<>();
        m.put("a", a);
        m.put("b", b);
        m.put("none", null);
        return m;
    }

    static Ifaces.Ci.Desc desc(Ifaces.Ci.Node a, Ifaces.Ci.Node b) {
        return new Ifaces.Ci.Desc(a, new ArrayList<>(Arrays.asList(b, null)), named(a, b), new Ifaces.Ci.Node[] { b, null }, 5);
    }

    static boolean same(Ifaces.Ci.Desc d, Ifaces.Ci.Node a, Ifaces.Ci.Node b) {
        return d.get_base() == a && d.get_kids().size() == 2 && d.get_kids().get(0) == b && d.get_kids().get(1) == null
            && d.get_named().equals(named(a, b)) && d.get_named().containsKey("none")
            && d.get_pair()[0] == b && d.get_pair()[1] == null && d.get_tag() == 5;
    }

    public static void main(String[] args) {
        Ifaces.Ci.Registry reg = new RegistryImpl(registryHandle());
        Ifaces.Ci.Node a = reg.make(1), b = reg.make(2);
        check(a != null && b != null && a != b && a.id() == 1 && b.id() == 2, "make");

        int nils = nilsSeen();
        Ifaces.Ci.Desc io = desc(a, b), o = new Ifaces.Ci.Desc();
        Ifaces.Ci.Desc r = reg.echo_desc(desc(a, b), io, o);
        check(same(r, a, b), "echo_desc result");
        check(same(o, a, b), "echo_desc out");
        // null became the provider's nil: pair[1] and named["none"].
        check(nilsSeen() - nils == 2, "echo_desc nils");
        check(io.get_tag() == 6 && io.get_kids().size() == 3 && io.get_kids().get(2) == a, "echo_desc inout kids");
        check(io.get_named().size() == 4 && io.get_named().get("base") == a && io.get_pair()[1] == b, "echo_desc inout named");

        Map<String, Ifaces.Ci.Node> nodes = named(a, b);
        Map<String, Ifaces.Ci.Node> nio = new LinkedHashMap<>(nodes), no = new LinkedHashMap<>();
        no.put("stale", a);
        Map<String, Ifaces.Ci.Node> nr = reg.echo_nodes(nodes, nio, no);
        check(nr.equals(nodes) && nr.containsKey("none"), "echo_nodes result");
        check(no.equals(nodes) && no.containsKey("none"), "echo_nodes out");
        check(nio.size() == 4 && nio.get("made").id() == 42, "echo_nodes inout");

        Ifaces.Ci.Pick one = new Ifaces.Ci.Pick();
        one.set_one(a);
        Ifaces.Ci.Pick pio = new Ifaces.Ci.Pick();
        pio.set_one(a);
        Ifaces.Ci.Pick po = new Ifaces.Ci.Pick();
        Ifaces.Ci.Pick pr = reg.echo_pick(one, pio, po);
        check(pr.get_discriminator() == 1 && pr.get_one() == a && po.get_one() == a, "echo_pick one");
        check(pio.get_discriminator() == 1 && pio.get_one().id() == 101, "echo_pick inout one");

        Ifaces.Ci.Pick many = new Ifaces.Ci.Pick();
        many.set_many(new ArrayList<>(Arrays.asList(a, b)));
        Ifaces.Ci.Pick mio = new Ifaces.Ci.Pick();
        mio.set_many(new ArrayList<Ifaces.Ci.Node>());
        pr = reg.echo_pick(many, mio, po);
        List<Ifaces.Ci.Node> got = pr.get_many();
        check(pr.get_discriminator() == 2 && got.size() == 2 && got.get(1) == b && po.get_many().get(0) == a, "echo_pick many");
        check(mio.get_many().size() == 1 && mio.get_many().get(0).id() == 7, "echo_pick inout many");

        check(allocatorIsClean(), "C values left allocated");
        // print, not println: the expected stdout ends in "\n" on Windows too.
        System.out.print("java c_abi_interfaces: all checks passed\n");
    }
}
