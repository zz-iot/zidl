# Strings across the Zig C ABI

`strings.idl`'s interface passes strings between a Zig provider
(`provider.zig`, over the Zig backend's `--zig-generate-c-api`) and its
callers: C (`test.c`, over the C backend's header) and C++ (`test.cpp`, over
`--cpp-generate-impl`). `zig build test-c-abi-strings` runs both.

- A typedef of a bounded string or wide string (`typedef string<8> Name`)
  passes as a parameter, result or attribute the way an anonymous
  `string<N>` does: a `char *` in C, `[*:0]const u8` in Zig. Results are
  borrowed from the provider. Only a member holds one inline.
- An `out` or `inout` string is a `char **` in C and a slot in Zig
  (`*[:0]const u8`). The callee fills it with a string allocated through
  the C ABI allocator (zidl-cdr's registered one, else libc's) and frees an
  `inout` string it replaces; an empty slot is never the callee's to free.
  The export reads no `out` value C passes, turns a NULL `inout` into an
  empty string, and hands C an allocated string back, never a literal.
