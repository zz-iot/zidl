"""Bounded XCDR1 / XCDR2 deserialization reader backed by memoryview."""

from __future__ import annotations

from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from decimal import Decimal
import struct

from .float128 import Float128
from .constants import (
    ByteOrder,
    Encapsulation,
    XcdrVersion,
    as_byte_view,
    parse_encapsulation,
    payload_end,
)
from .errors import (
    CdrBoundsError,
    CdrInvalidDataError,
    CdrTruncatedError,
    CdrUnsupportedEncodingError,
)
from .fixed import decode_fixed, fixed_byte_count

_U32_MAX = 0xFFFFFFFF
_PRIMITIVE_SIZES: dict[str, int] = {
    "b": 1,
    "B": 1,
    "h": 2,
    "H": 2,
    "i": 4,
    "I": 4,
    "q": 8,
    "Q": 8,
    "f": 4,
    "d": 8,
}


@dataclass(frozen=True, slots=True)
class EmHeader:
    """A mutable member's header and validated payload end offset.

    In XCDR1 it is a parameter header; ``lc`` is then 4 (an explicit length).
    """

    member_id: int
    must_understand: bool
    lc: int
    payload_bytes: int
    end: int


class CdrReader:
    """Bounded, alignment-tracking XCDR1/XCDR2 deserializer."""

    __slots__ = (
        "_view",
        "_pos",
        "_end",
        "_origin",
        "_version",
        "_order",
        "_align_cap",
        "_prefix",
        "_encap",
    )

    def __init__(
        self,
        data: bytes | bytearray | memoryview,
        *,
        version: XcdrVersion | int = XcdrVersion.XCDR2,
        order: ByteOrder | int = ByteOrder.LITTLE,
        pos: int = 0,
        origin: int = 0,
        end: int | None = None,
        encapsulation: Encapsulation | None = None,
    ) -> None:
        view = as_byte_view(data, "CdrReader input")
        limit = len(view) if end is None else end
        if origin < 0 or pos < origin or limit > len(view) or pos > limit:
            raise CdrInvalidDataError("invalid CdrReader bounds")
        self._view = view
        self._pos = pos
        self._end = limit
        self._origin = origin
        self._version = XcdrVersion(version)
        self._order = ByteOrder(order)
        self._align_cap = 4 if self._version is XcdrVersion.XCDR2 else 8
        self._prefix = self._order.struct_prefix
        self._encap = encapsulation

    @classmethod
    def from_bytes(cls, data: bytes | bytearray | memoryview) -> CdrReader:
        """Create a reader from a complete CDR message with a 4-byte encap header."""
        encap = parse_encapsulation(data)
        return cls(
            data,
            version=encap.version,
            order=encap.order,
            pos=4,
            origin=4,
            end=payload_end(data),
            encapsulation=encap,
        )

    @property
    def version(self) -> XcdrVersion:
        return self._version

    @property
    def order(self) -> ByteOrder:
        return self._order

    @property
    def encapsulation(self) -> Encapsulation | None:
        return self._encap

    @property
    def pos(self) -> int:
        return self._pos

    @property
    def end(self) -> int:
        return self._end

    @property
    def remaining(self) -> int:
        return self._end - self._pos

    def align(self, boundary: int) -> None:
        if boundary <= 1:
            return
        eff = boundary if boundary < self._align_cap else self._align_cap
        rem = (self._pos - self._origin) % eff
        if rem:
            pad = eff - rem
            if self._pos + pad > self._end:
                raise CdrTruncatedError("truncated alignment padding")
            self._pos += pad

    def rewind(self, pos: int) -> None:
        """Return to ``pos``, a position read earlier in the current frame."""
        if pos < self._origin or pos > self._end:
            raise ValueError(f"rewind position {pos} outside the current frame")
        self._pos = pos

    def skip(self, count: int) -> None:
        if count < 0 or count > self._end - self._pos:
            raise CdrTruncatedError("truncated skip")
        self._pos += count

    def require_xcdr2_mutable(self) -> None:
        """Refuse XCDR1; kept for code generated before API 4."""
        if self._version is not XcdrVersion.XCDR2:
            raise CdrUnsupportedEncodingError(
                "ordinary XCDR1 @mutable decoding is unsupported"
            )

    def check_trailing_padding(self) -> None:
        """Accept 0..3 trailing zero alignment octets (RTPS 4-byte padding)."""
        rem = self._end - self._pos
        if rem == 0:
            return
        if rem > 3:
            raise CdrInvalidDataError(
                f"unexpected {rem} trailing bytes after decoded value"
            )
        for i in range(self._pos, self._end):
            if self._view[i] != 0:
                raise CdrInvalidDataError("non-zero trailing padding byte")
        self._pos = self._end

    # ── Primitives ────────────────────────────────────────────────────────────

    def _read_scalar(self, fmt: str, size: int) -> object:
        eff = size if size < self._align_cap else self._align_cap
        rem = (self._pos - self._origin) % eff if eff > 1 else 0
        pad = (eff - rem) if rem else 0
        start = self._pos + pad
        end = start + size
        if end > self._end:
            raise CdrTruncatedError(f"truncated {fmt} value")
        val = struct.unpack_from(f"{self._prefix}{fmt}", self._view, start)[0]
        self._pos = end
        return val

    def read_bool(self) -> bool:
        if self._pos >= self._end:
            raise CdrTruncatedError("truncated boolean")
        b = self._view[self._pos]
        if b > 1:
            raise CdrInvalidDataError(f"invalid CDR boolean byte 0x{b:02x}")
        self._pos += 1
        return b == 1

    def read_i8(self) -> int:
        return self._read_scalar("b", 1)  # type: ignore[return-value]

    def read_u8(self) -> int:
        if self._pos >= self._end:
            raise CdrTruncatedError("truncated uint8")
        val = self._view[self._pos]
        self._pos += 1
        return val

    def read_char(self) -> str:
        return chr(self.read_u8())

    def read_wchar(self) -> str:
        return chr(self.read_u16())

    def read_i16(self) -> int:
        return self._read_scalar("h", 2)  # type: ignore[return-value]

    def read_u16(self) -> int:
        return self._read_scalar("H", 2)  # type: ignore[return-value]

    def read_i32(self) -> int:
        return self._read_scalar("i", 4)  # type: ignore[return-value]

    def read_u32(self) -> int:
        return self._read_scalar("I", 4)  # type: ignore[return-value]

    def read_i64(self) -> int:
        return self._read_scalar("q", 8)  # type: ignore[return-value]

    def read_u64(self) -> int:
        return self._read_scalar("Q", 8)  # type: ignore[return-value]

    def read_f32(self) -> float:
        return self._read_scalar("f", 4)  # type: ignore[return-value]

    def read_f64(self) -> float:
        return self._read_scalar("d", 8)  # type: ignore[return-value]

    def read_f128(self) -> Float128:
        pad = (-(self._pos - self._origin)) % self._align_cap
        start = self._pos + pad
        end = start + 16
        if end > self._end:
            raise CdrTruncatedError("truncated binary128 value")
        raw = bytes(self._view[start:end])
        self._pos = end
        return Float128(raw[::-1] if self._prefix == "<" else raw)

    def read_f128_array(self, count: int) -> list[Float128]:
        """Read a binary128 array body after checking its complete aligned span."""
        if count < 0:
            raise CdrInvalidDataError("negative array count")
        if count == 0:
            return []
        start = self._pos + (-(self._pos - self._origin)) % self._align_cap
        end = start + count * 16
        if end > self._end:
            raise CdrTruncatedError("truncated binary128 array")

        raw = bytes(self._view[start:end])
        if self._prefix == "<":
            values = [Float128(raw[i : i + 16][::-1]) for i in range(0, len(raw), 16)]
        else:
            values = [Float128(raw[i : i + 16]) for i in range(0, len(raw), 16)]
        self._pos = end
        return values

    def read_fixed(self, digits: int, scale: int) -> Decimal:
        n = fixed_byte_count(digits, scale)
        if self._pos + n > self._end:
            raise CdrTruncatedError(f"truncated fixed<{digits},{scale}>")
        val = decode_fixed(self._view[self._pos : self._pos + n], digits, scale)
        self._pos += n
        return val

    # ── Raw bytes & bulk primitives ───────────────────────────────────────────

    def read_raw_bytes(self, count: int) -> bytes:
        if count < 0 or self._pos + count > self._end:
            raise CdrTruncatedError(f"truncated {count}-byte slice")
        out = bytes(self._view[self._pos : self._pos + count])
        self._pos += count
        return out

    def read_octet_sequence(self, *, bound: int | None = None) -> bytes:
        count = self.read_count(bound=bound, elem_min_size=1)
        return self.read_raw_bytes(count)

    def read_count(
        self,
        bound: int | None = None,
        *,
        elem_min_size: int = 1,
    ) -> int:
        """Read a u32 collection count and validate against bound and remaining bytes."""
        saved = self._pos
        count = self.read_u32()
        if bound is not None and count > bound:
            self._pos = saved
            raise CdrBoundsError(
                f"CDR collection count {count} exceeds bound {bound}"
            )
        if elem_min_size > 0 and count * elem_min_size > self._end - self._pos:
            self._pos = saved
            raise CdrTruncatedError(
                f"CDR collection count {count} exceeds remaining bytes"
            )
        return count

    def read_primitive_array(self, fmt_char: str, count: int) -> list[object]:
        """Read `count` contiguous primitive elements into a Python list."""
        if count < 0:
            raise CdrInvalidDataError("negative array count")
        if count == 0:
            return []
        if fmt_char == "?":
            if self._pos + count > self._end:
                raise CdrTruncatedError("truncated boolean array")
            chunk = self._view[self._pos : self._pos + count]
            out: list[object] = []
            for b in chunk:
                if b > 1:
                    raise CdrInvalidDataError(f"invalid CDR boolean byte 0x{b:02x}")
                out.append(b == 1)
            self._pos += count
            return out
        size = _PRIMITIVE_SIZES.get(fmt_char)
        if size is None:
            raise CdrInvalidDataError(f"unsupported primitive format {fmt_char!r}")
        eff = size if size < self._align_cap else self._align_cap
        rem = (self._pos - self._origin) % eff if eff > 1 else 0
        pad = (eff - rem) if rem else 0
        start = self._pos + pad
        total = count * size
        end = start + total
        if end > self._end:
            raise CdrTruncatedError(f"truncated primitive array of {count} {fmt_char!r}")
        values = list(struct.unpack_from(f"{self._prefix}{count}{fmt_char}", self._view, start))
        self._pos = end
        return values

    # ── Strings ───────────────────────────────────────────────────────────────

    def _string_span(self, bound: int | None = None) -> tuple[int, int]:
        saved = self._pos
        try:
            count = self.read_u32()
            if count == 0:
                raise CdrInvalidDataError("zero CDR string length")
            if count > self._end - self._pos:
                raise CdrTruncatedError("truncated CDR string")
            end = self._pos + count
            if self._view[end - 1] != 0:
                raise CdrInvalidDataError("missing CDR string NUL terminator")
            if bound is not None and (count - 1) > bound:
                raise CdrBoundsError(
                    f"CDR string byte length {count - 1} exceeds bound {bound}"
                )
            return self._pos, end
        except Exception:
            self._pos = saved
            raise

    def read_string(self, *, bound: int | None = None) -> str:
        saved = self._pos
        start, end = self._string_span(bound=bound)
        raw = bytes(self._view[start : end - 1])
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError as exc:
            self._pos = saved
            raise CdrInvalidDataError("invalid UTF-8 in CDR string") from exc
        self._pos = end
        return text

    def read_string_trimmed(self, bound: int) -> str:
        """``@try_construct(TRIM)``: the string cut to at most ``bound`` bytes,
        before a character it would split (XTypes 1.3 Table 11)."""
        saved = self._pos
        start, end = self._string_span()
        raw = bytes(self._view[start : end - 1])
        # The whole text has to be valid, as untrimmed; then the kept bytes,
        # which end at a character, are too.
        try:
            raw.decode("utf-8")
        except UnicodeDecodeError as exc:
            self._pos = saved
            raise CdrInvalidDataError("invalid UTF-8 in CDR string") from exc
        cut = min(len(raw), bound)
        if cut < len(raw):
            while cut > 0 and (raw[cut] & 0xC0) == 0x80:
                cut -= 1
        self._pos = end
        return raw[:cut].decode("utf-8")

    def skip_string(self) -> None:
        _, end = self._string_span()
        self._pos = end

    def _wstring_span(self, bound: int | None = None) -> tuple[int, int]:
        saved = self._pos
        try:
            byte_count = self.read_u32()
            if byte_count & 1:
                raise CdrInvalidDataError("odd CDR wstring byte count")
            if byte_count > self._end - self._pos:
                raise CdrTruncatedError("truncated CDR wstring")
            if bound is not None and (byte_count // 2) > bound:
                raise CdrBoundsError(
                    f"CDR wstring code-unit length {byte_count // 2} exceeds bound {bound}"
                )
            return self._pos, self._pos + byte_count
        except Exception:
            self._pos = saved
            raise

    def read_wstring(self, *, bound: int | None = None) -> str:
        start, end = self._wstring_span(bound=bound)
        raw = bytes(self._view[start:end])
        text = raw.decode(self._order.utf16_codec, errors="surrogatepass")
        self._pos = end
        return text

    def read_wstring_trimmed(self, bound: int) -> str:
        """``@try_construct(TRIM)``: the wstring cut to at most ``bound`` code
        units, before a surrogate pair it would split."""
        start, end = self._wstring_span()
        units = (end - start) // 2
        keep = min(units, bound)
        if keep < units and keep > 0:
            fmt = f"{self._prefix}H"
            low = struct.unpack_from(fmt, self._view, start + 2 * keep)[0]
            high = struct.unpack_from(fmt, self._view, start + 2 * keep - 2)[0]
            if (low & 0xFC00) == 0xDC00 and (high & 0xFC00) == 0xD800:
                keep -= 1
        raw = bytes(self._view[start : start + 2 * keep])
        text = raw.decode(self._order.utf16_codec, errors="surrogatepass")
        self._pos = end
        return text

    def skip_wstring(self) -> None:
        _, end = self._wstring_span()
        self._pos = end

    # ── DHEADER / EMHEADER / @optional framing ────────────────────────────────

    def read_dheader_end(self) -> int:
        size = self.read_u32()
        if size > self._end - self._pos:
            raise CdrTruncatedError("DHEADER size exceeds containing frame")
        return self._pos + size

    @contextmanager
    def dheader_scope(self) -> Iterator[int]:
        """Bound reads to a DHEADER frame and advance to frame end on exit."""
        frame_end = self.read_dheader_end()
        parent_end = self._end
        self._end = frame_end
        try:
            yield frame_end
        finally:
            self._end = parent_end
            self._pos = frame_end

    @contextmanager
    def dheader_scope_if_xcdr2(self) -> Iterator[None]:
        if self._version is XcdrVersion.XCDR2:
            with self.dheader_scope():
                yield
        else:
            yield

    @contextmanager
    def mutable_scope(self) -> Iterator[None]:
        """Read a mutable struct or union: a DHEADER frame in XCDR2, a
        parameter list in XCDR1, which ``read_member`` reads to its end."""
        if self._version is XcdrVersion.XCDR2:
            with self.dheader_scope():
                yield
        else:
            yield

    def skip_mutable(self) -> None:
        if self._version is XcdrVersion.XCDR2:
            with self.dheader_scope():
                return
        while (header := self.read_member()) is not None:
            self._pos = header.end

    def _read_parameter(self) -> EmHeader | None:
        """XCDR1 (XTypes 1.3 §7.4.1.2): accepts short headers and padded
        lengths; skips PID_IGNORE, implementation-specific parameters and
        reserved IDs without FLAG_MUST_UNDERSTAND. None after PID_LIST_END."""
        saved = self._pos
        try:
            while True:
                self.align(4)
                pid = self.read_u16()
                size = self.read_u16()
                short_id = pid & 0x3FFF
                if short_id == 0x3F02:
                    return None
                impl = bool(pid & 0x8000)
                must_understand = bool(pid & 0x4000)
                member_id = short_id
                if short_id == 0x3F01:
                    if size != 8:
                        raise CdrInvalidDataError("invalid extended parameter header")
                    word = self.read_u32()
                    size = self.read_u32()
                    impl = bool(word & 0x80000000)
                    must_understand = bool(word & 0x40000000)
                    member_id = word & 0x0FFFFFFF
                elif short_id > 0x3F00:
                    if short_id != 0x3F03 and must_understand and not impl:
                        raise CdrInvalidDataError(
                            f"unknown must-understand parameter 0x{short_id:04x}"
                        )
                    impl = True
                if size > self._end - self._pos:
                    raise CdrTruncatedError("parameter exceeds containing frame")
                if impl:
                    self._pos += size
                    continue
                return EmHeader(
                    member_id=member_id,
                    must_understand=must_understand,
                    lc=4,
                    payload_bytes=size,
                    end=self._pos + size,
                )
        except Exception:
            self._pos = saved
            raise

    def read_member(self) -> EmHeader | None:
        """Read the next member header of the current mutable type.

        XCDR2 returns None when the DHEADER frame ends cleanly (including
        0..3 trailing alignment padding bytes); XCDR1 after PID_LIST_END.
        """
        if self._version is not XcdrVersion.XCDR2:
            return self._read_parameter()
        if self._pos == self._end:
            return None
        saved = self._pos
        rem = (self._pos - self._origin) % 4
        if rem:
            pad = 4 - rem
            if self._pos + pad > self._end:
                raise CdrTruncatedError("truncated EMHEADER alignment padding")
            self._pos += pad
        if self._pos == self._end:
            return None
        try:
            word = self.read_u32()
            must_understand = bool(word >> 31)
            lc = (word >> 28) & 0x7
            member_id = word & 0x0FFFFFFF

            if lc < 4:
                payload = 1 << lc
            elif lc == 4:
                payload = self.read_u32()
            else:
                if self._end - self._pos < 4:
                    raise CdrTruncatedError("truncated EMHEADER LC5-7 NEXTINT")
                nextint = struct.unpack_from(f"{self._prefix}I", self._view, self._pos)[0]
                shift = 0 if lc == 5 else (2 if lc == 6 else 3)
                payload = 4 + (nextint << shift)
                if payload > _U32_MAX:
                    raise CdrInvalidDataError("EMHEADER LC5-7 size overflow")

            if payload > self._end - self._pos:
                raise CdrTruncatedError("EMHEADER payload exceeds containing frame")
            return EmHeader(
                member_id=member_id,
                must_understand=must_understand,
                lc=lc,
                payload_bytes=payload,
                end=self._pos + payload,
            )
        except Exception:
            self._pos = saved
            raise

    @contextmanager
    def member_scope(self, header: EmHeader) -> Iterator[None]:
        """Bound reads to a single member and advance to its end on exit; in
        XCDR1 the value aligns from its own origin."""
        if header.end > self._end or self._pos > header.end:
            raise CdrInvalidDataError("invalid EMHEADER member scope")
        parent_end = self._end
        parent_origin = self._origin
        self._end = header.end
        if self._version is not XcdrVersion.XCDR2:
            self._origin = self._pos
        try:
            yield
        finally:
            self._end = parent_end
            self._origin = parent_origin
            self._pos = header.end

    @contextmanager
    def optional_scope(self, member_id: int) -> Iterator[bool]:
        """Read an @optional member header (XCDR2 bool or XCDR1 short/extended PID)."""
        if self._version is XcdrVersion.XCDR2:
            present = self.read_bool()
            yield present
            return

        if member_id < 0 or member_id > 0x0FFFFFFF:
            raise CdrInvalidDataError(f"invalid XCDR1 optional member_id={member_id}")
        self.align(4)
        pid = self.read_u16()
        size = self.read_u16()
        if pid & 0x8000:
            raise CdrInvalidDataError("XCDR1 optional implementation extension flag set")
        actual = pid & 0x3FFF
        if actual == 0x3F01:
            if size != 8:
                raise CdrInvalidDataError("invalid XCDR1 optional extended header size")
            word = self.read_u32()
            if word & 0x80000000:
                raise CdrInvalidDataError("XCDR1 optional extended implementation flag set")
            actual = word & 0x0FFFFFFF
            size = self.read_u32()
        elif actual > 0x3F00:
            raise CdrInvalidDataError("reserved XCDR1 optional member ID")
        if actual != member_id:
            raise CdrInvalidDataError(
                f"unexpected XCDR1 optional member ID: expected {member_id}, got {actual}"
            )
        if size > self._end - self._pos:
            raise CdrTruncatedError("truncated XCDR1 optional value")

        value_start = self._pos
        value_end = value_start + size
        parent_origin = self._origin
        parent_end = self._end
        self._origin = value_start
        self._end = value_end
        try:
            yield size != 0
        finally:
            self._origin = parent_origin
            self._end = parent_end
            self._pos = value_end
