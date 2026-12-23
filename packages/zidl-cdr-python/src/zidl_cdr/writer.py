"""XCDR1 / XCDR2 serialization writer backed by bytearray."""

from __future__ import annotations

from collections.abc import Iterator, Sequence
from contextlib import contextmanager
from decimal import Decimal
import struct

from .float128 import Float128
from .constants import (
    ByteOrder,
    Extensibility,
    XcdrVersion,
    as_byte_view,
    encapsulation_id,
)
from .errors import (
    CdrBoundsError,
    CdrInvalidDataError,
    CdrUnsupportedEncodingError,
)
from .fixed import encode_fixed

_U32_MAX = 0xFFFFFFFF
_PRIMITIVE_INFO: dict[str, tuple[int, int | None, int | None]] = {
    "b": (1, -128, 127),
    "B": (1, 0, 255),
    "h": (2, -32768, 32767),
    "H": (2, 0, 65535),
    "i": (4, -2147483648, 2147483647),
    "I": (4, 0, 4294967295),
    "q": (8, -(1 << 63), (1 << 63) - 1),
    "Q": (8, 0, (1 << 64) - 1),
    "f": (4, None, None),
    "d": (8, None, None),
}


def _check_int(value: int, lo: int, hi: int, name: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise CdrInvalidDataError(f"{name} expects int, got {type(value).__name__}")
    if value < lo or value > hi:
        raise CdrBoundsError(f"{name} value {value} out of range [{lo}, {hi}]")
    return value


class CdrWriter:
    """Alignment-tracking XCDR1/XCDR2 serializer."""

    __slots__ = ("_buf", "_version", "_order", "_align_cap", "_prefix", "_origin")

    def __init__(
        self,
        *,
        version: XcdrVersion | int = XcdrVersion.XCDR2,
        order: ByteOrder | int = ByteOrder.LITTLE,
    ) -> None:
        self._buf = bytearray()
        self._version = XcdrVersion(version)
        self._order = ByteOrder(order)
        self._align_cap = 4 if self._version is XcdrVersion.XCDR2 else 8
        self._prefix = self._order.struct_prefix
        self._origin = 0

    @property
    def version(self) -> XcdrVersion:
        return self._version

    @property
    def order(self) -> ByteOrder:
        return self._order

    @property
    def payload_pos(self) -> int:
        return len(self._buf) - self._origin

    def __len__(self) -> int:
        return len(self._buf)

    def to_bytes(self) -> bytes:
        return bytes(self._buf)

    def buffer(self) -> bytearray:
        return self._buf

    def align(self, boundary: int) -> None:
        if boundary <= 1:
            return
        eff = boundary if boundary < self._align_cap else self._align_cap
        rem = (len(self._buf) - self._origin) % eff
        if rem:
            self._buf.extend(b"\x00" * (eff - rem))

    # ── Encapsulation ─────────────────────────────────────────────────────────

    def write_encap_header(
        self,
        extensibility: Extensibility | int = Extensibility.FINAL,
        *,
        pl_cdr: bool = False,
        options: int = 0,
    ) -> None:
        """Write the 4-byte encapsulation header and reset the alignment origin."""
        encap = encapsulation_id(
            self._version, self._order, extensibility, pl_cdr=pl_cdr
        )
        _check_int(options, 0, 0xFFFF, "encap options")
        self._buf.extend(
            bytes(
                (
                    (encap >> 8) & 0xFF,
                    encap & 0xFF,
                    (options >> 8) & 0xFF,
                    options & 0xFF,
                )
            )
        )
        self._origin = len(self._buf)

    def require_xcdr2_mutable(self) -> None:
        """Refuse XCDR1; kept for code generated before API 4."""
        if self._version is not XcdrVersion.XCDR2:
            raise CdrUnsupportedEncodingError(
                "ordinary XCDR1 @mutable encoding is unsupported"
            )

    # ── Primitives ────────────────────────────────────────────────────────────

    def write_bool(self, value: bool) -> None:
        if not isinstance(value, bool):
            raise CdrInvalidDataError(
                f"boolean expects bool, got {type(value).__name__}"
            )
        self._buf.append(1 if value else 0)

    def write_i8(self, value: int) -> None:
        _check_int(value, -128, 127, "int8")
        self._buf.append(value & 0xFF)

    def write_u8(self, value: int) -> None:
        _check_int(value, 0, 255, "uint8")
        self._buf.append(value)

    def write_char(self, value: str) -> None:
        if not isinstance(value, str) or len(value) != 1 or ord(value) > 0xFF:
            raise CdrInvalidDataError(
                f"char expects single-byte character, got {value!r}"
            )
        self._buf.append(ord(value))

    def write_wchar(self, value: str) -> None:
        if not isinstance(value, str) or len(value) != 1 or ord(value) > 0xFFFF:
            raise CdrInvalidDataError(
                f"wchar expects single BMP character (<= 0xFFFF), got {value!r}"
            )
        self.write_u16(ord(value))

    def write_i16(self, value: int) -> None:
        _check_int(value, -32768, 32767, "int16")
        self.align(2)
        self._buf.extend(struct.pack(f"{self._prefix}h", value))

    def write_u16(self, value: int) -> None:
        _check_int(value, 0, 65535, "uint16")
        self.align(2)
        self._buf.extend(struct.pack(f"{self._prefix}H", value))

    def write_i32(self, value: int) -> None:
        _check_int(value, -2147483648, 2147483647, "int32")
        self.align(4)
        self._buf.extend(struct.pack(f"{self._prefix}i", value))

    def write_u32(self, value: int) -> None:
        _check_int(value, 0, _U32_MAX, "uint32")
        self.align(4)
        self._buf.extend(struct.pack(f"{self._prefix}I", value))

    def write_i64(self, value: int) -> None:
        _check_int(value, -(1 << 63), (1 << 63) - 1, "int64")
        self.align(8)
        self._buf.extend(struct.pack(f"{self._prefix}q", value))

    def write_u64(self, value: int) -> None:
        _check_int(value, 0, (1 << 64) - 1, "uint64")
        self.align(8)
        self._buf.extend(struct.pack(f"{self._prefix}Q", value))

    def write_f32(self, value: float) -> None:
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise CdrInvalidDataError(
                f"float32 expects float/int, got {type(value).__name__}"
            )
        self.align(4)
        try:
            self._buf.extend(struct.pack(f"{self._prefix}f", float(value)))
        except OverflowError as exc:
            raise CdrBoundsError(f"float32 overflow for {value!r}") from exc

    def write_f64(self, value: float) -> None:
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            raise CdrInvalidDataError(
                f"float64 expects float/int, got {type(value).__name__}"
            )
        self.align(8)
        self._buf.extend(struct.pack(f"{self._prefix}d", float(value)))

    def write_f128(self, value: Float128) -> None:
        if not isinstance(value, Float128):
            raise CdrInvalidDataError("binary128 requires a Float128 value")
        self.align(16)
        self._buf.extend(value[::-1] if self._prefix == "<" else value)

    def write_f128_array(self, values: Sequence[Float128]) -> None:
        """Write a binary128 array body, validating values before writing."""
        if len(values) == 0:
            return
        if any(not isinstance(value, Float128) for value in values):
            raise CdrInvalidDataError("binary128 array requires Float128 values")
        payload = (
            b"".join(value[::-1] for value in values)
            if self._prefix == "<"
            else b"".join(values)
        )
        self.align(16)
        self._buf.extend(payload)

    def write_fixed(self, digits: int, scale: int, value: Decimal | int | str) -> None:
        self._buf.extend(encode_fixed(digits, scale, value))

    # ── Raw bytes & bulk primitives ───────────────────────────────────────────

    def write_raw_bytes(
        self,
        data: bytes | bytearray | memoryview,
        *,
        fixed_len: int | None = None,
    ) -> None:
        view = as_byte_view(data, "raw bytes")
        if fixed_len is not None and len(view) != fixed_len:
            raise CdrBoundsError(
                f"fixed byte array expects length {fixed_len}, got {len(view)}"
            )
        self._buf.extend(view)

    def write_octet_sequence(
        self,
        data: bytes | bytearray | memoryview,
        *,
        bound: int | None = None,
    ) -> None:
        view = as_byte_view(data, "octet sequence")
        n = len(view)
        if bound is not None and n > bound:
            raise CdrBoundsError(f"octet sequence length {n} exceeds bound {bound}")
        if n > _U32_MAX:
            raise CdrBoundsError(f"octet sequence length {n} exceeds u32")
        self.write_u32(n)
        if n:
            self._buf.extend(view)

    def write_primitive_array(
        self,
        fmt_char: str,
        values: Sequence[int] | Sequence[float] | Sequence[bool],
    ) -> None:
        """Write a contiguous sequence of primitive values without a length prefix."""
        n = len(values)
        if n == 0:
            return
        if fmt_char == "?":
            out = bytearray(n)
            for i, v in enumerate(values):
                if not isinstance(v, bool):
                    raise CdrInvalidDataError(
                        f"boolean array element expects bool, got {type(v).__name__}"
                    )
                out[i] = 1 if v else 0
            self._buf.extend(out)
            return
        info = _PRIMITIVE_INFO.get(fmt_char)
        if info is None:
            raise CdrInvalidDataError(f"unsupported primitive format {fmt_char!r}")
        size, lo, hi = info
        if lo is not None and hi is not None:
            for v in values:
                _check_int(v, lo, hi, f"array[{fmt_char}]")  # type: ignore[arg-type]
        else:
            for v in values:
                if isinstance(v, bool) or not isinstance(v, (int, float)):
                    raise CdrInvalidDataError(
                        f"float array element expects float/int, got {type(v).__name__}"
                    )
        self.align(size)
        try:
            self._buf.extend(struct.pack(f"{self._prefix}{n}{fmt_char}", *values))
        except OverflowError as exc:
            raise CdrBoundsError(f"primitive array overflow for {fmt_char!r}") from exc

    # ── Strings ───────────────────────────────────────────────────────────────

    def write_string(self, value: str, *, bound: int | None = None) -> None:
        if not isinstance(value, str):
            raise CdrInvalidDataError(
                f"string expects str, got {type(value).__name__}"
            )
        try:
            encoded = value.encode("utf-8")
        except UnicodeEncodeError as exc:
            raise CdrInvalidDataError("string contains invalid UTF-8") from exc
        if bound is not None and len(encoded) > bound:
            raise CdrBoundsError(
                f"string byte length {len(encoded)} exceeds bound {bound}"
            )
        if len(encoded) >= _U32_MAX:
            raise CdrBoundsError("string length exceeds u32")
        self.write_u32(len(encoded) + 1)
        if encoded:
            self._buf.extend(encoded)
        self._buf.append(0)

    def write_wstring(self, value: str, *, bound: int | None = None) -> None:
        """Write UTF-16 code units with u32 byte count and no NUL terminator."""
        if not isinstance(value, str):
            raise CdrInvalidDataError(
                f"wstring expects str, got {type(value).__name__}"
            )
        encoded = value.encode(self._order.utf16_codec, errors="surrogatepass")
        code_units = len(encoded) // 2
        if bound is not None and code_units > bound:
            raise CdrBoundsError(
                f"wstring code-unit length {code_units} exceeds bound {bound}"
            )
        if len(encoded) > _U32_MAX:
            raise CdrBoundsError("wstring byte length exceeds u32")
        self.write_u32(len(encoded))
        if encoded:
            self._buf.extend(encoded)

    # ── DHEADER / EMHEADER / @optional framing ────────────────────────────────

    def reserve_dheader(self) -> int:
        self.align(4)
        offset = len(self._buf)
        self._buf.extend(b"\x00\x00\x00\x00")
        return offset

    def patch_dheader(self, offset: int) -> None:
        start = offset + 4
        if offset < 0 or start > len(self._buf):
            raise CdrInvalidDataError("invalid DHEADER patch offset")
        size = len(self._buf) - start
        if size > _U32_MAX:
            raise CdrBoundsError("DHEADER payload exceeds u32")
        struct.pack_into(f"{self._prefix}I", self._buf, offset, size)

    @contextmanager
    def dheader(self) -> Iterator[None]:
        offset = self.reserve_dheader()
        yield
        self.patch_dheader(offset)

    @contextmanager
    def dheader_if_xcdr2(self) -> Iterator[None]:
        if self._version is XcdrVersion.XCDR2:
            offset = self.reserve_dheader()
            yield
            self.patch_dheader(offset)
        else:
            yield

    def write_emheader_fixed(
        self, member_id: int, must_understand: bool, lc: int
    ) -> None:
        self.require_xcdr2_mutable()
        if member_id < 0 or member_id > 0x0FFFFFFF or lc < 0 or lc > 3:
            raise CdrInvalidDataError(
                f"invalid fixed EMHEADER: member_id={member_id}, lc={lc}"
            )
        word = ((1 if must_understand else 0) << 31) | (lc << 28) | member_id
        self.write_u32(word)

    def reserve_emheader(self, member_id: int, must_understand: bool) -> int:
        self.require_xcdr2_mutable()
        if member_id < 0 or member_id > 0x0FFFFFFF:
            raise CdrInvalidDataError(f"invalid EMHEADER member_id={member_id}")
        word = ((1 if must_understand else 0) << 31) | (4 << 28) | member_id
        self.write_u32(word)
        nextint_offset = len(self._buf)
        self._buf.extend(b"\x00\x00\x00\x00")
        return nextint_offset

    def patch_emheader(self, nextint_offset: int) -> None:
        self.patch_dheader(nextint_offset)

    @contextmanager
    def mutable(self) -> Iterator[None]:
        """Frame a mutable struct or union (XTypes 1.3 §7.4.3.5.3, §7.4.1.2).

        XCDR2 writes a DHEADER; XCDR1 ends the parameter list with
        PID_LIST_END carrying FLAG_MUST_UNDERSTAND.
        """
        if self._version is XcdrVersion.XCDR2:
            with self.dheader():
                yield
            return
        yield
        self.align(4)
        self.write_u16(0x7F02)
        self.write_u16(0)

    @contextmanager
    def _parameter(self, member_id: int, must_understand: bool) -> Iterator[None]:
        """An XCDR1 extended parameter header with an exact length; the value
        aligns from its own origin."""
        if member_id < 0 or member_id > 0x0FFFFFFF:
            raise CdrInvalidDataError(f"invalid XCDR1 member_id={member_id}")
        self.align(4)
        self.write_u16(0x7F01)
        self.write_u16(8)
        self.write_u32(member_id | ((1 if must_understand else 0) << 30))
        length_offset = len(self._buf)
        self._buf.extend(b"\x00\x00\x00\x00")
        old_origin = self._origin
        self._origin = len(self._buf)
        try:
            yield
        finally:
            self.patch_dheader(length_offset)
            self._origin = old_origin

    @contextmanager
    def emheader(
        self,
        member_id: int,
        must_understand: bool = False,
        *,
        fixed_lc: int | None = None,
    ) -> Iterator[None]:
        """Frame one member of a mutable type: an EMHEADER in XCDR2, a
        parameter header in XCDR1, where ``fixed_lc`` doesn't apply."""
        if self._version is not XcdrVersion.XCDR2:
            with self._parameter(member_id, must_understand):
                yield
            return
        if fixed_lc is not None:
            self.write_emheader_fixed(member_id, must_understand, fixed_lc)
            yield
        else:
            offset = self.reserve_emheader(member_id, must_understand)
            yield
            self.patch_emheader(offset)

    @contextmanager
    def optional(
        self,
        present: bool,
        *,
        member_id: int = 0,
        must_understand: bool = False,
    ) -> Iterator[bool]:
        """Write an @optional member header (XCDR2 bool or XCDR1 extended PID)."""
        if self._version is XcdrVersion.XCDR2:
            self.write_bool(bool(present))
            yield bool(present)
            return

        with self._parameter(member_id, must_understand):
            yield bool(present)
