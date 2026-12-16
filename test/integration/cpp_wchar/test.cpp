#include <cassert>
#include <cstdint>
#include <cwchar>
#include "wchar.hpp"

int main() {
    WideChar::Sample sample{};
    assert(sample.letter == wchar_t(0x005A));
    assert(!sample.maybe.has_value());

    sample.letter = wchar_t(0x03B1); // Greek small letter alpha
    sample.maybe = wchar_t(0x2603);  // Snowman
    sample.pair[0] = wchar_t(0x0041);
    sample.pair[1] = wchar_t(0xFFFF);
    sample.letters = {wchar_t(0x0068), wchar_t(0x0069)};
    sample.table[wchar_t(0x006B)] = wchar_t(0x0076);

    for (int version = 1; version <= 2; ++version) {
        uint8_t buf[256];
        ZidlCdrWriter w;
        zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, version);
        assert(zidl_cdr_write_encap(&w) == ZIDL_CDR_OK);
        assert(WideChar_Sample_serialize(&w, &sample) == ZIDL_CDR_OK);

        ZidlCdrReader r;
        assert(zidl_cdr_reader_init(&r, buf, w.len) == ZIDL_CDR_OK);
        WideChar::Sample decoded{};
        assert(WideChar_Sample_deserialize(&r, &decoded) == ZIDL_CDR_OK);
        assert(r.pos == w.len);
        assert(decoded.letter == sample.letter);
        assert(decoded.maybe == sample.maybe);
        assert(decoded.pair[0] == sample.pair[0] && decoded.pair[1] == sample.pair[1]);
        assert(decoded.letters == sample.letters);
        assert(decoded.table == sample.table);

        assert(zidl_cdr_reader_init(&r, buf, w.len) == ZIDL_CDR_OK);
        assert(WideChar_Sample_skip(&r) == ZIDL_CDR_OK && r.pos == w.len);
    }

    // Union with wchar discriminant.
    WideChar::Choice choice{};
    choice._d(wchar_t(0x0061));
    choice.num(42);
    {
        uint8_t buf[64];
        ZidlCdrWriter w;
        zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, 2);
        assert(zidl_cdr_write_encap(&w) == ZIDL_CDR_OK);
        assert(WideChar_Choice_serialize(&w, &choice) == ZIDL_CDR_OK);

        ZidlCdrReader r;
        assert(zidl_cdr_reader_init(&r, buf, w.len) == ZIDL_CDR_OK);
        WideChar::Choice decoded{};
        assert(WideChar_Choice_deserialize(&r, &decoded) == ZIDL_CDR_OK);
        assert(decoded._d() == wchar_t(0x0061) && decoded.num() == 42);
    }
    WideChar::Choice default_choice{};
    default_choice._d(wchar_t(0x0062));
    default_choice.other(wchar_t(0x03B2));
    {
        uint8_t buf[64];
        ZidlCdrWriter w;
        zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, 2);
        assert(zidl_cdr_write_encap(&w) == ZIDL_CDR_OK);
        assert(WideChar_Choice_serialize(&w, &default_choice) == ZIDL_CDR_OK);

        ZidlCdrReader r;
        assert(zidl_cdr_reader_init(&r, buf, w.len) == ZIDL_CDR_OK);
        WideChar::Choice decoded{};
        assert(WideChar_Choice_deserialize(&r, &decoded) == ZIDL_CDR_OK);
        assert(decoded._d() == wchar_t(0x0062) && decoded.other() == wchar_t(0x03B2));
    }

#if WCHAR_MAX > UINT16_MAX
    // Out-of-range wchar_t (> UTF-16) must fail cleanly instead of truncating.
    WideChar::Sample bad{};
    bad.letter = static_cast<wchar_t>(0x10000);
    {
        uint8_t buf[128];
        ZidlCdrWriter w;
        zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, 2);
        assert(zidl_cdr_write_encap(&w) == ZIDL_CDR_OK);
        assert(WideChar_Sample_serialize(&w, &bad) == ZIDL_CDR_INVALID);
    }
    WideChar::Choice bad_choice{};
    bad_choice.other(wchar_t(0x0041));
    bad_choice._d(static_cast<wchar_t>(0x10000));
    {
        uint8_t buf[64];
        ZidlCdrWriter w;
        zidl_cdr_writer_init_fixed(&w, buf, sizeof buf, 2);
        assert(zidl_cdr_write_encap(&w) == ZIDL_CDR_OK);
        assert(WideChar_Choice_serialize(&w, &bad_choice) == ZIDL_CDR_INVALID);
    }
#endif

    return 0;
}
