#pragma once
// Synthetic middleware contract for compiling the complete generated topic
// wrapper. Reader operations and write loans are exercised; unrelated calls
// fail loudly.
#include "dcps.h"
#include <cstdlib>
#include <cstddef>
#include <cstring>
#include <vector>

typedef int32_t DDS_ReturnCode_t;
typedef int32_t DDS_InstanceHandle_t;
struct DDS_Time_t { int32_t sec; uint32_t nanosec; };
#define DDS_TIME_INVALID_SEC ((int32_t)-1)
#define DDS_TIME_INVALID_NSEC ((uint32_t)4294967295)
enum DDS_WriteKind { DDS_WriteKind_ALIVE_WRITE_KIND, DDS_WriteKind_DISPOSE_WRITE_KIND, DDS_WriteKind_UNREGISTER_WRITE_KIND };
constexpr int DDS_RETCODE_OK = 0;
constexpr int DDS_RETCODE_ERROR = 1;
constexpr int DDS_RETCODE_BAD_PARAMETER = 3;
constexpr int DDS_RETCODE_PRECONDITION_NOT_MET = 4;
constexpr int DDS_RETCODE_OUT_OF_RESOURCES = 5;
constexpr int DDS_RETCODE_NO_DATA = 11;
constexpr DDS_InstanceHandle_t DDS_HANDLE_NIL = 0;
constexpr uint32_t DDS_ANY_SAMPLE_STATE = 3;
constexpr uint32_t DDS_ANY_VIEW_STATE = 3;
constexpr uint32_t DDS_ANY_INSTANCE_STATE = 7;
struct zzdds_filter_value {
    int kind;
    int64_t i;
    uint64_t u;
    double f;
    uint8_t f128_bytes[16];
    const uint8_t *s_ptr;
    size_t s_len;
};
extern "C" DDS_ReturnCode_t DDS_DataReader_return_loan_raw(
    DDS_DataReader, DDS_OctetSeqSeq *, DDS_OctetSeq *, DDS_SampleInfoSeq *);
extern "C" DDS_ReturnCode_t DDS_DataReader_return_loan_raw_failed(
    DDS_DataReader, DDS_OctetSeqSeq *, DDS_OctetSeq *, DDS_SampleInfoSeq *, const DDS_OctetSeq *);

// Templates accept the generated support signatures without pretending to
// implement writer/type-registration behavior in this reader-only fixture.
#define UNUSED_SUPPORT(name) template<class... Args> inline int name(Args...) { std::abort(); }
UNUSED_SUPPORT(DDS_DataWriter_write_raw)
UNUSED_SUPPORT(zzdds_lookup_instance_writer)
UNUSED_SUPPORT(zzdds_lookup_instance_reader)
#undef UNUSED_SUPPORT

// Write loans, as zzdds gives them: 8-byte aligned, and ended by publishing
// (which keeps the published bytes and key hash here) or returning.
struct StubWriteLoans {
    int outstanding = 0;
    int published = 0;
    int returned = 0;
    DDS_DataWriter returned_writer = nullptr;
    DDS_ReturnCode_t publish_result = DDS_RETCODE_OK;
    std::vector<uint8_t> bytes;
    uint8_t hash[16] = {};
    DDS_WriteKind kind = DDS_WriteKind_DISPOSE_WRITE_KIND;
    DDS_Time_t timestamp = { 0, 0 };
};
inline StubWriteLoans &stub_write_loans() {
    static StubWriteLoans loans;
    return loans;
}
inline DDS_ReturnCode_t DDS_DataWriter_loan_raw(DDS_DataWriter, uint32_t size, DDS_OctetSeq *out) {
    uint64_t *words = new uint64_t[size / 8 + 1];
    out->_buffer = reinterpret_cast<uint8_t *>(words);
    out->_length = size;
    out->_maximum = size;
    out->_release = false;
    stub_write_loans().outstanding++;
    return DDS_RETCODE_OK;
}
inline void stub_end_write_loan(DDS_OctetSeq *loan) {
    delete[] reinterpret_cast<uint64_t *>(loan->_buffer);
    loan->_buffer = nullptr;
    stub_write_loans().outstanding--;
}
inline DDS_ReturnCode_t DDS_DataWriter_return_loan_raw(DDS_DataWriter writer, DDS_OctetSeq *loan) {
    stub_end_write_loan(loan);
    stub_write_loans().returned++;
    stub_write_loans().returned_writer = writer;
    return DDS_RETCODE_OK;
}
inline DDS_ReturnCode_t DDS_DataWriter_publish_loan_raw(DDS_DataWriter, DDS_OctetSeq *loan, const DDS_OctetSeq *hash, DDS_InstanceHandle_t, DDS_WriteKind kind, const DDS_Time_t *timestamp) {
    StubWriteLoans &loans = stub_write_loans();
    loans.timestamp = *timestamp;
    loans.bytes.assign(loan->_buffer, loan->_buffer + loan->_length);
    std::memcpy(loans.hash, hash->_buffer, 16);
    loans.kind = kind;
    stub_end_write_loan(loan);
    loans.published++;
    return loans.publish_result;
}

// get_key_value support: the key "zzdds" keeps is the one register_instance
// passed, or one the test sets; the registered key projection is kept for
// the test to call.
struct StubKey {
    std::vector<uint8_t> bytes;
    int key_only = 1;
};
inline StubKey &stub_key() {
    static StubKey key;
    return key;
}
using stub_project_fn = DDS_ReturnCode_t (*)(void *, const uint8_t *, size_t, uint8_t *, size_t, size_t *);
inline stub_project_fn &stub_projection() {
    static stub_project_fn fn = nullptr;
    return fn;
}
inline DDS_DomainParticipant &stub_registered_participant() {
    static DDS_DomainParticipant participant = nullptr;
    return participant;
}
template <class... Args> inline int zzdds_register_type_support(DDS_DomainParticipant participant, Args...) {
    stub_registered_participant() = participant;
    return 0;
}
template <class P> inline DDS_ReturnCode_t zzdds_set_key_projection(P, const char *, stub_project_fn fn, void *, void (*)(void *)) {
    stub_projection() = fn;
    return DDS_RETCODE_OK;
}
inline DDS_InstanceHandle_t zzdds_register_instance_raw(DDS_DataWriter, const uint8_t *, const uint8_t *cdr, size_t len) {
    stub_key().bytes.assign(cdr, cdr + len);
    stub_key().key_only = 1;
    return 1;
}
inline DDS_ReturnCode_t stub_get_key_value(uint8_t *buf, size_t size, size_t *len, int *key_only) {
    StubKey &key = stub_key();
    *len = key.bytes.size();
    if (key_only) *key_only = key.key_only;
    if (key.bytes.size() > size) return DDS_RETCODE_PRECONDITION_NOT_MET;
    if (!key.bytes.empty()) std::memcpy(buf, key.bytes.data(), key.bytes.size());
    return DDS_RETCODE_OK;
}
template <class E> inline DDS_ReturnCode_t zzdds_get_key_value_writer(E, DDS_InstanceHandle_t, uint8_t *buf, size_t size, size_t *len, int *key_only) {
    return stub_get_key_value(buf, size, len, key_only);
}
template <class E> inline DDS_ReturnCode_t zzdds_get_key_value_reader(E, DDS_InstanceHandle_t, uint8_t *buf, size_t size, size_t *len, int *key_only) {
    return stub_get_key_value(buf, size, len, key_only);
}
