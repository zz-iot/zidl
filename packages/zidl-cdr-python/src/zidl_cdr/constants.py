"""CDR/XCDR version, byte-order, extensibility, and encapsulation constants."""

from __future__ import annotations

from dataclasses import dataclass
from enum import IntEnum

from .errors import CdrInvalidDataError, CdrTruncatedError, CdrUnsupportedEncodingError


class XcdrVersion(IntEnum):
    XCDR1 = 1
    XCDR2 = 2


class ByteOrder(IntEnum):
    BIG = 0
    LITTLE = 1

    @property
    def struct_prefix(self) -> str:
        return "<" if self is ByteOrder.LITTLE else ">"

    @property
    def utf16_codec(self) -> str:
        return "utf-16-le" if self is ByteOrder.LITTLE else "utf-16-be"


class Extensibility(IntEnum):
    FINAL = 0
    APPENDABLE = 1
    MUTABLE = 2


# Encapsulation representation identifiers (RTPS 2.3 / XTypes 1.3)
ENCAP_CDR1_BE = 0x0000
ENCAP_CDR1_LE = 0x0001
ENCAP_PL_CDR_BE = 0x0002
ENCAP_PL_CDR_LE = 0x0003
ENCAP_CDR2_BE = 0x0006
ENCAP_CDR2_LE = 0x0007
ENCAP_D_CDR2_BE = 0x0008
ENCAP_D_CDR2_LE = 0x0009
ENCAP_PL_CDR2_BE = 0x000A
ENCAP_PL_CDR2_LE = 0x000B

_VALID_ENCAPS = frozenset(
    {
        ENCAP_CDR1_BE,
        ENCAP_CDR1_LE,
        ENCAP_PL_CDR_BE,
        ENCAP_PL_CDR_LE,
        ENCAP_CDR2_BE,
        ENCAP_CDR2_LE,
        ENCAP_D_CDR2_BE,
        ENCAP_D_CDR2_LE,
        ENCAP_PL_CDR2_BE,
        ENCAP_PL_CDR2_LE,
    }
)


@dataclass(frozen=True, slots=True)
class Encapsulation:
    """Decoded 4-byte CDR encapsulation header."""

    id: int
    version: XcdrVersion
    order: ByteOrder
    is_pl_cdr: bool
    options: int = 0

    @property
    def align_cap(self) -> int:
        return 4 if self.version is XcdrVersion.XCDR2 else 8


def encapsulation_id(
    version: XcdrVersion | int = XcdrVersion.XCDR2,
    order: ByteOrder | int = ByteOrder.LITTLE,
    extensibility: Extensibility | int = Extensibility.FINAL,
    *,
    pl_cdr: bool = False,
) -> int:
    """Return the 16-bit CDR encapsulation identifier for the given parameters."""
    ver = XcdrVersion(version)
    ord_ = ByteOrder(order)
    ext = Extensibility(extensibility)
    if pl_cdr:
        if ver is not XcdrVersion.XCDR1:
            raise CdrUnsupportedEncodingError("PL_CDR is only valid for XCDR1")
        base = 2
    elif ver is XcdrVersion.XCDR1:
        # XCDR1 serializes a mutable type as a parameter list (XTypes 1.3 Table 35).
        base = 2 if ext is Extensibility.MUTABLE else 0
    else:
        if ext is Extensibility.FINAL:
            base = 6
        elif ext is Extensibility.APPENDABLE:
            base = 8
        else:
            base = 10
    return base + (1 if ord_ is ByteOrder.LITTLE else 0)


def as_byte_view(data: bytes | bytearray | memoryview, ctx: str = "bytes") -> memoryview:
    """Validate and return a contiguous 1-D unsigned-byte memoryview."""
    if not isinstance(data, (bytes, bytearray, memoryview)):
        raise CdrInvalidDataError(f"{ctx} expects bytes-like, got {type(data).__name__}")
    view = memoryview(data)
    if view.ndim != 1 or not view.c_contiguous or view.format != "B":
        raise CdrInvalidDataError(
            f"{ctx} expects contiguous 1-D unsigned-byte view, got ndim={view.ndim} format={view.format!r}"
        )
    return view


def payload_end(data: bytes | bytearray | memoryview) -> int:
    """Where a sample's serialized data ends (XTypes 1.3 7.6.3.1.2).

    The low two bits of the options' second byte count the padding after it.
    Only a 4-aligned payload can carry padding; a writer that sets the bits
    without padding leaves an unaligned payload, which is taken whole.
    """
    view = as_byte_view(data, "CDR payload")
    n = len(view)
    if n < 4 or n % 4 != 0:
        return n
    pad = view[3] & 3
    return n - pad if n - 4 >= pad else n


def parse_encapsulation(data: bytes | bytearray | memoryview) -> Encapsulation:
    """Parse and validate a 4-byte CDR encapsulation header."""
    view = as_byte_view(data, "encapsulation header")
    if len(view) < 4:
        raise CdrTruncatedError("truncated CDR encapsulation header")
    encap_id = (view[0] << 8) | view[1]
    if encap_id not in _VALID_ENCAPS:
        raise CdrInvalidDataError(
            f"unsupported CDR encapsulation id 0x{encap_id:04x}"
        )
    options = (view[2] << 8) | view[3]
    return Encapsulation(
        id=encap_id,
        version=XcdrVersion.XCDR1 if encap_id < 4 else XcdrVersion.XCDR2,
        order=ByteOrder.BIG if (encap_id % 2 == 0) else ByteOrder.LITTLE,
        is_pl_cdr=(encap_id in (ENCAP_PL_CDR_BE, ENCAP_PL_CDR_LE)),
        options=options,
    )
