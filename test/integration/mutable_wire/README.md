# Mutable wire conformance

Run `zig build test-mutable-wire`; the root `test` target includes it.
Regenerate the independent vectors with `python3 make_vectors.py` in this directory.

`vectors.txt` has forty-eight rows:

```
type variant version byte_order exact_payload_hex loose_payload_hex
```

Byte order is 0 for LE, 1 for BE. The separate Python encoder follows XTypes 1.3
§7.4.1.2 and §7.4.3.5.3 (rules 21–28) for mutable structs and unions. It doesn't
call zidl or either CDR runtime. In XCDR1, each member is a parameter: an extended
header, an exact length and a new alignment origin for its value, and each list
ends with PID_LIST_END carrying FLAG_MUST_UNDERSTAND. Writers must reproduce the
exact column. The loose column is what readers must also accept: short headers,
lengths padded to 4 as XTypes 1.1 had them, PID_LIST_END without the flag, and a
PID_IGNORE and an unknown member before each list end. In XCDR2 both columns
coincide.

The shapes cover a mutable struct with a key, every member alignment, a string,
a sequence of mutable structs, a final struct, an absent and present optional, an
extended member ID and a nested mutable struct; its key-only payload; a final
struct holding a mutable one; and a mutable union in each of its arms, one an array, directly
and as an optional member.

`reference.txt` holds the same values encoded by an independent XTypes
implementation, with other choices peers make: padded XCDR1 lengths, no
FLAG_MUST_UNDERSTAND on a key member, and XCDR2 lengths in NEXTINTs. Each decodes
and writes again as the exact row.

The C test (`test.c`, also compiled as C++ through `test.cpp`) checks the
generated C and C++ codecs against both files the same way. The Java test
(`MutableTest.java`, run on single-file and split output) checks the
little-endian rows, as Java codecs write little-endian: each decodes, writes the
exact row again and skips whole, and every truncated prefix fails.
The Python test (`test_python.py`) checks every row the same way. The Rust
test (`test_rust.rs`) also writes each row through fixed and counting outputs
and fails at every insufficient fixed capacity.

The Zig test writes every row in fixed and counting modes and fails at every
insufficient capacity. It decodes both columns, checks the result writes the
exact row, exhausts allocator failure points, decodes with strict validation,
skips each sample and rejects every truncated prefix.
