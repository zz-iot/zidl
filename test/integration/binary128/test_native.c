#include <assert.h>
#include <stdio.h>
#include <string.h>

#ifdef __cplusplus
#include "wide.hpp"
typedef Data::Sample Sample;
#define SAMPLE_DEFAULT(v) ((void)0)
#define SAMPLE_FREE(v) ((void)0)
#else
#include "wide.h"
typedef Data_Sample Sample;
#define SAMPLE_DEFAULT(v) Data_Sample_default(v)
#define SAMPLE_FREE(v) Data_Sample_free(v)
static unsigned allocation_attempts;

static void *deny_allocation(void *ctx, size_t size, size_t alignment) {
    (void)ctx;
    (void)size;
    (void)alignment;
    ++allocation_attempts;
    return NULL;
}
#endif

int main(int argc, char **argv) {
    static const ZidlFloat128 negative_zero = {{0x80}};
    static const ZidlFloat128 nan = {{
        0x7f, 0xff, 0x80, 0, 1, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef, 0x12, 0x34, 0x56, 0x78
    }};
    ZidlFloat128 subnormal = {{0}};
    subnormal.bytes[15] = 1;
#ifndef __cplusplus
    static const Data_Quad constant = ZIDL_INIT_Data_OnePlusUlp;
    assert(Data_OnePlusUlp_INIT.bytes[0] == 0x40);
    Data_Mutable optional_sample = {0};
    Data_Mutable_set_optionalValue(&optional_sample, constant);
    assert(Data_Mutable_has_optionalValue(&optional_sample));
    assert(memcmp(&optional_sample.optionalValue, &Data_OnePlusUlp, 16) == 0);
#endif
    assert(argc == 2);
    FILE *vectors = fopen(argv[1], "r");
    assert(vectors);
    for (int version = 1; version <= 2; ++version) {
        for (int little = 0; little <= 1; ++little) {
            char hex[170];
            uint8_t wire[84], encoded[84];
            assert(fscanf(vectors, "%169s", hex) == 1);
            size_t length = strlen(hex) / 2;
            for (size_t i = 0; i < length; ++i) {
                unsigned value;
                assert(sscanf(hex + 2 * i, "%2x", &value) == 1);
                wire[i] = (uint8_t)value;
            }
#ifdef __cplusplus
            Sample sample{};
            Sample decoded{};
#else
            Sample sample = {0};
            Sample decoded = {0};
#endif
            SAMPLE_DEFAULT(&sample);
            sample.marker = 0xab;
            assert(sample.value.bytes[0] == 0x3f && sample.value.bytes[15] == 1);
            sample.array[0] = negative_zero;
            sample.array[1] = nan;
#ifdef __cplusplus
            sample.sequenceValues.push_back(subnormal);
#else
            sample.sequenceValues._buffer = &subnormal;
            sample.sequenceValues._length = sample.sequenceValues._maximum = 1;
#endif
            ZidlCdrWriter writer;
            zidl_cdr_writer_init_fixed(&writer, encoded, sizeof encoded, version);
            zidl_cdr_writer_set_byte_order(&writer, little ? ZIDL_CDR_LE : ZIDL_CDR_BE);
            assert(zidl_cdr_write_encap(&writer) == 0);
            assert(Data_Sample_serialize(&writer, &sample) == 0);
            assert(writer.len == length && memcmp(wire, encoded, length) == 0);
            ZidlCdrReader reader;
            assert(zidl_cdr_reader_init(&reader, wire, length) == 0);
            assert(Data_Sample_deserialize(&reader, &decoded) == 0);
            assert(reader.pos == length && decoded.marker == sample.marker);
            assert(memcmp(&decoded.value, &sample.value, 16) == 0);
            assert(memcmp(&decoded.array[0], &negative_zero, 16) == 0);
            assert(memcmp(&decoded.array[1], &nan, 16) == 0);
#ifdef __cplusplus
            static constexpr ZidlFloat128 pos_zero = {{0}};
            static constexpr ZidlFloat128 neg_zero_c = {{0x80}};
            static_assert(Data::OnePlusUlp == Data::OnePlusUlp, "constexpr equality");
            static_assert(pos_zero != neg_zero_c, "bitwise inequality for signed zero");
            assert(decoded.value == sample.value);
            assert(decoded.array[0] == negative_zero);
            assert(decoded.array[1] == nan);
            assert(decoded.array[0] != decoded.array[1]);
            assert(decoded.sequenceValues.size() == 1);
            assert(decoded.sequenceValues[0] == subnormal);
#else
            assert(decoded.sequenceValues._length == 1);
            assert(memcmp(decoded.sequenceValues._buffer, &subnormal, 16) == 0);
#endif
            SAMPLE_FREE(&decoded);
            assert(zidl_cdr_reader_init(&reader, wire, length) == 0);
            assert(Data_Sample_skip(&reader) == 0 && reader.pos == length);

            assert(zidl_cdr_reader_init(&reader, wire, length - 1) == 0);
#ifdef __cplusplus
            Sample truncated{};
            assert(Data_Sample_deserialize(&reader, &truncated) == ZIDL_CDR_TRUNCATED);
            assert(truncated.sequenceValues.empty());
#else
            Sample truncated = {0};
            const ZidlAllocator denying = {NULL, deny_allocation, NULL, NULL};
            allocation_attempts = 0;
            zidl_cdr_set_allocator(&denying);
            assert(Data_Sample_deserialize(&reader, &truncated) == ZIDL_CDR_TRUNCATED);
            zidl_cdr_set_allocator(NULL);
            assert(allocation_attempts == 0);
#endif
        }
    }
#ifndef __cplusplus
    char mutable_hex[113];
    uint8_t mutable_wire[56], mutable_encoded[56];
    assert(fscanf(vectors, "%112s", mutable_hex) == 1 && strlen(mutable_hex) == 112);
    for (size_t i = 0; i < sizeof mutable_wire; ++i) {
        unsigned value;
        assert(sscanf(mutable_hex + 2 * i, "%2x", &value) == 1);
        mutable_wire[i] = (uint8_t)value;
    }
    Data_Mutable mutable_sample = {0}, mutable_decoded = {0};
    mutable_sample.keyValue = nan;
    Data_Mutable_set_optionalValue(&mutable_sample, negative_zero);
    ZidlCdrWriter mutable_writer;
    zidl_cdr_writer_init_fixed(&mutable_writer, mutable_encoded, sizeof mutable_encoded, 2);
    zidl_cdr_writer_set_byte_order(&mutable_writer, ZIDL_CDR_LE);
    assert(zidl_cdr_write_encap_kind(&mutable_writer, ZIDL_EXT_MUTABLE) == 0);
    assert(Data_Mutable_serialize(&mutable_writer, &mutable_sample) == 0);
    assert(mutable_writer.len == sizeof mutable_wire);
    assert(memcmp(mutable_wire, mutable_encoded, sizeof mutable_wire) == 0);
    ZidlCdrReader mutable_reader;
    assert(zidl_cdr_reader_init(&mutable_reader, mutable_wire, sizeof mutable_wire) == 0);
    assert(Data_Mutable_deserialize(&mutable_reader, &mutable_decoded) == 0);
    assert(mutable_reader.pos == sizeof mutable_wire);
    assert(memcmp(&mutable_decoded.keyValue, &nan, sizeof nan) == 0);
    assert(Data_Mutable_has_optionalValue(&mutable_decoded));
    assert(memcmp(&mutable_decoded.optionalValue, &negative_zero, sizeof negative_zero) == 0);
#endif
    fclose(vectors);
    return 0;
}
