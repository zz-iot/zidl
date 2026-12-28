// Java's C-ABI binding (-b java --generate-interfaces) round-trips
// mirrors.idl's types through the Zig provider (provider.zig), as test.c
// does from C. The data classes have no equals(), so values are compared
// field by field.

import io.zidl.cdr.Float128;
import java.lang.reflect.Array;
import java.lang.reflect.Field;
import java.lang.reflect.Modifier;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

public class MirrorsTest {
    static { System.loadLibrary("mirrors_jni"); }

    private static native long echoHandle();
    private static native boolean allocatorIsClean();

    private static final Float128 ONE = new Float128(0x3FFF000000000000L, 0);
    private static final Float128 TWO = new Float128(0x4000000000000000L, 0);

    static void same(Object got, Object want, String path) throws IllegalAccessException {
        if (want == null || got == null) {
            if (got != want) throw new AssertionError(path + ": " + got + " != " + want);
            return;
        }
        if (got.getClass() != want.getClass()) throw new AssertionError(path + ": " + got.getClass() + " != " + want.getClass());
        if (want instanceof List) {
            List<?> g = (List<?>) got, w = (List<?>) want;
            if (g.size() != w.size()) throw new AssertionError(path + ": size " + g.size() + " != " + w.size());
            for (int i = 0; i < w.size(); i++) same(g.get(i), w.get(i), path + "[" + i + "]");
            return;
        }
        if (want.getClass().isArray()) {
            if (Array.getLength(got) != Array.getLength(want)) throw new AssertionError(path + ": array length");
            for (int i = 0; i < Array.getLength(want); i++) same(Array.get(got, i), Array.get(want, i), path + "[" + i + "]");
            return;
        }
        if (want instanceof Number || want instanceof Boolean || want instanceof Character || want instanceof String || want instanceof Enum || want instanceof Float128) {
            if (!got.equals(want)) throw new AssertionError(path + ": " + got + " != " + want);
            return;
        }
        for (Class<?> c = want.getClass(); c != Object.class; c = c.getSuperclass()) {
            for (Field f : c.getDeclaredFields()) {
                if (Modifier.isStatic(f.getModifiers())) continue;
                f.setAccessible(true);
                same(f.get(got), f.get(want), path + "." + f.getName());
            }
        }
    }

    /// A union's setters each select one label; C may hold another.
    static <T> T withDiscriminator(T u, Object d) throws ReflectiveOperationException {
        Field f = u.getClass().getDeclaredField("_discriminator");
        f.setAccessible(true);
        f.set(u, d);
        return u;
    }

    static Mirrors.Mir.Inner inner(String s, int n) {
        return new Mirrors.Mir.Inner(s, n);
    }

    static List<Mirrors.Mir.Inner> inners(int n) {
        List<Mirrors.Mir.Inner> out = new ArrayList<>();
        for (int i = 0; i < n; i++) out.add(inner(i % 2 == 1 ? "odd" : "even", i * 10));
        return out;
    }

    /// Every case of Mixed, and both labels of the case that has two.
    static List<Mirrors.Mir.Mixed> mixeds() throws ReflectiveOperationException {
        List<Mirrors.Mir.Mixed> out = new ArrayList<>();
        Mirrors.Mir.Mixed m;
        m = new Mirrors.Mir.Mixed(); m.set_a(-17); out.add(m);
        m = new Mirrors.Mir.Mixed(); m.set_in_struct(inner("inside", 2)); out.add(m);
        m = new Mirrors.Mir.Mixed(); m.set_in_struct(inner("inside", 3)); out.add(withDiscriminator(m, (byte) 3));
        m = new Mirrors.Mir.Mixed(); m.set_s("a string case"); out.add(m);
        m = new Mirrors.Mir.Mixed(); m.set_inners(inners(3)); out.add(m);
        m = new Mirrors.Mir.Mixed(); m.set_nums(new ArrayList<>(Arrays.asList(-3, -2, 1, 6))); out.add(m);
        m = new Mirrors.Mir.Mixed(); m.set_q(new Float128(0x3FFF800000000000L, 0)); out.add(m);
        m = new Mirrors.Mir.Mixed(); m.set_in_plain(new Mirrors.Mir.Plain(77, (byte) 0xAB)); out.add(m);
        m = new Mirrors.Mir.Mixed(); m.set_empty(new Mirrors.Mir.Nothing()); out.add(m);
        char[] cs = new char[300];
        for (int i = 0; i < cs.length; i++) cs[i] = (char) ('a' + i % 26);
        m = new Mirrors.Mir.Mixed(); m.set_cs(cs); out.add(m);
        m = new Mirrors.Mir.Mixed(); m.set_ls(new int[] {Integer.MIN_VALUE, -1, Integer.MAX_VALUE}); out.add(m);
        m = new Mirrors.Mir.Mixed(); m.set_h(new byte[] {1, 2, 3}); out.add(withDiscriminator(m, (byte) 200));
        return out;
    }

    static Mirrors.Mir.Holder holder(boolean optionals) throws ReflectiveOperationException {
        Mirrors.Mir.Holder h = new Mirrors.Mir.Holder();
        h.set_name("holder");
        Mirrors.Mir.Mixed one = new Mirrors.Mir.Mixed();
        one.set_in_struct(inner("one", 1));
        h.set_one_mixed(one);
        Mirrors.Mir.ByKind bk = new Mirrors.Mir.ByKind();
        bk.set_pair(new Mirrors.Mir.Inner[] {inner("left", 1), inner("right", 2)});
        h.set_by_kind(bk);
        Mirrors.Mir.Flag fl = new Mirrors.Mir.Flag();
        fl.set_yes("yes!");
        h.set_the_flag(fl);
        Mirrors.Mir.Scalar sc = new Mirrors.Mir.Scalar();
        sc.set_d(2.5);
        h.set_the_scalar(sc);
        h.set_the_plain(new Mirrors.Mir.Plain(5, (byte) 6));
        h.set_aliased(inner("alias", 4));
        h.set_inners(inners(2));
        h.set_mixeds(mixeds());
        h.set_mixed_seq(mixeds());
        h.set_names(new ArrayList<>(Arrays.asList("first", "second")));
        Mirrors.Mir.Mixed p0 = new Mirrors.Mir.Mixed();
        p0.set_nums(new ArrayList<>(Arrays.asList(9)));
        Mirrors.Mir.Mixed p1 = new Mirrors.Mir.Mixed();
        p1.set_h(new byte[] {7, 8, 9});
        h.set_mixed_pair(new Mirrors.Mir.Mixed[] {p0, withDiscriminator(p1, (byte) 200)});
        if (optionals) {
            h.set_id(9);
            h.set_maybe_inner(inner("maybe", 3));
            h.set_maybe_s("maybe s");
            h.set_maybe_nums(new ArrayList<>(Arrays.asList(1, 2)));
            Mirrors.Mir.Mixed mm = new Mirrors.Mir.Mixed();
            mm.set_s("maybe mixed");
            h.set_maybe_mixed(mm);
            h.set_maybe_kind(Mirrors.Mir.Kind.K_C);
            h.set_maybe_mixeds(mixeds());
        }
        return h;
    }

    static Mirrors.Mir.Node node(int depth, int v) {
        List<Mirrors.Mir.Node> kids = new ArrayList<>();
        if (depth > 0) {
            kids.add(node(depth - 1, v * 2));
            kids.add(node(depth - 1, v * 2 + 1));
        }
        return new Mirrors.Mir.Node(v, kids, depth == 0 ? "leaf" : "branch");
    }

    static Mirrors.Mir.WideChild wideChild(boolean optionals) {
        Mirrors.Mir.WideChild w = new Mirrors.Mir.WideChild();
        w.set_v(ONE);
        w.set_tag("child");
        w.set_wides(new ArrayList<>(Arrays.asList(
            new Mirrors.Mir.Wide(new Float128(0x3F00000000000000L, 0), "one"),
            new Mirrors.Mir.Wide(new Float128(0x3F80000000000000L, 0), "two"))));
        w.set_qs(optionals ? new Float128[] {TWO, new Float128(0xC001000000000000L, 0)} : null);
        return w;
    }

    static Mirrors.Mir.Bounded bounded(boolean optionals, int d) {
        Mirrors.Mir.Boxed box = new Mirrors.Mir.Boxed();
        if (d == 1) box.set_code("abcd");
        else if (d == 2) box.set_pair(new Mirrors.Mir.Inner[] {inner("p0", 1), inner("p1", 2)});
        else box.set_few(inners(2));
        return new Mirrors.Mir.Bounded(
            "full",
            new ArrayList<>(Arrays.asList(-3, -2, 1)),
            inners(2),
            new String[] {"ab", "xyz"},
            optionals ? "maybe" : null,
            new Mirrors.Mir.Inner[] {inner("left", 5), inner("right", 6)},
            new ArrayList<>(Arrays.asList(new ArrayList<>(Arrays.asList(-3, -2)), new ArrayList<>(Arrays.asList(-3)))),
            box);
    }

    // UTF-16 beyond ASCII: a BMP character and a surrogate pair (two units).
    static final String WIDE_TEXT = "wide \u03a9 \uD834\uDD1E";

    static Mirrors.Mir.Texts texts(boolean optionals, int d) {
        Mirrors.Mir.WideCase wcase = new Mirrors.Mir.WideCase();
        if (d == 1) wcase.set_wcode("f\u00fcr");
        else if (d == 2) wcase.set_wtext(WIDE_TEXT);
        else wcase.set_plain(42);
        return new Mirrors.Mir.Texts(
            "four", // at the bound
            WIDE_TEXT,
            new String[] {"left", "\u00e9t\u00e9"},
            new String[] {"ab", "\uD834\uDD1E"}, // a pair, under the bound of 3
            optionals ? "maybe" : null,
            optionals ? "perhaps \u03a9" : null,
            new ArrayList<>(Arrays.asList("one", "\u4e8c")),
            wcase);
    }

    // Every @external member set, the @optional ones too with `optionals`
    // (`depth` more links through `next`); `choice` selects Pointed's case.
    static Mirrors.Mir.Ext ext(boolean optionals, int choice, int depth) {
        Mirrors.Mir.Ext e = new Mirrors.Mir.Ext();
        e.set_held(inner("held", 4));
        e.set_name("named");
        e.set_code("four");
        e.set_nums(new ArrayList<>(Arrays.asList(-3, -2, 1)));
        e.set_trio(new int[] {-1, 0, 7});
        e.set_wide(ONE);
        e.set_wpair(new Float128[] {TWO, new Float128(0xC001000000000000L, 0)});
        e.set_maybe(optionals ? inner("maybe", 9) : null);
        e.set_count(optionals ? 12 : null);
        Mirrors.Mir.Pointed p = new Mirrors.Mir.Pointed();
        if (choice == 1) p.set_one(inner("one", 1));
        else if (choice == 2) p.set_text("text");
        else if (choice == 3) p.set_plain(42);
        else if (choice == 5) p.set_halves(new Float128[] {new Float128(0x3F00000000000000L, 0), new Float128(0x3F80000000000000L, 0)});
        else p.set_wides(new ArrayList<>(Arrays.asList(TWO, new Float128(0xC001000000000000L, 0))));
        e.set_choice(p);
        e.set_next(optionals && depth > 0 ? ext(optionals, choice % 5 + 1, depth - 1) : null);
        Mirrors.Mir.Lone solo = new Mirrors.Mir.Lone();
        solo.set_only(optionals ? inner("only", 2) : null);
        solo.set_tail(3);
        e.set_solo(solo);
        return e;
    }

    public static void main(String[] args) throws Exception {
        Mirrors.Mir.Echo echo = new EchoImpl(echoHandle());

        List<Mirrors.Mir.Mixed> ms = mixeds(), ios = mixeds();
        for (int i = 0; i < ms.size(); i++) {
            Mirrors.Mir.Mixed m = ms.get(i), io = ios.get(i), out = new Mirrors.Mir.Mixed();
            same(echo.echo_mixed(m, io, out), m, "echo_mixed result " + i);
            same(out, m, "echo_mixed out " + i);
            // The provider adds one to case `a`.
            if (m.get_discriminator() == 1) {
                if (io.get_a() != m.get_a() + 1) throw new AssertionError("inout Mixed.a: " + io.get_a());
                io.set_a(m.get_a());
            }
            same(io, m, "echo_mixed inout " + i);
        }

        Mirrors.Mir.ByKind byA = new Mirrors.Mir.ByKind();
        Mirrors.Mir.Mixed inA = new Mirrors.Mir.Mixed();
        inA.set_inners(inners(2));
        byA.set_m(inA);
        Mirrors.Mir.ByKind byB = new Mirrors.Mir.ByKind();
        byB.set_pair(new Mirrors.Mir.Inner[] {inner("l", 1), inner("r", 2)});
        Mirrors.Mir.ByKind byC = withDiscriminator(new Mirrors.Mir.ByKind(), Mirrors.Mir.Kind.K_C);
        for (Mirrors.Mir.ByKind b : Arrays.asList(byA, byB, byC)) same(echo.echo_by_kind(b), b, "echo_by_kind");

        Mirrors.Mir.Flag yes = new Mirrors.Mir.Flag();
        yes.set_yes("yes");
        Mirrors.Mir.Flag no = new Mirrors.Mir.Flag();
        no.set_no(42);
        for (Mirrors.Mir.Flag f : Arrays.asList(yes, no)) same(echo.echo_flag(f), f, "echo_flag");
        Mirrors.Mir.Scalar si = new Mirrors.Mir.Scalar();
        si.set_i(-5);
        Mirrors.Mir.Scalar sd = new Mirrors.Mir.Scalar();
        sd.set_d(-0.25);
        for (Mirrors.Mir.Scalar s : Arrays.asList(si, sd)) same(echo.echo_scalar(s), s, "echo_scalar");

        for (boolean optionals : new boolean[] {true, false}) {
            Mirrors.Mir.Holder h = holder(optionals);
            Mirrors.Mir.Holder io = holder(optionals);
            Mirrors.Mir.Holder out = new Mirrors.Mir.Holder();
            same(echo.echo_holder(h, io, out), h, "echo_holder result");
            same(out, h, "echo_holder out");
            // The provider adds one to the plain member and to the base's id,
            // which it sets to 1 when unset.
            if (io.get_the_plain().get_a() != h.get_the_plain().get_a() + 1) throw new AssertionError("inout Holder.the_plain.a");
            int wantId = h.get_id() == null ? 1 : h.get_id() + 1;
            if (io.get_id() == null || io.get_id() != wantId) throw new AssertionError("inout Holder.id: " + io.get_id());
            io.get_the_plain().set_a(h.get_the_plain().get_a());
            io.set_id(h.get_id());
            same(io, h, "echo_holder inout");

            Mirrors.Mir.WideChild w = wideChild(optionals);
            Mirrors.Mir.WideChild wio = wideChild(optionals);
            Mirrors.Mir.WideChild wout = new Mirrors.Mir.WideChild();
            same(echo.echo_wide(w, wio, wout), w, "echo_wide result");
            same(wout, w, "echo_wide out");
            // The provider doubles the base's value: 1 becomes 2.
            same(wio.get_v(), TWO, "inout WideChild.v");
            wio.set_v(w.get_v());
            same(wio, w, "echo_wide inout");
        }

        Mirrors.Mir.Node n = node(3, 1);
        same(echo.echo_node(n), n, "echo_node");
        Mirrors.Mir.Bag bag = new Mirrors.Mir.Bag(7, inners(3));
        same(echo.echo_bag(bag), bag, "echo_bag");

        // Bounded strings and sequences, and an array typedef of mirrors.
        for (boolean optionals : new boolean[] {true, false}) {
            for (int d = 1; d <= 3; d++) {
                Mirrors.Mir.Bounded b = bounded(optionals, d);
                Mirrors.Mir.Bounded bio = bounded(optionals, d);
                Mirrors.Mir.Bounded bout = new Mirrors.Mir.Bounded();
                same(echo.echo_bounded(b, bio, bout), b, "echo_bounded result");
                same(bout, b, "echo_bounded out");
                // The provider adds one to the first bounded element.
                int first = b.get_few().get(0);
                if (bio.get_few().get(0) != first + 1) throw new AssertionError("inout Bounded.few[0]");
                bio.get_few().set(0, first);
                same(bio, b, "echo_bounded inout");
            }
        }

        // Unsigned constants past the signed range keep their bits.
        if (Byte.toUnsignedInt(Mirrors.Mir.HIGH_OCTET.value) != 0xF1) throw new AssertionError("HIGH_OCTET");
        if (Byte.toUnsignedInt(Mirrors.Mir.FULL_U8.value) != 255) throw new AssertionError("FULL_U8");
        if (Short.toUnsignedInt(Mirrors.Mir.HIGH_SHORT.value) != 40000) throw new AssertionError("HIGH_SHORT");

        // Wide strings, bounded and not, in every place a string goes.
        Mirrors.Mir.Names nm = new Mirrors.Mir.Names("f\u00fcr", WIDE_TEXT, 77);
        same(echo.echo_names(nm), nm, "echo_names");
        for (boolean optionals : new boolean[] {true, false}) {
            for (int d = 1; d <= 3; d++) {
                Mirrors.Mir.Texts t = texts(optionals, d);
                Mirrors.Mir.Texts tio = texts(optionals, d);
                Mirrors.Mir.Texts tout = new Mirrors.Mir.Texts();
                same(echo.echo_texts(t, tio, tout), t, "echo_texts result");
                same(tout, t, "echo_texts out");
                // The provider upper-cases the inout's first unit.
                if (!tio.get_wcode().equals("Four")) throw new AssertionError("inout Texts.wcode: " + tio.get_wcode());
                tio.set_wcode(t.get_wcode());
                same(tio, t, "echo_texts inout");
            }
        }

        // @external members and cases: C points at each value.
        for (boolean optionals : new boolean[] {true, false}) {
            for (int choice = 1; choice <= 5; choice++) {
                Mirrors.Mir.Ext e = ext(optionals, choice, 2);
                Mirrors.Mir.Ext eio = ext(optionals, choice, 2);
                Mirrors.Mir.Ext eout = new Mirrors.Mir.Ext();
                same(echo.echo_ext(e, eio, eout), e, "echo_ext result");
                same(eout, e, "echo_ext out");
                // The provider adds one to what io's held points at.
                int held = e.get_held().get_n();
                if (eio.get_held().get_n() != held + 1) throw new AssertionError("inout Ext.held.n");
                eio.get_held().set_n(held);
                same(eio, e, "echo_ext inout");
            }
        }

        if (!allocatorIsClean()) throw new AssertionError("the provider's allocator is not clean");
        System.out.println("java c_abi_mirrors: all checks passed");
    }
}
