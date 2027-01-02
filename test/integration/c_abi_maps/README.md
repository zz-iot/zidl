# Maps across the Zig C ABI

`maps.idl`'s interface passes maps between a Zig provider (`provider.zig`,
over the Zig backend's `--zig-generate-c-api`) and its callers: C (`test.c`,
over the C backend's header), C++ (`test.cpp`, over `--cpp-generate-impl`)
Rust (`test.rs`), Python (`test.py`) and Java (`MapsTest.java`, through a
JNI shim, `java_shim.c`), all over `--generate-interfaces`.
`layout.zig` checks each Zig type that crosses against the translated C
header, as `../c_abi_mirrors` does. `anon.idl` passes anonymous maps as
parameters and results, which Java does not yet, so they have a provider of
their own (`anon_provider.zig`), called from C (`test_anon.c`) and Rust
(`test_anon.rs`); its `Seen` listener checks Rust's listener bridge
compiles. `zig build test-c-abi-maps` runs them
all; Rust's needs `rustc`, Python's `python3` and its headers (and neither
runs on Windows), Java's a JDK.

C holds a map as a sequence of key/value entries (`{Map}` or, anonymous,
`zidl_map_{K}_{V}_map`). Zig's is a hash map, so a map crosses as a mirror:
`{Map}CAbi` for a typedef, `ZidlMap{N}CAbi` for the anonymous map types a
file uses, each over `{…}_zidlEntryCAbi`, the mirror of a native entry
struct, with the same converters (`{…}FromCAbi`, `{…}ToCAbi`, `{…}CAbiFree`)
as a struct's mirror. A key C repeats keeps its first value; entries come
back in the map's order. A typedef's `_free` export frees C's value.

Rust's `BTreeMap` crosses as a `CSeq<CMapEntry<K, V>>`, in key order; a key
C repeats keeps its first value, as in Zig. Python's `dict` crosses the same
way, in its insertion order; the `dict` an `out` or `inout` parameter passes
is updated in place, as a list is for a sequence. Java's `java.util.Map`
crosses the same way, in its iteration order; a new one is a
`LinkedHashMap`, and an `out` or `inout` map typedef's entries are replaced
in place. A key C repeats keeps its first value. As with sequences, Java
passes a map parameter or result only through a typedef.
