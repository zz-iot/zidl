# Interface handles inside values across the Zig C ABI

`ifaces.idl`'s `Registry` passes values holding `Node` handles between a Zig
provider (`provider.zig`, over the Zig backend's `--zig-generate-c-api`) and
callers in every other binding: C (`test.c`, over the C backend's header),
C++ (`test.cpp`, over `--cpp-generate-impl`), Java (`IfacesTest.java`, over
the JNI bridge), Python (`test.py`, over its abi3 extension) and Rust
(`test.rs`): a struct with a handle,
a sequence of handles, a map of them and an array of them as members, a map
typedef, and a union with a handle case and a sequence case, in every
parameter direction. `layout.zig` checks each Zig type that crosses against
the translated C header, as `../c_abi_mirrors` does. `zig build
test-c-abi-interfaces` runs them.

Zig holds an interface value as a fat pointer (`{ptr, vtable}`); C holds the
entity's handle. A value holding one crosses as a mirror whose field is the
handle (`?*anyopaque`): `{T}ToCAbi` stores the entity's own
`get_c_abi_handle`, and NULL for the provider's nil. `{T}FromCAbi` takes the
provider as its first argument (`comptime P: type`), since a NULL handle
becomes `P.nil(I)`, as a NULL parameter does; the export layer passes its
own. Handles are borrowed: neither side's `_free` releases an entity. A
listener can't take a value holding an interface yet: its thunk has no
provider.
