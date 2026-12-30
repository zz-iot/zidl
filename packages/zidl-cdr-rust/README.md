# `zidl-cdr` (Pure-Rust XCDR1/XCDR2 Runtime)

Zero-dependency, `#![forbid(unsafe_code)]`, `no_std + alloc`-capable OMG
XCDR1/XCDR2 serialization runtime used by `zidl -b rust` generated code.

## Highlights

- **Single traversal across output modes:** `CdrWriter<O>` supports growable
  `VecOutput`, zero-allocation `FixedOutput<'a>` (`&'a mut [u8]`, ideal for
  DDS write loans), zero-allocation `CountingOutput` (exact pre-sizing), and
  streaming `KeyHashOutput` (canonical PLAIN_CDR2 big-endian + built-in RFC 1321
  MD5).
- **Zero-copy bounded reader:** `CdrReader<'a>` borrows `&'a [u8]` directly
  with explicit frame bounds (`dheader_scope`, `member_scope`, `optional_scope`),
  strict boolean/string/UTF-8 validation, and cursor-unchanged-on-error
  guarantees.
- **Lossless `fixed<D, S>`:** `Fixed<const D: u8, const S: u8>` stores all
  1..31 decimal digits exactly in `i128` with strict packed-BCD encode/decode.
- **Mutable types in either version (API 4):** `with_mutable`, `mutable_scope`
  and `skip_mutable`, with `with_emheader`, `read_member` and `member_scope`
  writing and reading parameter lists in XCDR1 (XTypes 1.3 §7.4.1.2).
- **`@try_construct` (API 5):** `CdrError::UnknownEnumerator`,
  `CdrError::cannot_construct()` and `trim_utf8`/`trim_utf16` (XTypes 1.3
  Tables 11 and 18).
- **Compile-time API compatibility:** generated code emits
  `const _: () = zidl_cdr::require_api::<N>();`, 4 when it declares `@mutable` types,
  5 when it decodes an enum or uses `@try_construct`.

## Testing

```bash
cargo test --manifest-path packages/zidl-cdr-rust/Cargo.toml
cargo test --manifest-path packages/zidl-cdr-rust/Cargo.toml --no-default-features
```
