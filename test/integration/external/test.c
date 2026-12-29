/* @external members in generated C: a pointer the value owns (IDL4 to C++
 * 1.0 Table C.5), which changes how a member is held but not how it is
 * encoded. Each external type is checked against its inline twin's bytes in
 * both encodings and byte orders, and its ownership against a counting
 * allocator: every decode, cut short or failing at any allocation, must
 * leave nothing behind once freed. */
#include "fixture.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static size_t live;
static long budget = -1;
static void *allocate(void *ctx, size_t n, size_t a) {
    (void)ctx; (void)a;
    if (budget == 0) return NULL;
    if (budget > 0) budget--;
    void *p = malloc(n);
    if (p) live++;
    return p;
}
static bool resize(void *c, void *p, size_t a, size_t b, size_t d) { (void)c; (void)p; (void)a; (void)b; (void)d; return false; }
static void release(void *c, void *p, size_t n, size_t a) { (void)c; (void)n; (void)a; if (p) { assert(live); live--; free(p); } }

static int version, order;

static size_t encode(int (*ser)(ZidlCdrWriter *, const void *), const void *v, int kind, uint8_t *buf, size_t cap) {
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, cap, version);
    zidl_cdr_writer_set_byte_order(&w, order);
    assert(zidl_cdr_write_encap_kind(&w, kind) == 0);
    assert(ser(&w, v) == 0);
    return w.len;
}

#define SER(T) ((int (*)(ZidlCdrWriter *, const void *))T##_serialize)

/* Encodes VALUE, decodes and re-encodes it the same, and frees cleanly
 * every decode cut short or failing at any allocation. In XCDR1 a top-level
 * appendable sample has no frame: one ending where a member does is a
 * writer's type with fewer members (XTypes 1.3 §7.2.4.4.8), their external
 * values allocated, and its value encodes over it. */
#define ROUND_TRIP(T, VALUE, KIND) do { \
    uint8_t a[2048], c[2048]; \
    size_t na = encode(SER(T), &(VALUE), KIND, a, sizeof a); \
    ZidlCdrReader r; \
    { T out; memset(&out, 0, sizeof out); \
      assert(zidl_cdr_reader_init(&r, a, na) == 0 && T##_deserialize(&r, &out) == 0); \
      size_t nc = encode(SER(T), &out, KIND, c, sizeof c); \
      assert(nc == na && !memcmp(a, c, na)); \
      T##_free(&out); assert(!live); } \
    for (size_t cut = 4; cut < na; cut++) { \
      T out; memset(&out, 0, sizeof out); \
      assert(zidl_cdr_reader_init(&r, a, cut) == 0); \
      if (T##_deserialize(&r, &out) == 0) { \
        assert(version == ZIDL_XCDR1 && (KIND) == ZIDL_EXT_APPENDABLE); \
        size_t nc = encode(SER(T), &out, KIND, c, sizeof c); \
        assert(nc >= cut && !memcmp(a, c, cut)); } \
      T##_free(&out); assert(!live); } \
    for (long limit = 0;; limit++) { \
      budget = limit; T out; memset(&out, 0, sizeof out); \
      assert(zidl_cdr_reader_init(&r, a, na) == 0); \
      int rc = T##_deserialize(&r, &out); \
      T##_free(&out); assert(!live); budget = -1; \
      if (rc == 0) break;\
      assert(limit < 100); } \
} while (0)

#define EQUAL_WIRE(TE, EXT, TI, INL, KIND) do { \
    uint8_t a[2048], b[2048]; \
    size_t na = encode(SER(TE), &(EXT), KIND, a, sizeof a); \
    size_t nb = encode(SER(TI), &(INL), KIND, b, sizeof b); \
    assert(na == nb && !memcmp(a, b, na)); \
    ROUND_TRIP(TE, EXT, KIND); \
} while (0)

static void test_same_wire(void) {
    X_Leaf a = {7, (char *)"seven"}, b = {-1, (char *)""};
    X_Leaf leaves[2] = {{7, (char *)"seven"}, {-1, (char *)""}};

    X_FinalExt fe = {&a, 3};
    X_FinalInline fi = {a, 3};
    EQUAL_WIRE(X_FinalExt, fe, X_FinalInline, fi, ZIDL_EXT_FINAL);

    X_AppExt ae = {&a, &b};
    X_AppInline ai = {1u, a, b};
    EQUAL_WIRE(X_AppExt, ae, X_AppInline, ai, ZIDL_EXT_APPENDABLE);
    X_AppExt ae_absent = {&a, NULL};
    X_AppInline ai_absent = {0u, a, {0, NULL}};
    EQUAL_WIRE(X_AppExt, ae_absent, X_AppInline, ai_absent, ZIDL_EXT_APPENDABLE);

    X_Leaf_seq seq = {2, 2, leaves, false};
    X_MutExt me = {&a, &b, &seq};
    X_MutInline mi = {1u, a, b, {2, 2, leaves, false}};
    EQUAL_WIRE(X_MutExt, me, X_MutInline, mi, ZIDL_EXT_MUTABLE);

    X_KeyedExt ke = {&a, 9};
    X_KeyedInline ki = {a, 9};
    EQUAL_WIRE(X_KeyedExt, ke, X_KeyedInline, ki, ZIDL_EXT_FINAL);

    X_CaseExt ce = {1, {.big = &a}};
    X_CaseInline ci = {1, {.big = a}};
    EQUAL_WIRE(X_CaseExt, ce, X_CaseInline, ci, ZIDL_EXT_FINAL);
    X_CaseExt ce_small = {2, {.small = 5}};
    X_CaseInline ci_small = {2, {.small = 5}};
    EQUAL_WIRE(X_CaseExt, ce_small, X_CaseInline, ci_small, ZIDL_EXT_FINAL);

    X_MutCaseExt mce = {1, {.big = &a}};
    X_MutCaseInline mci = {1, {.big = a}};
    EQUAL_WIRE(X_MutCaseExt, mce, X_MutCaseInline, mci, ZIDL_EXT_MUTABLE);
}

static void test_arrays(void) {
    X_Leaf leaves[2] = {{1, (char *)"one"}, {2, (char *)"two"}};
    int32_t a[2][3] = {{1, 2, 3}, {4, 5, 6}};
    char s[9] = "hi";

    X_ArrExt ae = {&a, &s, &leaves};
    X_ArrInline ai = {1u, {{1, 2, 3}, {4, 5, 6}}, "hi", {{1, (char *)"one"}, {2, (char *)"two"}}};
    EQUAL_WIRE(X_ArrExt, ae, X_ArrInline, ai, ZIDL_EXT_APPENDABLE);
    X_ArrExt ae_absent = {&a, &s, NULL};
    X_ArrInline ai_absent = {0u, {{1, 2, 3}, {4, 5, 6}}, "hi", {{0, NULL}, {0, NULL}}};
    EQUAL_WIRE(X_ArrExt, ae_absent, X_ArrInline, ai_absent, ZIDL_EXT_APPENDABLE);

    X_ArrCaseExt ce = {1, {.pair = &leaves}};
    X_ArrCaseInline ci = {1, {.pair = {{1, (char *)"one"}, {2, (char *)"two"}}}};
    EQUAL_WIRE(X_ArrCaseExt, ce, X_ArrCaseInline, ci, ZIDL_EXT_FINAL);
    X_ArrCaseExt ce_small = {2, {.small = 5}};
    X_ArrCaseInline ci_small = {2, {.small = 5}};
    EQUAL_WIRE(X_ArrCaseExt, ce_small, X_ArrCaseInline, ci_small, ZIDL_EXT_FINAL);
    X_MutArrCaseExt mce = {1, {.pair = &leaves}};
    X_MutArrCaseInline mci = {1, {.pair = {{1, (char *)"one"}, {2, (char *)"two"}}}};
    EQUAL_WIRE(X_MutArrCaseExt, mce, X_MutArrCaseInline, mci, ZIDL_EXT_MUTABLE);
}

/* Several types pointed at, through a typedef and a map, and a wide string. */
static void test_many(void) {
    X_Leaf a = {1, (char *)"a"}, la = {3, (char *)"alias"};
    X_LeafLonger b = {2, (char *)"b", 9};
    uint16_t w[5] = {'w', 'i', 'd', 'e', 0};
    zidl_map_int32_t_X_Leaf_map_entry entries[2] = {{4, {4, (char *)"four"}}, {5, {5, (char *)"five"}}};
    zidl_map_int32_t_X_Leaf_map m = {2, 2, entries, false};
    X_ManyExt me = {&a, &b, &w, &m, &la};
    X_ManyInline mi = {a, b, {'w', 'i', 'd', 'e', 0}, m, la};
    EQUAL_WIRE(X_ManyExt, me, X_ManyInline, mi, ZIDL_EXT_APPENDABLE);
}

/* An exception is generated as a final struct with its members. */
static void test_exception(void) {
    X_Leaf at = {7, (char *)"here"}, detail = {8, (char *)"why"};
    int32_t trail[3] = {1, 2, 3};
    X_Fault fe = {1u, 5, (char *)"bad", detail, &at, {3, 3, trail, false}, 7};
    X_FaultInline fi = {1u, 5, (char *)"bad", detail, at, {3, 3, trail, false}, 7};
    EQUAL_WIRE(X_Fault, fe, X_FaultInline, fi, ZIDL_EXT_FINAL);
    X_Fault fe_absent = {0u, 0, (char *)"", {0, NULL}, &at, {0, 0, NULL, false}, 7};
    X_FaultInline fi_absent = {0u, 0, (char *)"", {0, NULL}, at, {0, 0, NULL, false}, 7};
    EQUAL_WIRE(X_Fault, fe_absent, X_FaultInline, fi_absent, ZIDL_EXT_FINAL);
}

static void test_key_hash(void) {
    X_Leaf a = {7, (char *)"seven"};
    X_KeyedExt ke = {&a, 9};
    X_KeyedInline ki = {a, 1};
    uint8_t want[16], got[16], from_cdr[16], buf[512];
    assert(X_KeyedInline_compute_key_hash(&ki, want) == 0);
    assert(X_KeyedExt_compute_key_hash(&ke, got) == 0);
    assert(!memcmp(want, got, 16));
    size_t n = encode(SER(X_KeyedExt), &ke, ZIDL_EXT_FINAL, buf, sizeof buf);
    assert(X_KeyedExt_compute_key_hash_from_cdr(buf, n, from_cdr) == 0);
    assert(!memcmp(want, from_cdr, 16));
    assert(!live);
}

static void test_recursion(void) {
    /* Node -> Wrap -> Node -> Wrap -> Node(leaf), and a three-long list. */
    X_Node leaf = {1, {.as_leaf = {3, (char *)"deep"}}};
    X_Node inner = {2, {.as_wrap = {&leaf}}};
    X_Node outer = {2, {.as_wrap = {&inner}}};
    ROUND_TRIP(X_Node, outer, ZIDL_EXT_FINAL);
    X_List third = {3, NULL}, second = {2, &third}, list = {1, &second};
    ROUND_TRIP(X_List, list, ZIDL_EXT_APPENDABLE);

    uint8_t buf[512];
    size_t n = encode(SER(X_Node), &outer, ZIDL_EXT_FINAL, buf, sizeof buf);
    ZidlCdrReader r;
    X_Node got; memset(&got, 0, sizeof got);
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_Node_deserialize(&r, &got) == 0);
    X_Node *deep = got._u.as_wrap.child->_u.as_wrap.child;
    assert(deep->_d == 1 && !strcmp(deep->_u.as_leaf.label, "deep"));
    X_Node_free(&got);
    assert(!live && got._u.as_wrap.child == NULL);
}

static void test_unset_member(void) {
    uint8_t buf[256];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, ZIDL_XCDR2);
    X_FinalExt fe = {NULL, 3};
    assert(X_FinalExt_serialize(&w, &fe) == ZIDL_CDR_INVALID);
    X_Wrap wrap = {NULL};
    zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, ZIDL_XCDR1);
    assert(X_Wrap_serialize(&w, &wrap) == ZIDL_CDR_INVALID);
    X_CaseExt ce = {1, {.big = NULL}};
    zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, ZIDL_XCDR2);
    assert(X_CaseExt_serialize(&w, &ce) == ZIDL_CDR_INVALID);
    X_KeyedExt ke = {NULL, 1};
    uint8_t hash[16];
    assert(X_KeyedExt_compute_key_hash(&ke, hash) == ZIDL_CDR_INVALID);
    X_Fault fault;
    X_Fault_default(&fault);
    assert(fault.at == NULL && fault.seven == 7);
    zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, ZIDL_XCDR2);
    assert(X_Fault_serialize(&w, &fault) == ZIDL_CDR_INVALID);
}

static void test_left_out(void) {
    /* MutPartial is MutExt without `a`; MutCaseNone carries only the discriminator. */
    uint8_t buf[256];
    X_MutPartial partial; memset(&partial, 0, sizeof partial);
    size_t n = encode(SER(X_MutPartial), &partial, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    ZidlCdrReader r;
    X_MutExt me; memset(&me, 0, sizeof me);
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutExt_deserialize(&r, &me) == 0);
    assert(me.a && me.a->v == 0 && !me.b && me.c && me.c->_length == 0);
    X_MutExt_free(&me);
    assert(!live);

    X_MutCaseNone none = {1, {.other = 0}};
    n = encode(SER(X_MutCaseNone), &none, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    X_MutCaseExt picked; memset(&picked, 0, sizeof picked);
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutCaseExt_deserialize(&r, &picked) == 0);
    assert(picked._d == 1 && picked._u.big && picked._u.big->v == 0);
    X_MutCaseExt_free(&picked);
    assert(!live);

    X_MutCaseNone small = {2, {.other = 0}};
    n = encode(SER(X_MutCaseNone), &small, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    X_MutDefaultExt by_default; memset(&by_default, 0, sizeof by_default);
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutDefaultExt_deserialize(&r, &by_default) == 0);
    assert(by_default._d == 2 && by_default._u.small == 0 && !live);
    X_MutDefaultExt_free(&by_default);
    none._d = 9;
    n = encode(SER(X_MutCaseNone), &none, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    memset(&by_default, 0, sizeof by_default);
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutDefaultExt_deserialize(&r, &by_default) == 0);
    assert(by_default._d == 9 && by_default._u.big && by_default._u.big->v == 0);
    X_MutDefaultExt_free(&by_default);
    assert(!live);
}

/* A case decoded and then refused (its member is longer than it reads) is
 * freed once. */
static void test_refused_case(void) {
    uint8_t buf[256];
    X_MutCaseLonger longer = {1, {.big = {1, (char *)"x", 5}}};
    size_t n = encode(SER(X_MutCaseLonger), &longer, ZIDL_EXT_MUTABLE, buf, sizeof buf);
    ZidlCdrReader r;
    X_MutCaseExt out; memset(&out, 0, sizeof out);
    assert(zidl_cdr_reader_init(&r, buf, n) == 0 && X_MutCaseExt_deserialize(&r, &out) != 0);
    X_MutCaseExt_free(&out);
    assert(!live);
}

int main(void) {
    const ZidlAllocator alloc = {NULL, allocate, resize, release};
    zidl_cdr_set_allocator(&alloc);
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
    test_unset_member();
    test_left_out();
    test_refused_case();
    zidl_cdr_set_allocator(NULL);
    printf("external C: all checks passed\n");
    return 0;
}
