# zidl-cdr-python

A standalone pure-Python CDR/XCDR runtime (`zidl_cdr`), with no native library,
C compiler, Zig toolchain, or third-party runtime dependencies. Requires Python 3.10+.

API 1 supplies alignment-tracking `CdrWriter` and bounded `CdrReader`, XCDR1 and
XCDR2 encapsulation headers (little-endian and big-endian), bulk primitive array
helpers, `bytes` octet sequences, strict UTF-8 `string` and UTF-16 `wstring`
helpers, lossless `decimal.Decimal` BCD `fixed<D,S>`, DHEADER / EMHEADER /
`@optional` framing scopes, canonical RTPS `KeyHashWriter`, and structured
`CdrError` exceptions.

API 4 frames mutable structs and unions in either version: `CdrWriter.mutable`,
`CdrReader.mutable_scope` and `skip_mutable`, with `emheader`, `read_member` and
`member_scope` writing and reading parameter lists in XCDR1 (XTypes 1.3
§7.4.1.2). XCDR1 mutable types get the PL_CDR encapsulation identifier.

API 5 supplies `@try_construct` decoding (XTypes 1.3 Tables 11 and 18):
`CdrUnknownEnumeratorError`, `CANNOT_CONSTRUCT_ERRORS`, `CdrReader.rewind`, and
`read_string_trimmed`/`read_wstring_trimmed`.

## Build and test

```sh
python3 packages/zidl-cdr-python/build.py wheel --output zidl_cdr.whl
python3 packages/zidl-cdr-python/test.py
```

`zig build python-runtime --prefix <install>` builds and installs a reproducible
`py3-none-any` wheel under `<install>/share/python/`. `zig build test-python-runtime`
(also run by `zig build test` when `python3` is available) runs the unit,
independent wire-vector, negative-input, and reproducible-packaging tests.

## Compatibility handshake

Generated Python modules call `zidl_cdr.require_api(N)` at import time: 1 by
default, 3 for bulk `long double` helpers, 4 when they declare `@mutable` types.
`API_LEVEL` is the highest supported generated API level and is tracked
independently from the package release version. `--no-typesupport` output remains
runtime-free.
