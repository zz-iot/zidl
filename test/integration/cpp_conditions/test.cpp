// Compile and run the generated condition bridge against a synthetic C ABI.
#include "topic.hpp"
#include "keyed.hpp"
#include "dcps_impl.hpp"
#include <memory_resource>
#include <new>
#include <cassert>
#include <type_traits>
#include <unordered_set>
#include <stdexcept>

static_assert(std::is_convertible_v<std::shared_ptr<DDS::QueryCondition>, std::shared_ptr<DDS::ReadCondition>>);
static_assert(!std::is_convertible_v<std::shared_ptr<DDS::GuardCondition>, std::shared_ptr<DDS::ReadCondition>>);
static_assert(!std::is_convertible_v<std::shared_ptr<DDS::StatusCondition>, std::shared_ptr<DDS::ReadCondition>>);

// Check the public typed signatures, including rejection of raw handles and
// sibling conditions. QueryCondition conversion must work for every method.
#define CHECK_CONDITION_METHOD(name, ...) \
static_assert(std::is_invocable_v<decltype(&TopicDataReader::name), TopicDataReader&, std::shared_ptr<DDS::QueryCondition>, __VA_ARGS__>); \
static_assert(!std::is_invocable_v<decltype(&TopicDataReader::name), TopicDataReader&, std::shared_ptr<DDS::GuardCondition>, __VA_ARGS__>); \
static_assert(!std::is_invocable_v<decltype(&TopicDataReader::name), TopicDataReader&, std::shared_ptr<DDS::StatusCondition>, __VA_ARGS__>); \
static_assert(!std::is_invocable_v<decltype(&TopicDataReader::name), TopicDataReader&, DDS_ReadCondition, __VA_ARGS__>);
CHECK_CONDITION_METHOD(take_w_condition, Topic*, DDS_SampleInfo*, int)
CHECK_CONDITION_METHOD(read_w_condition, Topic*, DDS_SampleInfo*, int)
CHECK_CONDITION_METHOD(take_next_instance_w_condition, DDS_InstanceHandle_t, Topic*, DDS_SampleInfo*, int)
CHECK_CONDITION_METHOD(read_next_instance_w_condition, DDS_InstanceHandle_t, Topic*, DDS_SampleInfo*, int)
#undef CHECK_CONDITION_METHOD

struct DDS_Condition_s {};
struct DDS_ReadCondition_s { DDS_Condition root; };
struct DDS_QueryCondition_s { DDS_ReadCondition base; };
struct DDS_GuardCondition_s { DDS_Condition root; };
struct DDS_StatusCondition_s { DDS_Condition root; };
struct DDS_DataReader_s {};
struct DDS_DataWriter_s {};
struct DDS_DomainParticipant_s {};

static DDS_ReadCondition expected_condition;
static int calls;
static bool typed_mode;
static int expected_op;
static int32_t expected_handle;
static DDS_ReturnCode_t typed_result = DDS_RETCODE_OK;
static int loans;
// take_view takes one sample; every other typed take here asks for 8.
static int32_t expected_max = 8;
// Only take_view's checks decode a sample that fails.
static bool allow_failed;
static int failed_loans;
// XCDR1 little-endian encapsulation followed by Topic.id = 123.
static uint8_t sample_bytes[] = {0, 1, 0, 0, 123, 0, 0, 0};
static DDS_OctetSeq sample_payload{8, 8, sample_bytes, false};
static DDS_SampleInfo sample_info{true};
static DDS_OctetSeqSeq *expected_payloads;
static DDS_OctetSeq *expected_hashes;
static DDS_SampleInfoSeq *expected_infos;

// The checked downcasts need to know each condition's real type, which a real
// provider reads from its own object. Here main() records it in this table.
struct KnownCondition {
    DDS_Condition root;
    DDS_ReadCondition read;
    DDS_QueryCondition query;
    DDS_GuardCondition guard;
    DDS_StatusCondition status;
};
static KnownCondition known[8];
static int known_count;
static void know(KnownCondition k) { known[known_count++] = k; }
static void forget(DDS_Condition root) {
    for (int i = 0; i < known_count; ++i)
        if (known[i].root == root) known[i] = KnownCondition{};
}

// The handle-retire hook: the provider reports a handle it frees. Here
// retire() stands in for freeing one.
static void (*retire_observer)(void*, void*);
static void* retire_ctx;
static std::unordered_set<void*> retired_handles;
static void retire(void* handle) {
    retired_handles.insert(handle);
    if (retire_observer) retire_observer(retire_ctx, handle);
}

static int listener_failures[3];

extern "C" {
// --listener-failure-report test_listener_failed
bool test_listener_failed(int reason) {
    if (reason < 1 || reason > 2) return false;
    ++listener_failures[reason];
    return true;
}
int test_is_retired(void* handle) {
    if (retired_handles.count(handle)) return 1;
    for (int i = 0; i < known_count; ++i) {
        auto& k = known[i];
        if (handle == k.read || handle == k.query || handle == k.guard || handle == k.status)
            if (retired_handles.count(k.root)) return 1;
    }
    return 0;
}
int test_retire_observe(void (*fn)(void*, void*), void* ctx) {
    if (retire_observer) return 1;
    retire_observer = fn;
    retire_ctx = ctx;
    return 0;
}
int test_retire_unobserve(void (*fn)(void*, void*), void* ctx) {
    if (retire_observer != fn || retire_ctx != ctx) return 1;
    retire_observer = nullptr;
    return 0;
}
DDS_ReadCondition DDS_Condition_as_DDS_ReadCondition(DDS_Condition h) {
    for (int i = 0; i < known_count; ++i) if (known[i].root == h && known[i].read) return known[i].read;
    return nullptr;
}
DDS_QueryCondition DDS_ReadCondition_as_DDS_QueryCondition(DDS_ReadCondition h) {
    for (int i = 0; i < known_count; ++i) if (known[i].read == h && known[i].query) return known[i].query;
    return nullptr;
}
DDS_GuardCondition DDS_Condition_as_DDS_GuardCondition(DDS_Condition h) {
    for (int i = 0; i < known_count; ++i) if (known[i].root == h && known[i].guard) return known[i].guard;
    return nullptr;
}
DDS_StatusCondition DDS_Condition_as_DDS_StatusCondition(DDS_Condition h) {
    for (int i = 0; i < known_count; ++i) if (known[i].root == h && known[i].status) return known[i].status;
    return nullptr;
}
static int enables;
DDS_ReturnCode_t DDS_DataReader_enable(DDS_DataReader) { ++enables; return DDS_RETCODE_OK; }
DDS_Condition DDS_ReadCondition_as_DDS_Condition(DDS_ReadCondition h) { return h ? h->root : nullptr; }
DDS_ReadCondition DDS_QueryCondition_as_DDS_ReadCondition(DDS_QueryCondition h) { return h ? h->base : nullptr; }
DDS_Condition DDS_GuardCondition_as_DDS_Condition(DDS_GuardCondition h) { return h ? h->root : nullptr; }
DDS_Condition DDS_StatusCondition_as_DDS_Condition(DDS_StatusCondition h) { return h ? h->root : nullptr; }
DDS_DataReader DDS_DataReader_get_reader(DDS_DataReader h) { return h; }
DDS_Condition DDS_DataReader_get_condition(DDS_DataReader) { return nullptr; }
DDS_ReadCondition DDS_DataReader_get_readcondition(DDS_DataReader) { return nullptr; }
DDS_QueryCondition DDS_DataReader_get_querycondition(DDS_DataReader) { return nullptr; }
DDS_GuardCondition DDS_DataReader_get_guardcondition(DDS_DataReader) { return nullptr; }
DDS_StatusCondition DDS_DataReader_get_statuscondition(DDS_DataReader) { return nullptr; }

#define RAW_OP(name, result) \
int32_t DDS_DataReader_##name(DDS_DataReader reader, DDS_OctetSeqSeq *payloads, DDS_OctetSeq *hashes, DDS_SampleInfoSeq *infos, int32_t handle, DDS_ReadCondition condition, uint32_t ss, uint32_t vs, uint32_t is, int32_t max) { \
    assert(reader && condition == expected_condition); \
    if (typed_mode) { \
        assert(expected_op == result && handle == expected_handle); \
        assert(ss == DDS_ANY_SAMPLE_STATE && vs == DDS_ANY_VIEW_STATE && is == DDS_ANY_INSTANCE_STATE && max == expected_max); \
        assert(payloads->_maximum == 0 && payloads->_length == 0); \
        if (typed_result == DDS_RETCODE_OK) { \
            payloads->_length = 1; payloads->_buffer = &sample_payload; \
            infos->_length = 1; infos->_buffer = &sample_info; \
        } \
        ++calls; return typed_result; \
    } \
    assert(payloads == expected_payloads && hashes == expected_hashes && infos == expected_infos); \
    assert(handle == 42 && ss == 1 && vs == 2 && is == 4 && max == 8); \
    ++calls; return result; \
}
RAW_OP(take_raw, 11)
RAW_OP(read_raw, 12)
RAW_OP(take_next_instance_raw, 13)
RAW_OP(read_next_instance_raw, 14)
#undef RAW_OP
DDS_ReturnCode_t DDS_DataReader_return_loan_raw(DDS_DataReader reader, DDS_OctetSeqSeq*, DDS_OctetSeq*, DDS_SampleInfoSeq*) {
    assert(reader && typed_mode);
    ++loans;
    return DDS_RETCODE_OK;
}
// Typed reads and takes here decode what they are given: none fails, except
// in take_view's checks.
DDS_ReturnCode_t DDS_DataReader_return_loan_raw_failed(DDS_DataReader, DDS_OctetSeqSeq*, DDS_OctetSeq*, DDS_SampleInfoSeq*, const DDS_OctetSeq*) {
    if (!allow_failed) std::abort();
    ++failed_loans;
    return DDS_RETCODE_OK;
}
}

struct ReaderListener : DDS::ReaderListenerBase {
    int calls = 0;
    bool fail = false;
    void on_reader(std::shared_ptr<DDS::DataReader> reader) override {
        assert(reader);
        ++calls;
#if defined(__cpp_exceptions)
        if (fail) throw std::runtime_error("listener failed");
#endif
    }
};

static void selected_frame_bounds() {
    uint8_t bytes[] = { 0,9,0,0, 8,0,0,0, 42,0,0,0, 99,0,0,0, 7,0,0,0 };
    ZidlCdrReader reader;
    Topic value{};
    assert(zidl_cdr_reader_init(&reader, bytes, sizeof bytes) == ZIDL_CDR_OK);
    assert(Topic_deserialize_selected(&reader, 1, &value) == ZIDL_CDR_OK);
    assert(value.id == 42 && reader.pos == 16 && reader.data_len == sizeof bytes);
    bytes[4] = 2;
    assert(zidl_cdr_reader_init(&reader, bytes, sizeof bytes) == ZIDL_CDR_OK);
    assert(Topic_deserialize_selected(&reader, 1, &value) == ZIDL_CDR_TRUNCATED);
    assert(reader.pos <= 10 && reader.data_len == sizeof bytes);
}

static void optional_selection() {
    uint8_t bytes[] = {0,1,0,0, 0,0,4,0, 42,0,0,0, 1,0,0,0, 99,0,0,0};
    ZidlCdrReader reader;
    OptionalConditionValue value{};
    assert(zidl_cdr_reader_init(&reader, bytes, sizeof bytes) == 0);
    assert(OptionalConditionValue_deserialize_selected(&reader, 4, &value) == 0);
    assert(value.tail == 99 && !value.number && !value.text);
    assert(reader.pos == sizeof bytes && reader.data == bytes && reader.data_len == sizeof bytes);
    zzdds_filter_value field{};
    uint8_t scratch[32];
    assert(OptionalConditionValue_get_field_from_cdr(bytes, sizeof bytes, "number", 6, &field, scratch, sizeof scratch));
    assert(field.kind == 0 && field.i == 42);
    assert(!OptionalConditionValue_get_field_from_cdr(bytes, sizeof bytes, "text", 4, &field, scratch, sizeof scratch));
    bytes[6] = 2;
    assert(zidl_cdr_reader_init(&reader, bytes, sizeof bytes) == 0);
    assert(OptionalConditionValue_deserialize_selected(&reader, 1, &value) == ZIDL_CDR_TRUNCATED);
    assert(reader.data == bytes && reader.data_len == sizeof bytes && reader.pos <= sizeof bytes);
}

// get_key_value fills only the key members, keeping the holder's own memory
// resource for them, from register_instance's key-only CDR and from the key
// projection's output for a complete sample.
static void key_value_keeps_the_holders_resource() {
    assert(KeyedNoteTypeSupport::register_type(nullptr) == 0);
    assert(stub_projection() != nullptr);

    KeyedNote value{};
    value.name = "a key long enough to need the heap, not the small buffer";
    value.code[0] = 3;
    value.code[1] = 4;
    value.note = "the writer's note";
    DDS_DataWriter_s writer_handle;
    KeyedNoteDataWriter writer(&writer_handle, ZIDL_XCDR2);
    assert(writer.register_instance(value) == 1);

    std::pmr::monotonic_buffer_resource pool;
    KeyedNote holder{};
    holder.name.~basic_string();
    new (&holder.name) std::pmr::string("the holder's old key, also long enough for the heap", &pool);
    holder.note = "kept";
    assert(writer.get_key_value(holder, 1) == DDS_RETCODE_OK);
    assert(holder.name == value.name);
    assert(holder.name.get_allocator().resource() == &pool);
    assert(holder.code[0] == 3 && holder.code[1] == 4);
    assert(holder.note == "kept");

    // A complete sample, projected to its key, decodes the same way.
    uint8_t sample[512];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, sample, sizeof sample, ZIDL_XCDR2);
    assert(zidl_cdr_write_encap_kind(&w, ZIDL_EXT_APPENDABLE) == 0);
    value.name = "another key, again long enough to need the heap";
    assert(KeyedNote_serialize(&w, &value) == 0);
    uint8_t key[256];
    size_t key_len = 0;
    // Too small: the size it needs, and nothing written.
    assert(stub_projection()(nullptr, w.buf, w.len, key, 8, &key_len) == DDS_RETCODE_PRECONDITION_NOT_MET);
    assert(key_len > 8);
    const size_t needed = key_len;
    key_len = 0;
    assert(stub_projection()(nullptr, w.buf, w.len, key, sizeof key, &key_len) == DDS_RETCODE_OK);
    assert(key_len == needed);
    stub_key().bytes.assign(key, key + key_len);
    DDS_DataReader_s reader_handle;
    KeyedNoteDataReader reader(&reader_handle);
    assert(reader.get_key_value(holder, 1) == DDS_RETCODE_OK);
    assert(holder.name == value.name);
    assert(holder.name.get_allocator().resource() == &pool);
    assert(holder.note == "kept");

    // A sample too short to decode is ERROR, not an exception.
    stub_key().bytes.assign(key, key + 6);
    assert(reader.get_key_value(holder, 1) == DDS_RETCODE_ERROR);
}

// A builder is loaned, filled in place and published, or cancelled, through
// the generated writer, and its loan is always ended.
static void builder_loans() {
    StubWriteLoans &loans = stub_write_loans();
    DDS_DataWriter_s writer_handle;
    FrameDataWriter writer(&writer_handle, ZIDL_XCDR2);
    const float points[3] = { 0.5f, -1.0f, 2.25f };
    const double extra[2] = { 1e300, -0.125 };

    FrameBuilder b;
    b.id = 7;
    b.label = "frame";
    b.points.resize(3);
    b.extra.emplace(2);
    FrameDataWriter::BuilderLoan loan;
    assert(writer.loan_builder(std::move(b), loan) == DDS_RETCODE_OK);
    assert(loan.active() && loans.outstanding == 1);
    // Four-byte elements are aligned in an 8-byte-aligned loan.
    float *p = loan.builder().points.as_native();
    assert(p != nullptr);
    for (int i = 0; i < 3; ++i) p[i] = points[i];
    loan.builder().extra->copy_from(extra);
    assert(writer.publish_builder(loan) == DDS_RETCODE_OK);
    assert(!loan.active() && loans.outstanding == 0 && loans.published == 1);
    assert(loans.kind == DDS_WriteKind_ALIVE_WRITE_KIND);
    // No timestamp: now.
    assert(loans.timestamp.sec == DDS_TIME_INVALID_SEC && loans.timestamp.nanosec == DDS_TIME_INVALID_NSEC);

    // The same bytes and key hash as the struct.
    Frame v;
    v.id = 7;
    v.label = "frame";
    v.points.assign(points, points + 3);
    v.extra.emplace(extra, extra + 2);
    uint8_t expected[256];
    ZidlCdrWriter w;
    zidl_cdr_writer_init_fixed(&w, expected, sizeof expected, ZIDL_XCDR2);
    assert(zidl_cdr_write_encap(&w) == 0 && Frame_serialize(&w, &v) == 0);
    assert(loans.bytes.size() == w.len && std::memcmp(loans.bytes.data() + 4, expected + 4, w.len - 4) == 0);
    uint8_t hash[16];
    assert(Frame_compute_key_hash(&v, hash) == 0 && std::memcmp(hash, loans.hash, 16) == 0);
    assert(writer.publish_builder(loan) == DDS_RETCODE_PRECONDITION_NOT_MET);

    // Cancelled, explicitly or by destruction: returned, nothing published.
    FrameBuilder c;
    assert(writer.loan_builder(c, loan) == DDS_RETCODE_OK && loans.outstanding == 1);
    assert(writer.cancel_builder(loan) == DDS_RETCODE_OK && loans.outstanding == 0 && loans.returned == 1);
    assert(writer.cancel_builder(loan) == DDS_RETCODE_PRECONDITION_NOT_MET);
    {
        FrameDataWriter::BuilderLoan scoped;
        assert(writer.loan_builder(c, scoped) == DDS_RETCODE_OK);
        FrameDataWriter::BuilderLoan moved(std::move(scoped));
        assert(!scoped.active() && moved.active());
    }
    assert(loans.outstanding == 0 && loans.returned == 2 && loans.published == 1);

    // A count over its bound fails before any loan.
    c.few.resize(5);
    assert(writer.loan_builder(c, loan) == DDS_RETCODE_BAD_PARAMETER);
    assert(!loan.active() && loans.outstanding == 0 && loans.returned == 2);

    // A failed publish still ends the loan.
    c.few.resize(4);
    loans.publish_result = DDS_RETCODE_OUT_OF_RESOURCES;
    assert(writer.loan_builder(c, loan) == DDS_RETCODE_OK);
    assert(writer.publish_builder(loan) == DDS_RETCODE_OUT_OF_RESOURCES);
    assert(!loan.active() && loans.outstanding == 0 && loans.published == 2);
    loans.publish_result = DDS_RETCODE_OK;

    // A timestamped publish carries its source timestamp.
    assert(writer.loan_builder(c, loan) == DDS_RETCODE_OK);
    assert(writer.publish_builder_w_timestamp(loan, DDS_Time_t{ 12, 34 }) == DDS_RETCODE_OK);
    assert(loans.published == 3 && loans.timestamp.sec == 12 && loans.timestamp.nanosec == 34);

    // Typed writes are loaned too, timestamped or not, with the same bytes.
    assert(writer.write_w_timestamp(v, DDS_Time_t{ 56, 78 }) == DDS_RETCODE_OK);
    assert(loans.published == 4 && loans.outstanding == 0 && loans.kind == DDS_WriteKind_ALIVE_WRITE_KIND);
    assert(loans.timestamp.sec == 56 && loans.timestamp.nanosec == 78);
    assert(loans.bytes.size() == w.len && std::memcmp(loans.bytes.data() + 4, expected + 4, w.len - 4) == 0);
    assert(writer.write(v) == DDS_RETCODE_OK);
    assert(loans.published == 5 && loans.timestamp.sec == DDS_TIME_INVALID_SEC);
}

static void retired_builder_loans() {
    DDS_DataWriter_s handle, other_handle;
    auto other_entity = std::make_shared<DDS::DataWriterImpl>(&other_handle);
    FrameDataWriter other(other_entity, ZIDL_XCDR2);
    FrameBuilder builder{};
    for (bool publish : {true, false}) {
        // Each iteration gets a distinct C++ wrapper around the native handle.
        auto entity = std::make_shared<DDS::DataWriterImpl>(&handle);
        FrameDataWriter owner(entity, ZIDL_XCDR2);
        FrameDataWriter::BuilderLoan loan;
        assert(owner.loan_builder(builder, loan) == DDS_RETCODE_OK);
        FrameDataWriter::BuilderLoan moved(std::move(loan));
        DDS::DataWriterImpl::_zidlRetire(entity.get());
        DDS::DataWriterImpl::_zidlRetire(other_entity.get());
        const int returned = stub_write_loans().returned;
        const int published = stub_write_loans().published;
        assert(other.publish_builder(moved) == DDS_RETCODE_PRECONDITION_NOT_MET);
        assert(other.cancel_builder(moved) == DDS_RETCODE_PRECONDITION_NOT_MET);
        assert(moved.active() && stub_write_loans().outstanding == 1);
        assert((publish ? owner.publish_builder(moved) : owner.cancel_builder(moved)) == DDS_RETCODE_ALREADY_DELETED);
        assert(!moved.active() && stub_write_loans().outstanding == 0);
        moved.reset();
        assert(stub_write_loans().returned == returned + 1);
        assert(stub_write_loans().returned_writer == &handle);
        assert(stub_write_loans().published == published);
    }
}

static void typed_entity_objects() {
    DDS_DomainParticipant_s participant_handle;
    auto participant = std::make_shared<DDS::DomainParticipantImpl>(&participant_handle);
    assert(TopicTypeSupport::register_type(participant) == DDS_RETCODE_OK);
    assert(stub_registered_participant() == &participant_handle);
    assert(TopicTypeSupport::register_type(std::shared_ptr<DDS::DomainParticipant>{}) == DDS_RETCODE_BAD_PARAMETER);
    DDS::DomainParticipantImpl::_zidlRetire(participant.get());
    assert(TopicTypeSupport::register_type(participant) == DDS::RETCODE_ALREADY_DELETED);

    DDS_DataWriter_s writer_handle;
    auto entity = std::make_shared<DDS::DataWriterImpl>(&writer_handle);
    std::weak_ptr<DDS::DataWriter> writer_ref = entity;
    auto* writer_object = entity.get();
    Topic value{};
    {
        TopicDataWriter writer(std::move(entity));
        assert(!entity && !writer_ref.expired());
        assert(writer.write(value) == DDS_RETCODE_OK);
        const int published = stub_write_loans().published;
        DDS::DataWriterImpl::_zidlRetire(writer_object);
        assert(writer.write(value) == DDS::RETCODE_ALREADY_DELETED);
        assert(stub_write_loans().published == published);
    }
    assert(writer_ref.expired());
    TopicDataWriter nil_writer(std::shared_ptr<DDS::DataWriter>{});
    assert(nil_writer.write(value) == DDS_RETCODE_BAD_PARAMETER);

    DDS_DataReader_s reader_handle;
    auto reader = DDS::DataReaderImpl::_getOrCreate(&reader_handle);
    std::weak_ptr<DDS::DataReader> reader_ref = reader;
    TopicDataReader::Loan loan;
    TopicDataReader::ViewLoan view;
    typed_result = DDS_RETCODE_OK;
    expected_condition = nullptr;
    expected_handle = DDS_HANDLE_NIL;
    expected_op = 11;
    expected_max = 1;
    const int before = loans;
    {
        TopicDataReader typed(std::move(reader));
        assert(!reader && !reader_ref.expired());
        assert(typed.take_loaned(loan) == DDS_RETCODE_OK && loan.sample().value.id == 123);
        assert(typed.take_view(view) == DDS_RETCODE_OK && view.view().id == 123);
    }
    assert(reader_ref.expired());
    assert(loans == before + 2); // Only the key-hash storage has been returned.
    TopicDataReader::Loan moved(std::move(loan));
    moved.reset();
    view.reset();
    assert(loans == before + 4);
    moved.reset();
    view.reset();
    assert(loans == before + 4);

    auto retired_reader = DDS::DataReaderImpl::_getOrCreate(&reader_handle);
    TopicDataReader typed(retired_reader);
    retire(&reader_handle);
    assert(typed.take_loaned(loan) == DDS::RETCODE_ALREADY_DELETED);
    assert(typed.take_view(view) == DDS::RETCODE_ALREADY_DELETED);
    retired_handles.erase(&reader_handle);
    TopicDataReader nil_reader(std::shared_ptr<DDS::DataReader>{});
    assert(nil_reader.take_loaned(loan) == DDS_RETCODE_BAD_PARAMETER);
}

int main() {
    builder_loans();
    key_value_keeps_the_holders_resource();
    optional_selection();
    selected_frame_bounds();
    DDS_DataReader_s reader_handle;
    auto reader = DDS::DataReaderImpl::_getOrCreate(&reader_handle);
    assert(reader == reader->get_reader());
    DDS_Condition_s roots[4];
    DDS_ReadCondition_s read_handle{&roots[0]}, query_read_handle{&roots[1]};
    // Distinct pointers ensure adaptation must call the ABI upcast helper.
    DDS_QueryCondition_s query_handle{&query_read_handle};
    DDS_GuardCondition_s guard_handle{&roots[2]};
    DDS_StatusCondition_s status_handle{&roots[3]};
    auto read = DDS::ReadConditionImpl::_getOrCreate(&read_handle);
    auto query = DDS::QueryConditionImpl::_getOrCreate(&query_handle);
    auto guard = DDS::GuardConditionImpl::_getOrCreate(&guard_handle);
    auto status = DDS::StatusConditionImpl::_getOrCreate(&status_handle);
    know({&roots[0], &read_handle, nullptr, nullptr, nullptr});
    know({&roots[1], &query_read_handle, &query_handle, nullptr, nullptr});
    know({&roots[2], nullptr, nullptr, &guard_handle, nullptr});
    know({&roots[3], nullptr, nullptr, nullptr, &status_handle});

    DDS_OctetSeqSeq payloads{};
    DDS_OctetSeq hashes{};
    DDS_SampleInfoSeq infos{};
    expected_payloads = &payloads;
    expected_hashes = &hashes;
    expected_infos = &infos;
    auto exercise = [&](std::shared_ptr<DDS::ReadCondition> condition, DDS_ReadCondition handle) {
        expected_condition = handle;
        assert(reader->take_raw(payloads, hashes, infos, 42, condition, 1, 2, 4, 8) == 11);
        assert(reader->read_raw(payloads, hashes, infos, 42, condition, 1, 2, 4, 8) == 12);
        assert(reader->take_next_instance_raw(payloads, hashes, infos, 42, condition, 1, 2, 4, 8) == 13);
        assert(reader->read_next_instance_raw(payloads, hashes, infos, 42, condition, 1, 2, 4, 8) == 14);
    };
    exercise(read, &read_handle);
    exercise(query, &query_read_handle); // implicit shared_ptr upcast
    exercise(nullptr, nullptr);
    assert(calls == 12);

    // Exercise freshly generated typed methods, not just the raw bridge.
    typed_mode = true;
    TopicDataReader typed(&reader_handle);
    Topic values[8];
    DDS_SampleInfo sample_infos[8];
    auto exercise_typed = [&](auto condition, DDS_ReadCondition handle) {
        expected_condition = handle;
        const int expected_result = typed_result == DDS_RETCODE_OK ? 1 : -1;
        expected_handle = DDS_HANDLE_NIL;
        expected_op = 11;
        assert(typed.take_w_condition(condition, values, sample_infos, 8) == expected_result);
        expected_op = 12;
        assert(typed.read_w_condition(condition, values, sample_infos, 8) == expected_result);
        expected_handle = 42;
        expected_op = 13;
        assert(typed.take_next_instance_w_condition(condition, 42, values, sample_infos, 8) == expected_result);
        expected_op = 14;
        assert(typed.read_next_instance_w_condition(condition, 42, values, sample_infos, 8) == expected_result);
        if (typed_result == DDS_RETCODE_OK) assert(values[0].id == 123 && sample_infos[0].valid_data);
    };
    exercise_typed(read, &read_handle);
    exercise_typed(query, &query_read_handle); // upcast at the typed entry points
    exercise_typed(nullptr, nullptr);
    assert(calls == 24 && loans == 12);
    typed_result = DDS_RETCODE_BAD_PARAMETER;
    exercise_typed(query, &query_read_handle);
    assert(calls == 28 && loans == 12); // no return-loan call after an ABI error
    TopicDataReader nil(nullptr);
    assert(nil.take_w_condition(query, values, sample_infos, 8) == -1);
    assert(nil.read_w_condition(query, values, sample_infos, 8) == -1);
    assert(nil.take_next_instance_w_condition(query, 42, values, sample_infos, 8) == -1);
    assert(nil.read_next_instance_w_condition(query, 42, values, sample_infos, 8) == -1);
    assert(calls == 28);

    // A sample without valid data may carry its key hash alone, with no
    // serialized key (DDSI-RTPS 2.5 9.6.4.3): it decodes nothing.
    typed_result = DDS_RETCODE_OK;
    sample_payload._length = 0;
    sample_info.valid_data = false;
    values[0].id = 77;
    expected_handle = DDS_HANDLE_NIL;
    expected_op = 11;
    assert(typed.take_w_condition(query, values, sample_infos, 8) == 1);
    assert(values[0].id == 0 && !sample_infos[0].valid_data); // a batch element's default value
    assert(calls == 29 && loans == 13);
    sample_payload._length = 8;
    sample_info.valid_data = true;

    // take_view (--generate-views): a view of a sample on loan, which the
    // ViewLoan returns once, on reset or destruction. The key hashes are
    // released at once, a loan return of their own.
    {
        expected_condition = nullptr;
        expected_handle = DDS_HANDLE_NIL;
        expected_op = 11;
        expected_max = 1;
        TopicDataReader::ViewLoan loan;
        assert(!loan.active());
        assert(typed.take_view(loan) == DDS_RETCODE_OK);
        assert(loan.active() && loan.view().id == 123 && loan.info().valid_data);
        assert(calls == 30 && loans == 14);
        TopicDataReader::ViewLoan moved = std::move(loan);
        assert(!loan.active() && moved.active() && moved.view().id == 123);
        moved.reset();
        assert(!moved.active() && loans == 15);
        moved.reset();
        assert(loans == 15);
        // Without valid data: an empty view, still on loan.
        sample_info.valid_data = false;
        assert(typed.take_view(moved) == DDS_RETCODE_OK && moved.active() && moved.view().id == 0);
        assert(calls == 31 && loans == 16);
        sample_info.valid_data = true;
        // Taking into a ViewLoan that holds one returns it first.
        assert(typed.take_view(moved) == DDS_RETCODE_OK && moved.view().id == 123);
        assert(calls == 32 && loans == 18);
        // A view that does not decode: the sample is returned failed, and
        // the ViewLoan holds nothing.
        allow_failed = true;
        sample_payload._length = 5;
        assert(typed.take_view(moved) != DDS_RETCODE_OK && !moved.active());
        assert(calls == 33 && loans == 20 && failed_loans == 1);
        sample_payload._length = 8;
        allow_failed = false;
        expected_max = 8;
    }
    typed_result = DDS_RETCODE_BAD_PARAMETER;
    assert(DDS::DataReaderImpl::_getOrCreate(&reader_handle) == reader);

    // Passing a condition must not replace the shared family-cache entry.
    auto check_identity = [](auto object, DDS_Condition handle) {
        auto roundtrip = DDS::ConditionImpl::_getOrCreate(handle);
        assert(roundtrip == object);
        assert(!roundtrip.owner_before(object) && !object.owner_before(roundtrip));
    };
    check_identity(read, &roots[0]);
    check_identity(query, &roots[1]);
    check_identity(guard, &roots[2]);
    check_identity(status, &roots[3]);

    // A member's lookup counts only the entries it created: after the root
    // wrapped a handle generically, the member constructs its own wrapper,
    // which then replaces the generic one in the shared cache.
    DDS_Condition_s late_root;
    DDS_ReadCondition_s late_handle{&late_root};
    auto generic = DDS::ConditionImpl::_getOrCreate(&late_root);
    auto late = DDS::ReadConditionImpl::_getOrCreate(&late_handle);
    assert(late && late != generic);
    assert(DDS::ReadConditionImpl::_getOrCreate(&late_handle) == late);
    assert(DDS::ConditionImpl::_getOrCreate(&late_root) == late);
    // The same through ReadCondition, a virtual base of QueryCondition.
    assert(DDS::QueryConditionImpl::_getOrCreate(&query_handle) == query);
    assert(DDS::ConditionImpl::_getOrCreate(&roots[1]) == query);

    // A user implementation has no native ABI handle: it reaches the C ABI as
    // a nil entity, exactly like an empty pointer, and the call reports the
    // C ABI's error.
    auto foreign = std::make_shared<DDS::ReadCondition>();
    exercise_typed(foreign, nullptr);
    assert(calls == 37 && loans == 20);

    // A root-typed lookup boxes the member a handle really is. A destroyed
    // ReadCondition's still-live wrapper is not returned for the
    // GuardCondition that now has its address, even unreported.
    DDS_Condition_s reused_root;
    DDS_ReadCondition_s old_read{&reused_root};
    know({&reused_root, &old_read, nullptr, nullptr, nullptr});
    auto old = DDS::ConditionImpl::_getOrCreate(&reused_root);
    assert(old == DDS::ReadConditionImpl::_getOrCreate(&old_read));
    forget(&reused_root);
    DDS_GuardCondition_s new_guard{&reused_root};
    know({&reused_root, nullptr, nullptr, &new_guard, nullptr});
    auto now = DDS::ConditionImpl::_getOrCreate(&reused_root);
    assert(now && now != old);
    assert(now == DDS::GuardConditionImpl::_getOrCreate(&new_guard));

    // Once the provider reports a handle retired, its wrapper is retired: it
    // no longer reaches the provider, returns @retired_result's value, hands
    // out no handle, and the address gets a new wrapper.
    DDS_DataReader_s doomed_handle;
    auto doomed = DDS::DataReaderImpl::_getOrCreate(&doomed_handle);
    assert(doomed->enable() == DDS_RETCODE_OK && enables == 1);
    auto listener = std::make_shared<ReaderListener>();
    auto bridge = DDS::ReaderListenerBase::c_listener(listener);
    bridge.on_reader(&doomed_handle, bridge.listener_data);
    assert(listener->calls == 1);
#if defined(__cpp_exceptions)
    // A throwing listener is reported and its bridge returns normally:
    // nothing unwinds into the provider.
    listener->fail = true;
    bridge.on_reader(&doomed_handle, bridge.listener_data);
    assert(listener->calls == 2 && listener_failures[1] == 1 && listener_failures[2] == 0);
    listener->fail = false;
    listener->calls = 1;
#endif
    retire(&doomed_handle);
    assert(doomed->_zidl_is_retired());
    assert(doomed->enable() == 9 && enables == 1);
    assert(doomed->native_handle() == nullptr);
    // An admitted callback may arrive here while native storage is pinned.
    assert(!DDS::DataReaderImpl::_getOrCreate(&doomed_handle));
    bridge.on_reader(&doomed_handle, bridge.listener_data);
    // A retired handle's late callback is skipped, not a failure.
    assert(listener->calls == 1 && listener_failures[2] == 0);
    bridge.release_listener_data(bridge.listener_data);
    retired_handles.erase(&doomed_handle); // a new native allocation at this address
    auto reborn = DDS::DataReaderImpl::_getOrCreate(&doomed_handle);
    assert(reborn && reborn != doomed && !reborn->_zidl_is_retired());
    // A handle can have a live wrapper per class it was boxed as: here a
    // QueryCondition boxed as a ReadCondition, then through the root (which
    // boxes it as a QueryCondition). Both stay identity-stable, and retiring
    // the handle retires both.
    DDS_Condition_s q_root;
    DDS_ReadCondition_s q_read{&q_root};
    DDS_QueryCondition_s q_query{&q_read};
    know({&q_root, &q_read, &q_query, nullptr, nullptr});
    auto as_read = DDS::ReadConditionImpl::_getOrCreate(&q_read);
    auto as_query = DDS::QueryConditionImpl::_getOrCreate(&q_query);
    assert(DDS::ConditionImpl::_getOrCreate(&q_root) == as_query);
    assert(DDS::ReadConditionImpl::_getOrCreate(&q_read) == as_read);
    retire(&q_root);
    assert(as_read->_zidl_is_retired() && as_query->_zidl_is_retired());
    assert(!DDS::ConditionImpl::_getOrCreate(&q_root));
    assert(!DDS::ReadConditionImpl::_getOrCreate(&q_read));
    assert(!DDS::QueryConditionImpl::_getOrCreate(&q_query));

    // The same for a member of a family, whose cache is keyed by the root's
    // handle.
    retire(&roots[2]);
    assert(guard->_zidl_is_retired());
    assert(!DDS::GuardConditionImpl::_getOrCreate(&guard_handle));
    retired_handles.erase(&roots[2]);
    auto guard2 = DDS::GuardConditionImpl::_getOrCreate(&guard_handle);
    assert(guard2 && guard2 != guard);
    assert(!read->_zidl_is_retired());
    typed_entity_objects();
    retired_builder_loans();
}
