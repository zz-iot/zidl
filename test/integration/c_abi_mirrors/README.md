# C-ABI mirrors

`zig build test-c-abi-mirrors` generates `mirrors.idl` twice, as a Zig provider
(`-b zig --generate-interfaces --zig-generate-c-api`) and as its C header
(`-b c --generate-interfaces`), then:

1. `layout.zig` translates the header and compares every `Mir_*` type with the
   Zig type that crosses for it (`{T}CAbi`, else `T`): size, alignment and
   field offsets, recursively through fields, union cases, arrays and
   pointer targets.
2. `test.c` builds values with every union case, optionals set and not, and
   recursive and nested sequences; passes them `in`, `inout` and `out` and
   gets them back as results from `provider.zig`; compares them deeply; and
   frees them with the header's `_free` functions. It builds them with a
   counting allocator registered through `zidl_cdr_set_allocator`, which the
   Zig side's conversions and frees use too, and checks every block is
   freed; the provider checks its own allocator ends clean.

## Readiness matrix

What crosses an interface's C ABI (`--generate-interfaces`), by binding. Each
cell is one of: **ok**, generates and works; **error**, generation fails and
names the construct; **gap**, generated but known wrong or not compiling;
**untested**, not checked either way. Nothing should be silent: an **untested**
cell is a test to write, and a **gap** a bug to fix.

| Construct | Position | C | Zig | C++ | Java | Python | Rust |
|---|---|---|---|---|---|---|---|
| union | member, case, array element | ok | ok | ok | error | error | error |
| union | `in`, `inout`, `out`, result | ok | ok | untested | error | error | error |
| union | sequence element (member) | ok | ok | untested | error | error | error |
| sequence of structs or unions with a mirror | parameter, result | untested | error | untested | untested | untested | untested |
| `@optional` struct, union, string, sequence | member | ok | ok | untested | untested | untested | untested |
| `@optional` array of non-scalars | member | untested | gap: `@compileError` in the mirror | untested | untested | untested | untested |
| derived struct whose base differs | member, parameter | ok | ok | untested | untested | untested | untested |
| recursive struct (sequence of itself) | member, parameter | ok | ok | untested | untested | untested | untested |
| `long double` | member, case, base, sequence, `@optional` array | ok | ok | untested | untested | untested | untested |
| `long double` | callback parameter, attribute | untested | error | untested | untested | untested | untested |
| bounded string, bounded sequence | member, case, array element, `@optional` | ok | ok | untested | untested | untested | untested |
| bounded string typedef, bounded sequence | parameter, result | untested | error | untested | untested | untested | untested |
| bounded sequence of strings | member | untested | error | untested | untested | untested | untested |
| array typedef of mirrored elements | member, case | ok | ok | untested | untested | untested | untested |
| array typedef of mirrored elements | parameter, result | untested | error | untested | untested | untested | untested |
| empty struct | union case | ok | ok | untested | error | error | error |
| `@external` | member | ok | error | error | ok | error | error |
| `@external` | union case | untested | error | untested | untested | untested | untested |

C and Zig cells marked ok are what this test runs, except C's `@external`
member. That cell and the other bindings' cells come from generating probe
IDL, so their ok means it generates, not that a test round-trips it.

Planned: unions in Java, Python and Rust; `@external` in Zig, C++, Python and
Rust; each binding round-tripping this IDL through the Zig provider; then
generated permutations of construct and position.
