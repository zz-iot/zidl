# zidl — Feature Inventory

What each backend currently generates. Per-backend type mapping tables, limitations, and
test coverage. See the individual backend reference documents for generated function
signatures and options.

---

## Shared Baseline (all backends)

The six backends share these capabilities. Supported shapes and generated
names vary by language. See the [testing guide](testing.md) for verification.

| Feature | Status |
|---|---|
| `struct` declarations (including inheritance) | Implemented |
| `enum` declarations | Implemented |
| `union` declarations | Implemented |
| `typedef` / type alias | Implemented |
| `const` declarations | Implemented |
| `bitmask` declarations | Implemented |
| `bitset` declarations | Implemented |
| `sequence<T>` (unbounded) | Implemented |
| `sequence<T, N>` (bounded) | Implemented |
| `T[N]` fixed-size arrays | Implemented |
| `string` (unbounded and bounded) | Implemented |
| `map<K, V>` | Value codecs implemented. C interface and callback adapters reject maps. |
| `@key` → `serializeKey` | Implemented |
| `@key` → `deserializeKey` | Implemented |
| `@key` → `computeKeyHash` (RTPS PLAIN_CDR2 + MD5 rule) | Implemented |
| `@optional` members | C presence mask (up to 64), C++ `std::optional<T>`, Zig `?T`, nullable Java and Python fields, Rust `Option<T>` |
| `@default(value)` | Supported on optional and non-optional fields. C provides `Foo_default` and `Foo_apply_defaults`. |
| CDR `@final` (no framing) | Implemented |
| CDR `@appendable` | XCDR1 plain, XCDR2 DHEADER |
| CDR `@mutable` (XCDR2 EMHEADER) | Implemented in all backends |
| Mutable XCDR1 | PL_CDR parameter lists in the Zig, C and C++ backends; Java, Python and Rust reject it. Zig `--zig-pl-cdr` supplies separate discovery helpers. |
| Selective decoding | [Field masks and fallback](implementation_status.md#selective-decoding) for final and appendable topics |
| `--generate-interfaces` | Language-specific bindings with [adapter limitations](roadmap.md) |
| `--plugin <name>` | External companion file generators, including [zzdds](plugins.md#zzdds-migration) |
| `--zig-generate-c-api` bare `sequence<EntityInterface>` operation params (Zig backend) | Boxes each result element to the C ABI's single-opaque-pointer sequence layout (previously reused the native `{ptr,vtable}` fat-pointer layout directly as the exported function's parameter type — a binary layout corruption for any binding calling `Subscriber.get_datareaders`/`WaitSet.wait`/`get_conditions` through the real C ABI) |
| `--zig-generate-c-api` C-ABI export functions (Zig backend) | Implemented — trivial forwarders from `DDS_*` C symbols to vtable |
| `--split-files` | Implemented with backend-specific layouts |
| `deinit(alloc)` on types with sequence fields (Zig) | Implemented |
| `clone(alloc)` deep copy on types with sequence fields (Zig) | Implemented |

See [TypeObjects and TypeInformation](#typeobjects-and-typeinformation) for
metadata availability.

---

## Zig Backend (`-b zig`)

**Reference**: [`backend_zig.md`](backend_zig.md)  
**Output**: `.zig` source  
**Runtime**: `zidl-cdr` and `zidl-bindings` (included in this repo)

### IDL → Zig type mapping

| IDL type | Zig type |
|---|---|
| `boolean` | `bool` |
| `octet` | `u8` |
| `char` | `u8` |
| `wchar` | `u16` |
| `short` / `int16` | `i16` |
| `unsigned short` / `uint16` | `u16` |
| `long` / `int32` | `i32` |
| `unsigned long` / `uint32` | `u32` |
| `long long` / `int64` | `i64` |
| `unsigned long long` / `uint64` | `u64` |
| `float` | `f32` |
| `double` | `f64` |
| `long double` | `f128` |
| `fixed<D,S>` | `f64` |
| `string` (unbounded) | `[]const u8` |
| `string<N>` (bounded) | `zidl_cdr.BoundedArray(u8, N)` |
| `wstring` (unbounded) | `[]const u16` (UTF-16, including named constants) |
| `wstring<N>` (bounded) | `zidl_cdr.BoundedArray(u16, N)` |
| `sequence<T>` | `extern struct { _maximum: u32, _length: u32, _buffer: ?[*]T, _release: bool }` (C PSM layout; named typedef if via `typedef sequence<T>`) |
| `sequence<T, N>` | `zidl_cdr.BoundedArray(T, N)` |
| `T[N]` | `[N]T` |
| `map<K,V>` (non-string key) | `std.AutoArrayHashMapUnmanaged(K, V)` |
| `map<string,V>` | `std.StringArrayHashMapUnmanaged(V)` |
| `@optional T` | `?T` |
| `enum` | `enum(u32)` by default, sized by `@bit_bound` |
| `bitmask` | Unsigned integer alias with named bit constants |
| `bitset` | `packed struct { ... }` with zero-initialized unnamed padding |
| `struct` | `pub const Foo = extern struct { ... }` when all fields are C-compatible; `struct` otherwise |
| `union` | `struct` containing discriminant `_d` and union `_u` |
| IDL module | Zig namespace (`pub const Foo = struct { ... }`) |

### Known limitations

| Feature | Status |
|---|---|
| PL_CDR (RTPS ParameterList) | Only via `--zig-pl-cdr` flag; distinct from the default XCDR2 EMHEADER path |
| TypeObject constants | Emitted for structs only; other types are in `type_objects` as dependencies |

---

## C Backend (`-b c`)

**Reference**: [`backend_c.md`](backend_c.md)  
**Output** uses a `.h` header and `_cdr.c` source with the `zidl-cdr` runtime.

### IDL → C type mapping

| IDL type | C type |
|---|---|
| `boolean` | `uint8_t` (0/1) |
| `octet` | `uint8_t` |
| `char` | `char` |
| `wchar` | `uint16_t` |
| `short` / `int16` | `int16_t` |
| `unsigned short` / `uint16` | `uint16_t` |
| `long` / `int32` | `int32_t` |
| `unsigned long` / `uint32` | `uint32_t` |
| `long long` / `int64` | `int64_t` |
| `unsigned long long` / `uint64` | `uint64_t` |
| `float` | `float` |
| `double` | `double` |
| `long double` | `ZidlFloat128` |
| `fixed<D,S>` | `double` |
| `string` (unbounded) | `char *` |
| `string<N>` (bounded) | `char[N+1]` |
| `wstring` (unbounded) | `uint16_t *` |
| `wstring<N>` (bounded) | `uint16_t[N+1]` |
| `sequence<T>` | `uint32_t _maximum`, `uint32_t _length`, `T *_buffer`, `bool _release` |
| `T[N]` | `T name[N]` |
| `map<K,V>` | Typed `{ K key; V value; }` entry array + CDR codecs (standalone types; interface/wrapper adapters rejected) |
| `@optional T` | Supported — `uint64_t _present` bitmask; `_has_`/`_set_` macros |
| `enum` | `typedef enum { ... } Foo;` with wire width determined by `@bit_bound` |
| `bitmask` | `typedef uint8/16/32/64_t Foo;` (storage sized by `@bit_bound`) |
| `bitset` | Struct with C bit-fields |
| `struct` | `typedef struct Foo_s { ... } Foo;` |
| `union` | `typedef struct Foo_s { ... } Foo;` (discriminant and data union) |
| IDL module | C name prefix (e.g. `Ns_Foo`) |

### Known limitations

| Feature | Status |
|---|---|
| `map<K,V>` | Supported in standalone C types and CDR codecs; interface/callback adapters remain explicitly rejected |
| `@optional`: more than 64 members per struct | Returns `error.TooManyOptionalMembers` at codegen time |
| `@optional`: `_set_` macro omitted for array-backed members | Use direct field assignment + manual `_present` bit update |
| User-supplied allocator for strings/sequences | Implemented (`ZidlAllocator` + `zidl_cdr_set_allocator`); process-wide only, no per-type / per-reader / per-call override |
| `--generate-interfaces`: full DDS object/resource adaptation | Opaque handle typedefs + free function declarations are generated; richer DDS object binding semantics remain runtime-specific future work |

---

## C++ Backend (`-b cpp`)

**Reference**: [`backend_cpp.md`](backend_cpp.md)  
**Output**: `.hpp` + `_cdr.cpp` (`_impl.cpp` when `--generate-interfaces` is enabled)  
**Runtime**: `zidl-cdr` (included in this repo)  
C++11 is the baseline. Optional fields, views, `--cpp-generate-impl` and PMR containers require C++17.

### IDL → C++ type mapping

| IDL type | C++ type |
|---|---|
| `boolean` | `bool` |
| `octet` | `uint8_t` |
| `char` | `char` |
| `wchar` | `wchar_t` |
| `short` / `int16` | `int16_t` |
| `unsigned short` / `uint16` | `uint16_t` |
| `long` / `int32` | `int32_t` |
| `unsigned long` / `uint32` | `uint32_t` |
| `long long` / `int64` | `int64_t` |
| `unsigned long long` / `uint64` | `uint64_t` |
| `float` | `float` |
| `double` | `double` |
| `long double` | `ZidlFloat128` |
| `fixed<D,S>` | `double` |
| `string` (unbounded) | `std::string` |
| `string<N>` (bounded) | `std::string` (bound enforced at CDR serialize time) |
| `wstring` | `std::wstring` |
| `sequence<T>` | `std::vector<T>` |
| `T[N]` | `std::array<T, N>` |
| `map<K,V>` | `std::map<K, V>` |
| `@optional T` | `std::optional<T>` |
| `enum` | Scoped enum with unsigned storage sized by `@bit_bound` |
| `bitmask` | Unsigned integer alias with `constexpr` bit constants |
| `bitset` | `struct Foo` with C++ bit-fields |
| `struct` | `struct Foo` (with `: public Base` for inheritance) |
| `union` | `class Foo` with `_d()` accessor + anonymous union |
| IDL module | C++ namespace |

### Known limitations

| Feature | Status |
|---|---|
| Container allocators | `--cpp-pmr-containers` (opt-in) emits `std::pmr::string` / `std::pmr::vector` / `std::pmr::wstring` / `std::pmr::map` routed through `zidl::setCppAllocator`'s process-wide default resource; without the flag, default STL allocators. Per-container allocator template parameters are not supported. |
| `@verbatim` annotations | Parsed and stored in IR but not yet injected into generated output |
| Interface adapters | Supported structs, sequence typedefs and input callbacks have adapters. See [remaining stubs](roadmap.md#c-backend-1). |

---

## Java Backend (`-b java`)

**Reference**: [`backend_java.md`](backend_java.md)  
**Output** uses a wrapper class per input or separate files with `--split-files`.
Generated codecs depend on the `zidl-cdr-java` runtime JAR.

### IDL → Java type mapping

| IDL type | Java type |
|---|---|
| `boolean` | `boolean` |
| `octet` | `byte` |
| `char` | `char` |
| `wchar` | `char` |
| `short` / `int16` | `short` |
| `unsigned short` / `uint16` | `short` |
| `long` / `int32` | `int` |
| `unsigned long` / `uint32` | `int` |
| `long long` / `int64` | `long` |
| `unsigned long long` / `uint64` | `long` |
| `float` | `float` |
| `double` | `double` |
| `long double` | `io.zidl.cdr.Float128` |
| `fixed<D,S>` | `double` |
| `string` / `wstring` | `String` |
| `sequence<T>` | `java.util.List<T>` backed by `ArrayList` |
| `T[N]` | `T[]` |
| `map<K,V>` | `java.util.Map<K, V>` |
| `@optional T` | nullable field (`T` with `null` default) |
| `enum` | Java `enum` with `getValue()` and `valueOf(int)` |
| `bitmask` | Integer values with constants in a final class |
| `bitset` | `class` with integer storage field |
| `struct` | Class with private fields and public accessors |
| `union` | Java `class` with discriminant field + typed case accessors |
| IDL module | Nested class in ordinary output. Split output flattens module types into the selected package. |

### Known limitations

| Feature | Status |
|---|---|
| [Generated names](backend_java.md#generated-names) | The generator rejects field collisions and nested types that reuse an enclosing name. |
| `any` / `object` / `value_base` member access | Emits `// TODO: any/object` |

---

## Python Backend (`-b python`)

Python 3.10+ dataclasses use the pure Python `zidl_cdr` runtime. Interface
generation adds an `abi3` C extension. See [Python implementation notes](implementation_status.md#srcbackendpythonzig).

## Rust Backend (`-b rust`)

Generated owned values use the pure Rust `zidl-cdr` crate. Interface generation
adds C ABI bindings and safe wrappers. See [Rust implementation notes](implementation_status.md#srcbackendrustzig).

## Key Serialization (all backends)

Names vary by language. For keyed topics, distinguish the key-only wire
representation from the canonical key holder used for hashing.

| Operation | Purpose |
|---|---|
| `serializeKey` | Writes a key-only payload in the selected wire encoding |
| `deserializeKey` | Reads a key-only payload. Use projection to extract keys from a full sample. |
| `computeKeyHash` | Serializes the canonical key holder as big-endian PLAIN_CDR2. If the maximum size exceeds 16 bytes, use MD5 even for short values. Otherwise zero-pad to 16 bytes. |

---

## TypeObjects and TypeInformation

`src/xtypes/root.zig` computes minimal and complete XTypes 1.3 TypeObjects for structs,
unions, enums, bitmasks, bitsets and aliases, recursive types included. A type XTypes 1.3
cannot describe gets none, and the CLI warns. For eligible structs, each backend emits TypeInformation
(the PID_TYPE_INFORMATION value) and a table of TypeObjects including dependencies.
See [plugin metadata flags](plugins.md) for exclusions. Zig structs also carry their minimal `type_object`, `equivalence_hash` (the
on-wire EquivalenceHash) and `type_identifier` (a SHA-256 fingerprint for out-of-band
tooling, not transmitted). Names per backend and the encoding are in
[`xtypes_typeobject.md`](xtypes_typeobject.md).
