# zidl — Feature Inventory

What each backend currently generates. Per-backend type mapping tables, limitations, and
test coverage. See the individual backend reference documents for generated function
signatures and options.

---

## Shared Baseline (all backends)

All four backends generate the same core set of outputs for every IDL input:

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
| `map<K, V>` | C: not supported (error); C++/Java/Zig: implemented |
| `@key` → `serializeKey` | Implemented |
| `@key` → `deserializeKey` | Implemented |
| `@key` → `computeKeyHash` (RTPS PLAIN_CDR2 + MD5 rule) | Implemented |
| `@optional` members | C: `uint64_t _present` bitmask + `_has_`/`_set_` macros (max 64 per struct); C++: `std::optional<T>`; Zig: `?T`; Java: nullable field |
| `@default(value)` on members | C++/Zig/Java: inline field initializer (optional and non-optional); C: `apply_defaults()` function for `@optional` members only — `@default` on non-optional C members is rejected at codegen time |
| CDR `@final` (no framing) | Implemented |
| CDR `@appendable` (DHEADER) | Implemented |
| CDR `@mutable` (XCDR2 EMHEADER) | Implemented in all backends |
| CDR `@mutable` (PL_CDR / RTPS ParameterList) | Zig only, via `--zig-pl-cdr` flag; `.lenient`/`.strict` decode; `@pl_retain_unknown` for lossless round trip |
| `--generate-interfaces` DCPS binding layer | Zig/C/Java: implemented; C++ abstract classes plus primitive/string C ABI adapters implemented, complex adapters remain TODO stubs |
| `--generate-zzdds-wrappers` | Opt-in typed zzdds TypeSupport/DataWriter/DataReader wrappers for non-mutable topic structs (keyed or keyless) in Zig, C, C++, and Java — keyless structs get trivial constant-zero-hash key-function bodies so a `TypeSupport` registration call is uniform either way |
| `--zig-generate-c-api` bare `sequence<EntityInterface>` operation params (Zig backend) | Boxes each result element to the C ABI's single-opaque-pointer sequence layout (previously reused the native `{ptr,vtable}` fat-pointer layout directly as the exported function's parameter type — a binary layout corruption for any binding calling `Subscriber.get_datareaders`/`WaitSet.wait`/`get_conditions` through the real C ABI) |
| `getFieldFromCdr`/`get_field_from_cdr` (all `--generate-zzdds-wrappers` backends) | Per-topic-struct field extraction from a raw CDR payload, wired into `TypeSupport.get_field` at registration — lets a `DataReader` created against a `ContentFilteredTopic` filter automatically at the reader layer, with no app-side re-checking. Full deserialize (any simple-typed member, not just `@key` ones), not a selective parse. Bare named `sequence<T>` operation params (`StringSeq`, `InstanceHandleSeq`, …) also get real JNI marshaling in the Java backend (previously stubbed to `UnsupportedOperationException`) |
| `--zig-generate-c-api` C-ABI export functions (Zig backend) | Implemented — trivial forwarders from `DDS_*` C symbols to vtable |
| `--split-files` (one file per type) | Implemented |
| `deinit(alloc)` on types with sequence fields (Zig) | Implemented |
| `clone(alloc)` deep copy on types with sequence fields (Zig) | Implemented |

**TypeObjects and TypeInformation** (all backends): each struct XTypes 1.3 can describe
gets its TypeInformation and TypeObject table as constants (outside Zig, with the type
support). See
[TypeObjects](#typeobjects-and-typeinformation) below.

---

## Zig Backend (`-b zig`)

**Reference**: [`backend_zig.md`](backend_zig.md)  
**Output**: `.zig` source  
**Runtime**: `zidl-cdr` and `zidl-bindings` (included in this repo)
**Tests**: 132 codegen + 11 integration + 61 runtime + 30 PL_CDR (codegen + native codec + compile-and-run) + 10 interop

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
| `wstring` (unbounded) | `[]const u16` (`u16` literals unsupported — emits comment) |
| `wstring<N>` (bounded) | `zidl_cdr.BoundedArray(u16, N)` |
| `sequence<T>` | `extern struct { _maximum: u32, _length: u32, _buffer: ?[*]T, _release: bool }` (C PSM layout; named typedef if via `typedef sequence<T>`) |
| `sequence<T, N>` | `zidl_cdr.BoundedArray(T, N)` |
| `T[N]` | `[N]T` |
| `map<K,V>` (non-string key) | `std.AutoArrayHashMapUnmanaged(K, V)` |
| `map<string,V>` | `std.StringArrayHashMapUnmanaged(V)` |
| `@optional T` | `?T` |
| `enum` | `enum(u32) { ... }` |
| `bitmask` | `packed struct(UNN) { ... }` |
| `bitset` | `packed struct(UNN) { ... }` |
| `struct` | `pub const Foo = extern struct { ... }` when all fields are C-compatible; `struct` otherwise |
| `union` | `pub const Foo = union(enum) { ... }` |
| IDL module | Zig namespace (`pub const Foo = struct { ... }`) |

### Known limitations

| Feature | Status |
|---|---|
| `wstring` constants | Emits comment — `[]const u16` literals not supported in Zig |
| PL_CDR (RTPS ParameterList) | Only via `--zig-pl-cdr` flag; distinct from the default XCDR2 EMHEADER path |
| TypeObject constants | Emitted for structs only; other types are in `type_objects` as dependencies |
| Union discriminant `wstring` / `fixed_pt` type | Emits TODO comment |

---

## C Backend (`-b c`)

**Reference**: [`backend_c.md`](backend_c.md)  
**Output**: `.h` (declarations) + `.c` (CDR serialize/deserialize)  
**Runtime**: `zidl-cdr` (included in this repo)  
**Tests**: 87 codegen + C integration suite + 44 cross-validation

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
| `sequence<T>` | `typedef struct { T *data; uint32_t size; uint32_t maximum; } FooSeq;` |
| `T[N]` | `T name[N]` |
| `map<K,V>` | Typed `{ K key; V value; }` entry array + CDR codecs (standalone types; interface/wrapper adapters rejected) |
| `@optional T` | Supported — `uint64_t _present` bitmask; `_has_`/`_set_` macros |
| `enum` | `typedef enum { ... } Foo; ` (CDR: `uint32_t`) |
| `bitmask` | `typedef uint8/16/32/64_t Foo;` (storage sized by `@bit_bound`) |
| `bitset` | `typedef uint8/16/32/64_t Foo;` |
| `struct` | `typedef struct _Foo { ... } Foo;` |
| `union` | `typedef struct _Foo { ... } Foo;` (discriminant + data union) |
| IDL module | C name prefix (e.g. `Ns_Foo`) |

### Known limitations

| Feature | Status |
|---|---|
| `map<K,V>` | Supported in standalone C types and CDR codecs; interface/callback and `--generate-zzdds-wrappers` adapters remain explicitly rejected |
| `@optional`: more than 64 members per struct | Returns `error.TooManyOptionalMembers` at codegen time |
| `@optional`: `_set_` macro omitted for array-backed members | Use direct field assignment + manual `_present` bit update |
| `@default` on non-optional members | Returns `error.DefaultOnNonOptionalNotSupportedInCBackend` at codegen time |
| User-supplied allocator for strings/sequences | Implemented (`ZidlAllocator` + `zidl_cdr_set_allocator`); process-wide only, no per-type / per-reader / per-call override |
| Union discriminant: complex types | Emits `/* TODO: unsupported discriminant */` |
| `--generate-interfaces`: full DDS object/resource adaptation | Opaque handle typedefs + free function declarations are generated; richer DDS object binding semantics remain runtime-specific future work |

---

## C++ Backend (`-b cpp`)

**Reference**: [`backend_cpp.md`](backend_cpp.md)  
**Output**: `.hpp` + `_cdr.cpp` (`_impl.cpp` when `--generate-interfaces` is enabled)  
**Runtime**: `zidl-cdr` (included in this repo)  
**Tests**: 88 codegen + C++ integration suite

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
| `enum` | `enum class Foo : uint32_t { ... }` |
| `bitmask` | `enum class Foo : uint8/16/32/64_t { ... }` |
| `bitset` | `struct Foo` with integer storage member |
| `struct` | `struct Foo` (with `: public Base` for inheritance) |
| `union` | `class Foo` with `_d()` accessor + anonymous union |
| IDL module | C++ namespace |

### Known limitations

| Feature | Status |
|---|---|
| Container allocators | `--cpp-pmr-containers` (opt-in) emits `std::pmr::string` / `std::pmr::vector` / `std::pmr::wstring` / `std::pmr::map` routed through `zidl::setCppAllocator`'s process-wide default resource; without the flag, default STL allocators. Per-container allocator template parameters are not supported. |
| `@verbatim` annotations | Parsed and stored in IR but not yet injected into generated output |
| Union discriminant: complex types | Emits `/* TODO: unsupported discriminant */` |
| `--generate-interfaces`: complex-type adaptation | Primitive and string operation signatures are adapted; richer signatures emit `/* TODO: adapt C++ types */` stubs |

---

## Java Backend (`-b java`)

**Reference**: [`backend_java.md`](backend_java.md)  
**Output**: `.java` (one file per module or one per type with `--split-files`)  
**Runtime**: none — CDR is inline  
**Tests**: 68 codegen + Java integration suite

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
| `fixed<D,S>` | emits literal value |
| `string` / `wstring` | `String` |
| `sequence<T>` | `java.util.ArrayList<T>` |
| `T[N]` | `T[]` |
| `map<K,V>` | `java.util.Map<K, V>` |
| `@optional T` | nullable field (`T` with `null` default) |
| `enum` | Java `enum` with `int value` field and `fromValue(int)` factory |
| `bitmask` | Java `enum` with `int value` field |
| `bitset` | `class` with integer storage field |
| `struct` | Java `class` (public fields, default constructor, copy constructor) |
| `union` | Java `class` with discriminant field + typed case accessors |
| IDL module | Java package (prepended with `--java-package` prefix) |

### Known limitations

| Feature | Status |
|---|---|
| `any` / `object` / `value_base` member access | Emits `// TODO: any/object` |

---

## Key Serialization (all backends)

For every struct with at least one `@key` member, all backends emit three additional functions:

| Function | Purpose |
|---|---|
| `serializeKey` | Serializes only `@key` members as canonical PLAIN_CDR2 big-endian |
| `deserializeKey` | Reads only `@key` members from a full CDR stream; skips non-key fields |
| `computeKeyHash` | Applies the RTPS §9.6.4.8 rule: key ≤ 16 bytes → zero-pad; key > 16 bytes → MD5 |

MD5 dependency per language: `std.crypto.hash.Md5` (Zig), the native-backed
`zidl_md5` C ABI (C/C++),
`java.security.MessageDigest` (Java).

---

## TypeObjects and TypeInformation

`src/xtypes/root.zig` computes minimal and complete XTypes 1.3 TypeObjects for structs,
unions, enums, bitmasks, bitsets and aliases, recursive types included. A type XTypes 1.3
cannot describe gets none, and the CLI warns. Each other struct gets, as constants in every
backend (with the type support, outside Zig), its TypeInformation (the PID_TYPE_INFORMATION
value) and the TypeObjects of it and its dependencies. Zig structs also carry their minimal `type_object`, `equivalence_hash` (the
on-wire EquivalenceHash) and `type_identifier` (a SHA-256 fingerprint for out-of-band
tooling, not transmitted). Names per backend and the encoding are in
[`xtypes_typeobject.md`](xtypes_typeobject.md).
