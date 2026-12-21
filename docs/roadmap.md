# zidl — Roadmap

Forward-looking only: known gaps, planned features, and open design questions.

- Shipped work → [`../CHANGELOG.md`](../CHANGELOG.md)
- What exists today + its limitations → [`implementation_status.md`](implementation_status.md) and [`features.md`](features.md)
- Fleshed-out designs → [`design/`](design/)
- Rationale for past decisions → [`decisions.md`](decisions.md)

> **Restructured 2026-08-27.** This file used to also hold shipped-work write-ups. Older
> references to roadmap sections that no longer exist here resolve as:
> *"Binding design review: interfaces vs. impls…"* / *"Binding design review: decision"* →
> [`design/binding-c-abi-identity.md`](design/binding-c-abi-identity.md);
> *"Mitigation work"* → [`design/cabi-type-coverage.md`](design/cabi-type-coverage.md);
> *"Recently Completed"* / *"Entity handle ABI (Implemented)"* /
> *"ContentFilteredTopic filtering (Done)"* → [`../CHANGELOG.md`](../CHANGELOG.md).

---

## Known Gaps & Deferred Work

These gaps affect existing backends. See *Planned Features* for proposed languages.

### All backends

- **Ordinary mutable XCDR1** requires ParameterList framing. Native codecs reject
  mandatory DHEADER operations under XCDR1 (`UnsupportedEncoding` in Zig,
  `ZIDL_CDR_INVALID` in C/C++). Java mutable codecs also reject version 1.
  Appendable XCDR1 and Zig discovery PL_CDR remain available.
- **Metadata outside generated code** remains partial. See the
  [shared encoder and generated constants](implementation_status.md#srcbackendzig_typeobjectzig).
  The opt-in [wire typesupport library prototype](../packages/zidl-typesupport/README.md)
  exports a separate minimal-object table for its supported final/bounded subset;
  broader coverage, complete metadata and reusable DDS integration remain open.

- **Managed references and construction-only Config fields** —
  [contract, open items and acceptance criteria](design/managed-references.md).
  Opt-in managed-reference lifetime for non-DDS reference interfaces (owning slot helpers,
  provider retain/release/identity/query_view, staged out/inout publication) and
  construction-only Config members excluded from TOML/wire. Includes the four generator
  corrections listed there (nil interface defaults, inout direction, aggregate view
  conversion, sequence-conversion failure). A narrow C/Zig experiment behind
  `@experimental_managed_reference`/`@experimental_managed_config` lives on the
  `concurrency-reference-support` branch, not in `main`; it is not a supported ABI.
  Needed by zzdds only for its advanced concurrency extension objects (runtime owners/refs,
  listener groups, resource scopes), not for its first shipped subset. Consumer semantics
  stay outside zidl via the subprocess plugin protocol.

- **Generated names** can collide with IDL members in Zig and Java
  ([#176](https://github.com/zz-iot/zidl/issues/176)). For example, a field
  named `KEY_FIELD_MASK` conflicts when the backend also emits that constant.
- **Annotation semantics** — complete TypeObjects carry metadata such as
  `@verbatim`, `@range`, `@min`, `@max` and `@unit`. Source injection and
  generated range checks remain open. See [IDL4 annotations](idl4_annotations.md).
- **Exact decimals** — C, C++, Java and Zig use floating-point values for
  `fixed<D,S>`. Rounding can affect round trips and key hashes.
- **Dynamic and opaque payloads** — C, C++ and Zig reject unsupported codec
  values with `UnsupportedDynamicCdrValue` or `UnsupportedOpaqueCdrValue`.
  Declarations-only generation remains available. Java lacks dynamic value
  codecs and its skip path throws `IllegalArgumentException`.
- **IDL4 declaration kinds dropped by the IR builder** — `value_dcl`/`valuetype`,
  `component_dcl`, `home_dcl`, `event_dcl`, `porttype_dcl`, `connector_dcl`, template
  modules, `annotation_dcl`, `type_id_dcl`, `type_prefix_dcl` are parsed then discarded with
  a warning for each construct.
- **Import limitations** — quoted file imports are recursive and report cycles.
  Scoped-name imports (`import ::Foo;`) are rejected with a diagnostic to use a
  quoted file import. Cross-module *entity*-interface flattening remains backend-specific
  (see `decisions.md`).
- **Types XTypes 1.3 cannot describe get no TypeObject** — union labels outside `int32`,
  `fixed<D,S>`, `native`, `any` / `Object` / `ValueBase`, exceptions, interfaces; the CLI
  warns per struct and peers fall back to matching by type name. XTypes 1.4 adds a
  fixed-point type (`TI_FIXED_POINT`, no TypeObject) and an XCDR2 encoding for it as a
  binary unscaled integer (XCDR1 stays packed BCD). zidl writes packed BCD under XCDR2 too,
  which 1.4 makes non-conforming; both move with the 1.4.1 target.
- **Recursive-type interop** — zidl follows the spec's component structure
  (`xtypes_typeobject.md`). One implementation sorts a component's anonymous types by
  member id rather than member name and names anonymous arrays, so it disagrees on structs
  with two or more anonymous recursive members out of alphabetical order. Another omits
  anonymous collections and the sequence DHEADER, so each side rejects the other's
  recursive types wherever received TypeObjects are validated.

- **Binary128 follow-ups** — the lossless `long double` mapping uses Zig
  `f128` and portable IEEE 754 bit representations in the other standalone
  bindings and plugin-generated topic wrappers, with bulk codecs
  and content-filter field extraction across all six generators.
  Add binary128 support in Java JNI (`--generate-interfaces`) and remaining Zig
  C ABI interface positions.

### C backend

The generated C representation and codecs are also the exception-free alternative
for C++ consumers requiring checked allocation failure. Improve IDL coverage here;
keep STL/PMR as the C++ mapping. Alternate C++ containers are outside this hardening
series and require a separate consumer-driven investigation. See
[backend policy](decisions.md#backend-policy).

- **C maps** — [typed codecs](design/map-codec-hardening.md) support primitive
  and non-primitive values. Duplicate checks are quadratic for large maps.
  Interface and callback adapters still need ownership and conversion rules.
- **`@optional` `_set_` macro** is not emitted for array-backed members (fixed arrays,
  bounded strings/wstrings) — callers do direct assignment + manual `_present` bit update.
  No memcpy-based shape-aware setter. `backend_c.md`.
- **`ZidlAllocator` scope** — the user-supplied CDR allocator (`zidl_cdr_set_allocator`) is
  process-wide by an explicit design decision (`decisions.md`): two topic types / two
  participants cannot use two different CDR-layer allocators. Whether a DDS implementation
  needs this un-closed is a zzdds-side design task (allocator scoping, `zzdds/docs/roadmap.md`).
- **`zidl_allocator_pmr.hpp`** — a no-throw, placement-new-based allocator bridge (bypassing
  `std::pmr`) is a deliberately deferred option; not built.
- **Zero-copy bulk CDR follow-ups** — read views and write reservations of
  primitive bodies are built ([`design/bulk-cdr-zero-copy.md`](design/bulk-cdr-zero-copy.md)).
  Left, each needing its own design: `bool` views that check their bytes in
  place, and generated-code integration, where a loaned sample exposes its
  primitive sequence members as views (a binding-mapping change, not a CDR one).

### C++ backend

- **C ABI adapters** — `paramAdaptKindForTypeRef` handles simple structs,
  some complex structs, supported sequence typedefs and input listeners.
  Bare sequences, array typedefs, `wstring`, maps and output callbacks still
  require adapters. Check `returnAdaptKind` separately for return values.
  Unsupported signatures can produce `TODO` stubs.
- **Custom STL allocators** — `std::string` / `std::vector` / `std::map` use default
  allocators unless `--cpp-pmr-containers` is passed; allocator-template-parameter support
  is not implemented. `backend_cpp.md`.
- **`_getOrCreate` weak_ptr cache has no active sweep** — expired entries are only
  overwritten lazily, so a long-running process creating/destroying many distinct entities
  with non-reused handle addresses accumulates dead (pointer-sized) map slots. Revisit if
  it matters in practice.
- **`nativeHandleBase` / cross-file entity-base handling** trusts "different root module" as
  a proxy for "the base owns its own handle" — no cross-file registry. A wrong assumption
  for some future IDL would surface as a loud C++ compile error, not silent breakage.

### Java backend

- **Enclosing names** — ordinary output for `reading.idl` containing
  `struct Reading` declares `Reading.Reading`, which javac rejects.
  Change the file stem or use `--split-files`.
- **JNI** — methods returning a value struct or a callback other than
  `get_listener()`, or taking an anonymous sequence or sequence of enums,
  can throw `UnsupportedOperationException`. Struct parameters and listener
  upcalls have generated adapters.
- **Cross-file dispatch** — `mostDerivedBoxFnName` and `familyOf` fall back
  to per-view behavior at file boundaries.

### Zig backend

- **Split output** — a module matching the input stem can be overwritten
  by the root file. For example, `module sample` in `sample.idl` produces
  a self-importing `sample.zig`.
- **Bitset members** can make a generated reader discard an allocator it
  also forwards to the bitset codec. Zig rejects this pointless discard.
- **Unnamed bitset fields are dropped from the Zig layout.** `bitset BS { bitfield<4> a;
  bitfield<4>; bitfield<4> c; }` becomes an 8-bit packed struct with `c` at bit 4 (the
  reserved bits are only a comment), while its codec bit-casts to `u12`, which does not
  compile once the type is used. The TypeObject places `c` at bit 8.
- **Bounded Zig storage policy for large wire ceilings:** validated admission is
  available through `deserializeValidated` (required mutable members, duplicate
  rejection and exact message extent). Bounded sequences still use inline
  schema-maximum storage; allocator-backed/borrowed bounded storage remains a
  separate consumer-driven mapping investigation.

- **Named `wstring` constants** emit only a comment. Referencing one in
  `@default` leaves an undeclared identifier. Literal wide defaults work.
- **`--zig-generate-toml-config`** (`applyToml`) — fixed-size arrays (incl. array typedefs),
  unions, bitmasks, bounded strings, and sequences of non-string turn the whole generated
  body into one `@compileError`.
- **C-ABI mirror struct** — an `@optional` non-scalar field emits
  `@compileError("C-ABI mirror: @optional non-scalar field … not supported")`.
- **Entity-sequence out-param `{Type}_free()`** has no entity parameter, so its allocation
  must match the process-wide `zidl_cdr_set_allocator` choice — only correct while an
  entity's own `_with_allocator` allocator equals the process-wide one; not structurally
  enforced. A full fix needs a C ABI change.
- **Idiomatic slice-friendly wrapper layer** over the generated C-ABI vtable — a planned
  ergonomic addition, not yet generated. `ecosystem.md`.

### C-ABI entity identity

The [shared-box design](design/binding-c-abi-identity.md) is used in zzdds
for Condition, Entity, TopicDescription and DomainParticipantFactory.

- **Secondary bases** such as Topic's TopicDescription view keep an
  independently cached box by design. See [decisions](decisions.md).
- **Listener trampolines** may carry a latent version of the same cross-view identity gap
  (listener-delivered entity args go through `_getOrCreate`-style wrapping) — not confirmed,
  not investigated.

### Standalone construction follow-ups

`@standalone`/`@constructor`/`@destructor`/`@finalizer` replace the earlier
`@factory_less_bootstrap(ctor=…)` decision; see
[`design/standalone-construction.md`](design/standalone-construction.md).

- **Java garbage-collection fallback** for an owner the application never closes:
  a reference-queue thread, since the Java 8 runtime has no `Cleaner`.
- **Constructors on a shared-box family root** (C++ `_getOrCreate` returns the
  interface type there).
- **`DomainParticipantFactory`** stays hand-written in zzdds: its DDS-base /
  vendor-extension duality and `FactoryOwner` do not fit the mechanism yet.

### Listener / condition keep-alive across GC'd bindings

Future bindings need to keep listener data alive per registration. See
[decisions](decisions.md) and the Python and Rust implementations. For
attached conditions, zzdds exposes `zzdds_waitset_attach_condition_with_release`
so bindings can release their references when the registration ends.

### PL_CDR in non-Zig backends — not planned

`--zig-pl-cdr` is Zig-backend-only; every other backend parses and silently ignores it, and
that is correct — see `decisions.md`. Re-raise only if a non-zzdds consumer needs a non-Zig
program to implement RTPS wire discovery directly.

---

## Planned Features

### C-ABI interface / callback type coverage

Missing positive tests (fixed-size array typedef param; nested named struct param) and
negative tests (each non-C-ABI-representable type must produce a named generator error, not
a `// TODO`). The ranked mitigation designs (synthesize typedefs for anonymous sequences;
OMG C PSM companion struct for unions; fixed-width `uint16_t *` for `wstring`;
`zidl_fixed_t` for `fixed<D,S>`; opaque `ZidlMap` handle for `map`) live in
[`design/cabi-type-coverage.md`](design/cabi-type-coverage.md).

### Embedded / MicroZig / XRCE

`--profile xrce` exists and validates XRCE constraints (only `@final`, bounded strings/
sequences, no maps/optional/wstring, no TypeObject output). The Zig backend emits bounded
code on fixed-capacity `zidl_cdr.BoundedArray`. This
is the first MicroZig-enabling slice, not a complete freestanding output mode. Remaining:

1. Wire the committed `test/xrce-microzig/` compile fixture into `zig build integration-test`
   (CI runs it as separate steps today).
2. Split generated Zig runtime assumptions into a full-runtime path and a constrained
   XRCE-client path.
3. Define the no-heap writer/reader surface for MicroZig clients — bounded-field storage is
   heap-free, but CDR buffers still use the normal runtime model.
4. Audit generated code + canonical runtime APIs for freestanding compatibility.
5. Add XRCE-client fixtures exercising bounded-only IDL on embedded-friendly output.
6. Keep DDS-XRCE agent/broker work out of zidl unless codegen needs explicit hooks — zidl
   generates client-side type support only.

### Python acceleration

Benchmark representative workloads before introducing an optional native
implementation behind the existing `zidl_cdr` API.

### C# / .NET backend (`-b csharp`)

Target: `netstandard2.1` (Unity/Mono, .NET Core 3+, .NET 5–10+), C# 10+ syntax. Spec:
[IDL4 to C# v1.0 Beta (ptc/20-03-02)](https://www.omg.org/spec/IDL4-CSHARP/1.0/). Inline
CDR via `System.Buffers.BinaryPrimitives` + `Span<byte>`.

**Type mapping** (per ptc/20-03-02): `struct` → `public sealed partial class` with
auto-properties; `enum` → `enum : int`; `union` → `sealed partial class` with discriminant +
typed case accessors; `sequence<T>` → `List<T>`; `T[N]`/`T[N1][N2]` → `T[]`/`T[][]`;
`map<K,V>` → `Dictionary<TKey,TValue>`; `string`/`wstring` → `string`; `@optional` → `T?`;
module → `namespace`; `@key` → `SerializeKey`/`DeserializeKey`/`ComputeKeyHash`; no
TypeObject.

**CDR**: inline `BinaryPrimitives`-based `CdrWriter`/`CdrReader` per file; `Span<byte>` for
primitives. XCDR2 LE baseline; DHEADER/EMHEADER rules as Java.

**Steps**: mirror Python's six — (1) `src/backend/dotnet.zig` declarations; (2) `@final`
CDR + inline `CdrWriter`/`CdrReader`; (3) appendable/mutable/sequences/arrays/maps;
(4) `@key`/`DeserializeKey`/`ComputeKeyHash`/`@optional`/wstring/fixed-pt; (5) `--split-files`
+ `--dotnet-namespace <ns>` + tests + golden; (6) compile + roundtrip via `dotnet run`.

### Haskell backend (`-b haskell`) — future consideration, not scheduled

Haskell ADTs are arguably the best semantic fit for IDL types (records, sum types,
`Maybe T` for `@optional`, `Data.Text` for strings). No steps assigned. Pain points: CDR
alignment tracking needs a custom writer monad (`binary`/`cereal` don't expose byte
position); DHEADER/EMHEADER size patching is awkward in pure functional style (two-pass /
`MonadFix` / builder); `T[N]` has no native representation; `fixed<D,S>` has no standard
Haskell type; open choice between fully-inline CDR (large files, no dep) and typeclass
instances with a `zidl-hs` Hackage package.

---

## Design Tasks — not yet scoped

### Typed DataWriter/DataReader from the DDS implied IDL — investigation

DDS 1.4 defines the typed `FooDataWriter`/`FooDataReader` (and `FooTypeSupport`) as
"implied IDL": a template, commented out in `dds_dcps.idl`, with `Data` standing for each
topic type. The [zzdds plugin](plugins.md#zzdds-migration) currently generates these wrappers.

Investigate generating these from the implied IDL itself: instantiate it per topic type
(`Data` → `Foo`, `DataSeq` → `FooSeq`), run it through each backend's normal interface
mapping for the declarations, and write only the bodies (CDR encoding and the raw-op calls
into the middleware) by hand. The signatures would then follow each language's IDL mapping,
reducing the risk of signature drift. Questions to answer:

- How the hand-written bodies attach to mapping-generated declarations in each backend
  (C function definitions, C++ and Java classes implementing a generated interface, Zig).
- How the instantiated IDL handles `DataSeq` and loans, which the raw ops already cover.
- What existing generated callers (zzdds's examples, bindings and tests) have to change.

## Deferred / Out of Scope

- **DDS-RPC request/reply codegen** — a separate future `--rpc` path; architecture must not
  preclude it.
- **Non-CDR wire encodings** (XCDR↔JSON, XCDR↔XML, MQTT bridge) and DynamicType /
  DynamicData / TypeObjectFactory — belong in a DDS runtime, not zidl.

### Structural traversal

The [mutable union audit](design/mutable-union-audit.md) covers discriminator
flags, member admission, ownership and evolution defaults in C/C++/Java/Zig.
Generic skip paths only traverse the encoding. Use full validation when
accepting a message.
