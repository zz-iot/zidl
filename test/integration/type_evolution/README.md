# Type evolution

Run `zig build test-type-evolution`; the root `test` target includes it.
Regenerate the independent vectors with `python3 make_vectors.py` in this directory.

`vectors.txt` has a row for each writer and reader pair in each encoding version:

```
case version writer_type reader_type input_hex expected_hex
```

The writer's type is assignable to the reader's (XTypes 1.3 §7.2.4.4.8). The
input is the writer's value, little-endian. The expected column is what the reader
decodes, written again with the reader's type: the members the two types share,
and the defaults (Table 9 and Table 19) of the reader's members that the writer's
data leaves out. `ERR` marks a sample the reader must reject. The Python encoder
works from schemas that mirror `evolution.idl`. It doesn't call zidl or any CDR
runtime.

The rows cover:

- appendable structs with members added or dropped at the end, at top level and
  nested in appendable, final and mutable structs, sequences, arrays and maps;
- `@default`, an enum's `@default_literal` and a nested struct's defaults for
  missing members;
- mutable structs with an unknown member, missing members (with defaults) and an
  unknown must-understand member;
- inheritance, with a base's members missing or the derived type's;
- unions with a case the reader lacks, or one that falls in its default arm;
- trailing padding counted by the encapsulation options (§7.6.3.1.2), and options
  that claim padding an unaligned payload can't have.
- values a reader can't construct (Table 18): an enum value or enum union
  discriminator its enum doesn't name, and a string over its bound in a member,
  an array, a sequence or a union arm; and bitmask bits the reader doesn't name,
  which it drops. A writer's enum and bitmask have other names than the
  reader's, `Wide` for `Kind`, because both versions share one IDL module.

A missing member is only detectable where the writer's data ends. That's the
DHEADER's frame in XCDR2. In XCDR1 it's the enclosing parameter's, or for a
top-level sample the payload's, so nested appendable rows are XCDR2 only.

Each runner decodes every row with the writer's type and expects the input
(without padding or option bits). It decodes with the reader's type and
expects the expected column. It also does both through `deserialize_selected`
with every field selected, where the type has it. The C, C++ and Zig runners
(`test.c`, compiled as C++ through `test.cpp`, and `test.zig`) also decode each
row as a view, which must accept and reject the same rows. They check the
views' values for the rows with defaults. The Python
(`test_python.py`), Rust (`test_rust.rs`) and Java (`EvolutionTest.java`)
runners check every row.
