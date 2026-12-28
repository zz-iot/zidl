// C++'s C-ABI binding (the --cpp-generate-impl EchoImpl) round-trips
// mirrors.idl's types through the Zig provider (provider.zig), as test.c does
// from C. Values compare by their CDR encoding, which holds every member.
#include <cstdlib>
#include <memory>
#include <new>
#include <cstdint>
#include <cstdio>
#include <string>
#include <utility>
#include <vector>

#include "mirrors_impl.hpp"

extern "C" {
void *test_mirrors_echo(void);
bool test_mirrors_allocator_is_clean(void);
void test_mirrors_count_c_allocations(void);
void test_mirrors_fail_c_allocation(size_t n);
size_t test_mirrors_c_blocks_live(void);
void test_mirrors_watch(const Mir_Watcher *w);
}

// Always evaluated, unlike assert: several checks make the calls under test.
#define CHECK(x)                                                              \
    do {                                                                      \
        if (!(x)) {                                                           \
            std::fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #x); \
            std::abort();                                                     \
        }                                                                     \
    } while (0)

// The C++ codec's entry points (mirrors_cdr.cpp).
#define MIR_SERIALIZE(T) int Mir_##T##_serialize(ZidlCdrWriter *_w, const ::Mir::T *_v);
MIR_SERIALIZE(Mixed)
MIR_SERIALIZE(ByKind)
MIR_SERIALIZE(Flag)
MIR_SERIALIZE(Scalar)
MIR_SERIALIZE(Holder)
MIR_SERIALIZE(Node)
MIR_SERIALIZE(Bag)
MIR_SERIALIZE(WideChild)
MIR_SERIALIZE(Bounded)
MIR_SERIALIZE(Names)
MIR_SERIALIZE(Texts)
MIR_SERIALIZE(Ext)
MIR_SERIALIZE(Lone)

template <class T> static std::vector<uint8_t> enc(int (*serialize)(ZidlCdrWriter *, const T *), const T &v) {
    ZidlCdrWriter w;
    zidl_cdr_writer_init_counting(&w, 2);
    CHECK(serialize(&w, &v) == 0);
    std::vector<uint8_t> buf(w.len);
    zidl_cdr_writer_init_fixed(&w, buf.data(), buf.size(), 2);
    CHECK(serialize(&w, &v) == 0);
    return buf;
}

#define SAME(T, a, b) (enc(Mir_##T##_serialize, (a)) == enc(Mir_##T##_serialize, (b)))

using namespace Mir;

static ZidlFloat128 f128(double v) {
    ZidlFloat128 out;
    zidl_cdr_f128_from_f64(v, &out);
    return out;
}

static Inner inner(const char *s, int32_t n) {
    Inner v;
    v.s = s;
    v.n = n;
    return v;
}

static std::vector<Inner> inners(int32_t n) {
    std::vector<Inner> out;
    for (int32_t i = 0; i < n; ++i) out.push_back(inner(i % 2 ? "odd" : "even", i * 10));
    return out;
}

// Every case of Mixed, both labels of the case that has two, and the default.
static std::vector<Mixed> mixeds() {
    std::vector<Mixed> out(12);
    out[0]._d(1), out[0].a(-17);
    out[1]._d(2), out[1].in_struct(inner("inside", 2));
    out[2]._d(3), out[2].in_struct(inner("inside", 3));
    out[3]._d(4), out[3].s("a string case");
    out[4]._d(5), out[4].inners(inners(3));
    out[5]._d(6), out[5].nums({-3, -2, 1, 6});
    out[6]._d(7), out[6].q(f128(1.5));
    Plain p;
    p.a = 77;
    p.b = 0xab;
    out[7]._d(8), out[7].in_plain(p);
    out[8]._d(9);
    char cs[300] = "three hundred";
    out[9]._d(10), out[9].cs(cs);
    const int32_t ls[3] = {-1, 0, 1};
    out[10]._d(11), out[10].ls(ls);
    const uint8_t h[3] = {1, 2, 3};
    out[11]._d(200), out[11].h(h);
    return out;
}

static Holder holder(bool optionals) {
    Holder v;
    v.name = "holder";
    v.one_mixed._d(2), v.one_mixed.in_struct(inner("one", 1));
    const Inner pair[2] = {inner("left", 1), inner("right", 2)};
    v.by_kind._d(Kind::K_B), v.by_kind.pair(pair);
    v.the_flag._d(true), v.the_flag.yes("yes!");
    v.the_scalar._d(2), v.the_scalar.d(2.5);
    v.the_plain.a = 5;
    v.the_plain.b = 6;
    v.aliased = inner("alias", 4);
    v.inners = inners(2);
    v.mixeds = mixeds();
    v.mixed_seq = mixeds();
    v.names = {"first", "second"};
    v.mixed_pair[0]._d(6), v.mixed_pair[0].nums({9});
    const uint8_t h[3] = {7, 8, 9};
    v.mixed_pair[1]._d(200), v.mixed_pair[1].h(h);
    if (optionals) {
        v.id = 9;
        v.maybe_inner = inner("maybe", 3);
        v.maybe_s = std::string("maybe s");
        v.maybe_nums = std::vector<int32_t>{1, 2};
        Mixed m;
        m._d(4), m.s("maybe mixed");
        v.maybe_mixed = m;
        v.maybe_kind = Kind::K_C;
        v.maybe_mixeds = mixeds();
    }
    return v;
}

static Node node(int depth, int32_t v) {
    Node n;
    n.v = v;
    n.label = depth ? "branch" : "leaf";
    if (depth > 0) n.kids = {node(depth - 1, v * 2), node(depth - 1, v * 2 + 1)};
    return n;
}

static WideChild wide_child(bool optionals) {
    WideChild w;
    w.v = f128(1.0);
    w.tag = "child";
    Wide a, b;
    a.v = f128(0.25), a.tag = "one";
    b.v = f128(0.5), b.tag = "two";
    w.wides = {a, b};
    if (optionals) w.qs = std::array<ZidlFloat128, 2>{{f128(2.0), f128(-4.0)}};
    return w;
}

// UTF-16 beyond ASCII, one unit per wchar_t: a BMP character and a
// surrogate pair (two units).
static const std::wstring WIDE_TEXT = {L'w', L'i', L'd', L'e', L' ', wchar_t(0x3a9), L' ', wchar_t(0xD834), wchar_t(0xDD1E)};

static Texts texts(bool optionals, int32_t d) {
    Texts t;
    t.wcode = L"four"; // at the bound
    t.wtext = WIDE_TEXT;
    t.wpair[0] = L"left";
    t.wpair[1] = {wchar_t(0xe9), L't', wchar_t(0xe9)};
    t.wcodes[0] = L"ab";
    t.wcodes[1] = {wchar_t(0xD834), wchar_t(0xDD1E)}; // a pair, under the bound of 3
    if (optionals) {
        t.maybe_wcode = std::wstring(L"maybe");
        t.maybe_wtext = std::wstring{L'p', L'e', L'r', L'h', L'a', L'p', L's', L' ', wchar_t(0x3a9)};
    }
    t.wlist = {L"one", std::wstring(1, wchar_t(0x4e8c))};
    if (d == 1) t.wcase._d(1), t.wcase.wcode({L'f', wchar_t(0xfc), L'r'});
    else if (d == 2) t.wcase._d(2), t.wcase.wtext(WIDE_TEXT);
    else t.wcase._d(3), t.wcase.plain(42);
    return t;
}

static Bounded bounded(bool optionals, int32_t d) {
    Bounded b;
    b.code = "full";
    b.few = {-3, -2, 1};
    b.few_inners = inners(2);
    b.codes[0] = "ab";
    b.codes[1] = "xyz";
    if (optionals) b.maybe_code = std::string("maybe");
    b.pair = {{inner("left", 5), inner("right", 6)}};
    b.nested = {{-3, -2}, {-3}};
    if (d == 1) b.box._d(1), b.box.code("abcd");
    else if (d == 2) b.box._d(2), b.box.pair({{inner("p0", 1), inner("p1", 2)}});
    else b.box._d(3), b.box.few(inners(2));
    return b;
}

// Every @external member set, the @optional ones too with `optionals`
// (`depth` more links through `next`); `choice` selects Pointed's case.
static Ext ext(bool optionals, int32_t choice, int depth) {
    Ext e;
    e.held = inner("held", 4);
    e.name = std::string("named");
    e.code = std::string("four");
    e.nums = std::vector<int32_t>{-3, -2, 1};
    e.trio = std::array<int32_t, 3>{{-1, 0, 7}};
    e.wide = f128(1.0);
    e.wpair = WidePair{{f128(2.0), f128(-4.0)}};
    if (optionals) {
        e.maybe = inner("maybe", 9);
        e.count = 12;
    }
    switch (choice) {
    case 1: e.choice._d(1), e.choice.one(inner("one", 1)); break;
    case 2: e.choice._d(2), e.choice.text(std::string("text")); break;
    case 3: e.choice._d(3), e.choice.plain(42); break;
    case 5: e.choice._d(5), e.choice.halves(WidePair{{f128(0.25), f128(0.5)}}); break;
    default: e.choice._d(4), e.choice.wides({f128(2.0), f128(-4.0)}); break;
    }
    if (optionals && depth > 0) e.next = ext(optionals, choice % 5 + 1, depth - 1);
    if (optionals) e.solo.only = inner("only", 2);
    e.solo.tail = 3;
    return e;
}

// What the provider reports through the listener: each value as C++
// converted it from C's layout.
struct Seen : ::Mir::WatcherBase {
    int calls = 0;
    Lone lone;
    Node node;
    Bounded bounded;
    Texts texts;
    Flag flag;
    void on_lone(Lone l) override { lone = std::move(l), ++calls; }
    void on_node(Node n) override { node = std::move(n), ++calls; }
    void on_bounded(Bounded b) override { bounded = std::move(b), ++calls; }
    void on_texts(Texts t) override { texts = std::move(t), ++calls; }
    void on_flag(Flag f) override { flag = std::move(f), ++calls; }
};

#if defined(__cpp_exceptions) || defined(__EXCEPTIONS)
// Fails each C allocation a call's conversions make, in turn: every C value
// made so far is freed, and the call throws without being made. Ends at the
// first n the conversions finish before.
template <class F> static void fail_each(F call) {
    for (size_t n = 1;; ++n) {
        test_mirrors_fail_c_allocation(n);
        bool threw = false;
        try {
            call();
        } catch (const std::bad_alloc &) {
            threw = true;
        }
        test_mirrors_fail_c_allocation(0);
        CHECK(test_mirrors_c_blocks_live() == 0);
        if (!threw) break;
        CHECK(n < 100000);
    }
}
#endif

int main() {
    // From here on the C values either side allocates are counted.
    test_mirrors_count_c_allocations();
    {
        EchoImpl impl(static_cast<Mir_Echo>(test_mirrors_echo()));
        Echo &echo = impl;
        // The provider reports what it is passed to this listener.
        auto seen = std::make_shared<Seen>();
        const Mir_Watcher watcher = ::Mir::WatcherBase::c_listener(seen);
        test_mirrors_watch(&watcher);

        for (const Mixed &m : mixeds()) {
            Mixed io = m, out;
            CHECK(SAME(Mixed, echo.echo_mixed(m, io, out), m));
            CHECK(SAME(Mixed, out, m));
            // The provider adds one to case `a`.
            if (m._d() == 1) {
                CHECK(io.a() == m.a() + 1);
            } else {
                CHECK(SAME(Mixed, io, m));
            }
        }

        std::vector<ByKind> kinds(3);
        Mixed m;
        m._d(5), m.inners(inners(2));
        kinds[0]._d(Kind::K_A), kinds[0].m(m);
        const Inner pair[2] = {inner("l", 1), inner("r", 2)};
        kinds[1]._d(Kind::K_B), kinds[1].pair(pair);
        kinds[2]._d(Kind::K_C);
        for (const ByKind &b : kinds) CHECK(SAME(ByKind, echo.echo_by_kind(b), b));
        Flag yes, no;
        yes._d(true), yes.yes("yes");
        no._d(false), no.no(42);
        CHECK(SAME(Flag, echo.echo_flag(yes), yes));
        CHECK(SAME(Flag, seen->flag, yes));
        CHECK(SAME(Flag, echo.echo_flag(no), no));
        CHECK(SAME(Flag, seen->flag, no));
        Scalar i, d;
        i._d(1), i.i(-5);
        d._d(2), d.d(-0.25);
        CHECK(SAME(Scalar, echo.echo_scalar(i), i));
        CHECK(SAME(Scalar, echo.echo_scalar(d), d));

        for (bool optionals : {true, false}) {
            const Holder h = holder(optionals);
            Holder io = h, out;
            CHECK(SAME(Holder, echo.echo_holder(h, io, out), h));
            CHECK(SAME(Holder, out, h));
            // The provider adds one to the plain member and to the base's
            // id, which it sets to 1 when unset.
            CHECK(io.the_plain.a == h.the_plain.a + 1);
            CHECK(io.id && *io.id == (h.id ? *h.id + 1 : 1));
            io.the_plain.a = h.the_plain.a;
            io.id = h.id;
            CHECK(SAME(Holder, io, h));

            const WideChild w = wide_child(optionals);
            WideChild wio = w, wout;
            CHECK(SAME(WideChild, echo.echo_wide(w, wio, wout), w));
            CHECK(SAME(WideChild, wout, w));
            // The provider doubles the base's value: 1 becomes 2.
            double v = 0;
            zidl_cdr_f128_to_f64(&wio.v, &v);
            CHECK(v == 2.0);
            wio.v = w.v;
            CHECK(SAME(WideChild, wio, w));
        }

        const Node n = node(3, 1);
        CHECK(SAME(Node, echo.echo_node(n), n));
        CHECK(SAME(Node, seen->node, n));
        Bag bag;
        bag.k = 7;
        bag.xs = inners(3);
        CHECK(SAME(Bag, echo.echo_bag(bag), bag));

        // Bounded strings and sequences, and an array typedef of mirrors.
        for (bool optionals : {true, false}) {
            for (int32_t c = 1; c <= 3; ++c) {
                const Bounded b = bounded(optionals, c);
                Bounded io = b, out;
                CHECK(SAME(Bounded, echo.echo_bounded(b, io, out), b));
                CHECK(SAME(Bounded, seen->bounded, b));
                CHECK(SAME(Bounded, out, b));
                // The provider adds one to the first bounded element.
                CHECK(io.few[0] == b.few[0] + 1);
                io.few[0] = b.few[0];
                CHECK(SAME(Bounded, io, b));
            }
        }

        // Wide strings, bounded and not, in every place a string goes.
        Names nm;
        nm.wcode = {L'f', wchar_t(0xfc), L'r'};
        nm.wtext = WIDE_TEXT;
        nm.tail = 77;
        CHECK(SAME(Names, echo.echo_names(nm), nm));
        for (bool optionals : {true, false}) {
            for (int32_t c = 1; c <= 3; ++c) {
                const Texts t = texts(optionals, c);
                Texts io = t, out;
                CHECK(SAME(Texts, echo.echo_texts(t, io, out), t));
                CHECK(SAME(Texts, seen->texts, t));
                CHECK(SAME(Texts, out, t));
                // The provider upper-cases the inout's first unit.
                CHECK(io.wcode == L"Four");
                io.wcode = t.wcode;
                CHECK(SAME(Texts, io, t));
            }
        }

        // @external members and cases: C points at each value.
        for (bool optionals : {true, false}) {
            for (int32_t choice = 1; choice <= 5; ++choice) {
                const Ext e = ext(optionals, choice, 2);
                Ext io = e, out;
                CHECK(SAME(Ext, echo.echo_ext(e, io, out), e));
                // An @external member reaches the listener too.
                CHECK(SAME(Lone, seen->lone, e.solo));
                CHECK(SAME(Ext, out, e));
                // The provider adds one to what io's held points at.
                CHECK(io.held->n == e.held->n + 1);
                io.held->n = e.held->n;
                CHECK(SAME(Ext, io, e));
            }
        }
        CHECK(seen->calls == 2 + 1 + 6 + 6 + 10);

#if defined(__cpp_exceptions) || defined(__EXCEPTIONS)
        // Running out of C memory part way through a conversion, at each
        // allocation in turn: optionals, externals, unions, sequences and
        // wide strings, nested.
        const Holder h = holder(true);
        fail_each([&] {
            Holder io = h, out;
            (void)echo.echo_holder(h, io, out);
        });
        const Ext e = ext(true, 1, 2);
        fail_each([&] {
            Ext io = e, out;
            (void)echo.echo_ext(e, io, out);
        });
        const Texts t = texts(true, 2);
        fail_each([&] {
            Texts io = t, out;
            (void)echo.echo_texts(t, io, out);
        });
        const Bounded b = bounded(true, 2);
        fail_each([&] {
            Bounded io = b, out;
            (void)echo.echo_bounded(b, io, out);
        });
#endif
        test_mirrors_watch(nullptr);
        watcher.release_listener_data(watcher.listener_data);
    }
    CHECK(test_mirrors_allocator_is_clean());
    std::puts("c++ c_abi_mirrors: all checks passed");
    return 0;
}
