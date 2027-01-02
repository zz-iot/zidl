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
3. `test.rs`, `test.py` and `MirrorsTest.java` do the same through the
   Rust, Python and Java C-ABI bindings (`-b rust`, `-b python` and
   `-b java --generate-interfaces`), linked to the same provider.
4. `test.cpp` does the same through C++'s (`-b cpp --generate-interfaces
   --cpp-generate-impl`), comparing values by their C++ CDR encoding, built
   with and without exceptions and RTTI. The provider also reports some of
   the values it is passed to a C++ `Watcher` listener, as C's layout, and
   the test compares what the listener received. Built with exceptions, it
   fails each C allocation a call's conversions make, in turn, and checks
   nothing is left allocated.

## Readiness matrix

What crosses an interface's C ABI (`--generate-interfaces`), by binding. Each
cell is one of: **ok**, generates and works; **error**, generation fails and
names the construct; **gap**, generated but known wrong or not compiling;
**untested**, not checked either way. Nothing should be silent: an **untested**
cell is a test to write, and a **gap** a bug to fix.

| Construct | Position | C | Zig | C++ | Java | Python | Rust |
|---|---|---|---|---|---|---|---|
| union | member, case, array element | ok | ok | ok | ok | ok | ok |
| union | `in`, `inout`, `out`, result | ok | ok | ok | ok | ok | ok |
| union | sequence element (member) | ok | ok | ok | ok | ok | ok |
| union | a case's other labels, a discriminator no case holds | ok | ok | ok | ok | ok | ok |
| sequence of structs or unions with a mirror | parameter, result | untested | error | untested | error (unions, results) | untested | untested |
| `@optional` struct, union, string, sequence | member | ok | ok | ok | ok | ok | ok |
| `@optional` array of non-scalars | member | untested | gap: `@compileError` in the mirror | untested | untested | untested | untested |
| derived struct whose base differs, optionals in both | member, parameter | ok | ok | ok | ok | ok | ok |
| recursive struct (sequence of itself) | member, parameter | ok | ok | ok | ok | ok | ok |
| `long double` | member, case, base, sequence, `@optional` array | ok | ok | ok | ok | ok | ok |
| `long double` | parameter, result, attribute | untested | error (callback, attribute) | untested | error | error | error |
| bounded string, bounded sequence | member, case, array element, `@optional` | ok | ok | ok | ok | ok | ok |
| bounded string typedef | parameter, result, attribute | ok | ok | ok | untested | untested | untested |
| bounded sequence | parameter, result | untested | error | untested | untested | untested | untested |
| bounded sequence of strings | member | untested | error | untested | untested | untested | untested |
| array typedef of mirrored elements | member, case | ok | ok | ok | ok | ok | ok |
| array typedef of mirrored elements | parameter, result | untested | error | error (result) | untested | untested | untested |
| empty struct | union case | ok | ok | ok | ok | ok | ok |
| `@external` | member, `@optional` member | ok | ok | ok | ok | ok | ok |
| `@external` | union case | ok | ok | ok | ok | ok | ok |
| struct | `in`, `inout`, `out`, result | ok | ok | ok | ok | ok | ok |
| `wstring`, bounded `wstring` | member, case, array element, `@optional` | ok | ok | ok | ok | ok | ok |
| `wstring` | sequence element | ok | ok | ok | ok | ok | ok |
| bounded string, bounded `wstring` | sequence element | untested | error | untested | untested | untested | untested |
| `wstring` | parameter, result, attribute | ok (result) | ok (result) | ok (result) | error | untested | untested |
| map (typedef or anonymous) | parameter, result, member, union case | ok | ok | ok | ok (anonymous parameter, result: error) | ok | ok |
| map of interfaces | parameter, result, member | ok | ok | ok | ok | untested | untested |
| interface, sequence or array of interfaces | member, union case | ok | ok | ok | ok | untested | untested |
| value holding an interface | listener parameter | untested | error | untested | untested | untested | untested |
| `any`, `Object`, `ValueBase` | anywhere | untested | untested | error | error | error | error |
| bitmask | `in` parameter, result | untested | untested | untested | ok | untested | untested |
| string, `wstring` | `out`, `inout` | ok | ok | ok | error | untested | untested |
| scalar, enum, bitmask | `out`, `inout` | untested | untested | untested | error | untested | untested |
| string, `wstring` | listener `out`, `inout` | untested | ok | gap: `/* TODO */` trampoline arguments | error | untested | untested |
| enum, bitmask, struct, union, string, scalar | listener `in` parameter | untested | untested | ok (struct, union) | ok | untested | untested |
| sequence, array, `fixed`, listener | listener parameter | untested | untested | untested | error | untested | untested |
| any type | listener `out`, `inout`, result | untested | untested | untested | error | untested | untested |

C, Zig, C++, Python, Rust and Java cells marked ok are what this test runs,
except the string rows. Strings as parameters, results and attributes are
what `../c_abi_strings` runs, for C, Zig and C++, the interface rows what
`../c_abi_interfaces` runs, for C, Zig, C++ and Java, and the map rows are what
`../c_abi_maps` runs, for C, Zig, C++, Python, Rust and Java; the other string cells come
from generating probe IDL (for Java, also compiling its JNI code), so their ok
means it generates, not that a test round-trips it.

C++'s C-ABI bindings (`--cpp-generate-impl`) convert every value to its C
mirror and back; a type they cannot convert (`any`, native types, a
listener or top-level interface inside a value) fails generation with the
member named. An entity inside a value crosses as its handle, wrapped by its
`Impl` class's identity cache on the way back.

Each binding's test frees everything it was given: test.c through a
counting allocator it registers, and the C++, Python, Rust and Java tests
through one the provider registers (`test_mirrors_count_c_allocations`),
with their bindings built to allocate through zidl_cdr. A block left live,
or freed with another length, fails the test.

Java refuses at generation an entity operation or attribute its JNI bridge
can't marshal, naming it, rather than generating a method that throws, and
likewise a listener method whose parameters or result its trampoline can't
pass. Its
data classes' setters each select a union case's first label, so a Java
caller can't yet pick another label, or a discriminator no case holds;
`MirrorsTest.java` sets `_discriminator` reflectively.

Planned: C++ forwarding struct and union values, then `@external`, and
round-tripping this IDL through the Zig provider; a Java setter for a union's discriminator;
then generated permutations of construct and position.
