# Unsupported codec values

Standalone generated codecs map IDL `long double` to lossless IEEE binary128.
Java middleware wrappers and Zig C ABI generation report
`UnsupportedLongDoubleCdrValue` pending binary128 conversion at those boundaries. C map values still have separate
restrictions. Constants and standalone aliases do not introduce codec roots.
Aliases reached from encoded fields receive value-family validation.

`UnsupportedZigMapKey` rejects key representations the current Zig mapping
cannot hash with correct content semantics: bounded narrow strings, wide
strings, floating-point and unsupported aggregate/container keys. This check
also applies without codecs because those declarations instantiate unsupported
containers. Narrow unbounded strings, including aliases, use string-content
hashing; integer, boolean, character, enum and bitmask keys retain their mapping.
Other backends' supported string-key representations are unaffected.

Validation traverses aliases, collections and aggregate payloads before output,
including split-file entry points. `test-codec-diagnostics` checks CLI failures
leave no partial files and declaration-only long-double output still succeeds.
These errors complement the existing native dynamic/opaque diagnostics; they
are not a complete audit of every unsupported IDL feature.
