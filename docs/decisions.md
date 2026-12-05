# zidl — Design Decisions

Stable decisions with rationale. These are invariants that new code should not
inadvertently violate. For current status see [`implementation_status.md`](implementation_status.md);
for planned work see [`roadmap.md`](roadmap.md); for shipped changes see
[`../CHANGELOG.md`](../CHANGELOG.md).

---

## CDR runtime

**Planned consolidation: one native core in Zig, with direct Zig and C ABI
interfaces.** Preserve the required capabilities of both existing codecs; do not
route native Zig through the C ABI. See the scope, compatibility constraints and
acceptance requirements in [Shared native CDR core](design/shared-native-cdr.md).
This is an agreed direction, not a claim that the migration has shipped.

**Writers and readers come from one generic source, with compile-time fast
instances and one run-time instance.** Encoding, byte order and output mode are
each fixed at compile time or chosen at run time. A compile-time `FastSet` at
each use selects the fast set (default XCDR1-LE and XCDR2-LE); the run-time instance is always
built. Output is counting or fixed-buffer only: callers count, then write into
an exact-size buffer, and treat a length mismatch as an error. The C ABI
exposes only the run-time instance: per-instance C entry points measured 10–15%
faster than a run-time ABI that stores in Zig, not enough for a copy of every
generated C/C++ serializer per instance. See
[Specialized CDR instances](design/cdr-specialized-instances.md) for the
measurements and rationale.

**Java retains its own codec, with common helpers moving to a shared Java
runtime.** Generated code continues to traverse Java values. Application builds
using prebuilt tools and native libraries must not require C or Zig compilers.
See [Shared Java CDR runtime](design/java-cdr-runtime.md) for rationale,
alternatives and migration questions.

**The user-supplied CDR allocator (`zidl_cdr_set_allocator`) is process-wide, not
per-reader.** A decoded unbounded `string`/`sequence` field is later freed by a generated
`{Type}_free()`-adjacent function that has no `ZidlCdrReader` or other per-call context in
scope — there is nowhere to record "which allocator made this" without growing every
generated struct with an extra field (an ABI break) or changing every `_free()` call site's
signature. A single global set once at startup (SQLite's `sqlite3_config` model) avoids
both. The accepted limitation: two topic types, or two participants, cannot use two
different CDR-layer allocators. Whether a DDS implementation needs this un-closed is an open
roadmap design task (allocator scoping).

**`zidl_cdr_free_str` / `_free_wstr` reconstruct the original allocation size.** A bare
`char *` / `uint16_t *` field has nowhere to store its length, so `_free_str` uses
`strlen(s) + 1` and `_free_wstr` scans to the NUL wchar. This is exact, not approximate,
because `zidl_cdr_read_string` rejects any decoded content with an embedded NUL before the
final one — so a size-class or slab allocator never receives a short size on free. Sequence
frees use the already-stored `_maximum * sizeof(elem)`.

**Every `zidl_cdr_alloc` call requests 8-byte alignment** — provably sufficient for any IDL
scalar, and cheap enough that per-type alignment tracking isn't worth it. The Zig adapter
(`zidl_bindings.toAllocator`) requests the type's alignment but at least 8, so a block the
generated C code allocates and the generated Zig code frees (or the other way round) carries
one alignment throughout, which an allocator checking it on free needs.

## Backend policy

**Generated C++ retains STL/PMR containers; generated C is the exception-free
alternative for C++ applications.** Keep the existing C++ language mapping and
custom-allocation support through PMR. Codecs translate the documented storage
exceptions into integer errors when exceptions are enabled; compiling without
exceptions does not make STL/PMR exhaustion recoverable. Applications requiring
exception-free checked allocation failure should use generated C values and
codecs directly from C++. Improve C coverage of IDL features (including the
currently unsupported `map<K,V>`) as part of correctness and robustness work.
Custom or external C++ containers, and a preallocated-only C++ mapping, are outside
this series. Investigate a different mapping separately only for an actual
consumer requirement. See the [codec contract](design/cpp-codec-allocation.md).

**IDL `interface`/`impl` policy is not baked into zidl core — until a plugin architecture
exists, it lands as blind mechanism-only flags.** `--cpp-impl-override` / `--cpp-impl-include`
substitute a concrete class name without zidl parsing or validating a second IDL file.
Inferring "which concrete class backs interface X" from another IDL file is exactly the kind
of policy a future implementation-owned plugin should own; building it into core now would
have to be unwound later. See roadmap "Plugin architecture".

**Cross-module entity flattening is scoped to the Java and C++ backends.** `ir.build` fills
an imported unit's own skeletons from its own AST (`buildWithImportedUnits`/`ImportedUnit`) so
a `@callback interface` inheriting a cross-module base gets its real member list. For entity
interfaces, `resetNonCallbackInterfaces` undoes that fill unless the backend asks for it
(`fill_entity_bases`). Java and C++ do: their concrete classes implement every inherited
operation, a cross-module base's included, by converting the handle to that base's view (an
extension such as `zzdds::DataReader : DDS::DataReader` is then concrete without a
hand-written subclass). The other backends keep the reset: for them the fill would only grow
providers' hand-written Zig vtable literals and member lists that nothing asks for.

**Quoted IDL imports are resolved recursively.** Each declaration is resolved relative
to the importing file before searching the `-I` directories. The compiler tracks canonical
paths to load shared dependencies once and diagnose cycles. Imported ASTs reach the IR
builder in dependency order. C and C++ headers refer to the generated file stems, including
when multiple files reopen the same IDL module. Java, Python, and Zig still use a
single generated namespace per imported module, so separately generated files that
reopen a module are supported together by the C and C++ generators.

**PL_CDR (RTPS ParameterList) codegen is Zig-backend-only, by design.** `--zig-pl-cdr` is
ignored by every other backend, and that is correct: RTPS wire-level SPDP/SEDP encode/decode
runs entirely inside a DDS implementation's Zig core and never crosses the C-ABI. By the
time a binding sees discovery data it is an ordinary decoded `@final` struct. Re-raise only
if a non-Zig program needs to implement RTPS wire discovery directly.

**PL_CDR decode has a strictness `mode` and an opt-in lossless-retention mode.**
`deserializeFromPlCdr` takes `mode: zidl_cdr.PlMode` — `.lenient` (tolerate a truncated tail
/ missing sentinel / misaligned length, as a hand-rolled RTPS parser does) or `.strict`
(typed errors for those plus an unknown must-understand PID and a repeated singleton PID).
`@pl_retain_unknown` on the struct additionally keeps every unmodelled parameter verbatim
(`unknown_params`) and replays it on re-encode. Both exist so a DDS core can adopt the
generated codec for real discovery traffic — lenient for its own LAN, strict for an
untrusted peer — and so a store-and-forward consumer (a discovery broker, an inspection
tool) round-trips vendor extensions and not-yet-modelled QoS without corrupting them. The
lossless requirement is why the codec is generated from a dedicated `@mutable` IDL rather
than reusing the `@final` DDS QoS structs.

**`--c-no-free` is scoped to `{Type}_free` only, not folded into `--no-typesupport`.**
`serialize`/`deserialize`/`skip` had no symbol collision to avoid in the motivating case
(a consumer that already exports `{Type}_free` from elsewhere); suppressing them too would
be a bigger hammer than the problem.

## C-ABI entity identity

**C-ABI cross-view identity is fixed at the box representation, not with a return-side
type-recovery cascade.** A parallel "try each concrete subclass" cascade for return values
(mirroring `collectBaseImplementors` for parameters) would duplicate machinery to solve a
problem better solved by not creating divergent boxes. Instead, `@shared_c_abi_box`-annotated
interfaces emit a nested `CAbiViews` struct so every primary-base ancestor view shares one
cached box; `unboxAsView` reads `.flat_vtable` back out. C++'s `_getOrCreate` and Java's box
cache then get unified identity for free because they key off the (now-identical) raw handle
value. See `design/binding-c-abi-identity.md`.

**Secondary bases do not get shared-box identity.** `Topic : Entity, TopicDescription` —
`TopicDescription` is the second listed base, so `Topic` keeps an independently-cached box
for that view. `extern struct` first-field-at-offset-0 nesting only composes along the
primary/first-listed base chain, and raw-pointer vtable reinterpretation is unsafe across a
base boundary once trailing synthetic slots (`deinit`/`get_c_abi_handle`/`as_{Base}`) shift
offsets. Not a regression — no reported identity bug on `Topic`'s `TopicDescription` view.

**Listener registration has no shared identity across entities.** `writer.zig` (and the
other entity impls) copy a listener struct's function-pointer *values* into per-entity
storage (`listener_ex_box`); there is one storage slot per entity, always holding the wider
`Ex` shape, widened/narrowed in place. A binding's callback-object keep-alive registry must
therefore be keyed **per registration** (per `set_listener` / `create_*` call), not per
listener-object identity — a dict keyed by listener identity drops the keep-alive for the
first entity's registration while a second entity still needs it.
