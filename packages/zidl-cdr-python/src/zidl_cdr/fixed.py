"""Exact lossless BCD fixed-point encoding/decoding using decimal.Decimal."""

from __future__ import annotations

from decimal import Decimal

from .constants import as_byte_view
from .errors import CdrBoundsError, CdrInvalidDataError, CdrTruncatedError


def fixed_byte_count(digits: int, scale: int) -> int:
    """Return the wire byte count for IDL fixed<digits, scale>."""
    if not isinstance(digits, int) or not isinstance(scale, int):
        raise CdrInvalidDataError("fixed<D,S> parameters must be integers")
    if digits < 1 or digits > 31 or scale < 0 or scale > digits:
        raise CdrInvalidDataError(
            f"invalid fixed<D,S> parameters: digits={digits}, scale={scale}"
        )
    return (digits // 2) + 1


def encode_fixed(digits: int, scale: int, value: Decimal | int | str) -> bytes:
    """Encode an exact Decimal (or int/str) into CDR packed BCD bytes.

    Validates that `value` is finite, fits within `digits` total decimal digits
    when scaled by 10**scale, and has no fractional digits beyond `scale`.
    Negative zero normalizes to positive sign nibble 0xC.
    """
    n = fixed_byte_count(digits, scale)
    if isinstance(value, bool):
        raise CdrInvalidDataError("bool is not a valid fixed<D,S> value")
    if isinstance(value, Decimal):
        dec = value
    elif isinstance(value, (int, str)):
        try:
            dec = Decimal(value)
        except Exception as exc:
            raise CdrInvalidDataError(f"invalid fixed<D,S> value: {value!r}") from exc
    else:
        raise CdrInvalidDataError(
            f"fixed<D,S> expects Decimal, int, or str; got {type(value).__name__}"
        )

    if not dec.is_finite():
        raise CdrInvalidDataError("fixed<D,S> value must be finite (not NaN/Infinity)")

    sign_bit, tup_digits, exponent = dec.as_tuple()
    assert isinstance(exponent, int)

    # Trim leading/trailing zeros before any power-of-10 math so extreme
    # exponents (e.g. 1e1000000000 or 1e-1000000000) fail in O(len(digits)).
    first_nz = 0
    while first_nz < len(tup_digits) and tup_digits[first_nz] == 0:
        first_nz += 1

    if first_nz == len(tup_digits):
        scaled = 0
    else:
        last_nz = len(tup_digits) - 1
        while last_nz > first_nz and tup_digits[last_nz] == 0:
            last_nz -= 1
        sig = tup_digits[first_nz : last_nz + 1]
        eff_exp = exponent + (len(tup_digits) - 1 - last_nz)
        shift = eff_exp + scale
        if shift < 0:
            raise CdrBoundsError(
                f"fixed<{digits},{scale}> value {dec} has precision finer than scale {scale}"
            )
        if len(sig) + shift > digits:
            raise CdrBoundsError(
                f"fixed<{digits},{scale}> value {dec} exceeds {digits} decimal digits"
            )
        raw_int = 0
        for d in sig:
            raw_int = raw_int * 10 + d
        scaled = raw_int * (10**shift)

    out = bytearray(n)
    # Negative zero normalizes to 0xC (positive), matching packages/zidl-cdr/src/cdr_fixed.zig.
    out[n - 1] = 0x0D if (sign_bit and scaled != 0) else 0x0C
    nibble = n * 2 - 1
    rem = scaled
    for _ in range(digits):
        nibble -= 1
        digit = rem % 10
        rem //= 10
        byte_idx = nibble // 2
        if nibble % 2 == 0:
            out[byte_idx] |= digit << 4
        else:
            out[byte_idx] |= digit
    return bytes(out)


def decode_fixed(
    data: bytes | bytearray | memoryview,
    digits: int,
    scale: int,
) -> Decimal:
    """Decode CDR packed BCD bytes into an exact Decimal."""
    n = fixed_byte_count(digits, scale)
    view = as_byte_view(data, f"fixed<{digits},{scale}>")
    if len(view) < n:
        raise CdrTruncatedError(
            f"truncated fixed<{digits},{scale}>: need {n} bytes, have {len(view)}"
        )

    pad = 1 if (digits % 2 == 0) else 0
    if pad and (view[0] >> 4) != 0:
        raise CdrInvalidDataError("non-zero high padding nibble in fixed<D,S>")

    out_digits = []
    for i in range(digits):
        nibble = pad + i
        b = view[nibble // 2]
        digit = (b >> 4) if (nibble % 2 == 0) else (b & 0x0F)
        if digit > 9:
            raise CdrInvalidDataError(
                f"invalid BCD digit nibble 0x{digit:x} in fixed<{digits},{scale}>"
            )
        out_digits.append(digit)

    sign_nibble = view[n - 1] & 0x0F
    if sign_nibble == 0x0C:
        negative = False
    elif sign_nibble == 0x0D:
        negative = True
    else:
        raise CdrInvalidDataError(
            f"invalid BCD sign nibble 0x{sign_nibble:x} in fixed<{digits},{scale}>"
        )

    is_zero = all(d == 0 for d in out_digits)
    # Construct directly from the digit tuple so all 31 digits stay exact
    # regardless of the thread-local decimal context precision (default 28).
    return Decimal((1 if (negative and not is_zero) else 0, tuple(out_digits), -scale))
