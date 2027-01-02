# Changelog

Notable changes to zidl, newest first. For current capability and known limitations see
[`docs/implementation_status.md`](docs/implementation_status.md); for planned work see
[`docs/roadmap.md`](docs/roadmap.md); for design rationale see
[`docs/decisions.md`](docs/decisions.md).

Versions are the `vX.Y.Z-zig.A.B.C` release tags, where `A.B.C` is the Zig version.

## Unreleased

- **Zig and C: interface handles cross the C ABI inside values** (struct
  members, sequences, arrays, maps and union cases). Zig's values held the
  interface's fat pointer where C holds its handle; now a value holding one
  crosses as a mirror of handles. `{T}FromCAbi` for such a value takes the
  provider (`comptime P: type`): a NULL handle becomes `P.nil(I)`, as a NULL
  parameter does. C lays out a map of interfaces, which it refused before
  (`UnsupportedCMapType`); its codec still refuses one. A Zig listener can't
  take such a value yet. `zidl_bindings.deinitOwned` and `cloneOwned` leave an
  interface value alone. See
  [`test/integration/c_abi_interfaces/README.md`](test/integration/c_abi_interfaces/README.md).
- **C++: `--cpp-generate-impl` forwards entities inside values** as their C
  handles, which it refused before. One coming back is wrapped by its `Impl`
  class's identity cache, so the same handle gives the same object.
- **Java: the JNI bridge passes entities inside values** (struct members,
  union cases, sequences, arrays and maps), which it refused before. They
  cross as handles, boxed and unboxed as a bare entity parameter is; `null`
  is the provider's nil. A listener inside a value is still refused.
- **Python: an entity inside a value is upcast as a bare parameter is**
  (through its `_as_handle`), so a derived object in a member, element or
  map value declared as its base passes the base's handle, not its own.
  Python's and Rust's entities inside values are now round-tripped by a test.
- **C++: a union case holding an interface is constructed and destroyed as
  its `std::shared_ptr`**; before, its placement-new named the abstract class
  and did not compile. A header whose only map is a typedef's now includes
  `<map>`.

- **Java: generated code names `java.lang.String` in full**, so an IDL type
  named `String`, as DDS-XTypes 1.3 Annex E's `DDS::String` is, no longer
  hides it from its module's other types. Members, accessors, sequences and
  maps of strings, and the CDR helpers, change spelling only.
- **All backends: generation time is linear in how deeply types nest.** A type
  reached along many paths, as in a chain or DAG of nested structs, unions or
  typedefs, is judged once per generation. Before, the Zig backend took 27 s
  on a 24-deep chain, and every backend was exponential on a DAG (#207).
- **Zig: anonymous sequences and maps as union cases, and arrays of them, compile.**
  Each spelling of their struct type is a type of its own, so decoders and
  defaults now take the member's type (#208). Across the C ABI's mirrors
  (`--zig-generate-c-api`), arrays of unbounded sequences, named or not, are
  now copied element by element. Before, the Zig value and the mirror shared
  the same buffers, and both freed them.
- **Zig: parameters named as Zig keywords or primitives** (`type`, `error`,
  `u8`) are spelled `@"…"`.
- **Bitsets: each name of a bitfield is a field of its own** (IDL 4.2
  §7.4.13.4.3.2), and a derived bitset holds its base's fields first, in C,
  C++, Java and Zig as Rust and Python already did. Before, `bitfield<3> a b;`
  put both names at the same position, and C, C++, Java and Zig dropped the
  base. A field over 32 bits with no destination type is 64-bit in C and C++.
  The analyzer rejects a bitfield outside 1 to 64 bits, one larger than its
  destination type, a bitset over 64 bits in total (an imported base's bits
  included), and a bitset that inherits from itself (#209).
- **C: bitsets are encoded.** The C codec wrote nothing for a bitset member and
  read nothing back.
- **Bounded string typedefs pass as parameters, results and attributes** the
  way an anonymous `string<N>` does: a `char *` in C, and a string in C++ and
  Zig. Before, C declared a function returning a char array, and C++
  (`--cpp-generate-impl`) and the Zig C ABI refused it.
- **Zig: `out` and `inout` strings cross the C ABI.** The Zig side takes a slot
  (`*[:0]const u8`) it fills with a string allocated through the C ABI
  allocator, as C's `char **` expects; a Zig listener handler gets the same.
  Before, the export took `[*:0]u8`, a mismatch with C's `char **`. String
  aliases (`typedef string Text`) cross as the strings they name; before, a
  parameter or result of one didn't compile. A listener handler gets an `in`
  string, bounded or not, as a slice. See
  [`test/integration/c_abi_strings/README.md`](test/integration/c_abi_strings/README.md).
- **C and Zig: maps cross the C ABI.** C generates interfaces for an IDL with
  maps, passing them as it passes sequences; before, it refused the whole file
  (`UnsupportedCMapBindings`). Zig converts its hash maps to and from C's
  key/value entries through mirrors, for parameters, results, struct members
  and union cases. Before, a union with a map case didn't compile, and a map
  parameter or member crossed in Zig's layout (#211). C++'s
  `--cpp-generate-impl` classes and Rust's, Python's and Java's
  `--generate-interfaces` bindings pass them too; Rust, Python and Java
  refused them before. Java passes a map parameter or result through a
  typedef, as it does a sequence, and its impl classes now spell a map
  parameter's key and value types. An anonymous map parameter or result
  works too: Zig passes an `in` one by pointer, as a typedef's, and frees
  the native copies its export makes. Python now
  frees a sequence typedef result, and an anonymous map result, too, and with `--python-c-api-cdr-allocator`
  includes `zidl_cdr.h` itself: before, the extension didn't compile unless
  the IDL's own header included it. See
  [`test/integration/c_abi_maps/README.md`](test/integration/c_abi_maps/README.md).

## v0.6.10-zig.0.17.1 — 2026-12-30

- **All backends: decoders apply `@try_construct`** to a value the reader can't
  construct (over its bound, or an unknown enumerator; XTypes 1.3 Tables 11 and
  18). USE_DEFAULT gives the member, element, map value or union arm its default
  and skips the writer's data; a USE_DEFAULT discriminator takes the default
  enumerator. TRIM cuts a string at a character boundary and keeps a sequence's
  or map's first N entries. A map key that can't be constructed fails the map.
  Malformed data still fails the read. See
  [`docs/idl4_annotations.md`](docs/idl4_annotations.md#try_construct).
- **"Can't construct" has its own error in each runtime.** C and C++ return the
  new `ZIDL_CDR_CANNOT_CONSTRUCT` (-4) for bounds and unknown enumerators, which
  were `ZIDL_CDR_INVALID`; Rust adds `CdrError::UnknownEnumerator` (it was
  `InvalidData`) and `CdrError::cannot_construct()` (runtime API 5, which code
  decoding an enum or using `@try_construct` now requires); Python adds
  `CdrUnknownEnumeratorError` and `CANNOT_CONSTRUCT_ERRORS` (runtime API 5); Java
  adds `io.zidl.cdr.CdrCannotConstructException`, a subclass of
  `IllegalArgumentException` (runtime API 6). A Java collection count past
  `int`'s range is still a plain `IllegalArgumentException`.
- **All backends: skipping is structural.** A skip, and a selected decode's
  unselected members, no longer check bounds; they used to reject a bounded
  string or sequence over its bound. Java unions get a generated `skip` and no
  longer decode to skip.
- **C views: a `@try_construct(TRIM)` string member is owned** (`char[N+1]`), as a
  borrowed view can't cut it.
- **`@try_construct` on sequence elements, map keys and values, and union
  discriminators** parses (`sequence<@try_construct(TRIM) string<5>, 10>`,
  `switch (@try_construct E)`) and sets their TypeObject flags. **Bare
  `@try_construct` is USE_DEFAULT,** the annotation's default (XTypes 1.3
  §7.3.1.2.1.12), not DISCARD: types that use it get other type hashes. TRIM on a
  type other than a string, sequence or map is an error, and so is a key
  discriminator (`switch (@key long)`), which isn't supported yet.
- **Semantic errors print their location** (`file.idl:3:12: error: …`), and
  parse and semantic errors name the file and line their text came from, an
  `#include`d file's included. Lines after a preprocessor directive were counted
  one short, `__LINE__` included. Plugins get the `@try_construct` kinds as `try_construct`,
  `element_try_construct`, `key_try_construct`, `value_try_construct` and
  `discriminant_try_construct`.
- **All backends: decoding rejects an enum value the reader's enum doesn't name**
  (XTypes 1.3 Table 18), in members, arrays, sequences and union discriminators.
  Zig reports `error.UnknownEnumerator` (from the new `zidl_cdr.knownEnumerator`),
  C and C++ `ZIDL_CDR_INVALID`, Python `CdrInvalidDataError`, Rust
  `CdrError::InvalidData` and Java a `RuntimeException`, as Java already did. Enums
  imported from older generated output decode the same way. A Rust or Java reader
  of a `@bit_bound` above 32 compares the whole value; Java used to narrow it to
  `int` first.
- **All backends: a decoded bitmask keeps only the bits its type names.**
- **Java: `string<N>` is checked against its bound** when decoded and when
  serialized, in members, arrays, sequences and union arms, as `wstring<N>` was.
- **All backends: a reader gives the members a writer's sample leaves out their
  defaults** (XTypes 1.3 §7.2.4.4.8). This covers an appendable struct whose frame
  ends before the reader's last members, and a mutable struct without some
  parameters, through whole, selected and view decoding. A default is the member's
  `@default`, an enum's default literal, or a nested struct's defaults. Only members
  after the last key member may be missing. In XCDR1, a top-level appendable sample
  ends at the payload's end.
- **Enums default to their `@default_literal` enumerator** (else the first, Table 9)
  in every backend's default values and TypeObject defaults.
- **Readers end the data before the trailing padding the encapsulation options
  count** (§7.6.3.1.2), in the Zig, C, Python, Rust and Java runtimes (`payloadEnd`).
  Java runtime API level 5 adds `Cdr.payloadEnd`; generated key-hash and key
  projection methods from whole payloads require it.
- **C: `Foo_deserialize` and views apply defaults themselves;** `@default` on a
  non-optional member was already supported, and the docs now say so. A default
  string that can't be allocated fails the decode with `ZIDL_CDR_OVERFLOW`, and
  `Foo_deserialize_selected` gives defaults only to the members it selects.
- **C: `Foo_apply_defaults` returns `int`:** `ZIDL_CDR_OVERFLOW` when a default
  string can't be allocated, which it used to skip silently. Callers that ignore
  the result still compile.
- **C and C++: an array of enums starts with the default literal in each
  element,** directly or through a typedef, as the other backends already did.
- **C++ and Zig: a missing `@optional` member is absent** after decoding, though
  a fresh value has its `@default`.
- **Java: a struct's array of structs, strings or enums starts with default
  elements,** as a union's did, instead of nulls that failed to serialize.
- **Zig: a mutable struct that inherits members compiles;** its member handles
  were named by member index, which a base's members repeat.

## v0.6.9-zig.0.17.1 — 2026-12-29

- **C: a struct or exception with no members has a `uint8_t _zidl_empty`
  member,** as do its `--generate-views` view and builder and a bitset with no
  named field, since C requires one: MSVC refused the header (an empty struct
  is a GNU extension). Zig and Rust C ABI mirrors carry the byte too, Zig
  through a mirror for an empty struct and any struct holding one. C and C++
  now agree on its size, so `-Wno-extern-c-compat` is no longer needed.
- **C and C++: an empty struct's codec compiles with `-Wall -Wextra -Werror`**
  (its parameters and `_rc` were unused).
- **Zig C ABI: an `@optional` array of strings or of mirrored structs crosses
  element by element under its `_present` bit;** it was a compile error in the
  mirror.

## v0.6.8-zig.0.17.1 — 2026-12-28

- **C++: a union's special members are `inline` in its header,** not in
  `_cdr.cpp`: a program that uses the types without the codec, or with
  `--no-typesupport`, links (it failed with undefined constructors and `_d`).
- **Zig: a `long double` in a type no callback takes is allowed beside
  `@callback` interfaces without `--zig-generate-c-api`,** as it is with it.
  Generation used to fail for the whole file.

## v0.6.7-zig.0.17.1 — 2026-12-28

- **C++ C ABI (`--cpp-generate-impl`) forwards every value:** structs,
  exceptions, unions, bitsets, sequences, arrays, bounded and wide strings,
  `@optional` and `@external` members, in `in`, `inout`, `out`, results and
  attributes, through each type's C mirror. Methods that were stubs
  returning a default value without calling C now call it; a type that
  cannot cross (maps, `any`, native types, interfaces inside a value,
  sequences of listeners, array results) fails generation with the member
  named. A typedef of an interface passes as the interface. A listener's
  struct or union argument is converted from C's layout, where it was cast
  (wrong for any member whose layout differs, such as a string or an
  `@external` one).

- **C++ `--generate-interfaces` without `--cpp-generate-impl` no longer writes
  `_impl.cpp`:** its classes called `zidl_<Interface>_<op>` functions no
  provider exports. `--cpp-generate-impl` with `--split-files` is refused.

- **C++ codec fixes:** a union whose enum discriminator leaves an enumerator
  without a case compiles under `-Wall -Werror`; so does an empty struct's
  skip function; and a recursive type's codec compiles when its IDL also has
  interfaces.

- **Zig C ABI: wide strings cross in C's layout:** a bounded `wstring` as
  `uint16_t[N + 1]`, an unbounded one as a `uint16_t *`, in members, union
  cases, arrays, `@optional` members and sequences. They crossed in Zig's
  native layout, silently wrong in a struct, and a union holding one failed
  to compile.

- **Java: an unsigned `octet`/`uint8` or `unsigned short` constant past the
  signed range** (such as `0xF1` or `40000`) is cast from its bits, where
  javac rejected it as a lossy conversion.

- **C: a sequence struct is emitted just before its first use, after its
  element type,** and bitsets and native types are declared up front like
  enums. A sequence of an array alias of a struct or union, of a bitset, or
  of a native type failed to compile.

- **A C listener callback may take any parameter type:** the header
  forward-declares each listener struct and defines it after the types its
  callbacks take, where an alias, an array of structs or unions, a bitset or
  a native type failed to compile. A listener's split-file header now holds
  its struct.

- **An operation's parameter or result, or an attribute, may not be of a
  struct or union that is only forward-declared there** (IDL 4.2
  §7.4.1.4.4.4.4: until defined, it may only be a sequence's element). zidl
  now reports this, where the generated code failed to compile.

- **C: a typedef of a struct or union forward-declared in IDL compiles:** the
  header forward-declares the struct before the alias.

- **C: a header that imports another no longer repeats its types'
  typedefs** for an alias, a sequence or a listener parameter of an imported
  struct or union. C99 rejects the repeat (`-pedantic`).

- **Generated Java no longer imports `java.util.List` or `ArrayList`;** it
  names them in full, so split-file output compiles when an IDL type is
  called `List` or `ArrayList`.

## v0.6.6-zig.0.17.1 — 2026-12-28

- **Java and Python exceptions are generated as final structs,** as C, C++,
  Zig and Rust ones are: a Java exception is its struct's class extending
  `RuntimeException`, a Python one its dataclass deriving from `Exception`.
  Their members take `@optional`, `@external` and `@default` as a struct's
  do, and they get the same codecs (`serialize`/`deserializeFrom`, and
  `to_cdr`/`from_cdr`), encoding as an equivalent final struct does. Java
  ones ignored `@optional` and `@default`, and neither had codecs.

- **Python rejects a struct or exception member named after a codec
  attribute** (`serialize`, `to_cdr`, `HAS_KEY`, ...) with a diagnostic,
  where it silently replaced the method and broke encoding.

- **`@external` crosses the Zig, Python and Rust C ABIs**
  (`--zig-generate-c-api`, `--generate-interfaces`), as struct members and
  union cases, `@optional` or not: each points at its C value, as the C
  header lays it out, and NULL is absent, with no `_present` bit. A Zig
  struct holding one always gets a C-ABI mirror. C++'s C-ABI bindings still
  refuse `@external` members, naming them. The C-ABI mirrors test now counts
  every block the Python, Rust and Java bindings allocate on the C side
  through zidl_cdr, as it did for C's.

- **Zig C-ABI mirrors compile `long double` in more places**: a union case
  of `sequence<long double>` is a `zidl_cdr.Float128Sequence`, as a struct
  member's is, and a union case of a `long double` array typedef holds
  `zidl_cdr.Float128` elements.

- **Rust emits C mirrors for a type that recurs** (through a sequence of
  itself, or an `@external` member or case) in a file no interface of its
  own uses, so another file can import it; such types were skipped.

- **Python's C-ABI conversions release what a failed element holds**: a
  sequence counts an element before converting it, so cleanup frees what it
  had converted, and a failing sequence or array element no longer leaks a
  reference to it and its container.

- **Rust and Python C-ABI bindings pass unions** (`--generate-interfaces`),
  as members, sequence elements, parameters and results, and `long double`
  inside structs, unions and sequences. A `long double` parameter, result or
  attribute on its own is a named generation error. Fixes Python's C-ABI
  presence bits for a derived struct with optionals in both it and its base:
  the derived struct's were numbered after the base's. Rust's and Python's
  bindings now round-trip `test/integration/c_abi_mirrors` through a Zig
  provider.

- **Rust and Python C-ABI fixes across files and on failure.** A Rust file
  emits C mirrors for a union no interface of its own uses, so another file
  can import it, and a struct deriving from another file's struct converts
  that base through its own file (an imported base holding a sequence failed
  to compile). Rust names `any`, `Object` and `ValueBase` as generation errors
  wherever an interface reaches them, instead of emitting code that doesn't
  compile, and gives a standalone type holding one no mirror. Python refuses
  a bare `long double` in statics, constructors
  and callbacks too, emits its binary128 helpers for a callback's
  `sequence<long double>`, and no longer leaks a reference when converting a
  struct member or union value fails.

- **Java's JNI bridge marshals values recursively** (`--generate-interfaces`):
  unions, derived structs, `@optional` members of any type, arrays of any
  element, `long double`, `@external` members and cases, and structs and
  unions returned by value. Fixes members it passed wrongly: a `wstring` (C
  holds UTF-16), a bounded string (C holds it inline), a bitmask (Java holds
  an `int` or `long`) and a struct reached through a typedef. A `long double`
  or `wstring` on its own, and an entity operation or attribute the bridge
  can't marshal, are now named generation errors instead of methods that
  throw `UnsupportedOperationException`. A bitmask parameter or result is
  its `int` or `long` storage, as a bitmask member is (the impl class didn't
  compile). A listener method passes enums and bitmasks, and is refused at
  generation, by name, where its trampoline can't pass a parameter
  (sequences, arrays, `fixed`, listeners, `out` and `inout`) or a result:
  generation used to panic or emit C that didn't compile. So are `any`,
  `Object` and `ValueBase` on their own, and `out` and `inout` scalars and
  strings, which Java passes by value; and constructors and statics are
  checked as operations are, before anything is written. A listener call
  frees its local references whether or not a retirement query is set. A
  union no interface uses gets converters, as a struct does, for another
  file's bridge to call. Primitive arrays cross in one JNI call, or one per
  256 elements where C stores the element narrower (a `char`). Java
  round-trips `test/integration/c_abi_mirrors` too.

- **Zig C-ABI mirrors cover unions and nest.** A union crossing the C ABI
  (`--zig-generate-c-api`, or a callback's) gets an `extern` mirror and a
  `_free` export; `@optional` structs, unions, sequences and strings get
  mirror fields; and a struct differs, and gets a mirror, when anything it
  holds by value does. Fixes three wrong layouts: a sequence of structs with a
  string crossed with Zig-layout elements, a derived struct with a differing
  base crossed without a mirror, and a sequence typedef's `_free` took the Zig
  layout. Bounded strings and sequences cross as C holds them (`char[N + 1]`,
  and an unbounded sequence) instead of as Zig's `BoundedArray`, and an array
  typedef of mirrored elements is mirrored element by element. A sequence or
  array typedef of mirrored elements, or a bounded string typedef or bounded
  sequence, as a parameter or result is a generation error, not a wrong
  layout. A copy that runs out of memory frees what it copied rather than
  handing back a static string to be freed.

- **Breaking: Zig, C++ and Python TypeObject constants moved into an
  `_xtypes` namespace,** so members may take their names: Zig
  `T._xtypes.type_information` (and `type_objects`, `type_object`,
  `equivalence_hash`, `type_identifier`), C++ `T::_xtypes::type_information`
  and `type_objects`, Python `T._xtypes.TYPE_INFORMATION` and `TYPE_OBJECTS`.
  IDL strips an identifier's leading underscore, so no member can be named
  `_xtypes`; `TypeObjectGeneratedNameCollision` is gone.

- **Exceptions are generated as final structs** in C, C++, Zig and Rust, so
  their members take `@optional`, `@external` and `@default` as a struct's do,
  and get the same codecs and free, deinit or clone functions. C++ exceptions
  still derive from `std::exception`, and Rust ones implement `Error`. Neither
  gets TypeObject constants. Zig and Rust exceptions had no codecs before, and
  C, C++ and Zig ones ignored those annotations.

- **An exception used as a type is an error.** It may appear only in a raises
  expression (IDL 4.2 §7.4.3.4.2), not as a member's, element's, typedef's,
  parameter's or return type.

- **An exception's member IDs are XTypes ones,** as its members are encoded
  as a final struct's (XCDR1 writes an optional member's ID): `@id` above
  `0x0fffffff`, or a repeated one, is now an error there too.

## v0.6.5-zig.0.17.1 — 2026-12-26

- **Rust holds `@external` members in a `Box`,** `Option<Box<T>>` when
  optional, so the XTypes TypeObject IDL now generates and compiles in Rust,
  split files included. A type whose default value would hold itself through
  one (a non-optional member, or a union's first case) is an error.

- **C++ holds `@external` members as `zidl::external<T>`,** a
  `std::shared_ptr<T>` whose copies are deep (new `zidl_external.hpp`), so the
  XTypes TypeObject IDL now generates and compiles in C++, split files
  included. An optional external member is absent when empty; serializing an
  unset non-optional one fails with `ZIDL_CDR_INVALID`. C++ views and
  `--generate-interfaces` reject external members.

- **A C++ struct with a member named `default_value`** (the XTypes
  `AnnotationParameter`s') keeps it and goes without the generated
  `default_value()` helper, which clashed with it; `T{}` is the same value.

- **C external arrays** include their element's header in split files; one
  whose element is defined after it is an error.

- **C holds `@external` members as pointers.** A struct or union is pointed at
  by its tag, so the XTypes TypeObject IDL now generates and compiles in C,
  split files included. An optional external member is absent when NULL and
  takes no `_present` bit; `_free` frees external members, decoding allocates
  them, and serializing an unset non-optional one fails with
  `ZIDL_CDR_INVALID`. Rust and Python `--generate-interfaces` bindings, which
  share C's layout, reject external members.

- **`@external` members.** A type may contain itself through one (XTypes 1.3
  §7.2.2.4.9), so the XTypes TypeObject IDL now generates; a member of a type
  not yet complete that is neither external nor a sequence's element is an
  error. Generated Zig holds one as an owned `?*T`, freed by `deinit` and
  copied by `clone`; serializing an unset non-optional one fails with
  `error.MissingExternalMember`. Zig types holding one have `anyerror` results.
  Rust still holds external members by value, and rejects a type that contains
  itself through one. Plugins receive `is_external` on members, and
  `@external` is no longer among their raw annotations.

- **A Zig union whose case is a struct owning memory no longer frees an
  undefined value** when the case's decode fails.

- **Bitmask bit values take `@position`.** Each backend's bit constants and the
  TypeObject's bit flags (ordered by position) follow it; a bit without one sits
  just after the bit before it (IDL 4.2 §7.4.13.4.3.3). A position outside the
  bitmask's bits or held twice, or a `@bit_bound` outside 1 to 64, is an error.
  Plugins receive `bit_positions` beside `bits`. C, C++ and Java bit constants
  past bit 31 no longer overflow.

- **Python and Rust generation no longer stops on a struct holding a `wstring`
  bounded at 16 or more:** sizing its key overflowed.

## v0.6.4-zig.0.17.1 — 2026-12-23

- **Python and Rust mutable types encode in XCDR1.** Generated mutable structs
  and unions write and read PL_CDR parameter lists in both byte orders,
  including key-only payloads and skipping, so every backend now supports them.
  The runtimes' `emheader`/`with_emheader`, `read_member` and `member_scope`
  work in either version, beside new mutable framing scopes and `skip_mutable`.
  Both runtimes move to API 4, which generated mutable types require.

- **Java mutable types encode in XCDR1.** Generated mutable structs and unions
  write and read PL_CDR parameter lists through new Java runtime calls
  (`Cdr.beginMemberWrite`, `Cdr.nextMember` and their pairs, API 4), including
  key-only payloads and skipping. `detectXcdr` accepts the PL_CDR encapsulation.
  Generated mutable types require runtime API 4.

- **C and C++ mutable types encode in XCDR1.** Generated mutable structs and
  unions write and read PL_CDR parameter lists, as Zig's do, through new C
  runtime calls (`zidl_cdr_begin_member_write`, `zidl_cdr_next_member_read` and
  their pairs). Key-only payloads, views and builders follow, and readers
  accept the same variations.

## v0.6.3-zig.0.17.1 — 2026-12-23

- **Zig mutable types encode in XCDR1.** Mutable structs and unions write and
  read PL_CDR parameter lists (XTypes 1.3 §7.4.1.2), including key-only payloads
  and skipping. A mutable top-level type gets the PL_CDR identifier. Readers also
  accept short headers, lengths padded to 4 and PID_IGNORE. An unknown
  must-understand member makes a sample unreadable.

## v0.6.2-zig.0.17.1 — 2026-12-21

- Java reports collisions with generated fields (#176), union discriminator
  getters and enclosing Java names. Fields can still share names with
  methods such as `serialize` and `deserializeSelected`.

- Zig packed bitsets retain unnamed fields at their declared offsets. Reserved
  bits start at zero and survive a decode and re-encode.

- Generated Zig readers correctly forward the allocator for direct and
  typedef-backed bitset members. Structs containing these packed values use
  ordinary Zig layout because their backing integers cannot be extern fields.
  The backend rejects bitsets crossing the Zig C ABI because generated C
  bit-fields can have different sizes and alignment.

- Zig emits named `wstring` constants as UTF-16 slices and checks bounded
  member defaults in UTF-16 code units, including references across modules.

- Zig split output rejects a root filename that would replace a module file.
  Key projection also compiles inside a module named `sample`.

- Zig reports an error when an IDL member conflicts with a generated declaration
  on its struct, view or builder (#176). The diagnostic identifies the member
  and the conflicting declaration before any files for that input are written.

## v0.6.1-zig.0.17.1 — 2026-12-20

- **Selective CDR decoding for Rust topics.** Select fields in one pass with
  `field_index`, `KEY_FIELD_MASK` and `deserialize_selected`. Key projection and
  hashing skip non-key fields on supported layouts.

- **Plugin requests report field mask support.** Check `has_field_mask` on each
  struct before generating selective reads. A missing flag means plugins
  should use the full decoder for compatibility with older generators.

- **Selective CDR decoding for Python topics.** Final and appendable non-nested Python
  structs now emit `KEY_FIELD_MASK`, `field_index`, and `deserialize_selected` (with
  subclasses opting out of selection hiding inherited base helpers).

- **Java backend fixes.**
  - Gate `KEY_FIELD_MASK`, `fieldIndex`, and `deserializeSelected` on selectable structs so
    keyed `@mutable` and `@nested` structs project keys via `deserializeFrom` rather than
    `@final` selective framing.
  - Apply `--type-prefix` to split-file `*Impl.java` filenames and resolve top-level split
    class names in `*Impl.java` and `*_jni.c` when `--generate-interfaces` and
    `--split-files` are combined (`#168`).
  - Marshal `fixed<D,S>` struct members as `double` under `--generate-interfaces` and return
    a diagnostic error (`UnsupportedJavaInterfaceType`) instead of panicking for unsupported
    JNI struct member shapes (`#172`).

- **Plugin requests say which structs have TypeObject constants.** Each struct in a
  `PluginRequest` now carries `has_type_metadata`: whether the core backend emits its XTypes
  TypeInformation and TypeObjects constants, so a middleware plugin's wrappers can register
  them with the type support. It is false with `--no-typeobject-support` or `--profile xrce`,
  outside Zig with `--no-typesupport`, for structs declared inside an interface, and for
  types XTypes 1.3 cannot describe.

## v0.6.0-zig.0.17.1 — 2026-12

- **Breaking change for zzdds consumers.** Use `--plugin zzdds` with
  `zidl-gen-zzdds` from the zzdds SDK in place of `--generate-zzdds-wrappers`.
  Typed topic wrappers and field lookup now live in the plugin. See the
  [migration notes](docs/plugins.md#zzdds-migration) for companion files.
  C++ implementation headers no longer include `zzdds_c.h` implicitly.
- C, C++, Zig and Java generate selective decoding for final and appendable
  topic structs without a plugin.
- Java split filenames now include `--type-prefix` to match public class names (#168).

- **Subprocess plugin architecture (`protocol_version: 1`).**
  - Added `--plugin <name>`, `--plugin-path <name>=<exe>`, `--plugin-opt <name>:<k>[=<v>]`,
    `--plugin-only`, and `--dump-plugin-request` CLI flags so external `zidl-gen-<name>`
    executables can emit companion files from `zidl`'s resolved IR over JSON stdin/stdout
    (see [`docs/plugins.md`](docs/plugins.md)).
  - Plugins are discovered via explicit `--plugin-path`, the `zidl` executable's sibling
    directory, or `PATH`, and `zidl` validates all returned paths against traversal and
    core-file collisions before writing under `-o <dir>`.
- **Java JNI strings are standard UTF-8.** Generated `_jni.c` bridges passed strings to and
  from the C API as JNI's modified UTF-8, so characters above U+FFFF (emoji, for example)
  reached native code in a form that matched no other binding, nor Java's own CDR codecs.
  Operation parameters and results, attributes, struct members, sequences and listener
  parameters now convert through the shared helpers `zidl_java_to_utf8` and
  `zidl_java_from_utf8`, which replace `zidl_java_strdup`. A call that runs out of memory
  converting a string argument now throws without reaching the C API, instead of passing it
  a null string. Java programs on either side of this change no longer agree on topic,
  partition or other names with characters above U+FFFF.

## v0.5.5-zig.0.17.1 — 2026-12

- **Lossless IEEE 754 `binary128` support for IDL `long double`.**
  - Floating-point constants are validated and rounded to their declared precision, and
    `long double` constants and defaults are parsed and evaluated at `f128` precision to
    preserve full `binary128` bits.
  - Standalone bindings, CDR codecs, and `--generate-zzdds-wrappers` topic wrappers across
    all six backends preserve all 128 bits: native `f128` in Zig, `ZidlFloat128` in C/C++
    (with `zidl_cdr_f128_*` arithmetic, comparison, classification, and decimal/`f32`/`f64`
    conversion helpers, plus `constexpr` bitwise `operator==`/`operator!=` in C++), and
    `Float128` in Java (`io.zidl.cdr.Float128`), Python (`zidl_cdr.Float128`), Rust
    (`zidl_cdr::Float128`), and Zig C ABI mirrors.
  - Bulk binary128 array CDR operations are emitted across all six backends.
  - Zig C ABI generation bridges scalar, optional, fixed-array, and named sequence
    `long double` fields/parameters/returns; unsupported Zig C ABI positions and Java JNI
    interfaces (`--generate-interfaces`) fail closed with `UnsupportedLongDoubleCdrValue`.
  - **Behavior change:** generated code now uses these types, and so the zidl-cdr runtime,
    everywhere it mapped `long double` before: constants, typedefs, interface operations and
    attributes, types declared in an interface, and `--no-typesupport` output. It used
    `long double` in C and C++, `double` in Java, `float` in Python and `f64` in Rust. Zig
    already used `f128`, but its C ABI exports (`--zig-generate-c-api`) now use
    `zidl_cdr.Float128`.
  - **Behavior change:** two outputs now reject `long double` where they accepted it: Java
    `--generate-interfaces` in operations and attributes (it used `double`), and the Zig C
    ABI in attributes, callbacks, unions and types declared in an interface.
- **Java array deserialization fixes.** Generated Java codecs now allocate missing target
  arrays during deserialization, fixing `NullPointerException` when decoding `@optional`
  array members and compilation errors on `map<K, V>` types with array values.
- **Python `char` / `wchar` union discriminator fix.** Generated Python unions with `char`
  or `wchar` discriminators now emit 1-character `str` literals and unclaimed `str`
  defaults instead of `int`, so arm selection, setters, and CDR round-trips work properly.
- **Python nested-struct `@key` projection fix.** Generated Python structs now emit
  recursive `serialize_key_value` / `deserialize_key_value` codecs so key-only payloads
  exclude non-key members inside nested structs, matching Java, Rust, C, C++, and Zig.
- **Java union discriminator width fixes.** Generated Java final and appendable unions
  now serialize `char` and `wchar` discriminators as 1 and 2 bytes (instead of 4), and
  read/write `@bit_bound(8)` and `@bit_bound(16)` enum discriminators at 1 and 2 bytes
  (instead of 4), matching C, C++, Python, Rust, and Zig.
- **Java boxed `char` / `wchar` serialization fix.** Generated Java codecs now unbox
  `Character` via `(byte)(char)` / `(short)(char)` before narrowing casts, fixing
  compilation errors on `@optional char`, `@optional wchar`, `sequence<char>`,
  `sequence<wchar>`, and maps with `char` or `wchar` keys/values.
- **Expanded content-filter field extraction across all six backends.** Added lossless
  `long double` (`f128`), unsigned 64-bit (`u64`), bitmask, and `wstring` (transcoded to
  UTF-8) support in generated `get_field_from_cdr` / `getFieldFromCdr` across Zig, C,
  C++, Java, Python, and Rust, plus `float32` discrimination in Zig, C, C++, Java, and
  Rust (Python still returns `float` for both `float` and `double`). Added
  `zidl_cdr_utf16_to_utf8` / `zidl_cdr_wchar_to_utf8` in `zidl_cdr.h`,
  `zidl_cdr.utf16ToUtf8` in the Zig runtime, and `FilterFieldValue::Float32` /
  `FilterFieldValue::Float128` in `zidl-cdr-rust`.
  - **Breaking** for providers: `zzdds_filter_value.kind` was renumbered (`0 = string`,
    `1 = i64`, `2 = u64`, `3 = f32`, `4 = f64`, `5 = f128`) and adds `uint64_t u` and
    `uint8_t f128_bytes[16]` fields; Zig's middleware `FilterValue` must provide `.uint`,
    `.float32`, and `.float128`; Java `getFieldFromCdr` now returns `Float` for `float`,
    `BigInteger` for `uint64`/64-bit bitmasks, and `Float128` for `long double`; Rust's
    `FilterFieldValue` adds `Float32(f32)` and `Float128(Float128)`.
- **Complete TypeObjects for every type, recursive types included.** A new backend-neutral
  module (`src/xtypes/`) builds minimal and complete XTypes 1.3 TypeObjects and identifiers
  for structs, unions, enums, bitmasks, bitsets and aliases, checked byte for byte against
  two independent implementations.
  - Recursive types no longer overflow the stack. They are identified as strongly
    connected components (1.3 §7.3.4.9), with the anonymous collections in a cycle as
    members, sorted by the spec's labels.
  - Types XTypes 1.3 cannot describe (`fixed<D,S>`, `native`, `any`, union labels outside
    `int32`, ...) and every type that uses one get no TypeObject, instead of a `TK_NONE`
    member and a hash peers cannot reproduce. The CLI warns once per struct, naming the
    member.
  - Minimal struct and union members are in declaration order (§7.3.4.5), not member-id
    order; this changes the hash of types whose ids are out of declaration order.
  - Default union arms set `IS_DEFAULT`, untyped bitfields get IDL 4.2's holder type and
    their own positions, `@external` sets `IS_EXTERNAL`, and `@autoid(HASH)` sets
    `IS_AUTOID_HASH`; each changes the hash of the types it affects.
- **TypeInformation and TypeObject tables.** Generated Zig structs get `type_information`
  (the PID_TYPE_INFORMATION value, listing every dependency) and `type_objects` (every
  TypeObject a TypeLookup server needs for the type), recursive structs included. A member
  named like one of the generated constants is now a generation error
  (`TypeObjectGeneratedNameCollision`) unless `--no-typeobject-support` is given.
- **TypeInformation and TypeObject tables in every backend.** C, C++, Java, Python and Rust
  structs get the same two constants, with the type support: `<Type>_type_information` /
  `<Type>_type_objects` (C), static `type_information` / `type_objects` (C++),
  `typeInformation()` / `typeObjects()` (Java), `TYPE_INFORMATION` / `TYPE_OBJECTS`
  (Python, Rust). In C++ and Python a member with one of those names is a generation
  error when the constants are emitted or hidden (`TypeObjectGeneratedNameCollision`). A
  derived struct XTypes 1.3 cannot describe hides its base's constants, if any (deleted in
  C++, null in Java, None in Python). The CLI's warning about types XTypes 1.3 cannot
  describe now covers every backend that emits the constants.
- **`case 2: @id(7) string b;` parses**, with the annotation applied to the case member
  (IDL 4.2 §7.4.15.4.2).
- **`@max` on a non-string member stays a range maximum** instead of being dropped, and
  `@min` / `@max` / `@range` / `@unit` parameters that are constant expressions
  (`@range(min=-1.5, max=2*LIMIT)`), on members and typedefs, are evaluated.

- **Key members are must-understand on the wire.** Every backend now sets the EMHEADER1
  M_FLAG for `@key` members of `@mutable` types, in samples and serialized keys, as
  XTypes requires (1.3 §7.2.2.4.4.4.8: key members always have their must-understand
  attribute set). Previously only `@must_understand` set it, so a key member went out
  as, for example, `0x40000001` instead of `0xc0000001`. DDS implementations differ
  here, and some readers are reported to reject must-understand on key members they do
  not expect, which no interop test here covers yet.
  - zidl readers decode a known member whatever its flag. A reader whose type lacks a
    member that is a key in the writer's type now drops the sample, as XTypes requires,
    where it used to skip the member.
  - Key hashes do not change: they use the FINAL key holder. TypeObjects and their
    hashes do not change either: `IS_MUST_UNDERSTAND` stays explicit-only. XTypes 1.3
    defines it and `IS_KEY` as separate member flags (Annex B), and other
    implementations keep it explicit-only, so type hashes keep matching theirs.
  - Members of a keyless struct used as a key keep their own flags: only members marked
    `@key` are must-understand.

- **Stricter string and character literals.** String constants longer than their type's
  bound, a string bound of 0 on a constant or typedef, string literals with an embedded
  NUL, and string or character literals with an unknown escape (`"\q"`), a `\x` without
  digits or an octal escape above `\377` are now errors. **Behavior change:** each `\x` or
  octal escape in a wide literal is one character, so `L"\xC3\xA9"` is two characters; it
  used to be read as UTF-8, giving one (`é`).

- Generated C++ for types with `wchar` members, including `@default(L'x')`, now compiles. A
  `wchar_t` above `0xFFFF` in a member or union discriminant fails to serialize with
  `ZIDL_CDR_INVALID`.

- `@key(FALSE)`, `@must_understand(FALSE)` and `@optional(FALSE)` now mean false; any
  value but a boolean is an error. `@key @optional` is rejected: key members shall never
  be optional.

## v0.3.13-zig.0.16.0 – v0.5.4-zig.0.17.1 — 2026-09-10 … 2026-12-08

### Zig 0.17.0 migration (v0.3.21)

- Build zidl and its native packages with Zig 0.17.0; generated Zig output now
  defaults to 0.17.0. Keep legacy output selectors and the bounded 0.15.1 runtime
  check temporarily while the Pico migration is validated.
- Update generated sentinel allocations, mutable parameter tracking, reflection,
  and build APIs for the new compiler.
- Translate the CDR test header through a pinned official translate-c package.

### Other changes

- **Zig `_toml_applied` removed.** Under `--zig-generate-toml-config`, `deinit` and
  `applyToml`'s release of a string's old value follow the rule every generated struct
  already uses: a string is owned unless it is empty or still its static `@default`, which
  they recognize by identity. A toml-config struct's layout now matches the struct
  without toml config, and needs a C-ABI mirror only for its strings or `@optional`
  members. A string a CDR decode left in a toml-config struct is now freed by `deinit`;
  the flag had leaked it. **Behavior change:** Zig code that assigns its own literal to a
  config string must not then `deinit` the struct; a `@callback` handler filling a string
  in an `out` struct allocates it with the C allocator, as without toml config. Code
  naming `_toml_applied` drops it.

- **Zig `_toml_applied` only on structs that own a string.** `--zig-generate-toml-config`
  added the flag to every struct, though it only tells a struct's own string copies from
  its literal defaults. A struct without a direct unbounded `string` member (through
  typedefs) now has none, so one holding only scalars, enums, arrays and such structs is an
  `extern struct` matching the C header and needs no C-ABI mirror. A nested struct carries
  its own flag. **Behavior change:** code naming `{Struct}CAbi` or its converters for such
  a struct uses the struct itself. A struct with an `@optional` member, directly or in a
  member struct, now always gets a mirror: its `?T` never matched the header's `_present`
  bit, which the flag had hidden under toml config and nothing covered without it; an
  array of such structs counts too. A mirror converts an array of unbounded strings or
  of mirrored structs element by element, where it used to copy the internal array
  (slices, or the internal struct), and an `@optional` scalar array honours its
  `_present` bit; an `@optional` array of non-scalars is a compile error in the mirror.
  A union's string case no longer names a `_toml_applied` the union never has.

- **Zig `@callback` operations take mirrored struct params.** A struct needing a C-ABI
  mirror (every struct under `--zig-generate-toml-config`, and any with an unbounded
  string) as a callback parameter left the generated Zig unbuildable: the callback struct
  named `{Struct}CAbi`, which only `--zig-generate-c-api` emitted, and the `Handlers`
  thunk passed the mirror where the handler takes the struct. The mirror and its
  converters are now emitted for every struct a callback takes, directly or as a member,
  with or without `--zig-generate-c-api`, and the thunk converts the mirror for the
  handler and frees the copy after it returns. An `out` or `inout` struct param reaches
  the handler as a pointer and is written back to the caller's mirror. The callback
  struct's layout is the C header's in every build.
- **Zig C-ABI mirror converters of a struct typedef are named by the struct.** A param,
  return or member typed as a typedef of a mirrored struct called `{Alias}FromCAbi`,
  which was never emitted; it now calls the struct's converters.

- **Zig PL_CDR decoders match the whole parameter ID, must-understand bit included.**
  `deserializeFromPlCdr` dispatched on `pid & 0x3FFF`, so a standard PID with bit `0x4000`
  set could not be declared (`@id` above `0x3FFF` was rejected) and on the wire aliased
  the PID without it: `0x400f` decoded as `0x000f`. RTPS 2.5 Table 9.18 defines such PIDs
  in their own right (`PID_DOMAIN_TAG` is `0x4014`). A PL_CDR struct may now declare an
  `@id` up to `0x7FFF`; the switch matches the whole 15-bit PID, and vendor-specific PIDs
  (`0x8000`) still go to the unknown arm. **Behavior change:** a PID with the
  must-understand bit that the struct does not declare is now unknown (retained in
  lenient mode, `error.UnknownMustUnderstand` in strict mode) instead of decoding into the
  member whose `@id` has the same low 14 bits.
- Every typed write in the zzdds wrappers serializes into a write loan, which zzdds's
  writer history keeps as the sample's payload, with no copy: Zig's `write`, `dispose`,
  `unregister_instance` and their `_w_timestamp` variants (which allocated with
  `serializeAlloc` and called `writeRaw`), C's and C++'s `_w_timestamp` variants (which
  called `zidl_cdr_serialize_alloc` and `write_raw`), and Java's. Generated code passes
  `DDS_DataWriter_publish_loan_raw` its new `source_timestamp` (`DDS_TIME_INVALID` for
  now), so it needs the zzdds release whose `publish_loan_raw` takes one; Zig's adapter
  contract gains `publishLoanRawWithTimestamp` and no longer needs `writeRaw`.
- Loaned builders publish with a source timestamp too: C's
  `FooDataWriter_publish_builder_w_timestamp`, C++'s `publish_builder_w_timestamp` and
  Zig's `BuilderLoan.publishWithTimestamp`.
- C++ interface bridges pass a plain struct `in` parameter of a DDS raw-loan operation
  (`publish_loan_raw`'s `source_timestamp`) as its C struct, where they emitted a TODO.
- Zig builder types (`--generate-views`): `Foo.Builder` mirrors `Foo.View` for writing,
  as in C and C++. Primitive sequences and arrays are
  `zidl_cdr.cdr_primitives.ReservedPrimitives` (new: a sequence's `count` is set, and
  serializing into a fixed writer binds `bytes`, filled through `asNative(T)` or
  `copyFrom`), strings `[]const u8`, nested structs builders; key members stay as
  declared. `Builder.serialize` takes any writer, `commit` commits every present
  reservation and `computeKeyHash` hashes the builder's key. With
  `--generate-zzdds-wrappers`, the typed DataWriter's `loan_builder` counts the builder,
  loans exactly that (`loanRaw`) and serializes into it, returning a `BuilderLoan`
  whose `publish` commits and publishes (`ALIVE`) and whose `deinit` returns an
  unpublished loan.

- C++ builder types (`--generate-views`): `FooBuilder` mirrors `FooView` for writing,
  as in C. Primitive sequences and arrays are `zidl::PrimitivesReservation<T>` (new in
  `zidl_cdr_view.hpp`: `resize` sets a sequence's count, and once serialized
  `as_native()`, `copy_from` and `data()` fill it in place), strings `std::string_view`,
  nested structs builders and optionals `std::optional`; key members stay as declared.
  With `--generate-zzdds-wrappers`, `FooDataWriter::loan_builder` serializes the builder
  into a write loan held by a move-only `BuilderLoan`, filled through `builder()`, then
  `publish_builder` commits and publishes (`ALIVE`); `cancel_builder`, `reset()` or
  destruction returns the loan.

- C builder types (`--generate-views`): `FooBuilder` mirrors `FooView` for writing.
  Primitive sequences and arrays are `ZidlCdrReservation`s (a sequence's `count` is
  set and checked against its bound), strings are borrowed and copied in, nested
  structs are builders, and key members stay as declared, so the key hash comes from
  the builder (`FooBuilder_serialize_key_holder`). `Foo_serialize_builder` reserves
  in place of writing and `Foo_commit_builder` commits every present reservation. With
  `--generate-zzdds-wrappers`, `FooDataWriter_loan_builder` counts the builder, loans
  exactly that and serializes into the loan, the application fills each reservation at
  `FooWriteLoan_data`, and `publish_builder` commits and publishes (`ALIVE`), or
  `cancel_builder` returns the loan (zzdds `docs/design/loaned-builders.md`).

- C ABI: writes store their bytes in Zig rather than calling back into C, and a
  counting writer only does the alignment arithmetic. Count-then-fixed through the C
  ABI takes about half as long (bench message: about 2,100 ns, from 4,300).
- C ABI: `ZidlCdrWriter` has no growable output (`zidl_cdr_writer_init` and
  `zidl_cdr_writer_deinit` are removed): use `zidl_cdr_writer_init_fixed`,
  `zidl_cdr_writer_init_counting`, or `zidl_cdr_serialize_alloc` (count, allocate
  exactly with the registered allocator, write; a length mismatch is an error).
  `ZidlCdrKeyHash` streams a key holder into the key hash without a buffer. Generated
  C/C++ key hashes stream, writes count then write and check that both passes agree,
  and the key projection writes straight into zzdds's buffer.
- zidl-cdr: `CdrWriter`, `PlCdrWriter` and `PrimitiveWriter` are removed, with their
  growable output: use `Writer`/`RuntimeWriter` (`initFixed`, `initCounting`) or
  `serializeAlloc`, and an XCDR1 instance with `writePlEncapHeader` for parameter
  lists. `reservedBytes` returns null for a counting writer.
- Zig: generated deserializers take any CDR reader (`reader: anytype`) and test the
  encoding with `isXcdr2()`, a compile-time constant in a fast reader. The typed
  DataReader decodes each sample through `zidl_cdr.readSample`, one header check per
  sample, then a fast reader where there is one; the typed DataWriter and `keyCdr`
  count, then write into one exact allocation (`zidl_cdr.serializeAlloc`), where they
  grew a buffer. `--cdr-fast` (`xcdr1-le,xcdr2-le`, the default, or `none`) chooses the
  encodings with fast instances; each generated file records it as `_cdr_fast`.
  `serializePlCdr` takes any writer.
- zidl-cdr: one generic CDR writer and reader, each parameter (encoding, byte order,
  and for the writer counting or fixed-buffer output) fixed at compile time or left to
  run time (`docs/design/cdr-specialized-instances.md`). `Writer`, `RuntimeWriter`,
  `WriterFor`, `serializeAlloc` (count, allocate exactly, write; a length mismatch is an
  error), `Reader`, `ReaderFor` and `readSample` (one header check per sample, then a
  fast instance). `CdrReader` is now the generic reader's run-time instance. In
  `zig build bench-cdr`, the fast writer's count-then-fixed path takes 243 ns against
  `CdrWriter`'s 416, and the fast reader 199 ns against `CdrReader`'s 682.
  Generated code and consumers move in later steps; `CdrWriter`, `PlCdrWriter` and
  `PrimitiveWriter` stay until then.
- C++ and Java: an operation or `@static` operation that returns an enum compiles and
  returns the enum. The C++ wrapper returned the C enum where the C++ `enum class` is
  required, and did not compile; the JNI bridge cast the C value to a Java reference,
  which failed at the call. Enum attributes and struct members already converted.
- IDL: a `\uhhhh` escape (1 to 4 hex digits) in a wide literal is the Unicode character it
  names, and a high/low surrogate pair of them is one character outside the BMP. It was
  kept verbatim (`\`, `u` and the digits). A `\u` escape in a narrow literal, an escape
  without digits and an unpaired surrogate are errors.

- Java: a default naming a constant is the constant's value. It named the constant's
  holder class, which did not compile. A `wstring` constant or `@default` is its text
  (they were `""` and `null`), a supplementary character as its surrogate pair. An
  integer default beyond its field's signed Java range keeps its bits, in hex as constants are.

- C++: a `wstring` constant is declared, as a `constexpr wchar_t` array of its UTF-16
  units (it was skipped, so a default naming it did not compile), and a `wstring`
  `@default` literal holds its units, as a decoded `std::wstring` does (it held one NUL).

- C: a `wstring` `@default`, literal or a named constant's, copies its UTF-16 units: into
  storage from the registered allocator for an unbounded member, in place for a bounded
  one. It was `0` (NULL). A default containing a NUL is refused at generation.

- Zig: a bounded `string<N>` or `wstring<N>` `@default` compiles: it fills the
  member's `BoundedArray`, and a literal longer than the bound is refused at generation.

- C: a `@default` naming a constant declared in a module compiles. It used the
  constant's bare name, but C `#define`s it with its module prefix; the default is now
  the constant's value, resolved as IDL resolves the name (`::X` and `Other::X`
  included; the IR's new `default_constant`). A wide character default is its code
  (it was 0).

- Zig: a string `@default` naming a constant is static, like a literal one: `deinit`
  no longer frees it.

- Zig: a decoded `wstring` member is owned and freed by `deinit` (it leaked),
  `sequence<wstring>` compiles (its elements are NUL-terminated UTF-16 units), and a
  `wstring` `@default` is a static UTF-16 literal that `deinit` leaves alone (it was
  `undefined`).

- `--generate-views` (C++ backend): each struct also gets a `{Type}View`, decoded in place
  by `{Type}_deserialize_view`, with the C and Zig backends' member kinds: primitive
  sequences and arrays become `zidl::PrimitivesView<T>`s of the input (new header
  `zidl_cdr_view.hpp`), strings `std::string_view`s into it, nested structs views, and
  other members decode as in the struct, owned. With `--generate-zzdds-wrappers`, readers
  gain `take_view`, returning a move-only `ViewLoan` that returns its loan once. Needs
  C++17.

- `--generate-views` (Zig backend): each struct also gets a `View`, decoded in place by
  `deserializeView`, with the C backend's member kinds: primitive sequences and arrays
  become `PrimitivesView`s of the input, strings zero-copy `[]const u8`, nested structs
  views, and other members decode as in the struct, owned until `View.deinit`. With
  `--generate-zzdds-wrappers`, readers gain `take_view`, whose `ViewSample.deinit` ends
  the loan.

- `--generate-views` (C backend): each struct also gets a view type, decoded in place
  from its CDR input by `{Type}_deserialize_view`. Primitive sequences and arrays become
  `ZidlCdrPrimitivesView`s of the input, strings zero-copy `const char *`, nested structs
  views, and other members decode as in the struct, owned until `{Type}View_free`. With
  `--generate-zzdds-wrappers`, readers gain `take_view`/`return_view` over a loan. Part B
  of zzdds' `docs/design/shmem-zero-copy.md`.

- `--listener-failure-report <name>` (C++ `--cpp-generate-impl`, Java): a generated
  listener bridge calls the provider's `bool name(int reason)` on the callback's own
  thread when its listener throws (1) or its arguments cannot be built (2), then returns
  normally, so no exception reaches the provider. C++ bridges wrap the conversions and
  the call in try blocks, omitted when exceptions are disabled; Java bridges report and
  clear the pending exception instead of printing it. Without the option, C++ catches
  nothing and Java prints and clears, as before.

- Java listener bridges no longer continue with an exception pending: a failed class
  lookup, constructor or method lookup skips the listener, where it used to carry on
  into further JNI calls.

- Zero-copy write reservations of bulk primitive bodies: `zidl_cdr_reserve_primitives`
  (natively `CdrWriter.reservePrimitives`) pads and advances the writer but leaves the
  elements for the caller to fill in place, found by offset across a dynamic writer's
  growth through `zidl_cdr_reservation_data`; `zidl_cdr_commit_primitives` then puts
  them in the writer's byte order, once. Phase 2 of `docs/design/bulk-cdr-zero-copy.md`.

- Zero-copy read views of bulk primitive bodies: `zidl_cdr_read_primitives_view`
  (natively `CdrReader.viewPrimitives`) points at the elements in the reader's buffer
  instead of copying them, with `ZIDL_CDR_VIEW_AS` for checked in-place use and
  `zidl_cdr_view_copy` as the fallback when the elements are byte-swapped or not aligned
  in memory. Phase 1 of `docs/design/bulk-cdr-zero-copy.md`.

- The CDR C API gains `zidl_cdr_read_sequence_count`, and the native reader
  `readSequenceCount`: they read a primitive sequence's length and check it against its
  bound and the input left before the caller allocates its elements, leaving the reader
  unchanged on failure, as generated code checks. Hand-written consumers such as ROS
  typesupport then allocate and `zidl_cdr_read_primitives` the elements.

- `--generate-zzdds-wrappers`: Zig generates `{Type}TypeSupport.register`, which registers
  every generated zzdds callback, the key projection included, under the type's IDL name,
  as C and C++'s `{Type}TypeSupport_register` do. Zig applications no longer assemble the
  TypeSupport by hand, where leaving out the key projection or field getter went unnoticed.

- `--generate-zzdds-wrappers`: typed reads and takes keep a sample that does not decode
  rather than lose it, for zzdds's two-step take. They take in loan mode and decode from
  the reader's own buffers, then name the samples that failed to the reader
  (`return_loan_raw_failed`; in Zig, an `OwnedRawSample` ended with `failed` set), which
  drops them with a warning by default or, opted in, keeps them for the application. A
  single-sample read or take returns the decode error as before. A batch returns the
  samples that decoded, in order, where before one failure failed the batch and lost it;
  it fails only when none decoded. The C++ and Java DDS interfaces pass
  `return_loan_raw_failed`'s loan by identity, as they do `return_loan_raw`'s. Needs a
  zzdds with `return_loan_raw_failed`.

- Add bulk CDR primitive and checked boolean array bodies to the native
  codec and C API, and use them for contiguous primitive collections in
  generated C, C++, and Zig codecs.

- `--generate-zzdds-wrappers`: a typed read or take decodes nothing for a sample without
  valid data and without a serialized key, which a dispose or unregister may carry as its
  key hash alone (DDSI-RTPS 2.5 §9.6.4.3), and no longer fails on it: Zig with
  `InvalidEncapsulation`, C and C++ with the CDR reader's error, Java with an exception.
  A single-sample read leaves the value as it was; a batch read gives the element its
  default value (zeroed in C), as does Java's. The sample's `instance_handle` names its
  instance.

- Zig: `--zig-provider-module <name>` gives each interface's `@static` operations and
  `@constructor`s Zig functions on its struct, such as
  `DDS.DomainParticipantFactory.get_instance()` and `try DDS.WaitSet.create(allocator)`,
  calling `@import(name).zidl_provider`, the provider `exportCAbi` takes. Before, only the
  C exports reached them. Each provider function's signature is checked at compile time
  when the interface is first used (`zidl_bindings.checkProviderStatic`,
  `checkProviderConstructor`), so a missing or mistyped one is a compile error naming it.
  Opt-in; output without the flag is unchanged.

- `--generate-zzdds-wrappers`: `get_key_value` passes on zzdds's DDS return codes
  (BAD_PARAMETER for a handle with no alive write or sample, NOT_ENABLED, ALREADY_DELETED;
  DDS 1.4 §2.2.2.4.2.9, §2.2.2.5.3.29). C and C++ return `DDS_ReturnCode_t`, take
  `(key_holder, handle)` in the IDL's order rather than `(handle, key_out)`, read a sample
  larger than `ZZDDS_KEY_VALUE_BUF_SIZE` again into a buffer from zidl-cdr's allocator
  (they failed for one before), and return RETCODE_ERROR for a payload that does not
  decode. Java's is now `int get_key_value(Foo key_holder, long handle)`, which fills
  `key_holder`'s key fields through a new `copyKeyFieldsFrom` on each topic type (only with
  `--generate-zzdds-wrappers`), in place of `Foo get_key_value(long handle)`, which returned
  null on any failure; a null `key_holder` is BAD_PARAMETER. Zig's calls
  `getKeyValueWriter`/`getKeyValueReader`, which copy the stored sample while they hold the
  entity, and returns their `error.AlreadyDeleted`, `NotEnabled` or `BadParameter`, or the
  decoder's error for a key that does not decode, as its other decoding operations do. Every
  backend now fills only `key_holder`'s key fields, as DDS specifies: C, C++ and Zig decoded
  straight into it, zeroing its other fields and leaking any they owned; they now decode
  into a temporary and swap the key members, a base type's included, into `key_holder`, and
  free the old ones, so in C and Zig they must be zeroed (default) or allocated by the
  binding's allocator.
  zzdds now keeps each instance's key rather than its first sample, and the generated code
  supplies it: `register_instance` passes the instance's key-only CDR; each topic type gets
  a key projection, a complete sample's key members re-encoded key-only, which C and C++
  register with `zzdds_set_key_projection` (`{T}_project_key_from_cdr`), Java offers as
  `projectKeyFromCdr` for zzdds's Java runtime, and Zig as `projectKeyFromCdr` (with
  `keyCdr`) for `TypeSupport.key_projection`; and `get_key_value` decodes the key with the
  key-only decoder or, for a whole sample, the selective one, as zzdds says. Needs the zzdds
  with those (zzdds #187).

- Remove the Zig backend's legacy `--zig-version` output modes (0.16.0 and 0.15.1) and their
  CI consumer checks. Generated Zig targets Zig 0.17 only; `zidl-cdr` and `zidl-bindings`
  require Zig 0.17.1.

- Build zidl and its native packages with Zig 0.17.1 (`minimum_zig_version`), so release
  tags end in `-zig.0.17.1`.

- Zig: a generated DataWriter's `register_instance` and `lookup_instance` pass the writer to
  zzdds (`registerInstanceRaw(dw, key_hash)`, `lookupInstanceWriter(dw, key_hash)`), and a
  DataReader's `lookup_instance` passes the key hash (`lookupInstanceReader(dr, key_hash)`),
  since zzdds now allocates instance handles per entity rather than hashing the key. Needs
  the zzdds that does.

- `zidl_bindings.toAllocator` passes a `ZidlAllocator` at least 8-byte alignment, as
  zidl-cdr's C side always does, so generated C and Zig code can free each other's blocks
  with an allocator that checks alignment on free.

- Java: `--java-jni-cdr-allocator` makes the JNI bridge allocate the native values it
  builds from Java arguments with `zidl_cdr_alloc` instead of `malloc`. The generated C
  `<Type>_free` releases them, so pass it with a C API whose frees go through zidl-cdr's
  allocator (`--zig-generate-c-api-cdr-allocator`).

- C++: a class extending an entity interface declared in an imported IDL file (zzdds's
  `zzdds::DataReader : DDS::DataReader`) now implements the imported bases' operations,
  forwarding each to the base's C function through the generated upcast, as Java already
  did. The generated class is concrete, so it can be constructed (a `@standalone`
  extension, or a wrapper of an extension handle) without a hand-written subclass that
  forwards them. Inherited raw-loan operations convert the handle too.

- **`@static` operations.** An operation marked `@static` belongs to its interface, not
  to an object, as DDS's `DomainParticipantFactory::get_instance()` and XTypes'
  `delete_instance()` do. C gets a function with no receiver, C++ a static member, and
  Java a static interface method; the Zig provider supplies them through
  `statics(comptime I: type) type` beside `nil` and `constructors`. An interface one
  returns is borrowed. See `docs/design/static-operations.md`.

- **Breaking** for providers of a `--zig-generate-c-api` module: its C functions are no
  longer exported on their own. Each module scope has `exportCAbi(comptime Provider:
  type)`, which the provider calls once, from a `comptime` block, and which exports the
  C functions of every interface declared directly in it. It replaces each
  `@standalone` interface's `exportCAbiConstructors`: the provider's
  `constructors(comptime I: type) type` gives each interface's constructors. See
  `docs/design/standalone-construction.md`.

- NULL is every interface's nil at the C ABI. The provider's `exportCAbi` type must
  declare `nil(comptime I: type) I`, its nil of each interface type (`.ptr` is
  `zidl_bindings.NIL_PTR`). A NULL handle passed as a function's object, an entity
  argument or an entity attribute value becomes that nil, and the call goes through it;
  a nil result, entity attribute or sequence element goes out as NULL, and an upcast of
  NULL is NULL. A failed `create_*` used to return a boxed nil, a non-NULL handle C
  callers could not tell from a real one, so their NULL checks never fired; a NULL
  object crashed, and a NULL entity argument reached the provider with an undefined
  vtable. C++ and Java already map NULL to `nullptr` and `null`, so their failed
  `create_*` now returns that too. **Breaking** for providers, which must supply the
  nils, and for C callers that called through a failed `create_*`'s result unchecked:
  it is now NULL, which still reaches the provider's nil. See
  `docs/design/c-abi-provider.md`.

- **Breaking** for providers: C++ and Java no longer read a new object's
  callback back after an operation that returns one (a `create_*`) to release
  a registration it did not install. A provider owns every callback passed to
  an operation without `@success_result`, installed or not, and releases one it
  does not install, failed creation included. The read-back could also release
  a registration twice when a callback of the new object replaced it first.

- Generate construction for `@standalone` interfaces: `@constructor` operations
  become C exports (plus `_with_allocator` forms), a Zig `exportCAbiConstructors`
  for providers, C++ static factories and Java static factories with
  `AutoCloseable`. The creator's wrapper owns the object: dropping or closing it
  runs the `@finalizer`, or the `@destructor` when there is none. A released
  object is never released again, and its wrapper's other operations return
  without reaching the provider, with or without `--handle-retire-hook`. See `docs/design/standalone-construction.md`.

- C++ identity caches of interfaces outside a `@shared_c_abi_box` family now allocate
  their entries through the pmr default resource, as family caches already did, so a
  binding under a custom memory resource never reaches the global `operator new` there.

- Add `--java-jni-onload-hook <name>`: the generated `JNI_OnLoad` calls the
  provider's `jint <name>(JavaVM *, JNIEnv *)`, so a provider can do load-time
  work such as `RegisterNatives` in the library's one `JNI_OnLoad`.

- Release decoded/cloned Zig literal-default strings on cleanup and rejected
  validated messages while preserving untouched borrowed default literals.

- Document structural skip/projection contracts and add malformed-wire regression
  checks separating traversal, key/field extraction and validated admission.

- Make boolean union dispatch warning-clean in C/C++, including aliases,
  canonical-key codecs and owning lifecycle helpers.

- Initialize Java union discriminators and selected payloads consistently, select
  valid default-arm discriminators in setters, and allocate decoded array arms.
  Include boolean default arms in ordinary union codecs.

- Add native checked sample-processing callbacks that decode ordinary/key-only
  values and publish hashes only on success, including keyless ALIVE data and
  allocation-failure cleanup. Existing registration remains explicit opt-in.

- Keep binding-only aliases separate from encoded-value diagnostic roots, so
  interface sequences can coexist with ordinary codecs.

- **Zig validated message admission.** Generated structs/unions expose
  `deserializeValidated` for exact message extent, required mutable members and
  strict known-member lengths. Validation propagates to nested values. Duplicate
  known mutable fields are rejected before replacing owning storage, in both
  ordinary and validated decoding. Failures retain the caller reader's state and
  clean owning output; ordinary decoding retains omitted-member evolution defaults.

- **Reject unsupported ordinary XCDR1 mutable framing.** Mandatory native
  DHEADER operations reject XCDR1 before advancing the cursor or writing bytes;
  generated Java mutable methods reject version 1 too. This replaces non-standard
  DHEADER/EMHEADER output masquerading as XCDR1. Appendable XCDR1, XCDR2 and the
  separate discovery PL_CDR helpers keep their existing framing contracts.

- **Native codec diagnostics.** C, C++ and Zig reject `any`, `Object`,
  `ValueBase` and opaque native/interface payload fields before emitting codec
  output, including aliases and nested collections. These families previously
  emitted unsupported comments or silently omitted wire data. Declarations-only
  output and opaque interface binding declarations remain available.

- **Owning/non-primitive C maps.** Add narrow/wide string keys, ordinary aggregate
  and collection values, nested maps and content-based duplicate checks. XCDR2
  non-primitive maps use DHEADER + count + pairs (OMG DDSXTY14-72).
  Preflight precedes allocation and zero-initialized entries make every partial
  owning decode freeable. Single/split headers defer entry definitions until their
  field types are complete. Binding adapters remain explicitly unsupported.

- **Initial generated C map coverage.** Primitive-key/value maps use typed entry
  buffers with explicit ownership, bound/extent preflight and duplicate-key
  rejection. Compiled tests cover XCDR1/XCDR2 byte witnesses, both byte orders,
  empty maps, nested sequences, allocation failure and exception-disabled C++
  consumers. The following owning-map change extends this to non-primitive
  values; binding adapters remain explicit errors.

- **C++ mutable-union admission.** Validate IDs, discriminator agreement,
  order, duplicates, presence, lengths and unknown MU fields. Decode into a local
  RAII candidate before committing, so failed or allocation-exhausted reads leave
  reused output unchanged. STL and PMR failpoint tests cover owning strings and
  sequences, late failures, default-first and enum arms in both byte orders.

- **C mutable-union admission.** Dispatch by member ID, check agreement with
  the discriminator, reject duplicate/reordered known members and incorrect
  extents, require a discriminator and honor unknown MU members. Never change
  the published discriminator on a late malformed parameter; partial owning
  output remains freeable by the caller. Omitted payloads retain safe C defaults.

- **Mutable union discriminator flags across backends.** C, C++ and Java now set
  the discriminator must-understand flag, matching Zig and XTypes 1.3. The shared
  independent wire-ID fixture now checks the same bit in every backend. Canonical
  key bytes and TypeObject identities are unchanged.

- **Zig union initialization.** Fresh unions initialize the payload arm selected
  by their default discriminator. Nested aggregates and arrays retain mapping
  defaults rather than byte-zeroing hidden union state. Fresh owning values are
  safe to clone, serialize and deinitialize. Mutable decoding synthesizes a safe
  default for an omitted locally selected payload, replacing `MissingUnionMember`.

- **Zig mutable union validation.** Set the required discriminator must-understand
  bit in XCDR2 output. Decode by member ID and reject IDs inconsistent with the
  discriminator, duplicate known members, reordered known payloads, absent
  discriminators and incorrect known-member lengths. Skip unknown non-MU
  parameters and reject unknown MU parameters. A missing locally selected arm
  receives its safe mapping default. Errors after publishing an
  owning arm release its allocations. Canonical key bytes and hashes are unchanged.

- **Zig mutable union default-arm coverage.** Remove the invalid `0xffffffff`
  fallback member ID for direct IR generation; default arms use the same
  declaration-index fallback as explicit arms. Normal IDL generation already uses
  resolved member IDs. Compiled regressions cover owning defaults, default-first
  declarations, sequential/explicit/hashed IDs, exact XCDR2 output, both input byte
  orders, truncated input, allocation failures and cleanup. Run them separately
  with `zig build test-zig-union-safety`.

- **Key-hash compatibility:** all supported canonical non-primitive collection
  shapes now retain collection DHEADERs and include them in schema maximum/MD5
  policy. C/C++ and Java back-patch buffered holders; Zig shares one generated
  body between counting and streaming passes without encoded scratch storage.
  Independent variable and projected-key witnesses replace earlier missing-header
  expectations. Vendor limits/disagreements are recorded separately in
  `docs/design/native-cdr-collection-keys.md`. Regenerate affected participants
  together; ordinary sample and key-only wire encodings are unchanged.

- **Key-hash compatibility:** canonical sequences of enums/bitmasks now retain
  their XCDR2 collection DHEADER in C, C++, Java and Zig. Empty sequences include
  the count in a four-byte payload; MD5 policy accounts for the schema bound,
  independently of actual length. Checked payload arithmetic rejects UINT32
  overflow before reading elements. Fifteen new independent witnesses agree with
  Cyclone key-hash extraction. See `docs/design/native-cdr-collection-keys.md`.

- **Key-hash compatibility:** C, C++, Java and Zig canonical key holders now
  include the XCDR2 collection DHEADER for arrays of enums/bitmasks, including
  multidimensional arrays and array typedef chains. The delimiter contributes
  to the schema maximum and can change the padded-key/MD5 decision. Regenerate
  affected participants together; old and corrected hashes identify different
  instances. Primitive arrays are unchanged. Nine independent byte/hash witnesses
  agree with Cyclone DDS key-hash extraction. Further collection framing is
  described in `docs/design/native-cdr-collection-keys.md`.

- Java scalar field filtering skips array typedefs, avoiding invalid `.getValue()`
  calls on enum arrays in generated single-file and split output.

- Preserve nested key-only sequence projections during allocation-free native preflight.

- Contain allocating C++ hash-callback defaults and preserve valid union arms when construction fails, including partial arrays.

- Preserve IDL module namespaces and codec C linkage in per-type C++ split
  headers, including cross-module dependencies and owning union lifecycles.

- **C++ mutable optional reuse.** Clear optional fields in the active decode
  projection before reading mutable parameters, so omitted fields cannot retain
  values from a previous sample. Include inherited fields and optional arrays;
  key-only decoding preserves non-key state. Compiled STL/PMR regressions exercise
  present/absent/re-present samples and inherited projections in both byte orders.

- **C++ optional arrays compile and round-trip.** Direct optional arrays use
  `std::optional<std::array<...>>`, including multidimensional arrays and arrays
  of array typedefs. Existing optional typedefs keep their alias types. Generated
  CDR indexing works for these wrappers in STL and PMR modes; ordinary member
  arrays retain their existing representation. Compiled checks cover both CDR
  versions, byte orders, present/absent values, counting writers and truncation.

- C declarations put bounded string/wstring capacity after member array
  dimensions, matching codec indexing. Regenerate affected C bindings together;
  native array strides change even though total storage size is unchanged.

- C++ decoder entry points translate `std::bad_alloc` and `std::length_error`
  into `ZIDL_CDR_OVERFLOW` when exceptions are enabled. Failed decodes leave
  destructible, potentially partial output and bounded reader progress. Fault
  injection checks STL/PMR cleanup, retry and hash-output preservation. Generated
  codecs still compile without exceptions; C++ consumers requiring exception-free
  checked allocation failure should use generated C values/codecs. STL/PMR remains
  the C++ mapping. See `docs/design/cpp-codec-allocation.md`.

- C/C++ decoders validate sequence counts against declared bounds and probe the
  complete wire extent before allocating a sequence container. Primitive spans use
  a bulk check; variable-size and nested elements use an allocation-free skip walk
  respecting XCDR2 collection/member boundaries. Skip traversal also rejects counts
  above sequence bounds. Compiled regressions cover both XCDR versions and byte orders,
  rejected-input allocation counts, nested typedef/struct elements, and cleanup.
  Valid samples can still encounter ordinary allocator/STL allocation failures.

- Remove the transitional `zidl-rt` package and `zidl_rt` module export after
  zidl and zzdds migrated. Import codec APIs from `zidl_cdr` and ownership,
  allocator, entity and authoring support from `zidl_bindings`.

- The shared native C ABI archive links with MSVC when built for an MSVC-ABI target
  (`-Dtarget=x86_64-windows-msvc`). It names `ntdll`, which its Zig runtime calls, as a
  default library, and no longer bundles the UBSan runtime, whose `/exclude-symbols`
  directives MSVC warned about. `test-external-c` links it with `cl` on Windows CI. An
  archive for Zig's default Windows target (GNU ABI) still does not link with MSVC.

- Add `@success_result(value)` for integer typedefs: an operation returning one succeeds
  only with that value. When such an operation takes an `in` `@callback` argument and
  returns anything else, the C++ and Java bindings release the registration they built
  for it. This replaces C++'s release on a nonzero return from an operation named
  `set_listener`; Java released on no failure, so a rejected call kept its Java listener
  alive.

- **Breaking:** only `@callback` makes an interface a callback. An interface whose name
  ends in `Listener` is no longer treated as one without it, and an operation named
  `set_listener` no longer releases its listener on a nonzero return. Annotate listener
  interfaces `@callback`, and return-code typedefs `@success_result`.

- C++ and Java find a callback's getter by its shape, not the name `get_listener`: an
  operation with no arguments returning a `@callback` interface. A `create_*` call's
  read-back uses the created interface's one getter for the callback's type or a base
  of it, and skips the read-back when there are several. The generated calls now use
  the getter's own name.

- Add optional `--handle-retire-query` support for C++ and Java bindings so late
  callbacks cannot recreate wrappers after logical deletion. Add runtime box
  retirement state and idempotent notification, separate from memory cleanup.

- C++: the first use of an entity identity cache no longer allocates on the heap. Since
  v0.3.25 its mutex and map were created with `new`; they now live in static storage, so an
  application that forbids heap allocation once started can still create its first entity of
  a family (e.g. a `GuardCondition`) afterwards.

- Java: boxing an entity no longer returns a destroyed entity's wrapper of the wrong class. The
  shared box-identity cache of a `@shared_c_abi_box` family kept an entry until its Java object
  was collected, so once an entity was deleted and its address reused for an entity of another
  type in the family, boxing the new one returned the old wrapper (for example a `DataReaderImpl`
  from `create_datawriter`), and its first interface call threw `IncompatibleClassChangeError`. A
  cached object is now returned only if it implements the requested interface; otherwise a new
  wrapper is made. Every Java entity interface now has an identity cache, hashed on the handle,
  that keeps every live wrapper of a handle and reclaims collected ones as it is searched.

- C++: a family root's `_getOrCreate` (e.g. `EntityImpl`, used by `StatusCondition::get_entity`
  and WaitSet results) boxes a handle as the member it really is, resolved through the provider's
  checked downcasts, so it no longer returns a destroyed entity's wrapper of another class.

- New `--handle-retire-hook <name>` (C++ `--cpp-generate-impl`, Java): the provider exports
  `<name>_observe`/`<name>_unobserve` and reports each entity handle it frees, including by
  cascading deletes. The binding drops the handle's wrapper from its cache and retires it: its
  operations no longer reach the provider and its handle accessors return null, and the address
  gets a new wrapper. zidl-rt's `freeEntityBox` reports, and `exportHandleRetireHook` exports the
  two functions. New `@retired_result(value)` on a typedef sets what a retired wrapper's
  operations returning it give (e.g. `RETCODE_ALREADY_DELETED`). See
  `docs/design/handle-lifetime.md`.

- C++: `get_listener()` reads the listener back from the provider instead of a copy in the
  wrapper, which was empty for an entity created with a listener and outlived the entity.

- Callback structs (C and Zig) end with an optional `retain_listener_data`, after
  `listener_identity`: a provider handing `listener_data` back through a `get_listener` calls it
  first, and the caller releases that reference, so a concurrent replacement cannot free it.
  The C++ and Java bindings set it.

- Listener identity: callback structs (C and Zig) end with `listener_identity`, after
  `release_listener_data`. A middleware treats registrations with the same non-null identity,
  or else the same `listener_data`, as one listener. New `@shared_base` interface annotation:
  the C++ backend inherits it virtually, rejects it on an interface that declares operations
  or attributes, and `c_listener` passes the object's `@shared_base` subobject (else its
  complete object) as the identity. The Java bridge keeps one reference-counted native
  context per listener object, found through a registry at registration, so every
  registration of an object passes the same `listener_data`.

- C++: a listener registration owns a reference to its listener. `c_listener` takes a
  `shared_ptr` and sets `release_listener_data`, so a listener replaced or cleared while one
  of its callbacks runs, or passed only to a `create_*` call, stays alive until the core
  releases it. A `set_listener` or `create_*` that installs no listener releases its
  registration at once.

- C++: the generated bindings compile and work without RTTI or exceptions, and use RTTI
  where the compiler provides it.
  - Every entity interface declares a virtual `_zidl_handle_<C type>()` accessor that each
    generated Impl overrides for its own interface and each one it inherits. Entity
    parameters convert through it instead of a `dynamic_cast` cascade. A pointer the binding
    did not create (a test double, say) now reaches the C ABI as a nil entity instead of
    throwing `std::invalid_argument`.
  - Listener registration takes the listener interface itself and dispatches through its
    virtual functions, with no cast to the generated `FooListenerBase`. A listener that
    implements the interface directly, which was silently not installed, now registers.
  - Shared family caches tag each entry with the class that created it, replacing
    `dynamic_pointer_cast`.
  - Without `@shared_base`, the listener identity is the complete object where RTTI is
    available (`ZIDL_HAS_RTTI`, detected or user-defined), else the listener interface's
    own subobject.
  - `zidl_allocator_pmr.hpp` aborts on allocation failure when exceptions are disabled
    (`ZIDL_HAS_EXCEPTIONS`).

- Extend generated authoring with conditional `_setting` handling, owned skip
  reports, explicit compatibility choices and independent reads from existing values
  (`decodeTomlFrom`). Keep legacy `applyToml` unchanged.

- Add opt-in `--zig-generate-authoring` metadata and strict arena-owned decoding
  through `zidl_rt.authoring`: presence/provenance, bounded record collections,
  named-key injection, canonical enums and failure-safe cleanup. Keep legacy
  `applyToml` output and dependency behavior unchanged. Generated decoder fixtures
  run in the regular test suite and emitted coverage artifacts.

- Keep normal `zig build test` success output quiet, with `-Dverbose-tests=true`
  for detailed output. Report missing optional Java/JNI tools as skip steps instead
  of configure-time warnings. Suppress Java's unavoidable generic-array conversion
  only on the affected generated constructor, and enforce unchecked-clean compilation
  of the Java known-answer fixture.

- Add an experimental Zig wire typesupport library generator and middleware-neutral
  C descriptor ABI, with minimal XTypes identities/dependencies, allocation-free
  sample validation and full/key-only key hashing for a restricted final/bounded
  subset. Include a standalone library build recipe and Linux C/Zig hosts loading
  equivalent and conflicting exports from independent projects. This is not a
  frozen ABI or an implementation of zzdds registration/hot reload.
  Preserve module annotations across reopenings so unsupported module semantics
  cannot silently disappear before library validation. Reject incompatible library
  options through both the CLI and direct backend API before producing output.

- **C++ and Java: an operation in an importing file now accepts the imported file's own
  subtypes for a parameter declared as an imported base interface.** For example, an
  extension IDL operation taking `DDS::TopicDescription` now accepts a `DDS::Topic`,
  `DDS::ContentFilteredTopic` or `DDS::MultiTopic` even when the extension file never
  names them. Previously the generated adapters only knew the generating file's own
  subtypes. In C++ the call threw `std::invalid_argument` for the missing ones; in Java
  the argument's handle was passed unconverted, giving the native side the wrong
  interface view (a crash). The IR now lists every interface an imported file declares
  (`Spec.imported_interfaces`), and both backends consider them as candidates after the
  file's own. Java JNI sources also declare the widening dispatchers with
  `ZIDL_JAVA_MAYBE_UNUSED`, since an imported base may now get one this file never calls.
  Also fixed in the same path: the C++ backend decided which interfaces own a
  `native_handle()` from the generating file alone, so an imported base that is a base
  only in its own file (such as `DDS::TopicDescription`) looked like a leaf, and the
  generated adapter called a `native_handle()` the base never declares (a compile
  error). Covered by a compiled cross-file fixture,
  `test/integration/cross_file_widening/`, run by `zig build integration-test` for C++
  and Java.

- **All backends: XCDR2 now interoperates with other XTypes implementations for
  collections, mutable members and type hashes.** Checked by the new
  `test/integration/xcdr_known_answer/` fixture against reference encodings from an
  independent implementation: every backend encodes the samples to the exact reference
  bytes (XCDR1 and XCDR2) and decodes the reference bytes, and the Zig backend
  reproduces the reference minimal TypeObject hashes. **Wire-format change:** XCDR2
  output for the collections below, and every TypeObject hash, differ from earlier zidl
  releases.
  - **Collection DHEADER.** A sequence, array or map whose element type is not
    primitive (enums, bitmasks, strings, aggregates, collections) is now prefixed by a
    DHEADER in XCDR2, as XTypes requires. Previously no collection had one, so zidl's
    XCDR2 encoding of e.g. `sequence<string>` or `sequence<SomeStruct>` was unreadable
    by other vendors. An array of array typedefs is one flattened array with at most one
    DHEADER.
  - **DHEADER alignment (Zig and C runtimes).** A DHEADER reserved after unaligned data
    recorded its offset before the alignment padding, so it was patched into the padding
    with the padding counted in its length. This also affected nested `@appendable`
    structs following an odd-sized member.
  - **EMHEADER length codes 5–7 (Zig and C runtimes, Java).** For these the NEXTINT is
    the first word of the member value (its DHEADER, string length or sequence length),
    so it must be peeked, not consumed; the sizes are 4 + NEXTINT × 1/4/8. The readers
    consumed it and used the wrong sizes (and rejected LC 7), so they could not read
    other implementations' `@mutable` samples with string or collection members.
  - **Encapsulation identifiers.** Readers accept D_CDR2 (`0x0008`/`0x0009`) and
    PL_CDR2 (`0x000a`/`0x000b`); the C, C++ and Java readers previously accepted only
    CDR2. The generated zzdds writers pick CDR2 / D_CDR2 / PL_CDR2 by the top-level
    type's extensibility (C: new `zidl_cdr_write_encap_kind`; Zig: new
    `writeEncapHeaderMutable`); C, C++ and Java always wrote CDR2, which other
    implementations reject for appendable and mutable topics.
  - **TypeObjects (Zig).** Member, literal, union-member, bit-flag and bit-field
    sequences get their collection DHEADER; the equivalence hash no longer includes the
    4-byte encapsulation header; `octet` is `TK_BYTE`; enum and bitmask flags carry the
    type's extensibility (new `EnumAnnotations.extensibility` in the IR) and the default
    literal is flagged; the union discriminator is must-understand and cases are
    numbered from 1 (matching the mutable wire encoding); typedefs get `MinimalAliasType`
    TypeObjects instead of a `TK_NONE` placeholder; and a plain sequence of a fully
    descriptive element is itself fully descriptive. The result is byte-identical to
    the reference.

- **All backends: nested sequences and array-typedef elements work.**
  `sequence<sequence<T>>` (anonymous, bounded, or through a typedef) and sequences or
  arrays of array typedefs previously failed to compile (Zig, C, Java) or compiled and
  corrupted memory (C, C++: nested loops shadowed their counters). Collection code now
  names its locals by nesting depth, and:
  - **Parser:** a nested template whose inner bound is followed by the closing `>` no
    longer fails to parse (`sequence<string<5>>`, `sequence<sequence<long, 5> >`). A
    `>>` in a bound is still a shift when the bound then ends where it must
    (`sequence<long, 8 >> 1>`); a bound needing both a shift and the closing `>` of a
    `>>` takes parentheses (`sequence<string<(8 >> 1)>>`).
  - **Zig:** unbounded sequences of bounded strings compile (their buffer elements are
    inline `BoundedArray`s, not C strings).
  - **Zig:** bounded sequences of strings, sequences and array typedefs decode (they were
    `// TODO` stubs, and the bounded array-typedef case silently returned an empty
    sequence); unbounded decode counts `_length` up as elements complete; nested
    elements are released and deep-copied through new `zidl_rt.deinitOwned` /
    `cloneOwned` / `SeqElem` helpers, and member arrays of heap-owning elements get
    `deinit`/`clone` (previously none, or uncompilable).
  - **C:** nested sequence element types are named (`int32_t_seq_seq`); array-typedef
    elements are declared before the sequence type. **Behaviour change:**
    `sequence<string<N>>` is now `stringN_seq` with inline `char[N + 1]` elements; it
    was `string_seq` (`char *` elements) while the decoder wrote through those pointers
    as if they were inline arrays.
  - **C++:** `sequence<boolean>` compiles (`std::vector<bool>` elements are proxies).
  - **Java:** nested and array-typedef sequence elements decode; `sequence<Triple>` is
    `List<int[]>`; arrays of array typedefs and of sequences compile; enums and
    bitmasks use their `@bit_bound` width (Java wrote every bitmask as 4 bytes).

- **Zig backend: bounded sequences of struct/union/bitset elements no longer generate
  uncompilable decoders.** A bounded sequence stores its elements inline, so
  `typeRefNeedsAllocator` treated it as allocation-free. However, the element read for
  struct, union, bitset and exception elements (directly or through a typedef) forwards
  `allocator` to the element's own `deserializeInto`. A struct, union or key decoder
  whose only such member was a bounded sequence therefore emitted `_ = allocator;` and
  then used `allocator`, which Zig rejects ("pointless discard of function parameter").
  The allocator check now also looks through bounded sequences to their element decoder.
  Scalar, enum and bitmask elements are unchanged. Added the
  `test/integration/sequence_elements/` compile-and-run fixture (typedef'd, heap-owning,
  union and enum elements; appendable/mutable holders; a union case; an over-bound
  count) and a codegen regression test. Found while generating the zzdds discovery-broker
  control schema.

- **Zig backend: sequences now release and deep-copy heap-owning elements.** Sequence
  cleanup handled only the element buffer (plus plain string elements), so struct and
  union elements that own strings or buffers leaked, and `clone` copied them shallowly:
  - A struct or union whose only heap-owning content is a bounded sequence of such
    elements (directly, through a typedef, `@optional`, or in a union case) got no
    `deinit`/`clone` at all. It now gets both: `deinit` releases each element in place,
    and `clone` rebuilds the array from element clones, releasing partial copies on
    failure.
  - Unbounded sequences (anonymous and typedef'd) now call each heap-owning element's
    `deinit` before freeing an owned (`_release == true`) buffer. `clone` deep-copies
    elements instead of `@memcpy`, with rollback on failure.
  - Decoding an unbounded sequence of heap-owning elements initializes every element to
    its default before reading, so a failure part-way leaves `deinit` safe to call.
    `@pl_repeated` appends do the same for the element being read.
  - Behaviour change: an owned unbounded sequence now also owns its struct/union
    elements' contents. Code that builds such a sequence around borrowed element
    strings or buffers must leave `_release` false.

  Plain scalar/enum/POD-struct element sequences generate the same code as before. The
  integration fixture covers every sequence form, clone independence,
  allocation-failure rollback for clone and decode, and truncated input.

- **C backend: sequences of union and alias elements compile, and a failed decode stays
  freeable.**
  - Headers no longer name union or typedef-alias element types before declaring them.
    The hoisted `X_seq` struct forward-declared only struct elements, so
    `sequence<SomeUnion>` or `sequence<SomeAlias>` (struct, union, string or enum alias,
    or an alias chain) did not compile.
  - `typedef sequence<T> X;` now gets an `X_free` definition in `_cdr.c`, matching the
    declaration the header already had (omitted under `--c-no-free`, like the struct and
    union `_free` functions).
  - Sequence decode zeroes a heap-owning element buffer before reading into it. `_length`
    already covers every slot, so a failure part-way used to leave `_free` walking
    uninitialized elements and freeing garbage pointers.
  - When the buffer allocation fails, the sequence is left empty instead of pointing
    `_length` slots at a NULL buffer.
  - A wire length whose byte size overflows `size_t` is rejected with
    `ZIDL_CDR_OVERFLOW` before allocating. On 32-bit targets the multiplication could
    wrap to a short buffer that the element loop then overran.
  - An `@optional` member is marked present, over zeroed storage, before it is read, so
    `_free` releases whatever a failed read already allocated instead of leaking it.
  - A union's `_skip` read its discriminant into a shadowing local and then switched on
    an uninitialized one, so skipping a union consumed the wrong number of bytes.
  - `--split-files` output compiles and links for these shapes.
    - Split headers re-declared struct (and now union and alias) element types that
      their dependency headers already provide. That is a duplicate typedef under C99,
      so any split header with a sequence of structs failed to compile.
    - Union headers did not include `zidl_cdr.h`.
    - Unions and unbounded sequence typedefs got no `_cdr.c`, leaving union CDR
      functions and the typedef `_free` undefined.

  `Foo_deserialize` still expects a zeroed or default-initialized `Foo`. The new C
  integration test runs every truncation point and every allocation failure through a
  tracking allocator, against both single-file and `--split-files` output.

- **C++ backend: unions and `@optional` members compile.**
  - A union's CDR prototypes were declared once with C++ linkage after the class and
    again in the header's `extern "C"` block. Any IDL with a union and type support
    failed to compile. They are now declared once, with C linkage.
  - A struct with an `@optional` member of any type produced a `_cdr.cpp` that did not
    compile. The presence flag was an `int8_t` passed as `bool *`, and the absent
    branch emitted a stray `{`.

  The shared fixture is now also compiled and run for C++.

- **All four backends: split the `compute_key_hash_from_cdr` family so the default name is
  the safe one, and removed the compile-time/runtime guards against a non-leading `@key`
  member.** Found via a zzdds stress test (`instance` scenario, see zzdds's
  `stress-tests/README.md`): the existing function assumed its wire-bytes argument was a
  *key-only* payload (correct for RTPS DISPOSE/UNREGISTER), but zzdds's own fallback path
  (used when a peer omits the inline `PID_KEY_HASH`) always fed it a *full* ALIVE sample —
  silently misreading any `@key` member that wasn't leading.
  - The unsuffixed name (`{Type}_compute_key_hash_from_cdr` / `computeKeyHashFromCdr`) is now
    the full-payload-safe function everywhere — the one a caller should reach for by default.
    The old key-only behavior moved to a new, explicitly-named sibling,
    `{Type}_compute_key_hash_from_cdr_key_only` / `computeKeyHashFromCdrKeyOnly`.
  - **Zig**: the new `computeKeyHashFromCdr` uses `deserializeSelected(KEY_FIELD_MASK)`
    (already generated alongside it), which skips non-key members instead of assuming they
    aren't there. Also removed `deserialize`/`deserializeKey` (value-returning; out-param
    `deserializeInto`/`deserializeKeyInto` only now) and changed `computeKeyHash` to take
    `*const @This()` instead of a value — bringing Zig in line with C/C++'s existing
    out-param/by-pointer convention.
  - **C**: the new `{Type}_compute_key_hash_from_cdr` decodes the whole sample via the
    already-correct `{Type}_deserialize` and extracts the key from the result, then frees it
    (`{Type}_free`, safe on a zeroed-or-partial value) — simpler and lower-risk than a
    hand-rolled skip-aware walk, and unconditionally available (matching the old function's
    scope; not gated behind `--generate-zzdds-wrappers`).
  - **C++**: same shape as C, but no explicit free at all — `_v_data`'s members
    (`std::string`, `std::vector`, ...) release themselves via RAII on any return path.
  - **Java**: `computeKeyHashFromCdr` was already full-payload-correct (it always fully
    `deserializeFrom`s before hashing), so it needed no behavior change — only the new
    `computeKeyHashFromCdrKeyOnly` sibling (via the existing `deserializeKey`) was added.
  - Removed the compile-time guard (C's `_Static_assert`, C++'s `static_assert`, Zig's
    `@compileError`) and Java's runtime `UnsupportedOperationException`, each of which
    rejected a `@final`/XCDR1-read `@appendable` struct with a non-leading `@key` member.
    The guard was only ever protecting against the exact full-payload misuse this change
    fixes at the root — the key-only decoder's own contract (wire bytes are *just* the key,
    back to back) is unambiguous regardless of `@key` position, since `serialize_key` never
    emits non-key bytes to skip over. A `@final` struct with a non-leading `@key` member,
    previously a hard compile error in the C++ and Zig backends (and a runtime throw in
    Java's XCDR1 path), is now legal in all four.
  - `zzdds`-side follow-up landed same date: `resolveKeyHash`'s fallback now dispatches on
    change kind (`compute_key_hash_from_cdr_key_only` for DISPOSE/UNREGISTER's genuine
    key-only payload, `compute_key_hash_from_cdr` for ALIVE) instead of calling one function
    regardless of kind. See zzdds's `CHANGELOG.md` 2026-09-14.

- **C/C++ backends: the generated `{Type}TypeSupport_register(...)` wrapper now also passes
  `{Type}_compute_key_hash_from_cdr_key_only`** to `zzdds_register_type_support`, which grew
  a matching `compute_key_hash_key_only_fn` parameter (inserted right after
  `compute_key_hash_fn`) — see zzdds's `CHANGELOG.md` 2026-09-14 for the C-ABI side. A C++
  consumer (always routed through the generated wrapper) needs no source change. A C
  consumer calling `zzdds_register_type_support` directly (zzdds's own `examples/c/*` do)
  needs to add the new argument — a real signature break, consistent with this project's
  pre-1.0 no-ABI-stability stance (`decisions.md`).

- **Zig backend: generated `deinit()` is now idempotent, and `deserializeInto` /
  `deserializeFromPlCdr` self-clean on a mid-decode error.**
  - A plain unbounded `string` field is now reset to `""` right after being freed
    (`emitPlainStringFreeStmt`), matching the reset-after-free that sequence fields and
    `@pl_retain_unknown`'s `unknown_params` already had. A second `deinit()` call — whether
    from a caller's own stray double-call or from the new internal `errdefer` below racing a
    caller's own `defer out.deinit(alloc)` — is now a safe no-op instead of a double-free.
    Struct/union fields that delegate to a nested type's `.deinit()` inherit this
    automatically (recursive, including inherited base structs), since the leaf fix is the
    only place that was non-idempotent.
  - Generated `deserializeInto` (struct and union) and `deserializeFromPlCdr` now carry
    their own `errdefer out.deinit(allocator)`, so a mid-decode error leaves `out` fully
    cleaned rather than merely safe-to-clean — closing the previously-documented
    family-wide contract that relied on the caller's own `defer out.deinit(alloc)` idiom.
    For `deserializeFromPlCdr` the `errdefer` is registered only after the
    `error.RetainedOutputNotEmpty` freshness check, so rejecting a non-fresh `out` never
    tears down state the caller still owns.
  - **Union `deserializeInto` decodes the discriminant into a local instead of writing
    `out._d` directly**, for both the `@final`/XCDR2 and `@mutable` EMHEADER-loop shapes. A
    union's payload storage (`_u`) has no per-field safe default the way struct members do
    (`= undefined`, since it's shared, untagged storage) — a heap-owning case's payload is
    decoded into a local temporary and only assigned to `out._u` on success, so writing the
    new discriminant into `out._d` any earlier would let a mid-case decode failure leave
    `out._d` pointing at a case whose `out._u` is still genuinely undefined. Three Greptile
    review rounds on this, each closing a distinct way the generated `errdefer
    out.deinit(allocator)` could still reach that undefined memory:
    1. The base case above (discriminant committed before the payload).
    2. For the `@mutable` EMHEADER loop specifically (case values may be interleaved with
       other members across iterations, unlike the single-shot `@final`/XCDR2 switch),
       committing `out._d` once at the end of the loop instead of per-case left it stale
       relative to an `out._u` a prior iteration already published, so a later, unrelated
       iteration's failure could leak that payload or free the wrong arm.
    3. A union whose discriminant *default* selects a heap-owning case (e.g. `union U
       switch(long) { case 0: string s; ... }`) — a failure before anything is ever
       published (reading the DHEADER or the discriminant itself) left `out._d` at that
       default, so an unconditional `errdefer` would follow it into the owning arm and free
       undefined memory regardless of points 1-2 being fixed.
    Final shape: `errdefer` is registered ONCE at function scope — required for point 2,
    since `errdefer` is block-scoped in Zig and one registered inside a loop iteration does
    not carry over to protect a later iteration once the current one exits normally — guarded
    by a local `_published` flag that starts `false` and is set `true` only in the same
    statement group that commits both `out._u` and `out._d` together, closing points 1 and 3
    without reopening point 2. New compile-and-run regression suite
    `test/integration/zig_union_safety/` covering all three: a mid-case truncation, a
    later-iteration failure after an earlier payload already published, a failure before the
    discriminant is ever read on a union whose default case owns memory, and the
    successful-decode path — each extensibility shape where it applies. A closely related,
    deeper pre-existing hazard remains and is deliberately NOT fixed here: calling `deinit()`
    directly on a genuinely fresh, never-decoded value of such a union (not via
    `deserializeInto` at all) is still unsafe — see `docs/roadmap.md`.
  - Unbounded `wstring` fields are unaffected — they have no generated cleanup at all yet,
    a separate pre-existing gap (`docs/roadmap.md`).

- **PL_CDR decode gained a strictness `mode` and an opt-in lossless-retention mode**
  (`--zig-pl-cdr`, `@mutable` types), for a DDS core adopting the generated codec for real
  RTPS SPDP/SEDP traffic instead of a hand-rolled parser.
  - `deserializeFromPlCdr` now takes `mode: zidl_rt.PlMode`. `.lenient` matches a
    hand-rolled RTPS parser (end the loop at a truncated tail or a missing `PID_SENTINEL`,
    round a non-multiple-of-4 length up). `.strict` returns `error.TruncatedParameter` /
    `error.MissingSentinel` / `error.MisalignedParameter` for those, plus
    `error.UnknownMustUnderstand` for an unrecognized PID with the must-understand flag
    (`pid & 0x4000`, RTPS 2.5 §9.6.4 Table 9.6), `error.DuplicateParameter` for a
    repeated non-`@pl_repeated` PID, and `error.TruncatedParameter` when a known member's
    encoding reads past the parameter's declared length. Contract matches `deserializeInto`:
    `out` must be a fresh `.{}` and on error may be left partially populated for the caller
    to `deinit`. A retaining type returns `error.RetainedOutputNotEmpty` if `out` already
    holds retained parameters (freeing them here could cross allocators).
  - The Zig backend rejects (`error.PlRetainUnknownFieldCollision`) a `@mutable`
    `@pl_retain_unknown` struct, built with `--zig-pl-cdr`, that declares its own
    `unknown_params` member — it would otherwise emit two fields of that name. Only checked
    where the field is generated; other backends and non-`@mutable` types are unaffected.
  - New internal `@pl_retain_unknown` struct annotation: the generated struct gets
    `unknown_params: []zidl_rt.RawParam`; `deserializeFromPlCdr` keeps every parameter it
    has no member for (value bytes, owned) and `serializePlCdr` replays them before the
    sentinel, so decode → re-encode preserves vendor extensions and not-yet-modelled
    parameters. Generated `deinit`/`clone` cover the field.
  - `zidl_rt`: `CdrReader.readPlParam` takes a `PlMode`; new `PlParam.value_start`, new
    `RawParam` type, new `PlCdrWriter.writeRawParam` / `writeBytes`, re-exported as
    `zidl_rt.PlMode` / `zidl_rt.PlParam` / `zidl_rt.RawParam`. The `PlParam` flag-bit doc
    comment was corrected (`0x8000` = vendor, `0x4000` = must-understand).
  - New compile-and-run integration suite `test/integration/zig_pl_cdr/`.

- **Zig backend: fixed `@optional` sequence / array members** (surfaced by a DDS core
  calling the PL_CDR codec for real — these paths compiled but were never exercised
  before). An `@optional` unbounded-sequence or fixed-array member no longer miscompiles:
  - **Field type.** `@optional octet x[16]` is now `?[16]u8`, not `?u8` — the array
    dimension is applied inside the optional. (Also fixes the `serialize` loop over the
    captured value.) A scalar `@default(v)` is not assignable to an array type, so — like a
    non-optional array member — it is ignored and the `@optional` array field initializes
    to `null`.
  - **Decoder temp.** The `@optional` decode arm's temp is now typed
    `@typeInfo(@FieldType(@This(), "<name>")).optional.child` instead of a freshly
    re-emitted anonymous `extern struct` literal, so `out.<name> = <temp>` for an
    unbounded-sequence member no longer fails with a nominal type mismatch. Applies to the
    `@mutable`, XCDR2, and `--zig-pl-cdr` decoders (shared `emitOptionalMemberDecode`).
  - **`deinit` / `clone`.** Generated cleanup for an `@optional` member that needs it (an
    unbounded sequence/string, or a nested type with its own `deinit`) now unwraps the
    optional (`if (self.<name> != null) { … self.<name>.? … }`) instead of accessing
    `self.<name>._release` / calling `self.<name>.deinit(alloc)` on the `?T` directly.
    `clone` nulls the shallow-copied optional and rebuilds only when present, with a
    presence-guarded errdefer.
  - New `OptSeqRec` (`@mutable`/PL_CDR) and `OptSeqRecApp` (`@appendable`/XCDR2) fixtures +
    tests in `test/integration/zig_pl_cdr/` covering `@optional sequence<octet>` /
    `sequence<string>` / `octet[16]` decode, serialize, deinit, clone, and the
    absent-→-`null` path on all three decoder families.

- **Zig backend: fixed a vendor-specific PID aliasing a standard `@id` in the PL_CDR
  decoder's switch.** `deserializeFromPlCdr` dispatched on `_p.pid & 0x3FFF`, but RTPS 2.5
  §9.6.4.2.1 reserves bit `0x8000` for vendor-specific PIDs whose low 15 bits are the
  vendor's own private numbering — never one of the struct's `@id`s. A real-world hit:
  RTI Connext sends a vendor PID `0x8021` (a compressed TypeObject blob) that
  `0x8021 & 0x3FFF` maps to `0x0021`; a DDS core with `PID_PRESENTATION` at `@id(0x21)`
  tried to parse the blob as that policy and failed. The switch discriminant now routes
  any `0x8000`-flagged PID straight to the `else` (retain/skip) arm:
  `const _stdpid: u32 = if ((_p.pid & 0x8000) != 0) 0x1_0000 else _p.pid & 0x3FFF;`. New
  `VendorAliasRec` fixture + integration test (`test/integration/zig_pl_cdr/`) decodes a
  vendor PID that aliases a modelled member and asserts the member is untouched and the
  vendor bytes land in `unknown_params`; codegen substring test updated.
  - Since `@id` is an unbounded `u32`, a `@mutable`/`--zig-pl-cdr` struct could in
    principle declare `@id(0x10000)` and collide with the `0x1_0000` sentinel above (every
    vendor PID would then decode into that member instead of being retained/skipped). Any
    `@id` above `0x3FFF` on such a struct is now rejected at generation time
    (`error.PlCdrMemberIdOutOfRange`) — it was already unreachable by a real 16-bit wire
    PID (`_p.pid & 0x3FFF` never exceeds `0x3FFF`), so this closes a latent gap rather than
    a new restriction. (Greptile, PR #50.)

## v0.3.12-zig.0.16.0 — 2026-08-30

- **Fixed `get_key_value` returning the wrong key for types whose `@key` member is not
  first.** zzdds stores the whole last-alive sample keyed by instance handle
  (`key_registry` on the writer, `key_cdr` on the reader), not a key-only blob, but every
  backend's generated `get_key_value` parsed it with the *key-only* deserializer
  (`deserializeKeyInto` / `{Type}_deserialize_key` / `deserializeKey`), which expects a
  stream that starts at the key member. For `struct M { string label; @key long id; }` it
  read `label`'s length prefix as `id`; it only worked when the key was the leading
  member. Found by zzdds's stress-suite `instance` scenario. Key-only helpers are
  unchanged (still used for disposed/unregistered samples on the take path).
  The fix is a **selective-parse family**, emitted per Topic struct under
  `--generate-zzdds-wrappers`: a `FieldMask` (`u64`, member index → bit),
  `KEY_FIELD_MASK`, a `name → index` lookup, `deserialize_selected(reader, want, out
  [, alloc])` — walks members in declaration order, decoding the ones whose bit is set in
  `want` and **skipping** (not decoding) the rest — and `deinit_selected(out, want
  [, alloc])`, which frees exactly the wanted heap members. `get_key_value` drives it with
  `KEY_FIELD_MASK`, so a large non-key member (a blob, a long string) is stepped over, not
  allocated and copied. Fallback to the full deserializer for a struct with a base type or
  > 64 members.
- **`get_field_from_cdr` now skip-parses too** (all four backends). ContentFilteredTopic /
  QueryCondition evaluation resolves the referenced field name to its member index and
  calls `deserialize_selected(1 << idx)` instead of a full `deserialize` — so a filter
  like `count > 5` on a type with a 100 KB non-key member no longer decodes (and, in
  C/C++, allocates + frees) that member on every sample. Previously each `get_field`
  call did a full decode; a multi-field filter (`a > 5 AND b < 10`) did one per reference.
  - **Zig**: `deserializeSelected` / `deinitSelected` / `KEY_FIELD_MASK` / `fieldIndex`.
    Runtime test: `test/integration/zig_wrapper_contract` "deserializeSelected …".
  - **C**: `{Type}_deserialize_selected` / `{Type}_deinit_selected` / `{TYPE}_KEY_FIELD_MASK`
    / `{Type}_field_index`.
  - **C++**: `{Type}_deserialize_selected` / `{TYPE}_KEY_FIELD_MASK` / `{Type}_field_index`
    — no `_deinit_selected` (the `::Foo` members are RAII, so a mid-parse error and normal
    teardown are both handled by `key_out` going out of scope).
  - **Java**: `{Type}.deserializeSelected(buf, cdrBase, xcdrVersion, want)` /
    `{Type}.KEY_FIELD_MASK` / `{Type}.fieldIndex(name)` — no `deinitSelected` (GC).
  - C/C++ compile-verified against the real zzdds headers; Java compile-verified
    (golden compiled by `integration-test`) and runtime-verified
    (`test/integration/java/Test.java` "testSampleDeserializeSelected").
- **`skipPrimitives(count, elem_wire_size)`** — `CdrReader.skipPrimitives` (zidl-rt) and
  `zidl_cdr_skip_primitives` (zidl-cdr) — plus a `skip()` fast path: a
  `sequence<primitive>` / primitive array is stepped over with one aligned cursor advance
  instead of a per-element read-and-discard loop. The C and C++ backends' near-verbatim
  skip codegen is now a single shared module, `src/backend/cdr_skip.zig` (skip is
  representation-agnostic — it never touches the output struct).
  - `count == 0` short-circuits before the element-alignment step: an empty sequence
    emits only its length prefix (no elements → no leading alignment padding), so
    aligning would consume bytes belonging to the next member. Manifested in XCDR1 where
    element alignment (up to 8) exceeds the 4-aligned post-length cursor. (greptile PR #47)
  - The C helper rejects a `count` whose `count * elem_wire_size` would wrap `size_t` on
    a 32-bit target rather than skipping a truncated body past the bounds check. The Zig
    helper already checked this (`std.math.mul`).
  - `zidl_cdr_skip` and `reader_read_slice` now bounds-check as `n > data_len - pos`
    (the subtraction is safe — `pos <= data_len` is invariant) instead of `pos + n >
    data_len`, which wraps for a hostile `n` on a 32-bit target and would move the
    cursor backwards. (greptile PR #47)
  - `reader_align_pos` clamps to `data_len` — a sample truncated inside a member's
    alignment padding could otherwise leave `pos` past the buffer, underflowing the
    `data_len - pos` check above and letting a later read run off the end. (greptile
    PR #47, security)

## v0.3.11-zig.0.16.0 — 2026-08-25

- **User-supplied CDR allocator implemented** (`ZidlAllocator` + `zidl_cdr_set_allocator`,
  `packages/zidl-cdr`). `zidl_cdr_read_string`/`read_wstring`, the C backend's generated
  inline sequence-buffer allocation, and `@default("...")` string handling all route
  through `zidl_cdr_alloc`/`_free`/`_strdup`/`_free_str`/`_free_wstr`, falling back to libc
  when no allocator is registered. Deliberately **process-wide** (one global, set once at
  startup) — see `docs/decisions.md`.
- **`--cpp-pmr-containers`** (C++ backend): opt-in `std::pmr` container generation so
  `std::vector`/`std::string` fields in generated types route through a caller-controlled
  allocator. Source/ABI break, hence opt-in.
- **`{Type}_free()` bodies** for the C backend completed, including two previously-silent
  gaps: string-only structs and bounded-sequence-only structs had no `_free()` declared at
  all.
- Fixed four C++ backend bugs surfaced only by a real compile+link+run of zzdds's own
  `zzdds_impl.cpp` (not `dcps_impl.cpp`): cross-module `native_handle()` override mismatch
  (import-fill was clearing real `.bases`); listener trampoline resolving a cross-module
  `@callback` entity parameter's class in the wrong namespace; an `_getOrCreate` regression
  compiling `make_shared` bodies for intentionally-abstract entity classes; scalar-typedef
  listener parameters passed by pointer where the C listener struct declared them by value.

## v0.3.10-zig.0.16.0 — 2026-08-25

- Fixed float32 content-filter metadata generation.

## v0.3.9-zig.0.16.0 — 2026-08-24

- Fixed a `key_hashes` allocator mismatch in the raw-op typed wrappers.

## v0.3.8-zig.0.16.0 — 2026-08-23

- **Raw / loaned DataReader & DataWriter codegen**, all four backends. Replaces the old
  hand-written, C/C++-only `zzdds_*_raw` family with real `dcps.idl` operations
  (`take_raw`, `read_raw`, `take_next_instance_raw`, `read_next_instance_raw`,
  `return_loan_raw` on `DataReader`; `write_raw`, `loan_raw`, `publish_loan_raw`,
  `return_loan_raw` on `DataWriter`), generated the same way every other reader/writer op
  is. `max_len == 0` signals loan-vs-copy, inferred from parameter shape (no new
  annotation); this retroactively fixed the `_w_condition`/`take_next_instance` family's
  spec compliance too. Design: `zzdds/docs/design/raw-loan-api.md`.
- `zidl-cdr` gained a third `ZidlCdrWriter` mode (`zidl_cdr_writer_init_counting`) for
  client-side write-loan sizing; wired into the C/C++ backends' generated
  `write`/`dispose`/`unregister`.
- Java write-loan buffers land as a `java.zig` codegen special case
  (`isWriteLoanBufferOp`) producing a real `java.nio.ByteBuffer`-backed
  `loan_raw`/`publish_loan_raw`/`return_loan_raw`, preserving buffer identity across the
  JNI boundary (the generic per-op marshaling copied through a fresh buffer per call,
  losing identity — confirmed to publish uninitialised memory before the fix).
- Fixed a real gap: C and C++'s typed reader family carried a 3-field `zzdds_sample_info`
  instead of the 12-field spec `SampleInfo`; Java's `Sample` had the same gap. Only Zig was
  correct before.

## v0.3.7-zig.0.16.0 — 2026-08-20

- Fixed the Java JNI `@optional` scalar marshaling path, which crashed the JVM
  (`zzdds_UdpConfig.deinit` dereferencing garbage) — a real C-ABI struct-layout mismatch,
  fixed via zidl's C-ABI mirror mechanism (`@optional` scalars only; string / nested-struct
  / sequence optional members still need the same treatment — see roadmap Known Gaps).
- Fixed `javaFieldDescriptor` (`descriptor()`) generation, found in the same generator.

## v0.3.6-zig.0.16.0 — 2026-08-18

- Fixed a Zig `getFieldFromCdr` unused-parameter bug.
- Exposed `instance_state` on Java's batch-take `Sample` family (was an
  `UNKNOWN_INSTANCE_STATE` -1 sentinel).

## v0.3.5-zig.0.16.0 — 2026-08-13

- **C-ABI entity identity unified across bindings.** A C-ABI handle is the address of a
  heap `EntityBox{ptr, vtable}` with no type tag; each interface *view* of one object was
  boxed to its own address, so an application could not recognise a `GuardCondition` it
  attached to a `WaitSet` in `wait()`'s base-`Condition` result by handle/wrapper identity.
  Fixed at the root with a new `@shared_c_abi_box` IDL annotation and a nested
  `CAbiViews`/`unboxAsView` box representation (opt-in per interface): every primary-base
  ancestor view of an object now shares one cached box. Propagated to C++ (shared-family
  `_getOrCreate` — one cache per box-identity family, not per concrete class) and Java (a
  native weak-global-ref box cache — Java had no wrapper-identity cache at all before).
  Design: `docs/design/binding-c-abi-identity.md`.
- **ContentFilteredTopic filtering wired for every backend** via `get_field_from_cdr` —
  previously no backend emitted zzdds's `TypeSupport.get_field` hook, so CFT filtering
  silently never activated in any binding. Needed a Java bare-`sequence<T>`-param JNI
  marshaling fix along the way.
- **Java backend: real entity JNI bridge, QoS/status struct marshaling, listener JNI
  upcall trampolines, `--generate-zzdds-wrappers` support.** Previously `dcps_jni.c` never
  linked (wrong symbol names, structs/listeners by value, naive `jobject`↔handle casts) and
  was never compiled or run. Also fixed a `jstring` handling bug (`string`/`wstring` params
  and returns cast directly to `const char *` instead of going through
  `GetStringUTFChars`/`NewStringUTF`) that produced consistent-garbage topic/type names
  within one JVM — invisible in-process, a silent cross-process discovery-match failure.
  Verified with two real JVM processes over UDP RTPS plus a compiled+linked JNI integration
  test in `integration-test`.
- **`--zig-generate-toml-config`** (Zig backend): per-struct `applyToml(alloc, table)`
  driven entirely by the IR. Found and fixed a real pre-existing leak: `clone()` was only
  emitted in the typesupport-enabled path, never under `--no-typesupport`.
- **`--cpp-impl-override` / `--cpp-impl-include`** (C++ backend): lets `--cpp-generate-impl`
  construction and `dynamic_cast` parameter-adaptation sites resolve a vendor-extended
  concrete class instead of the default abstract one. Scoped as a blind mechanism (no
  second-IDL parsing) so a future plugin could emit it.
- **`--c-no-free`** (C backend): suppresses `{Type}_free()` for a whole generation pass, for
  a consumer that already exports `{Type}_free` for the same structs from elsewhere (zzdds
  hit 25 duplicate-symbol link errors compiling its own `dcps_cdr.c` into `libzzdds.so`).
- **`--zig-generate-c-api` bare `sequence<EntityInterface>` params**: entity-sequence
  elements (`DataReaderSeq`, `ConditionSeq`, …) now boxed to the C-ABI single-opaque-pointer
  layout instead of the native 16-byte fat-pointer, fixing binary-layout corruption.
- **Zig backend `computeKeyHashFromCdr` + `deinit()`/`clone()` parity**: generates the
  Zig-backend equivalent of C/C++/Java's `{Type}_compute_key_hash_from_cdr`, and widened
  `deinit()`/`clone()` to cover plain unbounded `string`/`wstring` fields (previously only
  unbounded sequences — a real leak in generated code).
- **C++ backend `dynamic_cast` for entity parameters now tries every sibling implementor**
  (`collectBaseImplementors`), e.g. `TopicDescription` → `Topic`/`ContentFilteredTopic`;
  fixed a bug where `ReadCondition` (both a base and a real interface with its own ops) was
  wrongly excluded from that set.
- Fixed an entity-sequence typedef `_free` stride bug.

## v0.3.0–v0.3.4-zig.0.16.0 — 2026-07-31 … 2026-08-11

- Java backend updates and Java XCDR1/XCDR2 interop fixes (PRs #34, #35).
- Cross-backend C-ABI / JNI bug fixes (#36).
- Added missing implicit typed-DataReader/DataWriter methods across backends: the full
  `read_w_condition`/`take_w_condition`/`*_next_instance_w_condition` family (missing from
  every backend), batch `read_instance`/`take_instance` (C/C++/Java), and Java's
  `get_key_value`/`lookup_instance`/`register_instance`/`*_w_timestamp` family (#37, #38).
  Instance selection respects the condition per spec §2.2.2.5.3.18-19.

## v0.1.x–v0.2.x-zig.0.16.0 — 2026-05 … 2026-07

- Initial IDL4 front end (parser, semantic analysis, IR builder), and the C, C++, Java, and
  Zig backends with inline XCDR1/XCDR2 CDR.
- `--generate-interfaces` (opaque-handle / vtable interface+impl split), `--generate-c-api`
  (Zig C-ABI export wrappers), `--generate-zzdds-wrappers` (typed DataReader/DataWriter),
  `--zig-pl-cdr` (RTPS ParameterList CDR, Zig only), `--profile xrce` + `--zig-version
  0.15.1` (bounded-only XRCE-profile Zig output on `zidl_rt.BoundedArray`).
- TypeObject/TypeIdentifier encoder (Zig backend only).
- Const type-checking and union-discriminant-type validation diagnostics (PR #20).
- Entity-handle heap-boxing on the zidl side; the `as_{Base}` upcast vtable slot; the C
  backend's opaque `typedef struct Foo_s *Foo;` handle representation.
