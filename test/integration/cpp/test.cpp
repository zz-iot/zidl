// Integration test for generated C++ types + CDR serialization.
// Compiled and run by `zig build integration-test`.

#include "types.hpp"
#include "zidl_cdr.h"
#include <cassert>
#include <cmath>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

// ── helper ────────────────────────────────────────────────────────────────

static void check(int rc, const char *msg) {
    if (rc != ZIDL_CDR_OK) {
        std::cerr << "FAIL: " << msg << " (rc=" << rc << ")\n";
        std::exit(1);
    }
}

// ── roundtrip: Sample (@final) ────────────────────────────────────────────

static void test_sample_roundtrip() {
    uint8_t buf[1024];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, sizeof(buf), ZIDL_XCDR2);
    check(zidl_cdr_write_encap(&w), "write_encap");

    ::Sample s{};
    s.id       = 42;
    s.b        = true;
    s.u8_val   = 0xFF;
    s.s16_val  = -1000;
    s.u16_val  = 65000;
    s.s32_val  = -2000000;
    s.u32_val  = 4000000;
    s.s64_val  = -9000000000LL;
    s.u64_val  = 18000000000ULL;
    s.f32_val  = 3.14f;
    s.f64_val  = 2.718281828;
    s.str      = "hello world";
    s.bstr     = "bounded";
    s.nums     = {};
    s.arr[0] = 10; s.arr[1] = 20; s.arr[2] = 30;
    s.clr      = ::Color::GREEN;
    s.nested   = {7, -3};

    check(Sample_serialize(&w, &s), "Sample_serialize");

    ZidlCdrReader r;
    check(zidl_cdr_reader_init(&r, buf, w.pos + 4), "reader_init");

    ::Sample s2{};
    check(Sample_deserialize(&r, &s2), "Sample_deserialize");

    assert(s2.id      == 42);
    assert(s2.b       == true);
    assert(s2.u8_val  == 0xFF);
    assert(s2.s16_val == -1000);
    assert(s2.u16_val == 65000);
    assert(s2.s32_val == -2000000);
    assert(s2.u32_val == 4000000);
    assert(s2.s64_val == -9000000000LL);
    assert(s2.u64_val == 18000000000ULL);
    assert(std::fabs(s2.f32_val - 3.14f) < 1e-5f);
    assert(std::fabs(s2.f64_val - 2.718281828) < 1e-12);
    assert(s2.str     == "hello world");
    assert(s2.bstr    == "bounded");
    assert(s2.arr[0] == 10 && s2.arr[1] == 20 && s2.arr[2] == 30);
    assert(s2.clr     == ::Color::GREEN);
    assert(s2.nested.x == 7 && s2.nested.y == -3);

    std::cout << "  test_sample_roundtrip: OK\n";
}

// ── roundtrip: Frame (@appendable, DHEADER) ───────────────────────────────

static void test_frame_roundtrip() {
    uint8_t buf[256];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, sizeof(buf), ZIDL_XCDR2);
    check(zidl_cdr_write_encap(&w), "write_encap");

    ::Frame f{};
    f.seq_num = 7;
    f.topic   = "/sensors/imu";

    check(Frame_serialize(&w, &f), "Frame_serialize");

    ZidlCdrReader r;
    check(zidl_cdr_reader_init(&r, buf, w.pos + 4), "reader_init");

    ::Frame f2{};
    check(Frame_deserialize(&r, &f2), "Frame_deserialize");

    assert(f2.seq_num == 7);
    assert(f2.topic   == "/sensors/imu");

    std::cout << "  test_frame_roundtrip: OK\n";
}

// ── key serialization ─────────────────────────────────────────────────────

static void test_sample_key() {
    uint8_t buf[64];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, sizeof(buf), ZIDL_XCDR2);
    check(zidl_cdr_write_encap(&w), "write_encap");

    ::Sample s{};
    s.id = 99;

    check(Sample_serialize_key(&w, &s), "Sample_serialize_key");

    /* Key payload is just one u32 = 4 bytes */
    assert(w.pos == 4);

    static_assert(Sample_has_key == 1, "Sample must have key");
    static_assert(Frame_has_key  == 0, "Frame must not have key");

    std::cout << "  test_sample_key: OK\n";
}

static void test_sample_deserialize_key() {
    /* deserialize_key operates on a key-only payload produced by serialize_key */
    uint8_t buf[64];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, sizeof(buf), ZIDL_XCDR2);
    check(zidl_cdr_write_encap(&w), "write_encap");

    ::Sample s{};
    s.id = 0x01020304u;
    check(Sample_serialize_key(&w, &s), "Sample_serialize_key");

    ZidlCdrReader r;
    check(zidl_cdr_reader_init(&r, buf, w.pos + 4), "reader_init");

    ::Sample key{};
    check(Sample_deserialize_key(&r, &key), "Sample_deserialize_key");
    assert(key.id == s.id);
    assert(zidl_cdr_remaining(&r) == 0);

    std::cout << "  test_sample_deserialize_key: OK\n";
}

static void test_sample_compute_key_hash() {
    ::Sample s{};
    s.id = 0x01020304u;

    uint8_t hash[16];
    check(Sample_compute_key_hash(&s, hash), "Sample_compute_key_hash");
    const uint8_t expected[16] = {
        0x01, 0x02, 0x03, 0x04,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    assert(std::memcmp(hash, expected, sizeof(expected)) == 0);

    std::cout << "  test_sample_compute_key_hash: OK\n";
}

// ── cross-backend wire-byte tests ─────────────────────────────────────────
// See test/integration/c/test.c for the expected-byte layout comments.

static void test_compute_key_hash_from_cdr() {
    uint8_t buf[1024];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, sizeof(buf), ZIDL_XCDR2);
    check(zidl_cdr_write_encap(&w), "write_encap");
    ::Sample s{};
    s.id = 0x01020304u;
    s.b = true;
    s.str = "hello";
    check(Sample_serialize(&w, &s), "Sample_serialize");

    uint8_t hash_from_cdr[16], hash_from_struct[16];
    check(Sample_compute_key_hash_from_cdr(buf, w.len, hash_from_cdr), "Sample_compute_key_hash_from_cdr");
    check(Sample_compute_key_hash(&s, hash_from_struct), "Sample_compute_key_hash");
    assert(std::memcmp(hash_from_cdr, hash_from_struct, 16) == 0);

    uint8_t kbuf[64];
    ZidlCdrWriter kw;
    zidl_cdr_writer_init_fixed(&kw, kbuf, sizeof(kbuf), ZIDL_XCDR2);
    check(zidl_cdr_write_encap(&kw), "write_encap_beacon");
    ::Beacon b{};
    b.id = 7u;
    check(Beacon_serialize_key(&kw, &b), "Beacon_serialize_key");

    uint8_t bhash_from_key[16], bhash_from_struct[16];
    // Genuine key-only payload -> the key-only decoder, not the unsuffixed
    // (full-payload) function -- a key-only payload is missing every other
    // member's bytes, so Beacon_deserialize would fail on it outright.
    check(Beacon_compute_key_hash_from_cdr_key_only(kbuf, kw.len, bhash_from_key), "Beacon_compute_key_hash_from_cdr_key_only");
    check(Beacon_compute_key_hash(&b, bhash_from_struct), "Beacon_compute_key_hash");
    assert(std::memcmp(bhash_from_key, bhash_from_struct, 16) == 0);

    std::cout << "  test_compute_key_hash_from_cdr: OK\n";
}

static void test_wire_bytes_sample_key() {
    uint8_t buf[64];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, sizeof(buf), ZIDL_XCDR2);
    check(zidl_cdr_write_encap(&w), "write_encap");

    ::Sample s{};
    s.id = 0x01020304u;
    check(Sample_serialize_key(&w, &s), "Sample_serialize_key");

    assert(w.len == 8);
    const uint8_t expected[8] = {
        0x00, 0x07, 0x00, 0x00,
        0x04, 0x03, 0x02, 0x01,
    };
    assert(std::memcmp(buf, expected, sizeof(expected)) == 0);

    ZidlCdrReader r;
    check(zidl_cdr_reader_init(&r, buf, w.len), "reader_init");
    ::Sample key{};
    check(Sample_deserialize_key(&r, &key), "Sample_deserialize_key");
    assert(key.id == 0x01020304u);
    assert(zidl_cdr_remaining(&r) == 0);

    std::cout << "  test_wire_bytes_sample_key: OK\n";
}

static void test_wire_bytes_beacon_key() {
    uint8_t buf[64];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, buf, sizeof(buf), ZIDL_XCDR2);
    check(zidl_cdr_write_encap(&w), "write_encap");

    ::Beacon b{};
    b.id = 7u;
    check(Beacon_serialize_key(&w, &b), "Beacon_serialize_key");

    assert(w.len == 12);
    const uint8_t expected[12] = {
        0x00, 0x07, 0x00, 0x00,
        0x04, 0x00, 0x00, 0x00,
        0x07, 0x00, 0x00, 0x00,
    };
    assert(std::memcmp(buf, expected, sizeof(expected)) == 0);

    ZidlCdrReader r;
    check(zidl_cdr_reader_init(&r, buf, w.len), "reader_init");
    ::Beacon key{};
    check(Beacon_deserialize_key(&r, &key), "Beacon_deserialize_key");
    assert(key.id == 7u);
    assert(zidl_cdr_remaining(&r) == 0);

    uint8_t hash[16];
    check(Beacon_compute_key_hash(&b, hash), "Beacon_compute_key_hash");
    const uint8_t expected_hash[16] = {
        0x00, 0x00, 0x00, 0x07,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };
    assert(std::memcmp(hash, expected_hash, sizeof(expected_hash)) == 0);

    std::cout << "  test_wire_bytes_beacon_key: OK\n";
}

// ── bitmask: values at their @position ───────────────────────────────────────

static_assert(sizeof(Spread) == 8, "a 64-bit bitmask is held in 64 bits");
static_assert(Spread_LOW == 1u && Spread_MID == (1u << 5) && Spread_NEXT == (1u << 6), "bits at their positions");
static_assert(Spread_HIGH == (uint64_t(1) << 40), "a bit past 31 keeps its position");

int main() {
    std::cout << "C++ integration tests:\n";
    test_sample_roundtrip();
    test_frame_roundtrip();
    test_sample_key();
    test_sample_deserialize_key();
    test_sample_compute_key_hash();
    test_compute_key_hash_from_cdr();
    test_wire_bytes_sample_key();
    test_wire_bytes_beacon_key();
    std::cout << "All C++ integration tests passed.\n";
    return 0;
}
