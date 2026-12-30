# Implementation Status and Design Notes

> **Contributor reference.** This document is internal developer documentation:
> per-source-file design notes, verification targets, key invariants, and known limitations.
> For the pipeline architecture and design decisions at each stage, see
> [`architecture.md`](architecture.md). For what each backend generates and its
> current feature coverage, see [`features.md`](features.md). For planned work see
> [`roadmap.md`](roadmap.md); for the change history see [`../CHANGELOG.md`](../CHANGELOG.md);
> for stable design decisions see [`decisions.md`](decisions.md).

See the [testing guide](testing.md) for build targets, runtime checks and
toolchain prerequisites. Run `zig build test integration-test interop-test --summary all`
to see the checks run, cached or skipped on your host.

## Reader construction and defaults

All six backends implement [`@try_construct`](idl4_annotations.md#try_construct).
An omitted annotation defaults to DISCARD. A bare `@try_construct` selects
USE_DEFAULT. TRIM applies to strings, sequences and maps. A malformed wire
value still fails decoding. Missing trailing appendable members and omitted
mutable parameters use member defaults, subject to required-member checks.

## Selective decoding

All six backends can decode requested fields of keyed and keyless topics.
In `src/backend/interface.zig`, `supportsSelection` identifies non-nested final
and appendable structs. `usesFieldMask` checks that a struct has no base and
1–64 members. A generated helper can fall back to full decoding for inherited
or wider structs. Skipped fields do not receive complete validation.

Plugins should use [`has_field_mask`](plugins.md) and fall back to full
decoding when absent or false. This also covers disabled type support,
structs inside interfaces and Python fields that shadow helper names.

---

## src/backend/c.zig

Ordinary output pairs a `.h` header with a `_cdr.c` codec source file.

**Key decisions:**
- `typedef struct Foo_s { … } Foo;` embeds an inherited base as `_base`.
- Enumerations use `typedef enum`. The wire width follows `@bit_bound`.
- Sequences contain `uint32_t _maximum`, `uint32_t _length`, `T *_buffer` and `bool _release`.
- CDR serialize functions: `int Foo_serialize(ZidlCdrWriter* w, const Foo* v)`.
- CDR deserialize functions: `int Foo_deserialize(ZidlCdrReader* r, Foo* v)`. Unbounded strings and sequences are heap-allocated by `zidl_cdr_read_string` / `zidl_cdr_read_seq_*` through the registered `ZidlAllocator` (libc `malloc` if none registered — see `zidl_cdr_set_allocator`); callers free them via `zidl_cdr_free_str` / `zidl_cdr_free_wstr` / `zidl_cdr_free`. The allocator is a single process-wide global; per-type / per-reader overrides are not supported.
- Keyed structs emit `Foo_serialize_key`, `Foo_deserialize_key`, and
  `Foo_compute_key_hash`. Key hashes serialize keys as canonical PLAIN_CDR2
  big-endian, then use the [maximum key size](features.md#key-serialization-all-backends) to select padding or MD5.
- `@optional` members: `uint64_t _present` bitmask (bit N = optional member N, counted in declaration order). Max 64 per struct (error at codegen); `_has_NAME(p)` and `_set_NAME(p, v)` macros; `_set_` suppressed for array-backed members (fixed arrays and bounded strings/wstrings). Deserialize clears `_present` before reading.
- `Foo_default` initializes fresh storage. Free owned fields before reinitializing.
  `Foo_apply_defaults` overlays defaults on an existing value, replacing
  non-optional fields with declared defaults and filling absent optional fields.

---

## src/backend/cpp.zig

**Output:** One `.hpp` file plus a companion `_cdr.cpp` source file. With
`--generate-interfaces --cpp-generate-impl`, also emits `_impl.hpp`/`_impl.cpp`
with C ABI-backed interface implementations.

**Key decisions:**
- C++11 baseline. Features such as `std::optional`, views, `--cpp-generate-impl` and PMR containers
  require C++17. See the [C++ reference](backend_cpp.md).
- Namespaces: IDL modules → C++ namespaces, nested correctly.
- Structs: plain `struct` with public member fields, default member initializers.
- Inheritance: `: public Base`.
- Sequences: `std::vector<T>` (default allocator; `std::pmr::vector<T>` with `--cpp-pmr-containers`).
- Strings: `std::string` for both unbounded and bounded variants (bound enforced
  at CDR serialize time; no separate C++ bounded-string type is generated; default
  allocator, or `std::pmr::string` with `--cpp-pmr-containers`).
- Scoped enums use an unsigned underlying type sized by `@bit_bound`.
- Optional members: `std::optional<T>`.
- Serialize/deserialize declared as C ABI-friendly free functions
  `Foo_serialize(w, &v)` / `Foo_deserialize(r, &v)` and defined in `_cdr.cpp`.
- Keyed structs emit C ABI helpers `Foo_serialize_key`, `Foo_deserialize_key`,
  and `Foo_compute_key_hash` using the same canonical PLAIN_CDR2 big-endian key
  hash rule as C.
- `--generate-interfaces` generates abstract classes. C ABI adapters cover
  scalar values, input strings, entities, supported structs and sequence
  typedefs, and input listeners. The [roadmap](roadmap.md#c-backend-1)
  lists remaining stubs.

---

## src/backend/java.zig

Ordinary output wraps declarations in a class named after the input stem
with the first letter capitalized. Modules become nested classes. Split
output flattens module types into separate files in the package selected
by `--java-package`, or the default package. See [generated name checks](backend_java.md#generated-names).

- Structs have private fields, `get_name` and `set_name` accessors, a default
  constructor and a member constructor for populated structs.
- Enums expose `getValue()` and `valueOf(int)`. Sequences use `java.util.List<T>`
  backed by `ArrayList`. Bitsets have integer storage and generated codecs.
  Boolean unions dispatch with conditional expressions or branches.
- The instance method `serialize(ByteBuffer, int, int)` and static
  `deserializeFrom(ByteBuffer, int, int)` take a buffer, CDR base and XCDR
  version. Generated code uses `packages/zidl-cdr-java`.
- Keyed structs emit `serializeKey`, `deserializeKey` and `computeKeyHash`.
- With `--generate-interfaces`, the backend emits implementation classes with
  `System.loadLibrary(jni_library)` plus a real native `<stem>_jni.c` bridge —
  entity params/returns are boxed/unboxed via `GetLongField`/`NewObject`
  against each `*Impl`'s `long ptr_` field (with multi-hop `_as_<Base>`
  widening for entity interface views), `string` params and returns
  are converted to and from standard UTF-8 (not JNI's modified UTF-8),
  QoS/status structs are marshaled field-by-field to/from the matching C
  struct (`StructMarshalGenerator`, reusing the CDR emitter's field-shape
  dispatch), and listener callbacks get a generated native trampoline per
  `on_xxx` method (resolves a `JNIEnv*` for zzdds's own network threads via
  a cached `JavaVM*`, boxes entity + status args, `CallVoidMethod`s into a
  JNI global ref on the registered Java listener). Ops/attrs touching a type
  this backend can't yet marshal (a bare `sequence<T>` param not inside a
  struct) generate a Java stub throwing `UnsupportedOperationException`
  instead of a native call.

The JNI integration fixture in `test/integration/java/` tests entity boxing
and unboxing against a native implementation.

---

## src/backend/python.zig

The [Python backend](design/python-cdr-plan.md) generates Python 3.10+
dataclasses, enums, unions, bitmasks, bitsets and XCDR1/XCDR2 codecs.
`fixed<D,S>` maps to `decimal.Decimal`. Options include `--split-files`,
`--python-package` and `--python-import-package`. The standard-library-only
`zidl_cdr` runtime in `packages/zidl-cdr-python` exposes API level 5.

`python_capi.zig` generates `abi3` extensions (`Py_LIMITED_API 0x030A0000`)
with handle retirement outside the GIL and callbacks from native threads.

---

## src/backend/rust.zig

The [Rust backend](design/rust-cdr-plan.md) emits owned values and XCDR1/XCDR2
codecs with `--split-files` and `--no-typesupport` options. The dependency-free
`packages/zidl-cdr-rust` runtime supports `no_std` with `alloc` and forbids
unsafe code. Writers target vectors, fixed buffers, `CountingOutput` or
`KeyHashWriter`.

`rust_capi.zig` emits C ABI declarations and safe wrappers, including panic
containment for listener callbacks and reference-counted registrations.

---

## src/backend/zig.zig

Zig language mapping backend. See `docs/backend_zig.md` for comprehensive reference.
Keyed structs emit `serializeKey`, `deserializeKeyInto`, and
`computeKeyHash`. `computeKeyHash` uses `zidl_cdr.KeyHashWriter` for canonical
PLAIN_CDR2 big-endian key serialization and RTPS key-hash finalization.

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

Code generation tests live in `src/backend/zig.zig`.

---

## src/backend/zig_typeobject.zig

`src/xtypes` is the shared [XTypes encoder](xtypes_typeobject.md).
Its `Registry` builds minimal and complete TypeObjects, including aliases
and recursive types. `Registry.metadata` builds a struct's TypeInformation
and TypeObject table. All six backends emit these constants for eligible
structs. Other declarations can appear as dependencies in the table.
See [`has_type_metadata`](plugins.md) for exclusions.

`zig_typeobject.zig` wraps the minimal encoder for Zig and the experimental
typesupport library. Zig also exposes `type_object` with a four-byte XCDR2
little-endian encapsulation header and `equivalence_hash`, the first 14
bytes of the MD5 of the payload excluding that header. `type_identifier`
is a separate zidl convention (SHA-256). `zig_typeobject_proto.zig` remains
a prototype outside the generation pipeline.

---

## src/main.zig

CLI entry point. Parses argv, drives preprocessor → parser → semantic → IR → backend.
Validates `--profile xrce` before invoking backends.

Key behavior:
- Multiple input files are each processed as an independent compilation unit.
  The full pipeline (preprocess → parse → semantic → IR → backend) runs once per
  file; types defined in one input file are not visible to another.
- `-E` flag: preprocess only, emit expanded IDL to stdout, exit.
- Backend selection: `-b c` / `-b cpp` / `-b java` / `-b python` / `-b rust` / `-b zig`.
- `--plugin` invokes [protocol v1](plugins.md) subprocesses with resolved IR.
  zzdds owns the typed topic wrappers for all six backends.
- `--split-files`: passed through to backend; semantics are backend-specific.
- `SOURCE_DATE_EPOCH`: when set, drives deterministic UTC `__DATE__` / `__TIME__`
  expansion in the preprocessor; invalid values are rejected before generation.

---

## src/root.zig

Library root for use as a Zig package. Re-exports submodules: `ast`, `lexer`,
`preprocessor`, `parser`, `semantic`, `ir`, `xtypes`, `backend`, `plugin`, `test_corpus`. Also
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
independent C reference live in `packages/zidl-cdr/c-api/`. Known-answer
vectors provide independent wire checks.

See `docs/runtime_libraries.md` and `docs/xcdr_encoding.md` for the APIs.

---

## packages/zidl-xtypes/

Zig package exporting all XTypes constants (`EK_*`, `TK_*`, `TI_*`, flag values).
See `docs/xtypes_typeobject.md`.

No tests — pure constant definitions.

---

## interop/ and test/

`zig build interop-test` checks committed byte vectors without Cyclone DDS.
The [Cyclone harness](testing.md#cyclone-dds-interop-harness) captures fresh
reference bytes separately. `zig build test` includes golden comparisons,
Zig integration and language runtime and generated-code checks.
`zig build integration-test` runs the C, C++ and available Java/JNI fixtures.

---

## Known Limitations (current)

| Feature | Status |
|---|---|
| C backend: `map<K,V>` | Supported in standalone C types and CDR codecs; interface/callback adapters remain explicitly rejected |
| C backend: `@optional` > 64 members | Returns `error.TooManyOptionalMembers` at codegen time |
| C backend: `_set_` macro for array-backed `@optional` | Not emitted — use direct field assignment + manual `_present` bit update |
| C backend: user-supplied allocator | Implemented (`ZidlAllocator` + `zidl_cdr_set_allocator`); process-wide only, no per-type / per-reader / per-call override |
| C++ backend: container allocators | `--cpp-pmr-containers` (opt-in) emits `std::pmr` containers through the process-wide `zidl::setCppAllocator` resource; without it, default STL allocators. No per-container allocator template-parameter support. |
| MicroZig output | Partially implemented: bounded strings/sequences use fixed-capacity `zidl_cdr.BoundedArray`; full freestanding/no-heap runtime path remains planned |
| C++ interface adapters | Unsupported parameter and return shapes can generate stubs. See [remaining cases](roadmap.md#c-backend-1). |
| Const type-checking | Checks primitive and supported template types through typedefs, including integer, single-precision float, and string bounds, enum membership, and imported aliases |
| Union validation | Checks discriminant types through imported typedef chains, case value compatibility and range, enum membership, duplicate labels, and unreachable defaults |
| TypeObject for typedef/alias | Encoded as `TK_ALIAS` dependencies. Standalone constants are struct-only. |
| value_dcl / component_dcl / home_dcl / template modules | Parsed and dropped with a warning |
| Transitive imports | Quoted imports resolve recursively with cycle diagnostics; scoped-name imports (`import ::Foo;`) rejected |
| `@verbatim`, `@range`, `@min`, `@max`, `@unit` | Complete TypeObject metadata. Source injection and runtime range checks remain open. |
| C ABI identity across views | zzdds uses `@shared_c_abi_box` for Condition, Entity, TopicDescription and DomainParticipantFactory. Secondary bases retain independent boxes. See [identity design](design/binding-c-abi-identity.md). |
| Java JNI | [Unsupported signatures](roadmap.md#java-backend) can throw `UnsupportedOperationException`. |
| `@standalone` construction | All six backends have constructor paths. Java owners require explicit close. Constructors on shared-box family roots remain open. See [construction design](design/standalone-construction.md). |
| `@static` operations | All six backends support receiver-free operations. See [static operations](design/static-operations.md) for borrowed results. |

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
