# Python Backend and CDR Runtime Design Plan

Date: 2026-12-01. Status: implemented (`packages/zidl-cdr-python/`, `src/backend/python.zig`,
`src/backend/python_capi.zig`, and Python runtime/CDR/interface test suites).
This replaces the earlier inline-CDR Python roadmap notes in [`../roadmap.md`](../roadmap.md)
after the [shared native CDR consolidation](shared-native-cdr.md) and
[shared Java CDR runtime](java-cdr-runtime.md) delivery.

Coordinated middleware plan: `zzdds/docs/design/python-bindings-plan.md`.

---

## Decision: Shared Pure-Python CDR Runtime + Generated Traversal

Mirror [`zidl-cdr-java`](java-cdr-runtime.md) for topic serialization:

- **`packages/zidl-cdr-python/`** (importable as `zidl_cdr`) provides a small,
  pure-Python, stdlib-only CDR runtime (`struct`, `memoryview`, `bytearray`,
  `hashlib`, `decimal`).
- **`zidl -b python`** generates ordinary Python 3.10+ data types and
  schema-specific traversal methods that call into `zidl_cdr`.
- **`--no-typesupport`** output remains runtime-free (no `zidl_cdr` import).
- **`--generate-interfaces`** (for middleware C-ABI bindings such as `zzdds`)
  generates Python wrapper classes backed by a `Py_LIMITED_API` (`abi3`) C
  extension (`<stem>_py.c`), mirroring `java.zig`'s `<stem>_jni.c` architecture.
  Standalone data/CDR codegen has zero dependency on this C extension or on
  `libzidl_cdr`.

### Rationale and alternatives considered

| Approach | Benefits | Costs |
| --- | --- | --- |
| Inline CDR per generated `.py` file (old roadmap) | Zero runtime dependency | Duplicates XCDR1/XCDR2 framing, bounds, string/wstring, fixed-point, and key-hash logic into every file; every codec fix requires regenerating user code; awkward with `--split-files` |
| Thin `abi3` wrapper over native `libzidl_cdr` (Rust-style) | Single canonical native wire implementation | Standalone `zidl -b python` loses pure-Python portability and requires a multi-OS/arch wheel build; risks duplicate `zidl-cdr` symbols/allocator state alongside `libzzdds`; still pays Python-to-C call overhead per field unless user IDL compiles a C extension |
| **Shared pure-Python `zidl-cdr-python` + generated traversal (selected)** | Standalone `zidl -b python` is pure Python (`py3-none-any`), no C/Zig compiler for user IDL, stdlib C-backed `struct`/`memoryview`/`hashlib`, single place for CDR fixes and API versioning, clean separation from `libzzdds` | Separate wire implementation that must be validated against independent wire vectors and negative tests; pure-Python loop ceiling on deeply nested complex graphs |

Because generated code targets a narrow `zidl_cdr` runtime API, an optional
native-accelerated drop-in backed by `libzidl_cdr` can be introduced underneath
the same API later if representative benchmarks justify it, without changing
generated user code.

---

## Python 3.10+ Type Mapping

Target: **Python 3.10+** (`@dataclass(slots=True)`, `T | None`, `match`/`case`,
`TypeAlias`, `Final`). No OMG IDL-to-Python specification exists; follow pragmatic
Python idioms while preserving wire precision and evolution semantics.

| IDL Construct | Python Mapping | Notes |
| --- | --- | --- |
| `struct` | `@dataclass(slots=True)` | Default values from `@default` or zero/empty defaults; single inheritance via Python subclassing (`@dataclass(slots=True)`) |
| `boolean` | `bool` | Strict wire check (`0x00`/`0x01` only) |
| `octet`, `[unsigned] short/long/long long`, `int8`..`uint64` | `int` | Range-checked on serialize against exact IDL bit width and signedness |
| `float`, `double` | `float` | IEEE 754 binary32 / binary64 (`struct` `f` / `d`) |
| `long double` | Unsupported initially | Explicit generator error until portable IEEE binary128 policy is defined (see `roadmap.md`) |
| `char` / `wchar` | `str` | Length-1 validation; narrow `char` as 1 byte, `wchar` as UTF-16 code unit |
| `string` / `string<N>` | `str` | UTF-8 encoded with NUL terminator; byte/char bound enforced on both encode and decode |
| `wstring` / `wstring<N>` | `str` | UTF-16 code units matching XCDR1/XCDR2 wire rules; bound enforced on encode and decode |
| `sequence<octet>` / `octet[N]` | `bytes` | Accepts `bytes \| bytearray \| memoryview` on serialize (or normalized `bytes` on decode); avoids per-byte `list[int]` overhead |
| `sequence<T>` / `sequence<T, N>` | `list[T]` | Bound validated on serialize and before allocation on decode; bulk `struct.unpack_from` / `pack_into` fast path for primitive element types |
| `T[N]` / `T[N1][N2]` | `list[T]` / `list[list[T]]` | Exact length validated on serialize; fixed count decoded |
| `map<K, V>` / `map<K, V, N>` | `dict[K, V]` | Bound checked; duplicate keys rejected on decode (see [`map-codec-hardening.md`](map-codec-hardening.md)) |
| `enum` | `enum.IntEnum` | Override `_missing_` (or dedicated unknown-value wrapper) to preserve unknown wire integer values across decode/re-encode without raising `ValueError` |
| `bitmask` | `enum.IntFlag` | Wire width follows `@bit_bound` / underlying integer width |
| `bitset` | `@dataclass(slots=True)` | Integer fields with bit-width validation and CDR bitfield packing |
| `union` | Class with `_d` discriminator + typed arm properties | Reading an inactive arm raises `AttributeError`/`ValueError`; assigning an arm updates `_d`; preserves unknown/default arm state cleanly (see [`mutable-union-audit.md`](mutable-union-audit.md)) |
| `fixed<D, S>` | `decimal.Decimal` | Exact lossless BCD encode/decode with strict nibble, sign, digit-count, and scale validation (no `float` approximation) |
| `@optional` member | `T \| None = None` | Explicit presence flag/member omission on wire |
| `const` | Module-level `Final` binding | Typed constant value |
| `typedef` | `TypeAlias` | Preserves alias name for type checkers |
| `module` | Flat `.py` namespace class or package | Flat single `.py` by default; `--split-files` emits one `.py` per top-level named type inside module directories |
| `any`, `Object`, `ValueBase` | Unsupported for CDR | Explicit codegen error when codecs are requested; allowed under `--no-typesupport` (see [`unsupported-codec-values.md`](unsupported-codec-values.md)) |

### Package and import options

Mirror the Java backend's cross-file module options (`interface.zig`):

- `--python-package <pkg>` — root Python package prefix (e.g. `zzdds.dcps`).
- `--python-import-package <Module>=<pkg>` — maps an imported IDL module to the
  Python package it was compiled into (e.g. `DDS=zzdds.dcps` when generating
  `zzdds.idl` into `zzdds.ext`).
- `--split-files` — emits one `.py` module per top-level named declaration plus
  `__init__.py` re-exports so callers import naturally without filename
  collisions.

---

## `zidl-cdr-python` Runtime API and Wire Contract

Location: `packages/zidl-cdr-python/` (installed by `zig build python-runtime`,
distributable as a standalone `py3-none-any` wheel/sdist with no Zig or C
compiler required).

### API compatibility handshake

Generated modules call `zidl_cdr.require_api(1)` at import time (mirroring
`io.zidl.cdr.Cdr.requireApi(2)`). `API_LEVEL` is independent of the package
release version; compatible newer runtimes continue accepting older API levels,
while a too-old runtime raises a clear `RuntimeError`/`ImportError` immediately.

### Core runtime primitives

- **`CdrWriter`:**
  - Backed by a growable `bytearray` (with optional initial capacity).
  - Tracks CDR alignment origin reset immediately after the 4-byte encapsulation
    header (`pos - origin`), supporting XCDR1 (max align 8) and XCDR2 (max align
    4) in both little-endian (`<`) and big-endian (`>`).
  - Helpers: `write_encap_header`, primitive `write_*`, bulk primitive
    `write_primitive_array`, `write_bytes`, `write_string`, `write_wstring`,
    `write_fixed`, `reserve_dheader` / `patch_dheader`, `write_emheader` /
    `reserve_emheader` / `patch_emheader`, `write_optional_flag`.
- **`CdrReader`:**
  - Backed by a zero-copy `memoryview` slice with an explicit active frame limit
    (`end`) so nested `@appendable` DHEADERs, `@mutable` EMHEADER member windows,
    and `@optional` scopes cannot read past their containing boundary.
  - Helpers: `init` / `detect_encap`, primitive `read_*`, bulk
    `read_primitive_array`, `read_bytes`, `read_string` / `skip_string`,
    `read_wstring` / `skip_wstring`, `read_fixed`, `read_count(bound, elem_min_size)`
    (validates sequence/map counts against both declared bound and remaining
    frame bytes *before* allocating Python containers), `frame_scope()` (DHEADER),
    `read_member()` / `member_scope()` (EMHEADER), `optional_scope()`, and
    unknown-member skip.
  - Strict validation: `bool` accepts only `0x00`/`0x01`; strings check NUL
    termination and valid UTF-8/UTF-16; ordinary XCDR1 `@mutable` is rejected
    with `CdrUnsupportedEncodingError` (matching C/C++/Java/Zig).
- **`KeyHashWriter`:**
  - Encodes key fields in canonical PLAIN_CDR2 big-endian with zero padding.
  - Streams into the first 16 bytes + `hashlib.md5`; `final() -> bytes` returns
    zero-padded bytes when total key length ≤ 16, else the 16-byte MD5 digest.
- **Exception hierarchy:**
  - `CdrError(ValueError)` base class with subclasses `CdrTruncatedError`,
    `CdrInvalidDataError`, `CdrBoundsError`, and `CdrUnsupportedEncodingError`.
    Low-level `struct.error` or `IndexError` must never leak raw to callers.

### Generated methods on topic types

Every generated struct/union exposes a middleware-neutral CDR surface:

- `serialize(self, writer: CdrWriter) -> None` and `@classmethod deserialize(cls, reader: CdrReader) -> Self`
- Convenience wrappers: `to_cdr(self, *, xcdr: int = 2, little_endian: bool = True) -> bytes` and `@classmethod from_cdr(cls, data: bytes | bytearray | memoryview) -> Self`
- Keyed types: `serialize_key(self, writer)`, `@classmethod deserialize_key(cls, reader) -> Self`, `compute_key_hash(self) -> bytes`, `@classmethod compute_key_hash_from_cdr(cls, payload) -> bytes`, `@classmethod compute_key_hash_from_cdr_key_only(cls, payload) -> bytes`, `@classmethod project_key_from_cdr(cls, payload) -> bytes`
- Selective / checked helpers (matching C/C++/Java/Zig parity):
  - `@classmethod deserialize_selected(cls, reader, field_mask: int) -> Self`
  - `@classmethod get_field_from_cdr(cls, payload, field_name: str) -> int | float | str | None`
  - `@classmethod process_sample_from_cdr(cls, payload, key_only: bool) -> bytes` (decodes and validates complete ALIVE or key-only payload before computing and returning the key hash, matching [`checked-sample-processing.md`](checked-sample-processing.md))

No TypeObject / TypeIdentifier emission is planned for Python initially.

---

## Interface Generation (`--generate-interfaces`) via `Py_LIMITED_API` (`abi3`)

When `--generate-interfaces` is passed, `zidl -b python` generates:

1. **Python interface / wrapper modules** (`.py`, plus optional `.pyi` typing
   stubs) for IDL interfaces, callbacks, structs, enums, and constants.
2. **A `Py_LIMITED_API` (`0x030A0000`, Python 3.10+ `abi3`) C extension source**
   (`<stem>_py.c`) that `#include`s the C backend's generated header (`dcps.h`,
   `zzdds.h`) and links against the C-ABI provider library (`libzzdds`).

This mirrors `java.zig`'s `<stem>_jni.c` design and eliminates `ctypes` failure
modes:

- **Zero struct-layout or `bool`-width drift:** QoS/status structs and C enum
  widths are marshaled in C directly against the real generated C headers.
- **Single binary per OS/arch across Python 3.10+:** Targeting `Py_LIMITED_API`
  `0x030A0000` avoids per-minor-version CPython builds while still giving access
  to `PyObject`, `PyType_FromSpec`, `PyGILState_Ensure`/`Release`, `Py_BEGIN_ALLOW_THREADS`,
  and `Py_IsFinalizing()` (or `Py_IsInitialized()`).
- **Handle lifetime & cross-view identity:** Supports `@shared_c_abi_box`,
  `--handle-retire-hook`, and `--handle-retire-query`
  ([`handle-lifetime.md`](handle-lifetime.md)). Because the wrapper object is a
  C extension type (`struct ZidlPyEntity { PyObject_HEAD; void *handle; ... }`),
  the handle-retire observer can mark cached wrappers retired in pure C under a
  short C mutex **without acquiring the Python GIL**, avoiding GIL lock-order
  deadlocks and shutdown races.
- **`@standalone` and `@static`:** Generates `@classmethod` constructors/statics,
  explicit `destroy()` / `release()` methods, and deterministic `__enter__` /
  `__exit__` context-manager support (no GC-driven `__del__` destruction of
  native entities — see `zzdds/docs/design/generated-class-lifecycle-design.md`).
- **Listener upcalls (`@callback`):** Generates C trampolines that:
  - Check `!Py_IsInitialized() || Py_IsFinalizing()` before calling
    `PyGILState_Ensure()`.
  - Catch and report Python exceptions via `--listener-failure-report`
    (`zzdds_listener_invocation_failed`) instead of leaving an unhandled
    exception across the C boundary.
  - Separate per-registration `listener_data` keep-alive (released by
    `release_listener_data`) from `listener_identity` (the Python listener object
    identity for single-call concurrency exclusion).
- **Allocator parity:** Provide `--python-c-api-cdr-allocator` (mirroring
  `--java-jni-cdr-allocator`) so temporary native values built in C glue that
  are freed by generated C `<Type>_free` functions allocate through
  `zidl_cdr_alloc` when the C-ABI provider uses `--zig-generate-c-api-cdr-allocator`.
- **On-load hook:** Provide `--python-init-hook <fn>` (mirroring
  `--java-jni-onload-hook`) so a provider's hand-written runtime C module can
  register alongside the generated interface module inside one shared extension
  library.

Middleware-specific typed topic wrappers (`--generate-zzdds-wrappers`) follow the
zzdds runtime contract described in `zzdds/docs/design/python-bindings-plan.md`
(and remain a candidate for the future plugin architecture noted in
[`../roadmap.md`](../roadmap.md)).

---

## Phased Implementation and Acceptance

1. **`packages/zidl-cdr-python/` runtime + wire-vector tests.**
   Implement `CdrWriter`, `CdrReader`, `KeyHashWriter`, framing/optional scopes,
   `Decimal` BCD fixed-point, and `require_api(1)`. Validate against
   independently specified wire bytes (not only self-roundtrips) plus
   truncation, overflow, bad-bool, duplicate-map-key, invalid-UTF-8/16, and
   XCDR1-mutable-rejection tests.
2. **Minimal `-b python` backend (`src/backend/python.zig`).**
   Emit declarations (`--no-typesupport`) and CDR codecs for `@final` structs,
   primitives, strings, `bytes`, enums (including unknown-value preservation),
   and unions, with unit tests and golden outputs.
3. **Full CDR feature parity & cross-backend wire interop.**
   Add `@appendable`/`@mutable`, bounded/unbounded sequences/arrays/maps,
   `@optional`, `wstring`, `fixed<D,S>`, `@key` / `compute_key_hash*` /
   `project_key_from_cdr`, `deserialize_selected` / `get_field_from_cdr`, and
   `process_sample_from_cdr`. Verify byte-for-byte wire agreement against
   `zidl-cdr` (C/Zig) and `zidl-cdr-java` in `zig build integration-test`.
4. **Packaging modes (`--split-files`, `--python-package`, `--python-import-package`).**
   Verify single-file and split-file output parity across cross-file IDL imports
   (matching the Java output-parity bar in
   [`java-cdr-output-parity.md`](java-cdr-output-parity.md)).
5. **`--generate-interfaces` (`Py_LIMITED_API` `abi3` C extension).**
   Emit Python wrapper modules + `<stem>_py.c` with `@shared_c_abi_box`,
   `@standalone`, `@static`, `@callback` trampolines, and handle retirement.
   Validate with a compiled-and-linked integration suite under
   `test/integration/python/` (mirroring `test/integration/java/`) testing real
   C-ABI calls, listener upcalls from a native thread, retirement/address reuse,
   and exception reporting — not just text goldens.

No public `zidl-cdr-python` PyPI publication is promised until steps 1–4 pass
independent wire-vector and cross-backend validation; `zzdds` consumption begins
after step 5.
