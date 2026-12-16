# Unsupported codec values

Standalone generated codecs map IDL `long double` to lossless IEEE binary128.
Zig C ABI generation uses `ZidlFloat128` for required and optional scalar
fields in non-inherited structs with supported C ABI field mappings. This
also applies to scalar `in`, `out`, and `inout` arguments and scalar returns.
Fixed arrays and bounded or unbounded sequences of scalar binary128
are supported as required and optional struct fields. Named bounded and
unbounded binary128 sequences can also be used as `in`, `out`, and `inout`
parameters or returned by value from ordinary interface operations.
Java JNI interfaces (`--generate-interfaces`) and the other Zig C ABI positions
report `UnsupportedLongDoubleCdrValue`. Floating-point C map keys and C map
binding adapters still have separate restrictions.
Constants and aliases do not introduce codec roots. Sequence typedefs that
export a Zig C ABI free function are checked at generation time.

An optional field uses the C mirror's `_present` bit. Clearing the
bit maps to Zig `null`, even when the declared Zig default is present.
A null pointer passed for an entire input struct still selects that
struct's declared defaults.

Fixed arrays convert inline into the same dimensions in the C mirror.
Sequence input is copied into native Zig storage. A returned C sequence owns
a separate buffer and is released through the generated struct free function.
A descriptor with a null buffer, a length above its capacity or declared
bound, or a failed conversion allocation produces an empty sequence.
For an `in` parameter, a null pointer maps to an empty sequence. The native
copy is valid for the call and the original C descriptor and buffer stay
with the caller.
An optional sequence with its presence bit set remains present when empty.
Release an owned optional sequence before clearing its presence bit or
replacing its descriptor. The generated struct free function releases
present sequences and clears the mirror.

For sequence parameters, `out` storage may be uninitialized. `inout` takes
an initialized descriptor, and the wrapper releases its prior owned buffer
before writing the result. Borrowed buffers remain the caller's responsibility.
Each argument has a separate native temporary. Copy-back runs in parameter
order, so the final argument wins if multiple direct writable sequence
arguments share a descriptor. A null output pointer discards that result.
Output descriptors must use storage separate from fields of other arguments.

The provider uses the entity allocator for owned native `out` and `inout`
buffers. C copies use the allocator selected by the generated C ABI and can
be released with the underlying sequence typedef's generated `_free`
function, including bounded sequences. If conversion allocation fails, the
corresponding copy is empty and the operation's return value is preserved.

A direct sequence return uses the same descriptor and `_free` function as
an output parameter. The wrapper copies both owned and borrowed native
results. It releases owned native buffers through the entity allocator and
leaves borrowed native storage with the provider.

Each scalar binary128 `out` or `inout` argument has its own native Zig
temporary. The wrapper reads only `inout` inputs and copies results back
in parameter order. If several binary128 output arguments use the same
C storage, the last such parameter supplies the final value.

`UnsupportedZigMapKey` rejects key representations the current Zig mapping
cannot hash with correct content semantics: bounded narrow strings, wide
strings, floating-point and unsupported aggregate/container keys. This check
also applies without codecs because those declarations instantiate unsupported
containers. Narrow unbounded strings, including aliases, use string-content
hashing; integer, boolean, character, enum and bitmask keys retain their mapping.
Other backends' supported string-key representations are unaffected.

Validation traverses aliases, collections and aggregate payloads before output,
including split-file entry points. `test-codec-diagnostics` checks CLI failures
leave no partial files and declaration-only long-double output still succeeds.
These errors complement the existing native dynamic/opaque diagnostics; they
are not a complete audit of every unsupported IDL feature.
