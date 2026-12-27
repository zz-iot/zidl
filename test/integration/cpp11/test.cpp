// Generated C++ and the runtime header under the oldest supported standard.
// build.zig compiles this with -std=c++11 -pedantic-errors.
#if __cplusplus != 201103L
#error "this test must be compiled as C++11"
#endif

#ifdef SPLIT
#include "types_all.hpp"
#else
#include "types.hpp"
#endif
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <type_traits>

#define CHECK(condition)                                              \
  do {                                                                \
    if (!(condition)) {                                               \
      std::fprintf(stderr, "line %d: %s\n", __LINE__, #condition);    \
      std::exit(1);                                                   \
    }                                                                 \
  } while (0)

static constexpr ZidlFloat128 zero{};
static constexpr ZidlFloat128 third{{0x3F, 0xFD, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55,
                                     0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55}};
static_assert(zero == ZidlFloat128{}, "constexpr equality");
static_assert(third != zero, "constexpr inequality");
#ifndef SPLIT  // split output has no constants
static_assert(CXX11::THIRD == third, "constexpr constant");
#endif

static void float128_equality() {
  for (int bit = 0; bit < 128; ++bit) {
    ZidlFloat128 changed = third;
    changed.bytes[bit / 8] ^= static_cast<uint8_t>(1u << (bit % 8));
    CHECK(changed != third && !(changed == third));
  }
}

// Passing the arrays by pointer needs their out-of-class definitions.
static size_t nonzero(const std::uint8_t *bytes, size_t len) {
  size_t count = 0;
  for (size_t i = 0; i < len; ++i) count += bytes[i] != 0;
  return count;
}

static CXX11::Record sample() {
  CXX11::Record value{};
  ZidlFloat128 one_and_half;
  CHECK(!zidl_cdr_f128_from_f64(1.5, &one_and_half));
  CHECK(value.wide == one_and_half);
  value.id = 7;
  value.wide = third;
  value.grid[1] = third;
  value.wides.assign(2, third);
  value.text = "text";
  value.wtext = L"wide";
  value.items.resize(2);
  value.items[0].id = 8;
  value.items[1].id = 9;
  value.names[3] = "three";
  value.picked._d(CXX11::Color::GREEN);
  value.picked.wide(third);
  value.shade = CXX11::Color::GREEN;
  value.mask = CXX11::Flags_WRITE;
  value.more._d(1);
  value.more.real(third);
  value.packed.low = 5;
  value.packed.high = 17;
  return value;
}

static void round_trip(int version, int order) {
  const CXX11::Record value = sample();
  uint8_t bytes[2048];
  ZidlCdrWriter w;
  zidl_cdr_writer_init_fixed(&w, bytes, sizeof bytes, version);
  zidl_cdr_writer_set_byte_order(&w, order);
  CHECK(!zidl_cdr_write_encap(&w) && !CXX11_Record_serialize(&w, &value));

  CXX11::Record out{};
  ZidlCdrReader r;
  CHECK(!zidl_cdr_reader_init(&r, bytes, w.len) && !CXX11_Record_deserialize(&r, &out));
  CHECK(out.id == 7 && out.wide == third);
  CHECK(out.grid[0] == zero && out.grid[1] == third);
  CHECK(out.wides == value.wides);
  CHECK(out.text == value.text && out.wtext == value.wtext);
  CHECK(out.items.size() == 2 && out.items[0].id == 8 && out.items[1].id == 9);
  CHECK(out.names == value.names);
  CHECK(out.picked._d() == CXX11::Color::GREEN && out.picked.wide() == third);
  CHECK(out.more._d() == 1 && out.more.real() == third);
  CHECK(out.shade == value.shade && out.mask == value.mask);
  CHECK(out.packed.low == 5 && out.packed.high == 17);

  uint8_t hash[16], decoded_hash[16];
  CHECK(!CXX11_Record_compute_key_hash(&value, hash));
  CHECK(!CXX11_Record_compute_key_hash_from_cdr(bytes, w.len, decoded_hash));
  CHECK(!std::memcmp(hash, decoded_hash, sizeof hash));
}

static void mutable_union(int order) {
  CXX11::Patch value;
  value._d(1);
  value.value(third);
  uint8_t bytes[128];
  ZidlCdrWriter w;
  zidl_cdr_writer_init_fixed(&w, bytes, sizeof bytes, ZIDL_XCDR2);
  zidl_cdr_writer_set_byte_order(&w, order);
  CHECK(!zidl_cdr_write_encap(&w) && !CXX11_Patch_serialize(&w, &value));
  CXX11::Patch out;
  ZidlCdrReader r;
  CHECK(!zidl_cdr_reader_init(&r, bytes, w.len) && !CXX11_Patch_deserialize(&r, &out));
  CHECK(out._d() == 1 && out.value() == third);
}

static void external_members(int version) {
  CXX11::Base inner;
  inner.id = 3;
  CXX11::Tree leaf;
  leaf.v = 2;
  leaf.kids = std::vector<CXX11::Tree>();
  leaf.root = inner;
  CXX11::Tree tree;
  tree.v = 1;
  tree.kids = std::vector<CXX11::Tree>(1, leaf);
  tree.root = inner;
  CXX11::Fork value;
  value._d(1);
  value.grown(tree);

  uint8_t bytes[512];
  ZidlCdrWriter w;
  zidl_cdr_writer_init_fixed(&w, bytes, sizeof bytes, version);
  CHECK(!zidl_cdr_write_encap(&w) && !CXX11_Fork_serialize(&w, &value));
  CXX11::Fork out;
  ZidlCdrReader r;
  CHECK(!zidl_cdr_reader_init(&r, bytes, w.len) && !CXX11_Fork_deserialize(&r, &out));
  CHECK(out._d() == 1 && out.grown()->v == 1 && out.grown()->kids->size() == 1);
  CHECK((*out.grown()->kids)[0].v == 2 && (*out.grown()->kids)[0].root->id == 3);
  // Copies are deep.
  const CXX11::Fork copy = out;
  CHECK(copy.grown().get() != out.grown().get() && copy.grown()->kids.get() != out.grown()->kids.get());
}

int main() {
  float128_equality();
  CHECK(nonzero(CXX11::Record::_xtypes::type_information, sizeof CXX11::Record::_xtypes::type_information));
  CHECK(nonzero(CXX11::Record::_xtypes::type_objects, sizeof CXX11::Record::_xtypes::type_objects));
  for (int version = ZIDL_XCDR1; version <= ZIDL_XCDR2; ++version)
    for (int order = ZIDL_CDR_LE; order <= ZIDL_CDR_BE; ++order) round_trip(version, order);
  for (int order = ZIDL_CDR_LE; order <= ZIDL_CDR_BE; ++order) mutable_union(order);
  for (int version = ZIDL_XCDR1; version <= ZIDL_XCDR2; ++version) external_members(version);
}
