/* Generated C and C++ codecs against the type-evolution vectors (see
 * README.md). Also compiled as C++ through test.cpp. */
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef __cplusplus
#include <string_view>
#include "evolution.hpp"
#define TYPE(n) ::TypeEvolution::n
#define VIEW(n) ::TypeEvolution::n##View
#define INIT {}
#define FREE_0(n, v) ((void)(v))
#define FREE_1(n, v) ((void)(v))
#define VIEW_FREE(n, v) ((void)(v))
#define BASE(v) (v)
#define STR_EQ(s, lit) ((s) == std::string_view(lit))
#define STR_EMPTY(s) ((s).empty())
#define KIND_K1 ::TypeEvolution::Kind::K1
#define FRESH(n, v) TYPE(n) v{}
#define OPT_ABSENT(v, m, bit) (!(v).m)
#else
#include "evolution.h"
#define TYPE(n) TypeEvolution_##n
#define VIEW(n) TypeEvolution_##n##View
#define INIT = {0}
#define FREE_0(n, v) ((void)(v))
#define FREE_1(n, v) TypeEvolution_##n##_free(v)
#define VIEW_FREE(n, v) TypeEvolution_##n##View_free(v)
#define BASE(v) (v)._base
#define STR_EQ(s, lit) ((s) != NULL && strcmp((s), (lit)) == 0)
#define STR_EMPTY(s) ((s) == NULL || *(s) == 0)
#define KIND_K1 TypeEvolution_Kind_K1
#define FRESH(n, v) TYPE(n) v; TypeEvolution_##n##_default(&v)
#define OPT_ABSENT(v, m, bit) (((v)._present & (1ull << (bit))) == 0)
#endif

/* Each reader and writer type: whether the C type has a _free, and whether it
 * has _deserialize_selected (top-level, not mutable). */
#define TYPES(X) \
    X(App1, 0, 1) X(App2, 0, 1) X(App3, 1, 1) X(App5, 0, 1) X(AppD, 1, 1) X(AppE, 0, 1) X(AppN, 1, 1) \
    X(ArrApp1, 0, 1) X(ArrApp2, 0, 1) X(ArrApp3, 1, 1) X(DerA, 0, 1) \
    X(FHoldApp1, 0, 1) X(FHoldApp2, 0, 1) X(FHoldApp3, 1, 1) \
    X(HoldApp1, 0, 1) X(HoldApp2, 0, 1) X(HoldApp3, 1, 1) \
    X(MapApp1, 1, 1) X(MapApp2, 1, 1) X(MapApp3, 1, 1) \
    X(MDer, 0, 0) X(MHold1, 0, 0) X(MHold2, 0, 0) X(MHold3, 1, 0) X(MUnR, 0, 1) X(MUnW, 0, 1) \
    X(MutE, 0, 0) X(MutN, 1, 0) X(MutR, 0, 0) X(MutR2, 1, 0) X(MutRD, 1, 0) X(MutW, 1, 0) X(MutWlite, 0, 0) X(MutWmu, 0, 0) \
    X(PadAR, 0, 1) X(PadAW, 0, 1) X(PadW, 0, 1) X(SeqApp1, 1, 1) X(SeqApp2, 1, 1) X(SeqApp3, 1, 1) \
    X(UnDR, 1, 1) X(UnR, 1, 1) X(UnW, 1, 1) \
    X(EnW, 1, 1) X(EnR, 1, 1) X(BmW, 1, 1) X(BmR, 1, 1) X(UnKW, 0, 1) X(UnKR, 1, 1) \
    X(StrW, 1, 1) X(StrR, 1, 1) X(UnSW, 1, 1) X(UnSR, 0, 1) \
    X(TcW, 1, 1) X(TcR, 1, 1) X(MapKeyW, 1, 1) X(MapKeyR, 1, 1) X(UnTcR, 0, 1) X(UnSTR, 0, 1) X(UnAW, 0, 1) X(UnAR, 0, 1) \
    X(MutTcW, 1, 0) X(MutTcR, 0, 0) X(TcMoreW, 1, 1) X(TcMoreR, 1, 1)

typedef struct {
    char name[96], writer[32], reader[32];
    int version, rejects;
    uint8_t in[512], expected[512];
    size_t in_len, expected_len;
} Row;

static Row rows[256];
static size_t row_count;

static size_t hex(const char *text, uint8_t *out, size_t cap) {
    size_t n = strlen(text) / 2;
    assert(n <= cap);
    for (size_t i = 0; i < n; i++) {
        unsigned byte;
        assert(sscanf(text + 2 * i, "%2x", &byte) == 1);
        out[i] = (uint8_t)byte;
    }
    return n;
}

static void load(const char *path) {
    FILE *f = fopen(path, "r");
    assert(f);
    static char in[1100], expected[1100];
    for (;;) {
        Row *row = &rows[row_count];
        /* A full table would silently drop the remaining rows. */
        assert(row_count < sizeof rows / sizeof rows[0]);
        /* A field too long for its buffer would end the table early. */
        int fields = fscanf(f, "%95s %d %31s %31s %1099s %1099s", row->name, &row->version, row->writer, row->reader, in, expected);
        if (fields == EOF) break;
        assert(fields == 6 && strlen(row->name) < sizeof row->name - 1 && strlen(row->writer) < sizeof row->writer - 1 &&
               strlen(row->reader) < sizeof row->reader - 1 && strlen(in) < sizeof in - 1 && strlen(expected) < sizeof expected - 1);
        row->in_len = hex(in, row->in, sizeof row->in);
        row->rejects = strcmp(expected, "ERR") == 0;
        if (!row->rejects) row->expected_len = hex(expected, row->expected, sizeof row->expected);
        row_count++;
    }
    fclose(f);
    assert(row_count > 0);
}

/* The input without trailing padding or option bits: what a writer of its
 * type writes. */
static size_t stripped(const Row *row, uint8_t *out) {
    ZidlCdrReader r;
    assert(zidl_cdr_reader_init(&r, row->in, row->in_len) == 0);
    memcpy(out, row->in, r.data_len);
    out[2] = out[3] = 0;
    return r.data_len;
}

enum { FULL, SELECTED, VIEW_ONLY };

#define DECODE_SELECTED_0(n, r, v) TypeEvolution_##n##_deserialize(r, v)
#define DECODE_SELECTED_1(n, r, v) TypeEvolution_##n##_deserialize_selected(r, ~(uint64_t)0, v)

/* Decodes `in` as `type` and writes it again with the input's representation;
 * returns the decode's result, the length written in `*len`. */
#define RUN(n, has_free, has_selected) \
    if (strcmp(type, #n) == 0) { \
        ZidlCdrReader r; \
        assert(zidl_cdr_reader_init(&r, in, in_len) == 0); \
        if (mode == VIEW_ONLY) { \
            VIEW(n) view INIT; \
            int rc = TypeEvolution_##n##_deserialize_view(&r, &view); \
            VIEW_FREE(n, &view); \
            return rc; \
        } \
        TYPE(n) v INIT; \
        int rc = mode == SELECTED ? DECODE_SELECTED_##has_selected(n, &r, &v) : TypeEvolution_##n##_deserialize(&r, &v); \
        if (rc == 0) { \
            ZidlCdrWriter w; \
            zidl_cdr_writer_init_fixed(&w, out, 1024, r.xcdr_version); \
            zidl_cdr_writer_set_byte_order(&w, ZIDL_CDR_LE); \
            int id = in[1]; \
            assert(zidl_cdr_write_encap_kind(&w, id == 2 || id == 3 || id >= 10 ? ZIDL_EXT_MUTABLE : id >= 8 ? ZIDL_EXT_APPENDABLE : ZIDL_EXT_FINAL) == 0); \
            assert(TypeEvolution_##n##_serialize(&w, &v) == 0); \
            *len = w.len; \
        } \
        FREE_##has_free(n, &v); \
        return rc; \
    }

static int run(const char *type, const uint8_t *in, size_t in_len, int mode, uint8_t *out, size_t *len) {
    TYPES(RUN)
    fprintf(stderr, "unknown type %s\n", type);
    abort();
}

static void check_rows(void) {
    for (size_t i = 0; i < row_count; i++) {
        const Row *row = &rows[i];
        uint8_t out[1024], writer[512];
        size_t len = 0;
        /* The writer's own type reads its value whole. */
        size_t writer_len = stripped(row, writer);
        assert(run(row->writer, row->in, row->in_len, FULL, out, &len) == 0);
        if (len != writer_len || memcmp(out, writer, len) != 0) {
            fprintf(stderr, "%s v%d: %s does not read its own value\n", row->name, row->version, row->writer);
            abort();
        }
        for (int mode = FULL; mode <= VIEW_ONLY; mode++) {
            int rc = run(row->reader, row->in, row->in_len, mode, out, &len);
            if (row->rejects ? rc == 0 : rc != 0 || (mode != VIEW_ONLY && (len != row->expected_len || memcmp(out, row->expected, len) != 0))) {
                fprintf(stderr, "%s v%d: %s mode %d rc=%d\n", row->name, row->version, row->reader, mode, rc);
                abort();
            }
        }
    }
}

static const Row *find(const char *name, int version) {
    for (size_t i = 0; i < row_count; i++) {
        if (strcmp(rows[i].name, name) == 0 && rows[i].version == version) return &rows[i];
    }
    fprintf(stderr, "no row %s v%d\n", name, version);
    abort();
}

#define VIEW_OF(n, row_name, version, view) do { \
        const Row *row_ = find(row_name, version); \
        ZidlCdrReader r_; \
        assert(zidl_cdr_reader_init(&r_, row_->in, row_->in_len) == 0); \
        assert(TypeEvolution_##n##_deserialize_view(&r_, &(view)) == 0); \
    } while (0)

#define DECODE_OF(n, row_name, version, v) do { \
        const Row *row_ = find(row_name, version); \
        ZidlCdrReader r_; \
        assert(zidl_cdr_reader_init(&r_, row_->in, row_->in_len) == 0); \
        assert(TypeEvolution_##n##_deserialize(&r_, &(v)) == 0); \
    } while (0)

#ifndef __cplusplus
static void *fail_alloc(void *ctx, size_t len, size_t alignment) {
    (void)ctx; (void)len; (void)alignment;
    return NULL;
}
static bool fail_resize(void *ctx, void *ptr, size_t old_len, size_t new_len, size_t alignment) {
    (void)ctx; (void)ptr; (void)old_len; (void)new_len; (void)alignment;
    return false;
}
static void no_free(void *ctx, void *ptr, size_t len, size_t alignment) {
    (void)ctx; (void)ptr; (void)len; (void)alignment;
}

/* A default string that can't be allocated fails the decode, directly or in a
 * nested struct, and `_apply_defaults` reports it. */
static void check_default_allocation(void) {
    static const ZidlAllocator failing = {NULL, fail_alloc, fail_resize, no_free};
    zidl_cdr_set_allocator(&failing);
    for (int version = 1; version <= 2; version++) {
        ZidlCdrReader r;
        const Row *row = find("default_missing", version);
        assert(zidl_cdr_reader_init(&r, row->in, row->in_len) == 0);
        TypeEvolution_AppD d = {0};
        assert(TypeEvolution_AppD_deserialize(&r, &d) == ZIDL_CDR_OVERFLOW);
        row = find("nested_default_missing", version);
        assert(zidl_cdr_reader_init(&r, row->in, row->in_len) == 0);
        TypeEvolution_AppN n = {0};
        assert(TypeEvolution_AppN_deserialize(&r, &n) == ZIDL_CDR_OVERFLOW);
    }
    TypeEvolution_AppD d = {0};
    assert(TypeEvolution_AppD_apply_defaults(&d) == ZIDL_CDR_OVERFLOW);
    zidl_cdr_set_allocator(NULL);
}
#endif

/* A fresh value (`Foo_default` in C) has the optional's @default present; a
 * writer's sample without it leaves it absent. Enum arrays take the literal. */
static void check_values(void) {
    for (int version = 1; version <= 2; version++) {
        {
            FRESH(AppE, v);
            assert(!OPT_ABSENT(v, x, 0));
            DECODE_OF(AppE, "optional_and_enum_array_missing", version, v);
            assert(v.a == 7 && OPT_ABSENT(v, x, 0));
            for (int i = 0; i < 2; i++) assert(v.modes[i] == KIND_K1 && v.ks[i] == KIND_K1);
        }
        {
            FRESH(MutE, v);
            DECODE_OF(MutE, "mutable_optional_and_enum_array_missing", version, v);
            assert(v.a == 7 && OPT_ABSENT(v, x, 0) && v.tail == 99);
            for (int i = 0; i < 2; i++) assert(v.modes[i] == KIND_K1 && v.ks[i] == KIND_K1);
        }
#ifndef __cplusplus
        {
            /* Selected decoding gives defaults only to the selected members. */
            const Row *row = find("default_missing", version);
            ZidlCdrReader r;
            assert(zidl_cdr_reader_init(&r, row->in, row->in_len) == 0);
            TypeEvolution_AppD v = {0};
            assert(TypeEvolution_AppD_deserialize_selected(&r, 1u, &v) == 0);
            assert(v.a == 7 && v.b == 0 && v.s == NULL && v.mode == TypeEvolution_Kind_K0);
            TypeEvolution_AppD_deinit_selected(&v, 1u);
        }
#endif
    }
#ifndef __cplusplus
    check_default_allocation();
#endif
}

/* Views take the same defaults for the members the writer's data leaves out. */
static void check_views(void) {
    for (int version = 1; version <= 2; version++) {
        {
            VIEW(App3) v INIT;
            VIEW_OF(App3, "app_missing", version, v);
            assert(v.a == 7 && v.b == 0 && STR_EMPTY(v.s));
            VIEW_FREE(App3, &v);
        }
        {
            VIEW(AppD) v INIT;
            VIEW_OF(AppD, "default_missing", version, v);
            assert(v.a == 7 && v.b == 5 && STR_EQ(v.s, "hi") && v.mode == KIND_K1);
            VIEW_FREE(AppD, &v);
        }
        {
            VIEW(AppN) v INIT;
            VIEW_OF(AppN, "nested_default_missing", version, v);
            assert(v.a == 7 && v.d.a == 0 && v.d.b == 5 && STR_EQ(v.d.s, "hi") && v.d.mode == KIND_K1);
            for (int i = 0; i < 2; i++) assert(v.ds[i].b == 5 && STR_EQ(v.ds[i].s, "hi") && v.ds[i].mode == KIND_K1);
            VIEW_FREE(AppN, &v);
        }
        {
            VIEW(MutRD) v INIT;
            VIEW_OF(MutRD, "mutable_default_missing", version, v);
            assert(v.a == 7 && v.b == 5 && v.o == 7 && STR_EQ(v.s, "hi") && v.mode == KIND_K1 && v.tail == 99);
            VIEW_FREE(MutRD, &v);
        }
        {
            VIEW(MutN) v INIT;
            VIEW_OF(MutN, "mutable_nested_default_missing", version, v);
            assert(v.a == 7 && v.d.b == 5 && STR_EQ(v.d.s, "hi") && v.d.mode == KIND_K1 && v.tail == 99);
            VIEW_FREE(MutN, &v);
        }
        {
            VIEW(DerA) v INIT;
            VIEW_OF(DerA, "derived_missing", version, v);
            assert(BASE(v).a == 7 && BASE(v).d == 4 && v.b == 0 && v.c == 3);
            VIEW_FREE(DerA, &v);
        }
        {
            VIEW(MHold3) v INIT;
            VIEW_OF(MHold3, "mutable_nested_missing", version, v);
            assert(v.x.a == 7 && v.x.b == 0 && STR_EMPTY(v.x.s) && v.tail == 99);
            VIEW_FREE(MHold3, &v);
        }
        {
            VIEW(AppE) v INIT;
            VIEW_OF(AppE, "optional_and_enum_array_missing", version, v);
            assert(v.a == 7 && OPT_ABSENT(v, x, 0));
            for (int i = 0; i < 2; i++) assert(v.modes[i] == KIND_K1 && v.ks[i] == KIND_K1);
            VIEW_FREE(AppE, &v);
        }
        {
            VIEW(MutE) v INIT;
            VIEW_OF(MutE, "mutable_optional_and_enum_array_missing", version, v);
            assert(v.a == 7 && OPT_ABSENT(v, x, 0) && v.tail == 99);
            for (int i = 0; i < 2; i++) assert(v.modes[i] == KIND_K1 && v.ks[i] == KIND_K1);
            VIEW_FREE(MutE, &v);
        }
        for (int claimed = 0; claimed < 2; claimed++) {
            VIEW(PadAR) v INIT;
            VIEW_OF(PadAR, claimed ? "padding_claimed" : "padding_missing", version, v);
            assert(v.a == 7 && v.o == 1 && v.p == 9);
            VIEW_FREE(PadAR, &v);
        }
    }
}

int main(int argc, char **argv) {
    assert(argc == 2);
    load(argv[1]);
    check_rows();
    check_values();
    check_views();
    printf("type evolution %s: all checks passed\n",
#ifdef __cplusplus
           "C++"
#else
           "C"
#endif
    );
    return 0;
}
