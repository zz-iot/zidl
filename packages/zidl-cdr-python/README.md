# zidl-cdr-python

A standalone pure-Python CDR/XCDR runtime (`zidl_cdr`), with no native library,
C compiler, Zig toolchain, or third-party runtime dependencies. Requires Python 3.10+.

API 1 supplies alignment-tracking `CdrWriter` and bounded `CdrReader`, XCDR1 and
XCDR2 encapsulation headers (little-endian and big-endian), bulk primitive array
helpers, `bytes` octet sequences, strict UTF-8 `string` and UTF-16 `wstring`
helpers, lossless `decimal.Decimal` BCD `fixed<D,S>`, DHEADER / EMHEADER /
`@optional` framing scopes, canonical RTPS `KeyHashWriter`, and structured
`CdrError` exceptions.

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

Generated Python modules call `zidl_cdr.require_api(1)` at import time.
`API_LEVEL` is the highest supported generated API level and is tracked
independently from the package release version. `--no-typesupport` output remains
runtime-free.
