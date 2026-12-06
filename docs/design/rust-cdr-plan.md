# Rust Backend and Pure-Rust CDR Runtime Design Plan

Date: 2026-12-03. Status: implemented (Phases 1–5 complete and verified under `zig build test`).
This supersedes the 2026-11-12 C-ABI wrapper proposal after the
[pure-Python CDR runtime](python-cdr-plan.md) proved the clean separation between
a native-language CDR runtime and a C-ABI middleware binding, and after
re-evaluating FFI call overhead, Cargo packaging, and safety ergonomics in Rust.

Coordinated middleware plan: `zzdds/docs/design/rust-bindings-plan.md`.

---

## Decision: Pure-Rust `zidl-cdr` Crate + Generated Traversal

Mirror [`zidl-cdr-python`](python-cdr-plan.md) and [`zidl-cdr-java`](java-cdr-runtime.md)
for topic serialization:

- **`packages/zidl-cdr-rust/`** (crate `zidl-cdr`, library `zidl_cdr`) provides a
  small, pure-Rust, zero-dependency, `#![forbid(unsafe_code)]` XCDR1/XCDR2 runtime
  with compile-time / generic output targets (`Vec<u8>`, fixed `&mut [u8]`,
  zero-allocation `Counting`, and streaming `KeyHashWriter`).
- **`zidl -b rust`** generates ordinary owned Rust types and schema-specific
  traversal methods targeting `zidl_cdr`.
- **`--no-typesupport`** output remains runtime-free (no `zidl_cdr` dependency).
- **`--generate-interfaces`** (for C-ABI middleware bindings such as `zzdds`)
  generates safe Rust interface/callback wrappers backed by `extern "C"` bindings
  linking the provider's C-ABI library (`libzzdds`). Standalone topic/CDR codegen
  has zero dependency on C/Zig toolchains, `build.rs`, or `libzidl_cdr`.

### Rationale and alternatives considered

| Approach | Benefits | Costs |
| --- | --- | --- |
| Safe Rust wrapper over `libzidl_cdr` C ABI (2026-11-12 proposal) | Single canonical native wire implementation | Cannot inline scalar reads/writes across `extern "C"` into a prebuilt Zig `.a`; standalone Cargo builds require platform/ABI-matched prebuilt `libzidl_cdr.a` and risk duplicate `zidl_cdr_*` symbols alongside `libzzdds`; `#[repr(C)]` layout probes + `unsafe` friction (`&mut []` non-null vs `NULL` counting mode, process-wide `ZidlAllocator`, lossy `f64` fixed-point); opaque to Miri |
| **Pure-Rust `zidl-cdr` crate + generated traversal (selected)** | Zero-dependency, `#![forbid(unsafe_code)]`, `no_std + alloc`-friendly Cargo crate; full compiler inlining into generated `serialize`/`deserialize`; zero-copy `CdrReader<'a>` and `FixedBuf<'a>` directly over DDS raw loans; lossless 31-digit `Fixed<D, S>` on `i128`; Miri-testable; zero symbol collision with `libzzdds` | Separate wire implementation (~1,200–1,500 LOC) that must be validated against independent wire vectors, negative-input tests, and cross-backend byte-for-byte parity with `zidl-cdr` (Zig/C), `zidl-cdr-java`, and `zidl-cdr-python` |

---

## Rust Type Mapping

Target: **Rust 2021 edition** (MSRV 1.80+, verified on `rustc 1.85+`). No official
OMG IDL4-to-Rust specification exists; follow idiomatic owned Rust types while
preserving wire precision, unknown enum/union discriminants, and XCDR evolution
semantics.

| IDL Construct | Rust Mapping | Notes |
| --- | --- | --- |
| `struct` | `pub struct Name` | `#[derive(Clone, Debug, PartialEq, Default)]` (plus `Eq`/`Hash`/`Copy` where valid); single inheritance embedded via `pub base: Base` (or flattened fields — decided in Phase 2) |
| `boolean` | `bool` | Strict wire check (`0x00`/`0x01` only) |
| `octet`, `int8`..`uint64`, `short`/`long`/`long long` | `u8`, `i8`, `i16`, `u16`, `i32`, `u32`, `i64`, `u64` | Exact-width Rust primitives |
| `float`, `double` | `f32`, `f64` | IEEE 754 binary32 / binary64 (`from_le_bytes`/`from_be_bytes`) |
| `long double` | Unsupported initially | Explicit generator error until portable IEEE binary128 policy is defined (see `roadmap.md`) |
| `char` | `u8` (or `char` checked `<= 0xFF`) | Narrow 1-byte CDR `char`; exact mapping finalized in Phase 2 |
| `wchar` | `u16` | 16-bit UTF-16 code unit matching XCDR1/XCDR2 wire rules |
| `string` / `string<N>` | `String` | Validated UTF-8, NUL-terminated on wire; byte bound `N` enforced on encode and decode |
| `wstring` / `wstring<N>` | `Vec<u16>` or `String` | UTF-16 code units with u32 byte count (no NUL/BOM); exact unpaired-surrogate vs `String` policy finalized in Phase 2 (runtime provides both UTF-16 `Vec<u16>` and validated `String` helpers) |
| `sequence<octet>` / `sequence<T>` / `sequence<T, N>` | `Vec<u8>` / `Vec<T>` | Bound `N` validated on encode and before allocation on decode (also checked against remaining frame bytes) |
| `T[N]` / `T[N1][N2]` | `[T; N]` / `[[T; N2]; N1]` | Exact fixed-size Rust arrays (`Default` generated manually when `N > 32` if needed) |
| `map<K, V>` / `map<K, V, N>` | `BTreeMap<K, V>` | Deterministic wire order, works in `no_std + alloc`; bound checked; duplicate keys rejected on decode ([`map-codec-hardening.md`](map-codec-hardening.md)) |
| `enum` | `#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)] pub enum Name { ..., Unknown(i32) }` (or newtype `pub struct Name(pub i32)` with associated `const`s) | Must preserve unknown wire integer values across decode/re-encode without failing; exact ergonomics chosen in Phase 2 |
| `bitmask` | Newtype `pub struct Name(pub uN)` with bit `const`s & bitwise ops | Wire width follows `@bit_bound` / underlying integer width |
| `bitset` | `pub struct Name` with typed integer fields | Bit-width validation and CDR bitfield packing |
| `union` | `pub struct Name` with discriminant + enum payload (or `pub enum` with `Unknown(Disc)`) | Preserves unknown/default discriminant state and mutable-union admission semantics ([`mutable-union-audit.md`](mutable-union-audit.md)) |
| `fixed<D, S>` | `zidl_cdr::Fixed<D, S>` | Exact lossless packed-BCD type backed by `i128` (supports all 1..31 decimal digits; `Copy`, `Eq`, `Ord`, `Display`, `FromStr`) |
| `@optional` member | `Option<T>` | Explicit presence flag (XCDR2) or extended parameter header (XCDR1) |
| `const` | `pub const NAME: T = ...;` | Typed Rust constant |
| `typedef` | `pub type Alias = Target;` | Standard Rust type alias |
| `module` | `pub mod name { ... }` | Single `.rs` file by default; `--split-files` emits module tree (`mod.rs` + per-type `.rs`) |
| `any`, `Object`, `ValueBase` | Unsupported for CDR | Explicit codegen error when codecs are requested; allowed under `--no-typesupport` ([`unsupported-codec-values.md`](unsupported-codec-values.md)) |

---

## `zidl-cdr` Pure-Rust Runtime API and Wire Contract

Location: `packages/zidl-cdr-rust/` (Cargo crate `zidl-cdr`, `#![forbid(unsafe_code)]`,
zero external dependencies, `no_std + alloc`-ready).

### API compatibility handshake

Generated modules call `const _: () = zidl_cdr::require_api::<1>();` at compile
time (mirroring `zidl_cdr.require_api(1)` in Python and `Cdr.requireApi(2)` in
Java). Compatible newer runtimes accept older API levels while a too-old runtime
fails compilation immediately with a clear error.

### Core runtime primitives

- **Output targets (`CdrOutput` trait) & `CdrWriter<O>`:**
  - `VecOutput` (`Vec<u8>`): growable buffer for ergonomic `to_cdr()`.
  - `FixedOutput<'a>` (`&'a mut [u8]`): zero-allocation fixed-capacity writer for
    DDS write loans (`loan_raw` / `publish_loan_raw`) and stack buffers; returns
    `CdrError::Overflow` if full.
  - `CountingOutput`: tracks exact byte count and alignment without storing bytes
    or allocating — enables count-then-write into exact loans and canonical XCDR2
    key-collection DHEADER sizing.
  - Tracks CDR alignment origin reset after the 4-byte encapsulation header
    (`len - origin`), supporting XCDR1 (max align 8) and XCDR2 (max align 4) in
    both little-endian and big-endian.
  - Helpers: `write_encap_header`, primitive `write_*`, bulk primitive slices
    `write_primitive_slice` / `write_raw_bytes` / `write_octet_sequence`,
    `write_string` / `write_wstring`, `write_fixed`, `reserve_dheader` /
    `patch_dheader` / `with_dheader` / `with_dheader_if_xcdr2`,
    `write_emheader_fixed` / `reserve_emheader` / `patch_emheader` / `with_emheader`,
    `with_optional`, and `require_xcdr2_mutable`.
- **`CdrReader<'a>`:**
  - Borrows immutable `&'a [u8]` directly (zero-copy over DDS raw-loan slices)
    with an explicit active frame limit (`end`) and alignment origin (`origin`).
  - Cursor-unchanged-on-error guarantee for bounded reads, count checks, string
    validation, and EMHEADER decoding.
  - Helpers: `from_bytes` (parses 4-byte encap header), primitive `read_*`,
    `read_raw_bytes` (returns `&'a [u8]`), `read_octet_sequence`, `read_count`
    (validates against declared bound *and* remaining frame bytes before
    allocation), `read_primitive_vec` / `read_primitive_array`,
    `read_str` (zero-copy `&'a str`) / `read_string` / `skip_string`,
    `read_wstring` / `read_wstring_units` / `skip_wstring`, `read_fixed`,
    `dheader_scope` / `dheader_scope_if_xcdr2`, `read_member` (`EmHeader`) /
    `member_scope`, `optional_scope`, `check_trailing_padding`, and
    `require_xcdr2_mutable`.
  - Strict validation: `bool` accepts only `0x00`/`0x01`; strings reject zero
    length, missing NUL, embedded NUL, and invalid UTF-8; ordinary XCDR1
    `@mutable` is rejected with `CdrError::UnsupportedEncoding` (matching
    C/C++/Java/Zig/Python).
- **`KeyHashWriter`:**
  - Implements canonical PLAIN_CDR2 big-endian key serialization with zero heap
    allocation: keeps the first 16 bytes inline and streams all bytes into a
    built-in pure-Rust RFC 1321 MD5 hasher.
  - Supports nested key collections via `CountingOutput` DHEADER pre-sizing.
  - `final_hash(force_md5: bool) -> [u8; 16]` returns zero-padded bytes when
    total length `<= 16` and `!force_md5`, else the 16-byte MD5 digest.
- **`Fixed<const D: u8, const S: u8>`:**
  - Lossless packed-BCD fixed-point backed by `i128` for `1 <= D <= 31`, `S <= D`.
  - Strict nibble/sign/leading-pad validation on decode; negative zero normalizes
    to positive sign nibble `0xC` on encode.
- **`CdrError`:**
  - Explicit enum (`Overflow`, `Truncated`, `InvalidData`, `Bounds`,
    `UnsupportedEncoding`) implementing `Display` and `Error` (`core::error::Error`).

### Generated methods on topic types

Every generated struct/union exposes a middleware-neutral CDR surface:

- `serialize<O: CdrOutput>(&self, w: &mut CdrWriter<O>) -> Result<(), CdrError>` and
  `deserialize(r: &mut CdrReader<'_>) -> Result<Self, CdrError>`
- Convenience wrappers: `to_cdr(xcdr, order) -> Result<Vec<u8>, CdrError>`,
  `to_cdr_into(&self, buf: &mut [u8], xcdr, order) -> Result<usize, CdrError>`,
  `cdr_size(&self, xcdr, order) -> Result<usize, CdrError>`, and
  `from_cdr(data: &[u8]) -> Result<Self, CdrError>`
- Keyed types: `serialize_key(&self, w: &mut KeyHashWriter)`, `deserialize_key`,
  `compute_key_hash(&self) -> Result<[u8; 16], CdrError>`,
  `compute_key_hash_from_cdr(payload: &[u8]) -> Result<[u8; 16], CdrError>`,
  `compute_key_hash_from_cdr_key_only(payload: &[u8]) -> Result<[u8; 16], CdrError>`,
  `project_key_from_cdr(payload: &[u8]) -> Result<Vec<u8>, CdrError>`
- Selective / checked helpers (matching C/C++/Java/Zig/Python parity):
  - `deserialize_selected(r: &mut CdrReader<'_>, field_mask: u64) -> Result<Self, CdrError>`
  - `get_field_from_cdr(payload: &[u8], field_name: &str) -> Result<Option<FilterFieldValue>, CdrError>`
  - `process_sample_from_cdr(payload: &[u8], key_only: bool) -> Result<[u8; 16], CdrError>`

No TypeObject / TypeIdentifier emission is planned for Rust initially.

---

## Interface Generation (`--generate-interfaces`) via C ABI

When `--generate-interfaces` is passed, `zidl -b rust` generates:

1. **Raw FFI declarations (`*_sys.rs` or internal `ffi` module)** matching the C
   backend's generated headers (`dcps.h`, `zzdds.h`) — validated against compiled
   C layout/size/offset probes during CI testing (not required in downstream user
   builds).
2. **Safe Rust wrapper types & listener traits (`*.rs`)** providing:
   - Entity handle wrappers with `@shared_c_abi_box` identity,
     `--handle-retire-hook` / `--handle-retire-query` integration, and explicit
     entity deletion (no implicit `Drop` of DDS entities; `@standalone` owners
     expose explicit `destroy`/`release` plus safe RAII where appropriate).
   - `@callback` listener traits with `std::panic::catch_unwind` at every
     `extern "C"` trampoline boundary and `--listener-failure-report` reporting
     so Rust panics never unwind across C FFI.
   - Separate per-registration `listener_data` keep-alive (released via
     `release_listener_data`) and stable `listener_identity` for single-call
     concurrency exclusion.
   - Explicit `ReturnCode` error preservation (never folding `ALREADY_DELETED` or
     `ERROR` into `Option::None`).

Middleware-specific typed topic wrappers (`--generate-zzdds-wrappers`) follow
`zzdds/docs/design/rust-bindings-plan.md` (and remain a candidate for the future
plugin architecture noted in [`../roadmap.md`](../roadmap.md)).

---

## Phased Implementation and Acceptance

1. **`packages/zidl-cdr-rust/` pure-Rust runtime + wire-vector tests.**
   Implement `CdrWriter<O>` (`VecOutput`, `FixedOutput`, `CountingOutput`),
   `CdrReader<'a>`, `KeyHashWriter` (with built-in RFC 1321 MD5), `Fixed<D, S>`,
   framing/optional scopes, and `require_api::<1>()`. Validate with `cargo test`
   (wired into `zidl/build.zig` as `test-rust-runtime`) against independently
   specified wire bytes, truncation, overflow, bad-bool, invalid-UTF-8,
   EMHEADER/DHEADER bounds, XCDR1-optional, XCDR1-mutable rejection, and
   compile-fail/lifetime checks.
2. **Minimal `-b rust` backend (`src/backend/rust.zig`).**
   Emit declarations (`--no-typesupport`) and CDR codecs for `@final` structs,
   primitives, strings, byte sequences, enums (preserving unknown wire values),
   and unions, with unit tests and golden outputs.
3. **Full CDR feature parity & cross-backend wire interop.**
   Add `@appendable`/`@mutable`, bounded/unbounded sequences/arrays/`BTreeMap`
   maps, `@optional`, `wstring`, `fixed<D,S>`, `@key` / `compute_key_hash*` /
   `project_key_from_cdr`, `deserialize_selected` / `get_field_from_cdr`, and
   `process_sample_from_cdr`. Verify byte-for-byte wire agreement against
   `zidl-cdr` (C/Zig), `zidl-cdr-java`, and `zidl-cdr-python` in
   `zig build test` / `integration-test`.
4. **Packaging modes (`--split-files`, `--rust-module` / import mapping).**
   Verify single-file and split-file output parity across cross-file IDL imports.
5. **`--generate-interfaces` (C-ABI FFI + safe wrappers).**
   Emit Rust `ffi` declarations + safe wrappers with `@shared_c_abi_box`,
   `@standalone`, `@static`, `@callback` panic-safe trampolines, and handle
   retirement. Validate with a compiled-and-linked integration suite under
   `test/integration/rust/` (mirroring `test/integration/python/` and
   `test/integration/java/`) plus C-compiler ABI layout verification probes.

No crates.io publication is promised until steps 1–4 pass independent
wire-vector and cross-backend validation; `zzdds` consumption begins after step 5.
