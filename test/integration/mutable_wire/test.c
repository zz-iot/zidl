/* Generated C and C++ mutable codecs against the independent vectors (see
 * README.md). Also compiled as C++ through test.cpp. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef __cplusplus
#include "shapes.hpp"
#define TYPE(name) ::MutableWire::name
#define INIT {}
#define RELEASE(name, v) ((void)(v))
#else
#include "shapes.h"
#define TYPE(name) MutableWire_##name
#define INIT {0}
#define RELEASE(name, v) MutableWire_##name##_free(v)
#define MutableWire_Holder_free(v) ((void)(v))
#endif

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

/* Writes `exact`'s header, then the value: in a fixed buffer of each size up to
 * the payload's, and counting. */
#define CHECK_WRITE(ser, v, exact, n) do { \
    int _order = (exact)[1] % 2 == 0 ? ZIDL_CDR_BE : ZIDL_CDR_LE; \
    int _version = (exact)[1] < 4 ? ZIDL_XCDR1 : ZIDL_XCDR2; \
    int _kind = (exact)[1] >= 10 || (exact)[1] == 2 || (exact)[1] == 3 ? 2 : 0; \
    uint8_t _out[1024]; \
    ZidlCdrWriter _w; \
    for (size_t _cap = 4; _cap < (n); _cap++) { \
        zidl_cdr_writer_init_fixed(&_w, _out, _cap, _version); \
        zidl_cdr_writer_set_byte_order(&_w, _order); \
        assert(zidl_cdr_write_encap_kind(&_w, _kind) == ZIDL_CDR_OK); \
        assert(ser(&_w, (v)) == ZIDL_CDR_OVERFLOW); \
    } \
    zidl_cdr_writer_init_fixed(&_w, _out, sizeof _out, _version); \
    zidl_cdr_writer_set_byte_order(&_w, _order); \
    assert(zidl_cdr_write_encap_kind(&_w, _kind) == ZIDL_CDR_OK); \
    assert(ser(&_w, (v)) == ZIDL_CDR_OK); \
    assert(_w.len == (n) && memcmp(_out, (exact), (n)) == 0); \
    zidl_cdr_writer_init_counting(&_w, _version); \
    zidl_cdr_writer_set_byte_order(&_w, _order); \
    assert(zidl_cdr_write_encap_kind(&_w, _kind) == ZIDL_CDR_OK); \
    assert(ser(&_w, (v)) == ZIDL_CDR_OK && _w.len == (n)); \
} while (0)

/* Each input decodes to a value writing `exact` again, skips whole, and fails
 * to decode when truncated. */
#define CHECK(name, ser, de, sk, exact, en, loose, ln) do { \
    const uint8_t *_inputs[2] = { (exact), (loose) }; \
    size_t _lens[2] = { (en), (ln) }; \
    for (int _k = 0; _k < 2; _k++) { \
        ZidlCdrReader _r; \
        assert(zidl_cdr_reader_init(&_r, _inputs[_k], _lens[_k]) == 0); \
        { TYPE(name) _v = INIT; \
          assert(de(&_r, &_v) == ZIDL_CDR_OK && _r.pos == _lens[_k]); \
          CHECK_WRITE(ser, &_v, (exact), (en)); \
          RELEASE(name, &_v); } \
        assert(zidl_cdr_reader_init(&_r, _inputs[_k], _lens[_k]) == 0); \
        assert(sk(&_r) == ZIDL_CDR_OK && _r.pos == _lens[_k]); \
        for (size_t _n = 4; _n < _lens[_k]; _n++) { \
            TYPE(name) _v = INIT; \
            assert(zidl_cdr_reader_init(&_r, _inputs[_k], _n) == 0); \
            assert(de(&_r, &_v) != ZIDL_CDR_OK); \
            RELEASE(name, &_v); \
        } \
    } \
} while (0)

static size_t vectors(const char *path) {
    FILE *f = fopen(path, "r");
    assert(f);
    static char line[8192], name[32], exact_hex[4096], loose_hex[4096];
    static uint8_t exact[2048], loose[2048];
    size_t rows = 0;
    while (fgets(line, sizeof line, f)) {
        int variant, version, be;
        if (sscanf(line, "%31s %d %d %d %4095s %4095s", name, &variant, &version, &be, exact_hex, loose_hex) != 6) continue;
        size_t en = hex(exact_hex, exact, sizeof exact), ln = hex(loose_hex, loose, sizeof loose);
        if (!strcmp(name, "Sample")) {
            CHECK(Sample, MutableWire_Sample_serialize, MutableWire_Sample_deserialize, MutableWire_Sample_skip, exact, en, loose, ln);
        } else if (!strcmp(name, "SampleKey")) {
            CHECK(Sample, MutableWire_Sample_serialize_key_value, MutableWire_Sample_deserialize_key_value, MutableWire_Sample_skip_key_value, exact, en, loose, ln);
        } else if (!strcmp(name, "Holder")) {
            CHECK(Holder, MutableWire_Holder_serialize, MutableWire_Holder_deserialize, MutableWire_Holder_skip, exact, en, loose, ln);
        } else {
            assert(!strcmp(name, "Wrapper"));
            CHECK(Wrapper, MutableWire_Wrapper_serialize, MutableWire_Wrapper_deserialize, MutableWire_Wrapper_skip, exact, en, loose, ln);
        }
        rows++;
    }
    fclose(f);
    return rows;
}

/* The independent implementation's encodings decode and write the exact row. */
static size_t references(const char *path, const char *vectors_path) {
    FILE *f = fopen(path, "r");
    assert(f);
    static char line[8192], name[32], hex_text[4096], row[8192], want[64];
    static uint8_t ref[2048], exact[2048];
    size_t rows = 0;
    while (fgets(line, sizeof line, f)) {
        int variant, version, be;
        if (sscanf(line, "%31s %d %d %d %4095s", name, &variant, &version, &be, hex_text) != 5) continue;
        size_t rn = hex(hex_text, ref, sizeof ref), en = 0;
        snprintf(want, sizeof want, "%s %d %d %d ", name, variant, version, be);
        FILE *v = fopen(vectors_path, "r");
        assert(v);
        while (fgets(row, sizeof row, v)) {
            if (strncmp(row, want, strlen(want))) continue;
            assert(sscanf(row + strlen(want), "%4095s", hex_text) == 1);
            en = hex(hex_text, exact, sizeof exact);
            break;
        }
        fclose(v);
        assert(en);
        if (!strcmp(name, "Sample")) {
            CHECK(Sample, MutableWire_Sample_serialize, MutableWire_Sample_deserialize, MutableWire_Sample_skip, exact, en, ref, rn);
        } else if (!strcmp(name, "Holder")) {
            CHECK(Holder, MutableWire_Holder_serialize, MutableWire_Holder_deserialize, MutableWire_Holder_skip, exact, en, ref, rn);
        } else {
            CHECK(Wrapper, MutableWire_Wrapper_serialize, MutableWire_Wrapper_deserialize, MutableWire_Wrapper_skip, exact, en, ref, rn);
        }
        rows++;
    }
    fclose(f);
    return rows;
}

/* A decoded XCDR1 sample has its values, including an array union arm. */
static void values(void) {
    static const uint8_t wrapper[] = {
        0x00, 0x03, 0x00, 0x00,
        0x01, 0x7f, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x30, 0x00, 0x00, 0x00,
        0x01, 0x7f, 0x08, 0x00, 0x00, 0x00, 0x00, 0x40, 0x02, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00,
        0x01, 0x7f, 0x08, 0x00, 0x04, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00,
        0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01, 0x09, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x02, 0x7f, 0x00, 0x00,
        0x02, 0x7f, 0x00, 0x00,
    };
    ZidlCdrReader r;
    assert(zidl_cdr_reader_init(&r, wrapper, sizeof wrapper) == 0);
    TYPE(Wrapper) v = INIT;
    assert(MutableWire_Wrapper_deserialize(&r, &v) == ZIDL_CDR_OK && r.pos == sizeof wrapper);
#ifdef __cplusplus
    assert(v.pick._d() == 4 && v.pick.grid()[0] == 0x0102030405060708ull && v.pick.grid()[1] == 9);
    assert(!v.other.has_value());
#else
    assert(v.pick._d == 4 && v.pick._u.grid[0] == 0x0102030405060708ull && v.pick._u.grid[1] == 9);
    assert(!MutableWire_Wrapper_has_other(&v));
#endif
    RELEASE(Wrapper, &v);
}

/* An unknown must-understand member makes a sample unreadable. */
static void must_understand(void) {
    static const uint8_t leaf[] = {
        0x00, 0x03, 0x00, 0x00,
        0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x34, 0x52, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x02, 0x7f, 0x00, 0x00,
    };
    ZidlCdrReader r;
    assert(zidl_cdr_reader_init(&r, leaf, sizeof leaf) == 0);
    TYPE(Leaf) v = INIT;
    assert(MutableWire_Leaf_deserialize(&r, &v) == ZIDL_CDR_INVALID);
}

int main(int argc, char **argv) {
    assert(argc == 3);
    assert(vectors(argv[1]) == 48);
    assert(references(argv[2], argv[1]) == 36);
    values();
    must_understand();
    puts("mutable wire vectors passed");
    return 0;
}
