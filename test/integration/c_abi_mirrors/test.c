/* Round-trips mirrors.idl's types through the Zig provider's exported C API
 * (provider.zig), in every parameter direction, and compares deeply. Values
 * are built with the allocator registered through zidl_cdr_set_allocator,
 * which the Zig side frees them with: it counts every block, so a conversion
 * that leaks (or frees what it didn't allocate) fails the final check. */
#include <assert.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#include "mirrors.h"
#include "zidl_cdr.h"

extern Mir_Echo test_mirrors_echo(void);
extern bool test_mirrors_allocator_is_clean(void);

/* ── Counting allocator ───────────────────────────────────────────────────── */

static size_t live_blocks, live_bytes;

static void *count_alloc(void *ctx, size_t len, size_t alignment) {
    (void)ctx;
    (void)alignment;
    void *p = malloc(len ? len : 1);
    if (p) ++live_blocks, live_bytes += len;
    return p;
}

static bool count_resize(void *ctx, void *p, size_t old_len, size_t new_len, size_t alignment) {
    (void)ctx, (void)p, (void)old_len, (void)new_len, (void)alignment;
    return false;
}

static void count_free(void *ctx, void *p, size_t len, size_t alignment) {
    (void)ctx;
    (void)alignment;
    if (!p) return;
    assert(live_blocks > 0 && live_bytes >= len);
    --live_blocks, live_bytes -= len;
    free(p);
}

static const ZidlAllocator counting = {NULL, count_alloc, count_resize, count_free};

static char *dup_str(const char *s) {
    char *out = zidl_cdr_strdup(s);
    assert(out != NULL);
    return out;
}

static void *alloc_n(size_t n, size_t size) {
    void *out = zidl_cdr_alloc(n * size);
    assert(out != NULL);
    memset(out, 0, n * size);
    return out;
}

/* ── Builders ─────────────────────────────────────────────────────────────── */

static Mir_Inner make_inner(const char *s, int32_t n) {
    Mir_Inner v = {dup_str(s), n};
    return v;
}

static Mir_Inner_seq make_inners(uint32_t n) {
    Mir_Inner_seq seq = {n, n, alloc_n(n, sizeof(Mir_Inner)), true};
    for (uint32_t i = 0; i < n; ++i) seq._buffer[i] = make_inner(i % 2 ? "odd" : "even", (int32_t)i * 10);
    return seq;
}

static int32_t_seq make_nums(uint32_t n) {
    int32_t_seq seq = {n, n, alloc_n(n, sizeof(int32_t)), true};
    for (uint32_t i = 0; i < n; ++i) seq._buffer[i] = (int32_t)(i * i) - 3;
    return seq;
}

/* Every case of Mixed, by its discriminant; 200 selects the default case. */
static const uint8_t mixed_cases[] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 200};

static Mir_Mixed make_mixed(uint8_t d) {
    Mir_Mixed v;
    memset(&v, 0, sizeof v);
    v._d = d;
    switch (d) {
    case 1: v._u.a = -17; break;
    case 2: case 3: v._u.in_struct = make_inner("inside", d); break;
    case 4: v._u.s = dup_str("a string case"); break;
    case 5: v._u.inners = make_inners(3); break;
    case 6: v._u.nums = make_nums(4); break;
    case 7: for (int i = 0; i < 16; ++i) v._u.q.bytes[i] = (uint8_t)(0x3f + i); break;
    case 8: v._u.in_plain.a = 77; v._u.in_plain.b = 0xab; break;
    case 9: break;
    default: v._u.h[0] = 1; v._u.h[1] = 2; v._u.h[2] = 3; break;
    }
    return v;
}

static Mir_Mixed_seq make_mixeds(void) {
    const uint32_t n = sizeof mixed_cases;
    Mir_Mixed_seq seq = {n, n, alloc_n(n, sizeof(Mir_Mixed)), true};
    for (uint32_t i = 0; i < n; ++i) seq._buffer[i] = make_mixed(mixed_cases[i]);
    return seq;
}

static Mir_ByKind make_by_kind(Mir_Kind k) {
    Mir_ByKind v;
    memset(&v, 0, sizeof v);
    v._d = k;
    if (k == Mir_Kind_K_A) v._u.m = make_mixed(5);
    if (k == Mir_Kind_K_B) {
        v._u.pair[0] = make_inner("left", 1);
        v._u.pair[1] = make_inner("right", 2);
    }
    return v;
}

static Mir_Flag make_flag(bool d) {
    Mir_Flag v;
    memset(&v, 0, sizeof v);
    v._d = d;
    if (d) v._u.yes = dup_str("yes!");
    else v._u.no = 42;
    return v;
}

static Mir_Holder make_holder(bool optionals) {
    Mir_Holder v;
    memset(&v, 0, sizeof v);
    v._base.name = dup_str("holder");
    if (optionals) {
        Mir_Base_set_id(&v._base, 9);
        Mir_Holder_set_maybe_inner(&v, make_inner("maybe", 3));
        Mir_Holder_set_maybe_s(&v, dup_str("maybe s"));
        Mir_Holder_set_maybe_nums(&v, make_nums(2));
        Mir_Holder_set_maybe_mixed(&v, make_mixed(4));
        Mir_Holder_set_maybe_kind(&v, Mir_Kind_K_C);
        Mir_Holder_set_maybe_mixeds(&v, make_mixeds());
    }
    v.one_mixed = make_mixed(2);
    v.by_kind = make_by_kind(Mir_Kind_K_B);
    v.the_flag = make_flag(true);
    v.the_scalar._d = 2;
    v.the_scalar._u.d = 2.5;
    v.the_plain.a = 5;
    v.the_plain.b = 6;
    v.aliased = make_inner("alias", 4);
    v.inners = make_inners(2);
    v.mixeds = make_mixeds();
    v.mixed_seq = make_mixeds();
    v.names._maximum = v.names._length = 2;
    v.names._buffer = alloc_n(2, sizeof(char *));
    v.names._buffer[0] = dup_str("first");
    v.names._buffer[1] = dup_str("second");
    v.names._release = true;
    v.mixed_pair[0] = make_mixed(6);
    v.mixed_pair[1] = make_mixed(200);
    return v;
}

static Mir_Node make_node(int depth, int32_t v) {
    Mir_Node n;
    memset(&n, 0, sizeof n);
    n.v = v;
    n.label = dup_str(depth ? "branch" : "leaf");
    if (depth > 0) {
        n.kids._maximum = n.kids._length = 2;
        n.kids._buffer = alloc_n(2, sizeof(Mir_Node));
        n.kids._release = true;
        n.kids._buffer[0] = make_node(depth - 1, v * 2);
        n.kids._buffer[1] = make_node(depth - 1, v * 2 + 1);
    }
    return n;
}

/* ── Comparisons ──────────────────────────────────────────────────────────── */

static bool eq_inner(const Mir_Inner *a, const Mir_Inner *b) {
    return a->n == b->n && strcmp(a->s, b->s) == 0;
}

static bool eq_inners(const Mir_Inner_seq *a, const Mir_Inner_seq *b) {
    if (a->_length != b->_length) return false;
    for (uint32_t i = 0; i < a->_length; ++i)
        if (!eq_inner(&a->_buffer[i], &b->_buffer[i])) return false;
    return true;
}

static bool eq_nums(const int32_t_seq *a, const int32_t_seq *b) {
    return a->_length == b->_length && (a->_length == 0 || memcmp(a->_buffer, b->_buffer, a->_length * sizeof(int32_t)) == 0);
}

static bool eq_mixed(const Mir_Mixed *a, const Mir_Mixed *b) {
    if (a->_d != b->_d) return false;
    switch (a->_d) {
    case 1: return a->_u.a == b->_u.a;
    case 2: case 3: return eq_inner(&a->_u.in_struct, &b->_u.in_struct);
    case 4: return strcmp(a->_u.s, b->_u.s) == 0;
    case 5: return eq_inners(&a->_u.inners, &b->_u.inners);
    case 6: return eq_nums(&a->_u.nums, &b->_u.nums);
    case 7: return memcmp(&a->_u.q, &b->_u.q, sizeof a->_u.q) == 0;
    case 8: return a->_u.in_plain.a == b->_u.in_plain.a && a->_u.in_plain.b == b->_u.in_plain.b;
    case 9: return true;
    default: return memcmp(a->_u.h, b->_u.h, sizeof a->_u.h) == 0;
    }
}

static bool eq_mixeds(const Mir_Mixed_seq *a, const Mir_Mixed_seq *b) {
    if (a->_length != b->_length) return false;
    for (uint32_t i = 0; i < a->_length; ++i)
        if (!eq_mixed(&a->_buffer[i], &b->_buffer[i])) return false;
    return true;
}

static bool eq_by_kind(const Mir_ByKind *a, const Mir_ByKind *b) {
    if (a->_d != b->_d) return false;
    if (a->_d == Mir_Kind_K_A) return eq_mixed(&a->_u.m, &b->_u.m);
    if (a->_d == Mir_Kind_K_B) return eq_inner(&a->_u.pair[0], &b->_u.pair[0]) && eq_inner(&a->_u.pair[1], &b->_u.pair[1]);
    return true;
}

static bool eq_flag(const Mir_Flag *a, const Mir_Flag *b) {
    if (a->_d != b->_d) return false;
    return a->_d ? strcmp(a->_u.yes, b->_u.yes) == 0 : a->_u.no == b->_u.no;
}

static bool eq_scalar(const Mir_Scalar *a, const Mir_Scalar *b) {
    if (a->_d != b->_d) return false;
    return a->_d == 1 ? a->_u.i == b->_u.i : a->_u.d == b->_u.d;
}

static bool eq_holder(const Mir_Holder *a, const Mir_Holder *b) {
    if (strcmp(a->_base.name, b->_base.name) != 0) return false;
    if (a->_base._present != b->_base._present) return false;
    if (Mir_Base_has_id(&a->_base) && a->_base.id != b->_base.id) return false;
    if (a->_present != b->_present) return false;
    if (Mir_Holder_has_maybe_inner(a) && !eq_inner(&a->maybe_inner, &b->maybe_inner)) return false;
    if (Mir_Holder_has_maybe_s(a) && strcmp(a->maybe_s, b->maybe_s) != 0) return false;
    if (Mir_Holder_has_maybe_nums(a) && !eq_nums(&a->maybe_nums, &b->maybe_nums)) return false;
    if (Mir_Holder_has_maybe_mixed(a) && !eq_mixed(&a->maybe_mixed, &b->maybe_mixed)) return false;
    if (Mir_Holder_has_maybe_kind(a) && a->maybe_kind != b->maybe_kind) return false;
    if (Mir_Holder_has_maybe_mixeds(a) && !eq_mixeds(&a->maybe_mixeds, &b->maybe_mixeds)) return false;
    if (a->names._length != b->names._length) return false;
    for (uint32_t i = 0; i < a->names._length; ++i)
        if (strcmp(a->names._buffer[i], b->names._buffer[i]) != 0) return false;
    return eq_mixed(&a->one_mixed, &b->one_mixed) && eq_by_kind(&a->by_kind, &b->by_kind) &&
           eq_flag(&a->the_flag, &b->the_flag) && eq_scalar(&a->the_scalar, &b->the_scalar) &&
           a->the_plain.a == b->the_plain.a && a->the_plain.b == b->the_plain.b &&
           eq_inner(&a->aliased, &b->aliased) && eq_inners(&a->inners, &b->inners) &&
           eq_mixeds(&a->mixeds, &b->mixeds) && eq_mixeds(&a->mixed_seq, &b->mixed_seq) &&
           eq_mixed(&a->mixed_pair[0], &b->mixed_pair[0]) && eq_mixed(&a->mixed_pair[1], &b->mixed_pair[1]);
}

static bool eq_node(const Mir_Node *a, const Mir_Node *b) {
    if (a->v != b->v || strcmp(a->label, b->label) != 0 || a->kids._length != b->kids._length) return false;
    for (uint32_t i = 0; i < a->kids._length; ++i)
        if (!eq_node(&a->kids._buffer[i], &b->kids._buffer[i])) return false;
    return true;
}

/* ── Round trips ──────────────────────────────────────────────────────────── */

static void check_mixed(Mir_Echo echo) {
    for (size_t i = 0; i < sizeof mixed_cases; ++i) {
        Mir_Mixed in = make_mixed(mixed_cases[i]);
        Mir_Mixed io = make_mixed(mixed_cases[i]);
        Mir_Mixed out;
        memset(&out, 0, sizeof out);
        Mir_Mixed ret = Mir_Echo_echo_mixed(echo, &in, &io, &out);
        assert(eq_mixed(&ret, &in));
        assert(eq_mixed(&out, &in));
        if (in._d == 1) {
            assert(io._u.a == in._u.a + 1);
        } else {
            assert(eq_mixed(&io, &in));
        }
        Mir_Mixed_free(&ret);
        Mir_Mixed_free(&out);
        Mir_Mixed_free(&io);
        Mir_Mixed_free(&in);
    }
}

static void check_by_kind(Mir_Echo echo) {
    const Mir_Kind kinds[] = {Mir_Kind_K_A, Mir_Kind_K_B, Mir_Kind_K_C};
    for (size_t i = 0; i < 3; ++i) {
        Mir_ByKind in = make_by_kind(kinds[i]);
        Mir_ByKind ret = Mir_Echo_echo_by_kind(echo, &in);
        assert(eq_by_kind(&ret, &in));
        Mir_ByKind_free(&ret);
        Mir_ByKind_free(&in);
    }
}

static void check_flag_and_scalar(Mir_Echo echo) {
    for (int d = 0; d < 2; ++d) {
        Mir_Flag in = make_flag(d != 0);
        Mir_Flag ret = Mir_Echo_echo_flag(echo, &in);
        assert(eq_flag(&ret, &in));
        Mir_Flag_free(&ret);
        Mir_Flag_free(&in);
    }
    Mir_Scalar s = {1, {.i = -5}};
    Mir_Scalar r = Mir_Echo_echo_scalar(echo, &s);
    assert(eq_scalar(&r, &s));
    s._d = 2;
    s._u.d = -0.25;
    r = Mir_Echo_echo_scalar(echo, &s);
    assert(eq_scalar(&r, &s));
}

static void check_holder(Mir_Echo echo, bool optionals) {
    Mir_Holder in = make_holder(optionals);
    Mir_Holder io = make_holder(optionals);
    Mir_Holder out;
    memset(&out, 0, sizeof out);
    Mir_Holder ret = Mir_Echo_echo_holder(echo, &in, &io, &out);
    assert(eq_holder(&ret, &in));
    assert(eq_holder(&out, &in));
    /* The provider changed io: the plain member, and the base's id, which
     * becomes set when it was not. */
    assert(io.the_plain.a == in.the_plain.a + 1);
    assert(Mir_Base_has_id(&io._base));
    assert(io._base.id == (optionals ? in._base.id + 1 : 1));
    io.the_plain.a = in.the_plain.a;
    io._base.id = in._base.id;
    io._base._present = in._base._present;
    assert(eq_holder(&io, &in));
    Mir_Holder_free(&ret);
    Mir_Holder_free(&out);
    Mir_Holder_free(&io);
    Mir_Holder_free(&in);
}

static void check_node_and_bag(Mir_Echo echo) {
    Mir_Node n = make_node(2, 1);
    Mir_Node r = Mir_Echo_echo_node(echo, &n);
    assert(eq_node(&r, &n));
    Mir_Node_free(&r);
    Mir_Node_free(&n);

    Mir_Bag b = {7, make_inners(3)};
    Mir_Bag rb = Mir_Echo_echo_bag(echo, &b);
    assert(rb.k == 7 && eq_inners(&rb.xs, &b.xs));
    Mir_Bag_free(&rb);
    Mir_Bag_free(&b);
}

/* binary128 crosses as its IEEE bytes, most significant first (zidl_cdr.h);
 * these set only sign and exponent: 0x3fff is 1, 0x4000 is 2. */
static ZidlFloat128 f128_bytes(uint8_t hi, uint8_t hi2) {
    ZidlFloat128 v;
    memset(&v, 0, sizeof v);
    v.bytes[0] = hi;
    v.bytes[1] = hi2;
    return v;
}

static Mir_Wide make_wide(uint8_t hi2, const char *tag) {
    Mir_Wide w = {f128_bytes(0x3f, hi2), dup_str(tag)};
    return w;
}

static bool eq_wide(const Mir_Wide *a, const Mir_Wide *b) {
    return memcmp(&a->v, &b->v, sizeof a->v) == 0 && strcmp(a->tag, b->tag) == 0;
}

static Mir_WideChild make_wide_child(bool optionals) {
    Mir_WideChild w;
    memset(&w, 0, sizeof w);
    w._base = make_wide(0xff, "child"); /* 1 */
    w.wides._maximum = w.wides._length = 2;
    w.wides._buffer = alloc_n(2, sizeof(Mir_Wide));
    w.wides._release = true;
    w.wides._buffer[0] = make_wide(0x00, "one");
    w.wides._buffer[1] = make_wide(0x80, "two");
    if (optionals) {
        w._present |= 1;
        w.qs[0] = f128_bytes(0x40, 0x00);
        w.qs[1] = f128_bytes(0xc0, 0x01);
    }
    return w;
}

static bool eq_wide_child(const Mir_WideChild *a, const Mir_WideChild *b) {
    if (!eq_wide(&a->_base, &b->_base) || a->_present != b->_present || a->wides._length != b->wides._length) return false;
    for (uint32_t i = 0; i < a->wides._length; ++i)
        if (!eq_wide(&a->wides._buffer[i], &b->wides._buffer[i])) return false;
    return !(a->_present & 1) || memcmp(a->qs, b->qs, sizeof a->qs) == 0;
}

static void check_wide(Mir_Echo echo, bool optionals) {
    Mir_WideChild in = make_wide_child(optionals);
    Mir_WideChild io = make_wide_child(optionals);
    Mir_WideChild out;
    memset(&out, 0, sizeof out);
    Mir_WideChild ret = Mir_Echo_echo_wide(echo, &in, &io, &out);
    assert(eq_wide_child(&ret, &in));
    assert(eq_wide_child(&out, &in));
    /* The provider doubled io's base value: 1 became 2. */
    ZidlFloat128 two = f128_bytes(0x40, 0x00);
    assert(memcmp(&io._base.v, &two, sizeof two) == 0);
    io._base.v = in._base.v;
    assert(eq_wide_child(&io, &in));
    Mir_WideChild_free(&ret);
    Mir_WideChild_free(&out);
    Mir_WideChild_free(&io);
    Mir_WideChild_free(&in);
}

/* Each case of Boxed, by its discriminant. */
static Mir_Boxed make_boxed(int32_t d) {
    Mir_Boxed v;
    memset(&v, 0, sizeof v);
    v._d = d;
    switch (d) {
    case 1: strcpy(v._u.code, "abcd"); break;
    case 2: v._u.pair[0] = make_inner("p0", 1); v._u.pair[1] = make_inner("p1", 2); break;
    default: v._u.few = make_inners(2); break;
    }
    return v;
}

static Mir_Bounded make_bounded(bool optionals, int32_t boxed) {
    Mir_Bounded v;
    memset(&v, 0, sizeof v);
    strcpy(v.code, "full"); /* at the bound */
    v.few = make_nums(3);
    v.few_inners = make_inners(2);
    strcpy(v.codes[0], "ab");
    strcpy(v.codes[1], "xyz");
    if (optionals) {
        strcpy(v.maybe_code, "maybe");
        v._present |= 1;
    }
    v.pair[0] = make_inner("left", 5);
    v.pair[1] = make_inner("right", 6);
    v.nested._maximum = v.nested._length = 2;
    v.nested._buffer = alloc_n(2, sizeof(int32_t_seq));
    v.nested._release = true;
    v.nested._buffer[0] = make_nums(2);
    v.nested._buffer[1] = make_nums(1);
    v.box = make_boxed(boxed);
    return v;
}

static bool eq_boxed(const Mir_Boxed *a, const Mir_Boxed *b) {
    if (a->_d != b->_d) return false;
    switch (a->_d) {
    case 1: return strcmp(a->_u.code, b->_u.code) == 0;
    case 2: return eq_inner(&a->_u.pair[0], &b->_u.pair[0]) && eq_inner(&a->_u.pair[1], &b->_u.pair[1]);
    default: return eq_inners(&a->_u.few, &b->_u.few);
    }
}

static bool eq_bounded(const Mir_Bounded *a, const Mir_Bounded *b) {
    if (a->_present != b->_present) return false;
    if (Mir_Bounded_has_maybe_code(a) && strcmp(a->maybe_code, b->maybe_code) != 0) return false;
    if (a->nested._length != b->nested._length) return false;
    for (uint32_t i = 0; i < a->nested._length; ++i)
        if (!eq_nums(&a->nested._buffer[i], &b->nested._buffer[i])) return false;
    return strcmp(a->code, b->code) == 0 && eq_nums(&a->few, &b->few) && eq_inners(&a->few_inners, &b->few_inners) &&
           strcmp(a->codes[0], b->codes[0]) == 0 && strcmp(a->codes[1], b->codes[1]) == 0 &&
           eq_inner(&a->pair[0], &b->pair[0]) && eq_inner(&a->pair[1], &b->pair[1]) && eq_boxed(&a->box, &b->box);
}

static void check_bounded(Mir_Echo echo, bool optionals, int32_t boxed) {
    Mir_Bounded in = make_bounded(optionals, boxed);
    Mir_Bounded io = make_bounded(optionals, boxed);
    Mir_Bounded out;
    memset(&out, 0, sizeof out);
    Mir_Bounded ret = Mir_Echo_echo_bounded(echo, &in, &io, &out);
    assert(eq_bounded(&ret, &in));
    assert(eq_bounded(&out, &in));
    /* The provider bumped io's first bounded element. */
    assert(io.few._length == 3 && io.few._buffer[0] == in.few._buffer[0] + 1);
    io.few._buffer[0] -= 1;
    assert(eq_bounded(&io, &in));
    Mir_Bounded_free(&ret);
    Mir_Bounded_free(&out);
    Mir_Bounded_free(&io);
    Mir_Bounded_free(&in);
}

/* Every @external member set, the @optional ones too with `optionals`
   (`depth` more links through `next`); `choice` selects Pointed's case. */
static Mir_Ext make_ext(bool optionals, int32_t choice, int depth) {
    Mir_Ext v;
    memset(&v, 0, sizeof v);
    v.held = alloc_n(1, sizeof *v.held);
    *v.held = make_inner("held", 4);
    v.name = alloc_n(1, sizeof *v.name);
    *v.name = dup_str("named");
    v.code = alloc_n(1, sizeof *v.code);
    strcpy(*v.code, "four"); /* at the bound */
    v.nums = alloc_n(1, sizeof *v.nums);
    *v.nums = make_nums(3);
    v.trio = alloc_n(1, sizeof *v.trio);
    (*v.trio)[0] = -1, (*v.trio)[1] = 0, (*v.trio)[2] = 7;
    v.wide = alloc_n(1, sizeof *v.wide);
    *v.wide = f128_bytes(0x3f, 0xff);
    v.wpair = alloc_n(1, sizeof *v.wpair);
    (*v.wpair)[0] = f128_bytes(0x40, 0x00);
    (*v.wpair)[1] = f128_bytes(0xc0, 0x01);
    if (optionals) {
        v.maybe = alloc_n(1, sizeof *v.maybe);
        *v.maybe = make_inner("maybe", 9);
        v.count = 12;
        v._present |= 1; /* count's: an @optional @external takes no bit */
        if (depth > 0) {
            v.next = alloc_n(1, sizeof *v.next);
            *v.next = make_ext(optionals, choice % 5 + 1, depth - 1);
        }
    }
    v.choice._d = choice;
    switch (choice) {
    case 1:
        v.choice._u.one = alloc_n(1, sizeof *v.choice._u.one);
        *v.choice._u.one = make_inner("one", 1);
        break;
    case 2:
        v.choice._u.text = alloc_n(1, sizeof *v.choice._u.text);
        *v.choice._u.text = dup_str("text");
        break;
    case 3: v.choice._u.plain = 42; break;
    case 5:
        v.choice._u.halves[0] = f128_bytes(0x3f, 0x00);
        v.choice._u.halves[1] = f128_bytes(0x3f, 0x80);
        break;
    default:
        v.choice._u.wides._maximum = v.choice._u.wides._length = 2;
        v.choice._u.wides._buffer = alloc_n(2, sizeof(ZidlFloat128));
        v.choice._u.wides._release = true;
        v.choice._u.wides._buffer[0] = f128_bytes(0x40, 0x00);
        v.choice._u.wides._buffer[1] = f128_bytes(0xc0, 0x01);
        break;
    }
    v.solo.tail = 3;
    if (optionals) {
        v.solo.only = alloc_n(1, sizeof *v.solo.only);
        *v.solo.only = make_inner("only", 2);
    }
    return v;
}

static bool eq_pointed(const Mir_Pointed *a, const Mir_Pointed *b) {
    if (a->_d != b->_d) return false;
    switch (a->_d) {
    case 1: return a->_u.one && b->_u.one && eq_inner(a->_u.one, b->_u.one);
    case 2: return a->_u.text && b->_u.text && strcmp(*a->_u.text, *b->_u.text) == 0;
    case 3: return a->_u.plain == b->_u.plain;
    case 5: return memcmp(a->_u.halves, b->_u.halves, sizeof a->_u.halves) == 0;
    default:
        return a->_u.wides._length == b->_u.wides._length &&
               memcmp(a->_u.wides._buffer, b->_u.wides._buffer, a->_u.wides._length * sizeof(ZidlFloat128)) == 0;
    }
}

static bool eq_ext(const Mir_Ext *a, const Mir_Ext *b) {
    if (!a->held || !b->held || !eq_inner(a->held, b->held)) return false;
    if (!a->name || !b->name || strcmp(*a->name, *b->name) != 0) return false;
    if (!a->code || !b->code || strcmp(*a->code, *b->code) != 0) return false;
    if (!a->nums || !b->nums || !eq_nums(a->nums, b->nums)) return false;
    if (!a->trio || !b->trio || memcmp(*a->trio, *b->trio, sizeof *a->trio) != 0) return false;
    if (!a->wide || !b->wide || memcmp(a->wide, b->wide, sizeof *a->wide) != 0) return false;
    if (!a->wpair || !b->wpair || memcmp(*a->wpair, *b->wpair, sizeof *a->wpair) != 0) return false;
    if ((a->maybe == NULL) != (b->maybe == NULL) || (a->maybe && !eq_inner(a->maybe, b->maybe))) return false;
    if (a->_present != b->_present || ((a->_present & 1) && a->count != b->count)) return false;
    if ((a->next == NULL) != (b->next == NULL) || (a->next && !eq_ext(a->next, b->next))) return false;
    if ((a->solo.only == NULL) != (b->solo.only == NULL) || (a->solo.only && !eq_inner(a->solo.only, b->solo.only))) return false;
    if (a->solo.tail != b->solo.tail) return false;
    return eq_pointed(&a->choice, &b->choice);
}

static void check_ext(Mir_Echo echo, bool optionals, int32_t choice) {
    Mir_Ext in = make_ext(optionals, choice, 2);
    Mir_Ext io = make_ext(optionals, choice, 2);
    Mir_Ext out;
    memset(&out, 0, sizeof out);
    Mir_Ext ret = Mir_Echo_echo_ext(echo, &in, &io, &out);
    assert(eq_ext(&ret, &in));
    assert(eq_ext(&out, &in));
    /* The provider bumped what io's held points at. */
    assert(io.held->n == in.held->n + 1);
    io.held->n -= 1;
    assert(eq_ext(&io, &in));
    Mir_Ext_free(&ret);
    Mir_Ext_free(&out);
    Mir_Ext_free(&io);
    Mir_Ext_free(&in);
}

/* ── Wide strings ─────────────────────────────────────────────────────────── */

/* ASCII `s` as a NUL-terminated uint16_t string the C ABI owns. */
static uint16_t *dup_wstr(const char *s) {
    size_t n = strlen(s);
    uint16_t *out = alloc_n(n + 1, sizeof(uint16_t));
    for (size_t i = 0; i < n; ++i) out[i] = (uint16_t)(unsigned char)s[i];
    return out;
}

/* ASCII `s` into the inline wide string `dst` (bound + 1 units). */
static void put_wstr(uint16_t *dst, const char *s) {
    size_t i = 0;
    for (; s[i]; ++i) dst[i] = (uint16_t)(unsigned char)s[i];
    dst[i] = 0;
}

static bool eq_wstr(const uint16_t *a, const uint16_t *b) {
    if (a == NULL || b == NULL) return a == b;
    size_t i = 0;
    for (; a[i] && a[i] == b[i]; ++i) {}
    return a[i] == b[i];
}

static Mir_WideCase make_wide_case(int32_t d) {
    Mir_WideCase v;
    memset(&v, 0, sizeof v);
    v._d = d;
    switch (d) {
    case 1: put_wstr(v._u.wcode, "full"); break; /* at the bound */
    case 2: v._u.wtext = dup_wstr("wide text"); break;
    default: v._u.plain = 42; break;
    }
    return v;
}

static bool eq_wide_case(const Mir_WideCase *a, const Mir_WideCase *b) {
    if (a->_d != b->_d) return false;
    switch (a->_d) {
    case 1: return eq_wstr(a->_u.wcode, b->_u.wcode);
    case 2: return eq_wstr(a->_u.wtext, b->_u.wtext);
    default: return a->_u.plain == b->_u.plain;
    }
}

static Mir_Texts make_texts(bool optionals, int32_t d) {
    Mir_Texts v;
    memset(&v, 0, sizeof v);
    put_wstr(v.wcode, "four");
    v.wtext = dup_wstr("unbounded");
    v.wpair[0] = dup_wstr("left");
    v.wpair[1] = dup_wstr("right");
    put_wstr(v.wcodes[0], "ab");
    put_wstr(v.wcodes[1], "xyz");
    if (optionals) {
        put_wstr(v.maybe_wcode, "maybe");
        v.maybe_wtext = dup_wstr("perhaps");
        v._present |= 3;
    }
    v.wlist._maximum = v.wlist._length = 2;
    v.wlist._buffer = alloc_n(2, sizeof *v.wlist._buffer);
    v.wlist._release = true;
    v.wlist._buffer[0] = dup_wstr("one");
    v.wlist._buffer[1] = dup_wstr("two");
    v.wcase = make_wide_case(d);
    return v;
}

static bool eq_texts(const Mir_Texts *a, const Mir_Texts *b) {
    if (a->_present != b->_present) return false;
    if (Mir_Texts_has_maybe_wcode(a) && !eq_wstr(a->maybe_wcode, b->maybe_wcode)) return false;
    if (Mir_Texts_has_maybe_wtext(a) && !eq_wstr(a->maybe_wtext, b->maybe_wtext)) return false;
    if (a->wlist._length != b->wlist._length) return false;
    for (uint32_t i = 0; i < a->wlist._length; ++i)
        if (!eq_wstr(a->wlist._buffer[i], b->wlist._buffer[i])) return false;
    return eq_wstr(a->wcode, b->wcode) && eq_wstr(a->wtext, b->wtext) && eq_wstr(a->wpair[0], b->wpair[0]) &&
           eq_wstr(a->wpair[1], b->wpair[1]) && eq_wstr(a->wcodes[0], b->wcodes[0]) && eq_wstr(a->wcodes[1], b->wcodes[1]) &&
           eq_wide_case(&a->wcase, &b->wcase);
}

static void check_names(Mir_Echo echo) {
    Mir_Names in;
    memset(&in, 0, sizeof in);
    put_wstr(in.wcode, "four");
    in.wtext = dup_wstr("unbounded");
    in.tail = 77;
    Mir_Names ret = Mir_Echo_echo_names(echo, &in);
    assert(eq_wstr(ret.wcode, in.wcode) && eq_wstr(ret.wtext, in.wtext) && ret.tail == 77);
    Mir_Names_free(&ret);
    Mir_Names_free(&in);
}

static void check_texts(Mir_Echo echo, bool optionals, int32_t d) {
    Mir_Texts in = make_texts(optionals, d);
    Mir_Texts io = make_texts(optionals, d);
    Mir_Texts out;
    memset(&out, 0, sizeof out);
    Mir_Texts ret = Mir_Echo_echo_texts(echo, &in, &io, &out);
    assert(eq_texts(&ret, &in));
    assert(eq_texts(&out, &in));
    /* The provider upper-cases the inout's first unit. */
    assert(io.wcode[0] == 'F');
    Mir_Texts_free(&ret);
    Mir_Texts_free(&out);
    Mir_Texts_free(&io);
    Mir_Texts_free(&in);
}

int main(void) {
    zidl_cdr_set_allocator(&counting);
    Mir_Echo echo = test_mirrors_echo();
    assert(echo != NULL);
    check_mixed(echo);
    check_by_kind(echo);
    check_flag_and_scalar(echo);
    check_holder(echo, true);
    check_holder(echo, false);
    check_node_and_bag(echo);
    check_wide(echo, true);
    check_wide(echo, false);
    for (int32_t d = 1; d <= 3; ++d) {
        check_bounded(echo, true, d);
        check_bounded(echo, false, d);
    }
    for (int32_t choice = 1; choice <= 5; ++choice) {
        check_ext(echo, true, choice);
        check_ext(echo, false, choice);
    }
    check_names(echo);
    for (int32_t d = 1; d <= 3; ++d) {
        check_texts(echo, true, d);
        check_texts(echo, false, d);
    }
    assert(test_mirrors_allocator_is_clean());
    assert(live_blocks == 0 && live_bytes == 0);
    return 0;
}
