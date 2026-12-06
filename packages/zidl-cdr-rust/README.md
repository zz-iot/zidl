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
- **Compile-time API compatibility:** generated code emits
  `const _: () = zidl_cdr::require_api::<1>();`.

## Testing

```bash
cargo test --manifest-path packages/zidl-cdr-rust/Cargo.toml
cargo test --manifest-path packages/zidl-cdr-rust/Cargo.toml --no-default-features
```
