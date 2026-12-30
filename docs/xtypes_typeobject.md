# TypeIdentifier / TypeObject Reference

Extracted from DDS-XTypes v1.3 (formal/20-02-04), Annex B and §7.3.4.
Implementation: `src/xtypes/root.zig` (minimal and complete TypeObjects and identifiers for
every IR type, backend-neutral; TypeInformation and TypeObject tables for every backend),
`src/backend/zig_typeobject.zig` (Zig's `type_object` constant),
`packages/zidl-xtypes/src/root.zig` (constants).

---

## EquivalenceKind

| Constant | Value | Meaning |
|---|---|---|
| `EK_MINIMAL`  | `0xF1` | MinimalTypeObject |
| `EK_COMPLETE` | `0xF2` | CompleteTypeObject |
| `EK_BOTH`     | `0xF3` | Fully-descriptive (plain/primitive); same under both relations |

---

## TypeKind (TK_*)

| Constant | Value | IDL type |
|---|---|---|
| `TK_NONE`      | `0x00` | Placeholder / unsupported |
| `TK_BOOLEAN`   | `0x01` | `boolean` |
| `TK_BYTE`      | `0x02` | `byte` |
| `TK_INT16`     | `0x03` | `short` / `int16` |
| `TK_INT32`     | `0x04` | `long` / `int32` |
| `TK_INT64`     | `0x05` | `long long` / `int64` |
| `TK_UINT16`    | `0x06` | `unsigned short` / `uint16` |
| `TK_UINT32`    | `0x07` | `unsigned long` / `uint32` |
| `TK_UINT64`    | `0x08` | `unsigned long long` / `uint64` |
| `TK_FLOAT32`   | `0x09` | `float` |
| `TK_FLOAT64`   | `0x0A` | `double` |
| `TK_FLOAT128`  | `0x0B` | `long double` |
| `TK_INT8`      | `0x0C` | `int8` |
| `TK_UINT8`     | `0x0D` | `uint8` / `octet` |
| `TK_CHAR8`     | `0x10` | `char` |
| `TK_CHAR16`    | `0x11` | `wchar` |
| `TK_STRING8`   | `0x20` | `string` (named type) |
| `TK_STRING16`  | `0x21` | `wstring` (named type) |
| `TK_ALIAS`     | `0x30` | `typedef` |
| `TK_ENUM`      | `0x40` | `enum` |
| `TK_BITMASK`   | `0x41` | `bitmask` |
| `TK_ANNOTATION`| `0x50` | `@annotation` |
| `TK_STRUCTURE` | `0x51` | `struct` |
| `TK_UNION`     | `0x52` | `union` |
| `TK_BITSET`    | `0x53` | `bitset` |
| `TK_SEQUENCE`  | `0x60` | `sequence<T>` (named) |
| `TK_ARRAY`     | `0x61` | `T[N]` (named) |
| `TK_MAP`       | `0x62` | `map<K,V>` (named) |

**Common mistake:** The prototype had `TK_INT32=0x05` and `TK_STRUCTURE=0x04` — these are wrong. Use the values above.

---

## TypeIdentifier kinds (TI_*)

Plain (non-named) type identifiers; the discriminant encodes the full type.

| Constant | Value | Meaning |
|---|---|---|
| `TI_STRING8_SMALL`          | `0x70` | `string<B>` with B=0 (unbounded) or B<256 |
| `TI_STRING8_LARGE`          | `0x71` | `string<B>` with B>=256 |
| `TI_STRING16_SMALL`         | `0x72` | `wstring<B>` with B=0 or B<256 |
| `TI_STRING16_LARGE`         | `0x73` | `wstring<B>` with B>=256 |
| `TI_PLAIN_SEQUENCE_SMALL`   | `0x80` | `sequence<T,B>` with B=0 or B<256 |
| `TI_PLAIN_SEQUENCE_LARGE`   | `0x81` | `sequence<T,B>` with B>=256 |
| `TI_PLAIN_ARRAY_SMALL`      | `0x90` | `T[D1][D2]…` with all dims <256 |
| `TI_PLAIN_ARRAY_LARGE`      | `0x91` | `T[D1][D2]…` with any dim >=256 |

---

## TypeFlag (StructTypeFlag, UnionTypeFlag)

`u16` bitmask encoding the extensibility and nestedness of a named type.

| Constant | Value | Meaning |
|---|---|---|
| `IS_FINAL`      | `0x0001` | `@final` extensibility |
| `IS_APPENDABLE` | `0x0002` | `@appendable` extensibility |
| `IS_MUTABLE`    | `0x0004` | `@mutable` extensibility |
| `IS_NESTED`     | `0x0008` | `@nested` — not a top-level DDS topic |

---

## MemberFlag (StructMemberFlag)

`u16` bitmask on each struct member.

| Constant | Value | Meaning |
|---|---|---|
| `TRY_CONSTRUCT_DISCARD` | `0x0001` | T1=1, T2=0 — discard on decode failure (XCDR default) |
| `FLAG_IS_OPTIONAL`      | `0x0008` | Member has `@optional` |
| `FLAG_IS_MUST_UNDERSTAND`| `0x0010` | Member has `@must_understand` |
| `FLAG_IS_KEY`           | `0x0020` | Member has `@key` |

---

## Hashing Algorithms

### NameHash (for member names and @hashid)

```
NameHash(member_name) = MD5(UTF-8 bytes of member_name)[0..4]
```

- No null terminator in the hash input.
- Used in `MinimalMemberDetail.name_hash`.
- Also used as the `@hashid` member ID (masked to 28 bits: `& 0x0FFFFFFF`).

### EquivalenceHash (on-wire TypeIdentifier for named types)

```
EquivalenceHash(type_object) = MD5(type_object_CDR_bytes)[0..14]
```

- Input: serialized XCDR2 LE TypeObject payload, excluding the 4-byte encapsulation header.
  Pass `encoded[encap_header_len..]` to `computeEquivalenceHash`.
- Output: 14 bytes, used in `TypeIdentifier` when discriminant = `EK_MINIMAL`.
- This is what other DDS implementations compare to match types.
- Defined in DDS-XTypes §7.3.4.5.

### type_identifier (zidl convention, not on-wire)

```
type_identifier = SHA-256(type_object_CDR_bytes)
```

- 32 bytes.
- Not transmitted; used as a strong fingerprint for out-of-band tooling.
- Emitted as `pub const type_identifier: [32]u8` in generated Zig struct bodies.

---

## Generated Constants (Zig backend)

Inside each generated struct body, in its `_xtypes` namespace:

```zig
pub const _xtypes = struct {
    pub const type_information: []const u8 = &[_]u8{ … };
    // XCDR2 LE TypeInformation (no encapsulation header): the PID_TYPE_INFORMATION value

    pub const type_objects: []const u8 = &[_]u8{ … };
    // XCDR2 LE TypeIdentifierTypeObjectPairSeq: what a TypeLookup server needs to answer

    pub const type_object: []const u8 = &[_]u8{ 0x00, 0x07, 0x00, 0x00, … };
    // Full XCDR2 LE MinimalTypeObject bytes (encap header + payload)

    pub const equivalence_hash: [14]u8 = [14]u8{ … };
    // EquivalenceHash — on-wire DDS type match identifier

    pub const type_identifier: [32]u8 = [32]u8{ … };
    // SHA-256 fingerprint — zidl convention only
};
```

A struct that XTypes 1.3 cannot describe gets none of these. A recursive struct gets
`type_information` and `type_objects` only: its identifier is its component's, not a hash
of its own object.

## Generated Constants (other backends)

Every backend gives each struct XTypes 1.3 can describe its `type_information` and
`type_objects`, the same bytes as the Zig constants:

| Backend | Constants |
|---|---|
| C | `extern const uint8_t <Type>_type_information[N]` and `<Type>_type_objects[N]`, declared in the header and defined in `_cdr.c` |
| C++ | `static constexpr std::uint8_t type_information[N]` and `type_objects[N]` in the struct's nested `struct _xtypes`; before C++17 their definitions are in `_cdr.cpp` |
| Java | `static byte[] typeInformation()` and `typeObjects()`, a new array each call (Base64 literals: an array initializer would be bytecode, which a method limits to 64 KiB) |
| Python | `TYPE_INFORMATION` and `TYPE_OBJECTS`, `ClassVar[bytes]` of the class's nested `class _xtypes` |
| Rust | `TYPE_INFORMATION` and `TYPE_OBJECTS`, `&'static [u8]` associated constants |

Outside Zig they come with the type support, so `--no-typesupport` drops them;
`--no-typeobject-support` drops them in every backend. Members may take any of these
names: in Zig, C++ and Python, where a member and a constant would share the type's scope,
the constants are in `_xtypes`, which IDL strips an identifier's leading underscore to
keep from any member (IDL 4.2 §7.2.3); Java methods, C names and Rust associated constants
do not clash with members.

A derived struct XTypes 1.3 cannot describe would otherwise inherit its base's constants in
C++, Java and Python, and name the wrong type. When its direct base has them, C++ declares
an incomplete `_xtypes` (using its constants does not compile), Java's methods return null
and Python's `_xtypes` variables are None; structs derived from it inherit those.

---

## XCDR2 LE Stream Layout: MinimalStructType

```
[4]  Encap header: 0x00 0x07 0x00 0x00   (CDR2_LE, big-endian representation ID)
[TypeObject — @appendable union]:
  [4]  DHEADER (u32, payload byte count after this DHEADER)
  [1]  EK_MINIMAL (0xF1)
  [MinimalTypeObject — @final union]:
    [1]  TK_STRUCTURE (0x51)
    [MinimalStructType — @final struct]:
      [2]  struct_flags (TypeFlag u16, 2-byte aligned)
      [MinimalStructHeader — @appendable]:
        [4]  DHEADER
        [1+…]  base_type TypeIdentifier (TK_NONE = 0x00 if no base; or EK_MINIMAL + 14 bytes)
        (MinimalTypeDetail is @final and empty — nothing written)
      [sequence<MinimalStructMember>]:
        [4]  count (u32, 4-byte aligned)
        Members in declaration order (member_index, §7.3.4.5), not member_id order.
        for each member:
          [MinimalStructMember — @appendable]:
            [4]  DHEADER
            [CommonStructMember — @final]:
              [4]  member_id (u32)
              [2]  member_flags (MemberFlag u16)
              [1+…]  member_type_id TypeIdentifier
            [MinimalMemberDetail — @final]:
              [4]  name_hash ([4]u8, no alignment — written as raw bytes)
```

**member_id** rule: the resolved member id — `@id` if present, the name hash under
`@autoid(HASH)` (or `@hashid`), otherwise the 0-based index counting from the first member of
the root base class (inheritance flattening). `@autoid(HASH)` also sets `IS_AUTOID_HASH`
(0x10) in the struct flags.

---

## XCDR2 LE Stream Layout: MinimalEnumeratedType

```
[4]  Encap header: 0x00 0x07 0x00 0x00
[TypeObject — @appendable union]:
  [4]  DHEADER
  [1]  EK_MINIMAL
  [MinimalTypeObject — @final union]:
    [1]  TK_ENUM (0x40)
    [MinimalEnumeratedType — @final struct]:
      [2]  enum_flags (u16 = 0, unused)
      [MinimalEnumeratedHeader — @appendable]:
        [4]  DHEADER
        [CommonEnumeratedHeader — @final]:
          [2]  bit_bound (u16; default = 32 if no @bit_bound annotation)
      [sequence<MinimalEnumeratedLiteral>]:
        [4]  count (u32)
        Literals sorted ascending by numeric value (not declaration order).
        for each literal:
          [MinimalEnumeratedLiteral — @appendable]:
            [4]  DHEADER
            [CommonEnumeratedLiteral — @appendable]:
              [4]  DHEADER
              [4]  value (i32)
              [2]  flags (EnumeratedLiteralFlag u16 = 0)
            [MinimalMemberDetail — @final]:
              [4]  name_hash ([4]u8)
```

---

---

## XCDR2 LE Stream Layout: MinimalUnionType

```
[4]  Encap header: 0x00 0x07 0x00 0x00
[TypeObject — @appendable union]:
  [4]  DHEADER
  [1]  EK_MINIMAL (0xF1)
  [MinimalTypeObject — @final union]:
    [1]  TK_UNION (0x52)
    [MinimalUnionType — @final struct]:
      [2]  union_flags (UnionTypeFlag u16, 2-byte aligned)
      [MinimalUnionHeader — @appendable]:
        [4]  DHEADER
        (MinimalTypeDetail is @final and empty — nothing written)
      [MinimalDiscriminatorMember — @appendable]:
        [4]  DHEADER
        [CommonDiscriminatorMember — @final]:
          [2]  member_flags (UnionDiscriminatorFlag u16 = TRY_CONSTRUCT_DISCARD)
          [1+…]  type_id TypeIdentifier (discriminant type)
      [sequence<MinimalUnionMember>]:
        [4]  count (u32, 4-byte aligned)
        Members in declaration order (member_index, §7.3.4.5).
        for each member:
          [MinimalUnionMember — @appendable]:
            [4]  DHEADER
            [CommonUnionMember — @final]:
              [4]  member_id (u32; @id annotation value, else sequential index)
              [2]  member_flags (UnionMemberFlag u16; IS_DEFAULT=0x0040 for default arm)
              [1+…]  type_id TypeIdentifier
              [sequence<long>]:  label_seq (i32 values, ascending; empty for default arm)
                [4]  count (u32)
                for each label: [4]  value (i32)
            [MinimalMemberDetail — @final]:
              [4]  name_hash ([4]u8)
```

**default arm**: a `default` label (or an empty `labels` slice) → `IS_DEFAULT` flag set,
`label_seq` holds the arm's other labels. Labels outside the `int32` range make the union
undescribable (see below).
**enumerator labels**: resolved to numeric value by looking up the discriminant's enum IR node.

---

## XCDR2 LE Stream Layout: MinimalBitmaskType

```
[4]  Encap header: 0x00 0x07 0x00 0x00
[TypeObject — @appendable union]:
  [4]  DHEADER
  [1]  EK_MINIMAL (0xF1)
  [MinimalTypeObject — @final union]:
    [1]  TK_BITMASK (0x41)
    [MinimalBitmaskType — @appendable struct]:
      [4]  DHEADER
      [2]  bitmask_flags (u16 = 0, unused)
      [MinimalBitmaskHeader — @appendable]:
        [4]  DHEADER
        [CommonEnumeratedHeader — @final]:
          [2]  bit_bound (u16; @bit_bound annotation value, default 32)
      [sequence<MinimalBitflag>]:
        [4]  count (u32, 4-byte aligned)
        Ordered by position (declaration index 0, 1, 2, …).
        for each bit:
          [MinimalBitflag — @appendable]:
            [4]  DHEADER
            [CommonBitflag — @final]:
              [2]  position (u16, = declaration index)
              [2]  flags (BitflagFlag u16 = 0, unused)
            [MinimalMemberDetail — @final]:
              [4]  name_hash ([4]u8)
```

---

## XCDR2 LE Stream Layout: MinimalBitsetType

```
[4]  Encap header: 0x00 0x07 0x00 0x00
[TypeObject — @appendable union]:
  [4]  DHEADER
  [1]  EK_MINIMAL (0xF1)
  [MinimalTypeObject — @final union]:
    [1]  TK_BITSET (0x53)
    [MinimalBitsetType — @appendable struct]:
      [4]  DHEADER
      [2]  bitset_flags (u16 = 0, unused)
      [MinimalBitsetHeader — @appendable, empty]:
        [4]  DHEADER (payload = 0)
      [sequence<MinimalBitfield>]:
        [4]  count (u32, 4-byte aligned)  — one entry per name (multi-name fields → N entries)
        Ordered by bit position (accumulated from field 0; an unnamed field only
        reserves its bits).
        for each named bitfield:
          [MinimalBitfield — @appendable]:
            [4]  DHEADER
            [CommonBitfield — @final]:
              [2]  position (u16, starting bit index)
              [2]  flags (BitsetMemberFlag u16 = 0, unused)
              [1]  bitcount (octet = field.bits)
              [1]  holder_type (TypeKind of an explicit `bitfield<N, T>`; otherwise IDL
                   4.2's default: TK_BOOLEAN for 1 bit, TK_BYTE 2–8, TK_UINT16 9–16,
                   TK_UINT32 17–32, TK_UINT64 33–64)
            [4]  name_hash ([4]u8, written directly)
```

---

## TypeIdentifier Encoding Rules

| IDL type | Discriminant | Payload after discriminant |
|---|---|---|
| Primitive (boolean, octet, char, etc.) | `TK_*` | None |
| `string<B>` B=0 or B<256 | `TI_STRING8_SMALL` | 1 byte: bound (0 = unbounded) |
| `string<B>` B>=256 | `TI_STRING8_LARGE` | 4 bytes: bound (u32 LE) |
| `wstring<B>` B=0 or B<256 | `TI_STRING16_SMALL` | 1 byte: bound |
| `wstring<B>` B>=256 | `TI_STRING16_LARGE` | 4 bytes: bound |
| `sequence<T,B>` B=0 or B<256 | `TI_PLAIN_SEQUENCE_SMALL` | PlainCollectionHeader + SBound(u8) + elem TI |
| `sequence<T,B>` B>=256 | `TI_PLAIN_SEQUENCE_LARGE` | PlainCollectionHeader + LBound(u32) + elem TI |
| Array (all dims<256) | `TI_PLAIN_ARRAY_SMALL` | PlainCollectionHeader + SBoundSeq + elem TI |
| Array (any dim>=256) | `TI_PLAIN_ARRAY_LARGE` | PlainCollectionHeader + LBoundSeq + elem TI |
| `map<K,V,B>` B<256 | `TI_PLAIN_MAP_SMALL` | PlainCollectionHeader + SBound + value TI + key_flags (u16) + key TI |
| `map<K,V,B>` B>=256 | `TI_PLAIN_MAP_LARGE` | PlainCollectionHeader + LBound + value TI + key_flags (u16) + key TI |
| Named type | `EK_MINIMAL` / `EK_COMPLETE` | 14-byte EquivalenceHash |
| Type in a cycle | `TI_STRONGLY_CONNECTED_COMPONENT` | 3 pad + DHEADER(24) + EK + 14-byte hash + pad + scc_length (i32) + scc_index (i32) |

**PlainCollectionHeader** (@final struct, no DHEADER):
```
[1]  equiv_kind   (EK_BOTH for fully-descriptive elements; else EK_MINIMAL / EK_COMPLETE)
[2]  element_flags (u16 = TRY_CONSTRUCT_DISCARD = 0x0001, 2-byte aligned)
```

---

## Complete TypeObjects

Complete objects follow the same layouts with `CompleteTypeDetail` (the qualified type name)
and `CompleteMemberDetail` (the member name) in place of name hashes. They carry XTypes 1.3's
built-in annotations only (decision 5 in the TypeObject project; custom annotations and
`@default` have no 1.3 slot):

| Annotation | Where |
|---|---|
| `@verbatim` | `CompleteTypeDetail.ann_builtin` (first one only; defaults `BEFORE_DECLARATION`, `*`) |
| `@unit`, `@min`, `@max`, `@range` | `CompleteMemberDetail.ann_builtin` (constant expressions are evaluated; the value kind follows the value: integers → INT32/INT64/UINT64, floats → FLOAT64/FLOAT128, `char`/`wchar` → CHAR8/CHAR16, strings → STRING8/STRING16, an enumerator of the member's enum type → ENUM) |
| `@hashid` | `ann_builtin.hash_id` (`""` when bare) |
| `@external` | `IS_EXTERNAL` member flag (minimal too) |
| `@try_construct` | `TRY_CONSTRUCT` bits (DISCARD 1, USE_DEFAULT 2, TRIM 3) in member, collection element, map key and discriminator flags (minimal too); the bare form is USE_DEFAULT |

---

## Recursive types (strongly connected components)

Types that refer to each other, directly or through collections, form a strongly connected
component (§7.3.4.9) and share one `TI_STRONGLY_CONNECTED_COMPONENT` hash:

- **Members** are the named types *and the anonymous sequences, arrays and maps* in the cycle
  (§7.3.4.8.1 / Figure 22: `TreeNode` and `sequence<TreeNode>`). `struct Node {
  sequence<Node> kids; }` is a component of two. An anonymous collection in a cycle gets its
  own Minimal/Complete Sequence, Array or Map TypeObject: no detail for sequences and maps
  (anonymous types have no name, XTypes 1.4 §7.2.2.2.2), an empty name in the array header's
  required detail, and `TRY_CONSTRUCT_DISCARD` element flags. Anonymous collections outside
  any cycle stay plain types with no TypeObject.
- **Order**: by sort label (§7.3.4.9.2 step 4b; spelled out by 1.4 §7.3.3.10.2). A named
  type's label is its qualified name; an anonymous type's is its container's label plus
  `.member`, `.t` (aliased type), `.s` / `.a` (sequence / array element) or `.k` / `.v` (map
  key / value), e.g. `M::Q.grid.a`. `scc_index` is 1-based.
- **Hash**: the objects are built with zero-hash component identifiers, serialized as an XCDR2
  `TypeObjectSeq` (DHEADER, count, each object 4-aligned — rule (12) gives sequences of
  non-primitive elements a DHEADER), and hashed with MD5 (first 14 bytes). The published
  objects are rebuilt with the final identifiers; a receiver zeroes them again to check.
- Each declarator is its own position: `sequence<sequence<Q> > a, b;` has four anonymous types.
- A type that refers to itself with no collection in between (`@external S next;`) is a
  component of one.

**Interop**: one independent implementation builds components the same way and matches byte
for byte, except that it labels anonymous types by member id (`M::S.0.s`) where the spec uses
the member name, and names the anonymous array in a complete array header. The two differ only
for a struct with two or more anonymous members in one component declared out of alphabetical
order, or an anonymous array in a cycle (complete objects). Another leaves anonymous
collections out of components, treats a self-referencing struct as a component of one, and
hashes the sequence without its DHEADER, so it rejects these identifiers.

---

## Types XTypes 1.3 cannot describe

A type that is, or reaches, one of these gets no TypeObject and no identifier (never a
`TK_NONE` placeholder): `fixed<D,S>` (1.3 has no fixed-point type; 1.4 adds one), `native`,
`any` / `Object` / `ValueBase`, exceptions, interfaces, bitset inheritance, union labels or
enumerator values outside `int32`, bounds above `uint32`, names over 256 characters, bitfield
positions beyond 16 bits and `@min` / `@max` values the annotation union cannot hold: `fixed`
values, names that are not enumerators of the member's enumerated type, integers outside
`int64`..`uint64`, `wchar` values that are not BMP code points (surrogates included), wide
strings with lone surrogates, strings over 128 bytes and wide strings over 128 UTF-16 code
units. Codecs are still generated. The CLI (unless `--no-typeobject-support`, the XRCE
profile, or `--no-typesupport` outside Zig) prints one warning per struct, naming the member:

```
warning: no XTypes TypeObject for 'M::G': 'M::F' member 'amount' (fixed-point types have no XTypes 1.3 type)
```

---

## TypeInformation and the TypeObject table

`Registry.metadata` returns both buffers for a topic type (1.3 §7.6.3.2.1):

- **`type_information`**: `TypeInformation` (`@mutable`; each member behind an EMHEADER
  with LC 4) holding a minimal and a complete `TypeIdentifierWithDependencies`:
  - `typeid_with_size`: the type's own identifier and the size of its TypeObject. A
    recursive type is announced by its own member identifier (`scc_index` ≥ 1). Read
    literally, §7.6.3.2.1 asks for the component's identifier here, but that would not say
    which member is the topic type; the reference implementations announce the member, and
    zidl does the same deliberately.
  - `dependent_typeid_count` and `dependent_typeids`: every identifier the type depends on,
    all listed, so a peer can fetch everything with one `getTypes`. The order is depth-first
    in reference order (base, discriminant, members, elements), each identifier once.
    Equal minimal identifiers (aliases of one type, say) appear once.
  - A strongly connected component is one dependency: its identifier with `scc_index` 0
    (§7.3.4.9.3), sized as its `TypeObjectSeq`. A recursive type depends on its own
    component, even one of a single self-referencing struct.
- **`type_objects`**: one `TypeIdentifierTypeObjectPairSeq`, the minimal pairs and then
  the complete pairs for the type and every dependency, each identifier once. Component
  members are listed one by one, so a server can answer a request for a whole component.

Both use XCDR2 little-endian without an encapsulation header, like the TypeObjects. A
server answers a minimal request with minimal objects, so `complete_to_minimal` is never
needed.

---

## Supported / Deferred

| Type | Status |
|---|---|
| `struct`, `union`, `enum`, `bitmask`, `bitset`, `typedef` | Minimal and complete TypeObjects |
| Collections (array, sequence, map) | TypeIdentifier only, unless part of a cycle |
| Recursive types | Strongly connected components (above) |
| TypeInformation, TypeObject table | `Registry.metadata` (above) |
| Generated constants | Every backend: a struct's `type_information` and `type_objects`; in Zig also its minimal `type_object` and `equivalence_hash` unless it is recursive |
| Middleware registration | Plugin requests give each struct `has_type_metadata` (`plugins.md`); the middleware's plugin registers the constants |
