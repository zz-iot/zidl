// @external members in generated C++: a zidl::external, a std::shared_ptr
// whose copies are deep (IDL4 to C++ 1.0 Table 7.18), which changes how a
// member is held but not how it is encoded. Each external type is checked
// against its inline twin's bytes in both encodings and byte orders, and its
// ownership against a counting global operator new: every decode, cut short
// or failing at any allocation, must leave nothing behind.
#ifdef SPLIT
#include "fixture_all.hpp"
#else
#include "fixture.hpp"
#endif
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <new>
#include <utility>

static long live;
static long budget = -1;

void *operator new(std::size_t n) {
    if (budget == 0) throw std::bad_alloc();
    if (budget > 0) budget--;
    void *p = std::malloc(n ? n : 1);
    if (!p) throw std::bad_alloc();
    live++;
    return p;
}
void operator delete(void *p) noexcept {
    if (!p) return;
    assert(live > 0);
    live--;
    std::free(p);
}
void operator delete(void *p, std::size_t) noexcept { operator delete(p); }

static int version, order;

template <class T> using Ser = int (*)(ZidlCdrWriter *, const T *);
template <class T> using Des = int (*)(ZidlCdrReader *, T *);

template <class T>
static size_t encode(Ser<T> ser, const T &v, int kind, uint8_t *buf, size_t cap) {
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, cap, version);
    zidl_cdr_writer_set_byte_order(&w, order);
    assert(zidl_cdr_write_encap_kind(&w, kind) == 0);
    assert(ser(&w, &v) == 0);
    return w.len;
}

// Encodes `value`, decodes and re-encodes it the same, and frees everything
// of each decode cut short or failing at any allocation.
template <class T>
static void round_trip(Ser<T> ser, Des<T> des, const T &value, int kind) {
    uint8_t a[2048], c[2048];
    const size_t na = encode(ser, value, kind, a, sizeof a);
    const long before = live;
    ZidlCdrReader r;
    {
        T out{};
        assert(zidl_cdr_reader_init(&r, a, na) == 0 && des(&r, &out) == 0);
        const size_t nc = encode(ser, out, kind, c, sizeof c);
        assert(nc == na && !std::memcmp(a, c, na));
        // A copy is deep, and encodes the same.
        T copy = out;
        assert(encode(ser, copy, kind, c, sizeof c) == na && !std::memcmp(a, c, na));
    }
    assert(live == before);
    // In XCDR1 a top-level appendable sample has no frame: one ending where a
    // member does is a writer's type with fewer members (XTypes 1.3
    // §7.2.4.4.8), their external values allocated, and its value encodes
    // over it.
    for (size_t cut = 4; cut < na; cut++) {
        {
            T out{};
            assert(zidl_cdr_reader_init(&r, a, cut) == 0);
            if (des(&r, &out) == 0) {
                assert(version == ZIDL_XCDR1 && kind == ZIDL_EXT_APPENDABLE);
                const size_t nc = encode(ser, out, kind, c, sizeof c);
                assert(nc >= cut && !std::memcmp(a, c, cut));
            }
        }
        assert(live == before);
    }
    for (long limit = 0;; limit++) {
        int rc;
        {
            T out{};
            assert(zidl_cdr_reader_init(&r, a, na) == 0);
            budget = limit;
            rc = des(&r, &out);
            budget = -1;
        }
        assert(live == before);
        if (rc == 0) break;
        assert(limit < 200);
    }
}

#define RT(T, VALUE, KIND) round_trip<::X::T>(X_##T##_serialize, X_##T##_deserialize, VALUE, KIND)
#define EQUAL_WIRE(TE, EXT, TI, INL, KIND) do { \
    uint8_t a_[2048], b_[2048]; \
    const size_t na_ = encode<::X::TE>(X_##TE##_serialize, EXT, KIND, a_, sizeof a_); \
    const size_t nb_ = encode<::X::TI>(X_##TI##_serialize, INL, KIND, b_, sizeof b_); \
    assert(na_ == nb_ && !std::memcmp(a_, b_, na_)); \
    RT(TE, EXT, KIND); \
} while (0)

static void test_same_wire() {
    const X::Leaf a{7, "seven"}, b{-1, ""};

    const X::FinalExt fe{a, 3};
    const X::FinalInline fi{a, 3};
    EQUAL_WIRE(FinalExt, fe, FinalInline, fi, ZIDL_EXT_FINAL);

    const X::AppExt ae{a, b};
    const X::AppInline ai{a, b};
    EQUAL_WIRE(AppExt, ae, AppInline, ai, ZIDL_EXT_APPENDABLE);
    const X::AppExt ae_absent{a, nullptr};
    const X::AppInline ai_absent{a, std::nullopt};
    EQUAL_WIRE(AppExt, ae_absent, AppInline, ai_absent, ZIDL_EXT_APPENDABLE);

    const X::MutExt me{a, b, std::vector<X::Leaf>{a, b}};
    const X::MutInline mi{a, b, {a, b}};
    EQUAL_WIRE(MutExt, me, MutInline, mi, ZIDL_EXT_MUTABLE);

    const X::KeyedExt ke{a, 9};
    const X::KeyedInline ki{a, 9};
    EQUAL_WIRE(KeyedExt, ke, KeyedInline, ki, ZIDL_EXT_FINAL);

    X::CaseExt ce;
    ce._d(1);
    ce.big(a);
    X::CaseInline ci;
    ci._d(1);
    ci.big(a);
    EQUAL_WIRE(CaseExt, ce, CaseInline, ci, ZIDL_EXT_FINAL);
    X::CaseExt ce_small;
    ce_small._d(2);
    ce_small.small(5);
    X::CaseInline ci_small;
    ci_small._d(2);
    ci_small.small(5);
    EQUAL_WIRE(CaseExt, ce_small, CaseInline, ci_small, ZIDL_EXT_FINAL);

    X::MutCaseExt mce;
    mce._d(1);
    mce.big(a);
    X::MutCaseInline mci;
    mci._d(1);
    mci.big(a);
    EQUAL_WIRE(MutCaseExt, mce, MutCaseInline, mci, ZIDL_EXT_MUTABLE);
}

static void test_arrays() {
    const std::array<X::Leaf, 2> leaves{{{1, "one"}, {2, "two"}}};
    const std::array<std::array<int32_t, 3>, 2> grid{{{{1, 2, 3}}, {{4, 5, 6}}}};

    const X::ArrExt ae{grid, std::string("hi"), leaves};
    const X::ArrInline ai{{{1, 2, 3}, {4, 5, 6}}, "hi", leaves};
    EQUAL_WIRE(ArrExt, ae, ArrInline, ai, ZIDL_EXT_APPENDABLE);
    const X::ArrExt ae_absent{grid, std::string("hi"), nullptr};
    const X::ArrInline ai_absent{{{1, 2, 3}, {4, 5, 6}}, "hi", std::nullopt};
    EQUAL_WIRE(ArrExt, ae_absent, ArrInline, ai_absent, ZIDL_EXT_APPENDABLE);

    X::ArrCaseExt ce;
    ce._d(1);
    ce.pair(leaves);
    X::ArrCaseInline ci;
    ci._d(1);
    const X::Leaf raw[2] = {{1, "one"}, {2, "two"}};
    ci.pair(raw);
    EQUAL_WIRE(ArrCaseExt, ce, ArrCaseInline, ci, ZIDL_EXT_FINAL);
    X::MutArrCaseExt mce;
    mce._d(1);
    mce.pair(leaves);
    X::MutArrCaseInline mci;
    mci._d(1);
    mci.pair(raw);
    EQUAL_WIRE(MutArrCaseExt, mce, MutArrCaseInline, mci, ZIDL_EXT_MUTABLE);
}

// Several types pointed at, through a typedef and a map, and a wide string.
static void test_many() {
    const X::Leaf a{1, "a"}, la{3, "alias"};
    const X::LeafLonger b{2, "b", 9};
    const std::map<int32_t, X::Leaf> m{{4, X::Leaf{4, "four"}}, {5, X::Leaf{5, "five"}}};
    const X::ManyExt me{a, b, std::wstring(L"wide"), m, la};
    const X::ManyInline mi{a, b, L"wide", m, la};
    EQUAL_WIRE(ManyExt, me, ManyInline, mi, ZIDL_EXT_APPENDABLE);
}

static void test_key_hash() {
    const X::Leaf a{7, "seven"};
    const X::KeyedExt ke{a, 9};
    const X::KeyedInline ki{a, 1};
    uint8_t want[16], got[16], from_cdr[16], buf[512];
    assert(X_KeyedInline_compute_key_hash(&ki, want) == 0);
    assert(X_KeyedExt_compute_key_hash(&ke, got) == 0);
    assert(!std::memcmp(want, got, 16));
    const size_t n = encode<X::KeyedExt>(X_KeyedExt_serialize, ke, ZIDL_EXT_FINAL, buf, sizeof buf);
    assert(X_KeyedExt_compute_key_hash_from_cdr(buf, n, from_cdr) == 0);
    assert(!std::memcmp(want, from_cdr, 16));
}

static void test_recursion() {
    // Node -> Wrap -> Node -> Wrap -> Node(leaf), and a three-long list.
    X::Node leaf;
    leaf._d(1);
    leaf.as_leaf(X::Leaf{3, "deep"});
    X::Node inner;
    inner._d(2);
    inner.as_wrap(X::Wrap{leaf});
    X::Node outer;
    outer._d(2);
    outer.as_wrap(X::Wrap{inner});
    RT(Node, outer, ZIDL_EXT_FINAL);
    const X::List list{1, X::List{2, X::List{3, nullptr}}};
    RT(List, list, ZIDL_EXT_APPENDABLE);

    uint8_t buf[512];
    const size_t n = encode<X::Node>(X_Node_serialize, outer, ZIDL_EXT_FINAL, buf, sizeof buf);
    ZidlCdrReader r;
    X::Node got;
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_Node_deserialize(&r, &got) == 0);
    // A struct case's getter returns a copy, which owns copies of its own.
    const X::Wrap outer_wrap = got.as_wrap();
    const X::Wrap inner_wrap = outer_wrap.child->as_wrap();
    const X::Node &deep = *inner_wrap.child;
    assert(deep._d() == 1 && deep.as_leaf().label == "deep");
}

static void test_copies() {
    const long before = live;
    {
        const X::List list{1, X::List{2, X::List{3, nullptr}}};
        X::List copy = list;
        assert(copy.next.get() != list.next.get() && copy.next->next->v == 3);
        X::List assigned{0, nullptr};
        assigned = list;
        assert(assigned.next.get() != list.next.get() && assigned.next->next->v == 3);
        // A move keeps the object it moves.
        const X::List *second = assigned.next.get();
        X::List moved = std::move(assigned);
        assert(moved.next.get() == second && !assigned.next);
        moved.next = nullptr;
        assert(!moved.next);

        X::CaseExt ce;
        ce._d(1);
        ce.big(X::Leaf{4, "four"});
        X::CaseExt case_copy = ce;
        assert(case_copy.big().get() != ce.big().get() && case_copy.big()->label == "four");
        X::CaseExt case_assigned;
        case_assigned = ce;
        assert(case_assigned._d() == 1 && case_assigned.big().get() != ce.big().get());
        // Leaving the case releases what it pointed at.
        case_assigned._d(2);
        case_assigned.small(5);
    }
    assert(live == before);
}

// An exception is generated as a final struct with its members, deriving
// from std::exception.
static void test_exception() {
    const X::Leaf at{7, "here"};
    X::Fault fe;
    fe.code = 5;
    fe.msg = "bad";
    fe.detail = X::Leaf{8, "why"};
    fe.at = at;
    fe.trail = {1, 2, 3};
    const X::FaultInline fi{5, "bad", X::Leaf{8, "why"}, at, {1, 2, 3}, 7};
    EQUAL_WIRE(Fault, fe, FaultInline, fi, ZIDL_EXT_FINAL);
    X::Fault absent;
    absent.at = at;
    X::FaultInline inline_absent;
    inline_absent.at = at;
    EQUAL_WIRE(Fault, absent, FaultInline, inline_absent, ZIDL_EXT_FINAL);
    const std::exception &thrown = fe;
    assert(std::strcmp(thrown.what(), "Fault") == 0);
}

static void test_unset_member() {
    uint8_t buf[256];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, ZIDL_XCDR2);
    const X::FinalExt fe{nullptr, 3};
    assert(X_FinalExt_serialize(&w, &fe) == ZIDL_CDR_INVALID);
    const X::Wrap wrap{};
    zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, ZIDL_XCDR1);
    assert(X_Wrap_serialize(&w, &wrap) == ZIDL_CDR_INVALID);
    X::CaseExt ce;
    ce._d(1);
    zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, ZIDL_XCDR2);
    assert(X_CaseExt_serialize(&w, &ce) == ZIDL_CDR_INVALID);
    const X::Fault fault;
    assert(fault.seven == 7 && !fault.at);
    zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, ZIDL_XCDR2);
    assert(X_Fault_serialize(&w, &fault) == ZIDL_CDR_INVALID);
    const X::KeyedExt ke{nullptr, 1};
    uint8_t hash[16];
    assert(X_KeyedExt_compute_key_hash(&ke, hash) == ZIDL_CDR_INVALID);
}

static void test_left_out() {
    // MutPartial is MutExt without `a`; MutCaseNone carries only the discriminator.
    uint8_t buf[256];
    size_t n = encode<X::MutPartial>(X_MutPartial_serialize, X::MutPartial{}, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    ZidlCdrReader r;
    X::MutExt me;
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutExt_deserialize(&r, &me) == 0);
    assert(me.a && me.a->v == 0 && !me.b && me.c && me.c->empty());
    // Decoded into a reused value, a left-out member keeps what it held, as
    // an inline one does; a present one gets an object of its own.
    const X::MutExt full{X::Leaf{5, "five"}, X::Leaf{6, "six"}, std::vector<X::Leaf>{}};
    n = encode<X::MutExt>(X_MutExt_serialize, full, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutExt_deserialize(&r, &me) == 0);
    const std::shared_ptr<X::Leaf> held = me.a;
    n = encode<X::MutPartial>(X_MutPartial_serialize, X::MutPartial{}, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutExt_deserialize(&r, &me) == 0);
    assert(me.a == held && me.a->v == 5 && !me.b);
    n = encode<X::MutExt>(X_MutExt_serialize, full, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutExt_deserialize(&r, &me) == 0);
    assert(me.a != held && held->v == 5);

    X::MutCaseNone none;
    none._d(1);
    n = encode<X::MutCaseNone>(X_MutCaseNone_serialize, none, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    X::MutCaseExt picked;
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutCaseExt_deserialize(&r, &picked) == 0);
    assert(picked._d() == 1 && picked.big() && picked.big()->v == 0);

    // An external default case takes only the discriminators no other case does.
    none._d(2);
    n = encode<X::MutCaseNone>(X_MutCaseNone_serialize, none, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    X::MutDefaultExt by_default;
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutDefaultExt_deserialize(&r, &by_default) == 0);
    assert(by_default._d() == 2 && by_default.small() == 0);
    none._d(9);
    n = encode<X::MutCaseNone>(X_MutCaseNone_serialize, none, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    X::MutDefaultExt other;
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutDefaultExt_deserialize(&r, &other) == 0);
    assert(other._d() == 9 && other.big() && other.big()->v == 0);
}

// A case decoded and then refused (its member is longer than it reads)
// leaves nothing behind.
static void test_refused_case() {
    uint8_t buf[256];
    X::MutCaseLonger longer;
    longer._d(1);
    longer.big(X::LeafLonger{1, "x", 5});
    const size_t n = encode<X::MutCaseLonger>(X_MutCaseLonger_serialize, longer, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    const long before = live;
    {
        ZidlCdrReader r;
        X::MutCaseExt out;
        assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutCaseExt_deserialize(&r, &out) != 0);
    }
    assert(live == before);
}

int main() {
    for (version = ZIDL_XCDR1; version <= ZIDL_XCDR2; version++)
        for (order = ZIDL_CDR_LE; order <= ZIDL_CDR_BE; order++) {
            test_same_wire();
            test_arrays();
            test_many();
            test_exception();
            test_recursion();
        }
    version = ZIDL_XCDR2;
    order = ZIDL_CDR_LE;
    test_key_hash();
    test_copies();
    test_unset_member();
    test_left_out();
    test_refused_case();
    std::printf("external C++: all checks passed\n");
    return 0;
}
