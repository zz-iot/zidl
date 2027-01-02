# Maps across the Zig C ABI

`maps.idl`'s interface passes maps between a Zig provider (`provider.zig`,
over the Zig backend's `--zig-generate-c-api`) and its callers: C (`test.c`,
over the C backend's header) and C++ (`test.cpp`, over `--cpp-generate-impl`). `layout.zig` checks each Zig type that crosses against the
translated C header, as `../c_abi_mirrors` does. `zig build test-c-abi-maps`
runs all three.

C holds a map as a sequence of key/value entries (`{Map}` or, anonymous,
`zidl_map_{K}_{V}_map`). Zig's is a hash map, so a map crosses as a mirror:
`{Map}CAbi` for a typedef, `ZidlMap{N}CAbi` for the anonymous map types a
file uses, each over `{…}_zidlEntryCAbi`, the mirror of a native entry
struct, with the same converters (`{…}FromCAbi`, `{…}ToCAbi`, `{…}CAbiFree`)
as a struct's mirror. A key C repeats keeps its first value; entries come
back in the map's order. A typedef's `_free` export frees C's value.
