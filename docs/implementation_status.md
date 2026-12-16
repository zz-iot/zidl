# Implementation Status and Design Notes

> **Contributor reference.** This document is internal developer documentation:
> per-source-file design notes, test counts, key invariants, and known limitations.
> For the pipeline architecture and design decisions at each stage, see
> [`architecture.md`](architecture.md). For what each backend generates and its
> current feature coverage, see [`features.md`](features.md). For planned work see
> [`roadmap.md`](roadmap.md); for the change history see [`../CHANGELOG.md`](../CHANGELOG.md);
> for stable design decisions see [`decisions.md`](decisions.md).

Current verification inventory:
- `zig build test`: 783 tests passed (771 library tests, 1 CLI test, 11 Zig integration tests) plus golden-output comparison. C/C++/Java integration tests run separately via `zig build integration-test`.
- `zig build integration-test`: compile-and-run integration for generated C, C++, and Java code.
- `zig build interop-test`: 10 committed CDR interop vector tests.
- `packages/zidl-cdr`: native codec tests.
- `packages/zidl-bindings`: ownership, entity, allocator and authoring tests.
- `packages/zidl-cdr/c-api`: C ABI/native agreement and C reference tests.

---

## src/backend/c.zig

**Output:** One `.h` file (declarations) + one `.c` file (CDR serialize/deserialize).

**Key decisions:**
- C structs map IDL struct members 1-to-1. No struct inheritance; base members
  are manually inlined (base struct embedded as first field named `_base`).
- `typedef struct _Foo { … } Foo;` pattern for all structs.
- Enum: `typedef enum { … } Foo;` → CDR encodes as `uint32_t` always.
- Sequence: `typedef struct { T* data; uint32_t size; uint32_t maximum; } FooSeq;`
- CDR serialize functions: `int Foo_serialize(ZidlCdrWriter* w, const Foo* v)`.
- CDR deserialize functions: `int Foo_deserialize(ZidlCdrReader* r, Foo* v)`. Unbounded strings and sequences are heap-allocated by `zidl_cdr_read_string` / `zidl_cdr_read_seq_*` through the registered `ZidlAllocator` (libc `malloc` if none registered — see `zidl_cdr_set_allocator`); callers free them via `zidl_cdr_free_str` / `zidl_cdr_free_wstr` / `zidl_cdr_free`. The allocator is a single process-wide global; per-type / per-reader overrides are not supported.
- Keyed structs emit `Foo_serialize_key`, `Foo_deserialize_key`, and
  `Foo_compute_key_hash`. Key hashes serialize keys as canonical PLAIN_CDR2
  big-endian, then apply the RTPS <=16-byte padding / MD5 rule via `zidl-cdr`.
- `@optional` members: `uint64_t _present` bitmask (bit N = optional member N, counted in declaration order). Max 64 per struct (error at codegen); `_has_NAME(p)` and `_set_NAME(p, v)` macros; `_set_` suppressed for array-backed members (fixed arrays and bounded strings/wstrings). Deserialize clears `_present` before reading.
- `@default` on `@optional` members: emits `void Foo_apply_defaults(Foo *v)` that fills absent optional members with their IDL defaults. `@default` on non-optional members is rejected at codegen time (`error.DefaultOnNonOptionalNotSupportedInCBackend`).
- Include guards: `#ifndef PREFIX_FOO_H` / `#define PREFIX_FOO_H` / `#endif`.

**Tests:** 87.

---

## src/backend/cpp.zig

**Output:** One `.hpp` file plus a companion `_cdr.cpp` source file. With
`--generate-interfaces`, also emits an `_impl.cpp` source file for C ABI-backed
interface implementations.

**Key decisions:**
- C++11 target (formal/25-03-03 IDL4-native mapping).
- Namespaces: IDL modules → C++ namespaces, nested correctly.
- Structs: plain `struct` with public member fields, default member initializers.
- Inheritance: `: public Base`.
- Sequences: `std::vector<T>` (default allocator; `std::pmr::vector<T>` with `--cpp-pmr-containers`).
- Strings: `std::string` for both unbounded and bounded variants (bound enforced
  at CDR serialize time; no separate C++ bounded-string type is generated; default
  allocator, or `std::pmr::string` with `--cpp-pmr-containers`).
- Enums: `enum class Foo : uint32_t { … }`.
- Optional members: `std::optional<T>`.
- Serialize/deserialize declared as C ABI-friendly free functions
  `Foo_serialize(w, &v)` / `Foo_deserialize(r, &v)` and defined in `_cdr.cpp`.
- Keyed structs emit C ABI helpers `Foo_serialize_key`, `Foo_deserialize_key`,
  and `Foo_compute_key_hash` using the same canonical PLAIN_CDR2 big-endian key
  hash rule as C.
- `--generate-zzdds-wrappers` emits typed `FooTypeSupport`, `FooDataWriter`,
  and `FooDataReader` wrappers for keyed, non-mutable topic structs. The wrappers call the
  zzdds C ABI declared by `zzdds_c.h`.
- `--generate-interfaces` emits abstract interface classes plus C ABI-backed
  `Impl` classes. Primitive and string operation signatures are adapted; richer
  signatures still need explicit adapter support.
- Generated C++ implementation classes now use the `FooImpl` suffix; older
  generated output used `FooZigImpl`.
- `@verbatim` annotations are preserved in the IR as raw annotations but are not
  yet acted on by the C++ backend (planned: injection at `BEGIN_FILE`,
  `BEFORE_DECLARATION`, etc. filtered by `language == "c++"` or `language == "*"`).

**Tests:** 88.

---

## src/backend/java.zig

**Output:** One `.java` file per top-level IDL module or one per type (split mode).

**Key decisions:**
- IDL4-to-Java mapping (formal/21-08-01 v1.0).
- Modules → Java packages (`--java-package` prepended).
- Structs → Java classes with public fields, default constructor, copy constructor.
- Enums → Java `enum` with a numeric `value` field, `fromValue(int)` factory.
- Sequences → `java.util.ArrayList<T>`.
- CDR serialize/deserialize: `public static void serialize(ZidlCdrWriter w, T v)`
  and `public static T deserialize(ZidlCdrReader r)`.
- Keyed structs emit `serializeKey`, `deserializeKey`, `deserializeKeyInto`, and
  `computeKeyHash`; MD5 uses `java.security.MessageDigest`.
- JNI bridge: when `--generate-interfaces`, emits a `*Impl.java` class with
  `System.loadLibrary(jni_library)` plus a real native `<stem>_jni.c` bridge —
  entity params/returns are boxed/unboxed via `GetLongField`/`NewObject`
  against each `*Impl`'s `long ptr_` field (with multi-hop `_as_<Base>`
  widening for entity interface views), `string`/`wstring` params and returns
  go through `GetStringUTFChars`/`NewStringUTF` (not a raw `jstring` cast),
  QoS/status structs are marshaled field-by-field to/from the matching C
  struct (`StructMarshalGenerator`, reusing the CDR emitter's field-shape
  dispatch), and listener callbacks get a generated native trampoline per
  `on_xxx` method (resolves a `JNIEnv*` for zzdds's own network threads via
  a cached `JavaVM*`, boxes entity + status args, `CallVoidMethod`s into a
  JNI global ref on the registered Java listener). Ops/attrs touching a type
  this backend can't yet marshal (a bare `sequence<T>` param not inside a
  struct) generate a Java stub throwing `UnsupportedOperationException`
  instead of a native call.
- `--generate-zzdds-wrappers`: per `@topic`-annotated struct, emits a typed
  `<Type>DataWriter`/`<Type>DataReader` Java class (`write`/`take`/`read`)
  over the type's own inline `serialize`/`deserialize`/`computeKeyHash`, plus
  a `computeKeyHashFromCdr(byte[])` static helper mirroring the C backend's
  `Foo_compute_key_hash_from_cdr`.
- Package annotation: `package com.example;` header per file.

**Tests:** 71 (`src/backend/java.zig`) plus a compiled-and-linked entity JNI
integration test (`test/integration/java/`, run via `zig build
integration-test`) that exercises real entity box/unbox against a
hand-written native backing — not just golden-output text comparison.

---

## src/backend/zig.zig

Zig language mapping backend. See `docs/backend_zig.md` for comprehensive reference.
Keyed structs emit `serializeKey`, `deserializeKey`, `deserializeKeyInto`, and
`computeKeyHash`. `computeKeyHash` uses `zidl_cdr.KeyHashWriter` for canonical
PLAIN_CDR2 big-endian key serialization and RTPS key-hash finalization.

**Tests:** 132.

### PL_CDR (`--zig-pl-cdr`)

When `opts.pl_cdr && struct.extensibility == .mutable`, emits additional functions alongside
the normal XCDR2 serialize/deserialize:

```zig
fn serializePlCdr(writer: anytype, value: @This()) !void
fn deserializeFromPlCdr(out: *@This(), reader: anytype, allocator: std.mem.Allocator, mode: zidl_cdr.PlMode) !void
```

- PID = `@id(N)` if present on the member, else sequential member index (same as EMHEADER)
- `@optional` members: serialize skips if null (no presence byte); deserialize assigns if PID seen
- `deserializeFromPlCdr` always calls `seekTo(_p.end_pos)` after each param (handles unknown PIDs)
- `@pl_repeated` on a `sequence<T>` member: serialize emits one PID entry per element (no count
  prefix); deserialize appends one element per occurrence of the PID
- `@pl_repeated` on a non-sequence member is a build-time error (`error.PlRepeatedOnNonSequence`
  from the IR builder)
- `mode: zidl_cdr.PlMode` (`.lenient` / `.strict`): `.lenient` ends the parameter loop cleanly
  at a truncated parameter or a missing `PID_SENTINEL` and rounds a non-multiple-of-4 length
  up; `.strict` returns `error.TruncatedParameter` / `error.MissingSentinel` /
  `error.MisalignedParameter` for those, `error.UnknownMustUnderstand` for an unrecognized
  PID with the must-understand flag (`pid & 0x4000`, RTPS 2.5 §9.6.4),
  `error.DuplicateParameter` for a repeated non-`@pl_repeated` PID, and
  `error.TruncatedParameter` when a known member's encoding reads past its parameter's
  declared length (into the next parameter). `.strict` is memory-safe on any input; on error
  it self-cleans via an internal `errdefer out.deinit(allocator)` (same as `deserializeInto`)
  — `out` must still be a fresh `.{}` going in, but the caller no longer needs its own
  `defer out.deinit(alloc)` to avoid leaking a partial decode (generated `deinit()` is
  idempotent, so keeping that `defer` anyway is still safe).
- `@pl_retain_unknown` on the struct: adds `unknown_params: []zidl_cdr.RawParam`;
  `deserializeFromPlCdr` keeps each unrecognized parameter (value bytes, owned) and
  `serializePlCdr` replays them before the sentinel, so a decode → re-encode round trip
  preserves vendor extensions and unmodelled parameters. Generated `deinit`/`clone` cover
  the field. `deserializeFromPlCdr` returns `error.RetainedOutputNotEmpty` if `out` already
  holds retained parameters — reuse must go through `deinit` first, since the retained
  buffers belong to the previous decode's allocator.
- The decode switch never dispatches a vendor-specific PID (bit `0x8000`, RTPS 2.5
  §9.6.4.2.1) into a modelled member: those PIDs' low 15 bits are the vendor's own private
  numbering and can coincide with a standard `@id` (e.g. RTI Connext's `0x8021` aliasing
  `0x0021`). The discriminant forces any `0x8000`-flagged PID to the `else` (retain/skip)
  arm and otherwise is the whole PID: the must-understand bit `0x4000` is part of it, so
  `0x4014` (`PID_DOMAIN_TAG`) and `0x0014` are different parameters. A
  `@mutable`/`--zig-pl-cdr` struct member's `@id` must fit in the switch's usable range
  (`<= 0x7FFF`) — generation fails with `error.PlCdrMemberIdOutOfRange` otherwise, since a
  larger id both could never be matched by a standard wire PID and would otherwise collide
  with the vendor-routing sentinel.

**Tests:** codegen (`src/backend/zig.zig`), native codec round-trip (`packages/zidl-cdr/src/cdr.zig`),
and a compile-and-run integration suite (`test/integration/zig_pl_cdr/`).

### TOML config application (`--zig-generate-toml-config`)

Emits `applyToml(alloc, table: anytype) !void` per struct, driven by the IR (including
`@default` metadata and each enum's existing `_fromString` helper) — no new parser dependency;
`table` is duck-typed, see `docs/backend_zig.md` §TOML config application for the full accessor
contract and supported field-type subset. Built for `zzdds`'s config-file support.

**Tests:** 10 codegen (`backend/zig.zig`), plus full functional verification (compile + run
against a hand-written duck-typed table, all field kinds and both error paths) done out-of-tree
during development, not committed as an in-repo test.

---

## src/backend/zig_typeobject.zig

TypeObject/TypeIdentifier encoder. See `docs/xtypes_typeobject.md` for the
XTypes stream format. Key implementation notes:

- `Encoder` struct writes into a growing `std.ArrayList(u8)`.
- `writeEncapHeader()`: writes 4-byte encap header, resets `pos` to 0 so all
  subsequent alignment is relative to CDR payload start (not buffer start).
- `nameHash(name)`: MD5 of UTF-8 name bytes, returns `[4]u8`.
- `computeEquivalenceHash(bytes)`: first 14 bytes of MD5 of the serialized
  TypeObject payload, excluding the encapsulation header; returns `[14]u8`.
- `computeTypeIdentifier(bytes)`: SHA-256 of type object bytes, returns `[32]u8`.
- `encodeMinimalStruct`, `encodeMinimalEnum`, `encodeMinimalUnion`,
  `encodeMinimalBitmask`, and `encodeMinimalBitset` produce spec-compliant
  MinimalTypeObject streams verified against Cyclone DDS.
- `src/backend/zig_typeobject_proto.zig`: prototype/scratch file used during
  initial implementation; not part of production pipeline.
- **Housekeeping**: `zig_typeobject.zig` imports the `zidl-xtypes` package for
  all `TK_*`/`EK_*`/`IS_*` constants.

**Tests:** 29.

---

## src/main.zig

CLI entry point. Parses argv, drives preprocessor → parser → semantic → IR → backend.
Validates `--profile xrce` before invoking backends.

Key behavior:
- Multiple input files are each processed as an independent compilation unit.
  The full pipeline (preprocess → parse → semantic → IR → backend) runs once per
  file; types defined in one input file are not visible to another.
- `-E` flag: preprocess only, emit expanded IDL to stdout, exit.
- Backend selection: `-b c` / `-b cpp` / `-b java` / `-b zig`.
- `--split-files`: passed through to backend; semantics are backend-specific.
- `SOURCE_DATE_EPOCH`: when set, drives deterministic UTC `__DATE__` / `__TIME__`
  expansion in the preprocessor; invalid values are rejected before generation.

---

## src/root.zig

Library root for use as a Zig package. Re-exports submodules: `ast`, `lexer`,
`preprocessor`, `parser`, `semantic`, `ir`, `backend`, `test_corpus`. Also
has a top-level `test` block that calls `refAllDecls` to ensure every submodule's
test blocks are discovered by `zig build test`.

---

## Native runtime packages

- `packages/zidl-cdr/` owns the Zig codec and builds the stable C ABI archive.
  Generated C/C++ code links that archive; building it from source requires Zig.
- `packages/zidl-bindings/` owns allocators, owned values, authoring support and
  entity handles, with a one-way dependency on the codec.
- The transitional `packages/zidl-rt/` package and `zidl_rt` module are removed
  after zidl and zzdds migrated to the canonical modules.

Generated Zig code imports `zidl_cdr` and `zidl_bindings` directly. Native suites
cover codec and binding tests. C ABI tests and the
independent C reference live in `packages/zidl-cdr/c-api/` and cover 103 contracts.
Agreement between adapters alone is not independent wire-format validation;
known-answer vectors and the separate C reference remain in use.

See `docs/runtime_libraries.md` and `docs/xcdr_encoding.md` for the APIs.

---

## packages/zidl-xtypes/

Zig package exporting all XTypes constants (`EK_*`, `TK_*`, `TI_*`, flag values).
See `docs/xtypes_typeobject.md`.

No tests — pure constant definitions.

---

## interop/

Cyclone DDS interoperability harness. Requires a Cyclone DDS checkout.
`make -C interop test` compiles zidl-generated C code alongside Cyclone DDS
and verifies byte-for-byte CDR stream equality.

**Tests:** 10.

---

## test/

Integration tests. Run with `zig build integration-test`.
Compile-and-run tests for generated C, C++, and Java backends. Zig generated-code
integration tests run as part of `zig build test`.

**Tests:** 11 integration tests (Zig integration tests run as part of `zig build test`; C/C++/Java integration tests run via `zig build integration-test`).

---

## Known Limitations (current)

| Feature | Status |
|---|---|
| C backend: `map<K,V>` | Supported in standalone C types and CDR codecs; interface/callback and `--generate-zzdds-wrappers` adapters remain explicitly rejected |
| C backend: `@optional` > 64 members | Returns `error.TooManyOptionalMembers` at codegen time |
| C backend: `_set_` macro for array-backed `@optional` | Not emitted — use direct field assignment + manual `_present` bit update |
| C backend: `@default` on non-optional member | Returns `error.DefaultOnNonOptionalNotSupportedInCBackend` at codegen time |
| C backend: `@optional` `_set_` macro shape-aware setter | No `memcpy`-based setter for fixed arrays / bounded strings — future work |
| C backend: user-supplied allocator | Implemented (`ZidlAllocator` + `zidl_cdr_set_allocator`); process-wide only, no per-type / per-reader / per-call override |
| C++ backend: container allocators | `--cpp-pmr-containers` (opt-in) emits `std::pmr` containers through the process-wide `zidl::setCppAllocator` resource; without it, default STL allocators. No per-container allocator template-parameter support. |
| MicroZig output | Partially implemented: bounded strings/sequences use fixed-capacity `zidl_cdr.BoundedArray`; full freestanding/no-heap runtime path remains planned |
| `--generate-interfaces` C++: complex-type adaptation | Primitive and string operation signatures are adapted; richer signatures emit `/* TODO */` stubs |
| Const type-checking | Checks primitive and supported template types through typedefs, including integer, single-precision float, and string bounds, enum membership, and imported aliases |
| Union validation | Checks discriminant types through imported typedef chains, case value compatibility and range, enum membership, duplicate labels, and unreachable defaults |
| TypeObject for typedef/alias | Deferred |
| value_dcl / component_dcl / home_dcl / template modules | Parsed, silently dropped + warning diagnostic |
| Transitive imports | Quoted imports resolve recursively with cycle diagnostics; scoped-name imports (`import ::Foo;`) rejected |
| `@verbatim` and validation/codegen annotations (`@range`/`@min`/`@max`/`@unit`/…) | Parsed into the IR, no backend acts on them |
| C-ABI entity identity across views | Phase 1 (`Condition` family, via `@shared_c_abi_box`) shipped in v0.3.5; `Entity`/`TopicDescription`/`DomainParticipantFactory` families and embedded-substruct impls open — see [`design/binding-c-abi-identity.md`](design/binding-c-abi-identity.md) |
| Java `--generate-interfaces` residual stubs | A few parameter/return shapes (by-value `value_struct` return, anonymous inline `sequence<T>` param, `sequence<enum>` param, non-`get_listener` `.callback` return) throw `UnsupportedOperationException`; none occur in dcps.idl/zzdds.idl. QoS/status struct params + listener JNI upcalls are implemented |
| `@standalone` construction | C, Zig, C++ and Java generate constructors, ownership and release-once from `@constructor`/`@destructor`/`@finalizer`; no Java garbage-collection fallback yet, and no constructors on a shared-box family root — see [`design/standalone-construction.md`](design/standalone-construction.md) |
| `@static` operations | C, Zig, C++ and Java generate operations with no receiver, whose interface results are borrowed — see [`design/static-operations.md`](design/static-operations.md) |

### Experimental wire typesupport libraries

`zidl -b zig --experimental-typesupport-library` emits a C-callable descriptor
wrapper alongside normal generated Zig types. The middleware-neutral
[`zidl-typesupport` package](../packages/zidl-typesupport/README.md) supplies the
experimental ABI, registration-independent metadata checks and a standalone build
recipe. Linux integration hosts load multiple independent libraries and exercise
equivalent/conflicting exports and wire callbacks; static consumption is also tested.

This is a restricted final/bounded prototype, not general TypeObject coverage,
assignability, a stable ABI, a zzdds loader or hot reload. Unsupported shapes fail
explicitly. See the package README for the supported matrix and ownership contract.
