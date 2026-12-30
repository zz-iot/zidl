"""Standalone pure-Python CDR/XCDR runtime for zidl-generated code."""

from __future__ import annotations

from .float128 import Float128
from .constants import (
    ENCAP_CDR1_BE,
    ENCAP_CDR1_LE,
    ENCAP_CDR2_BE,
    ENCAP_CDR2_LE,
    ENCAP_D_CDR2_BE,
    ENCAP_D_CDR2_LE,
    ENCAP_PL_CDR2_BE,
    ENCAP_PL_CDR2_LE,
    ENCAP_PL_CDR_BE,
    ENCAP_PL_CDR_LE,
    ByteOrder,
    Encapsulation,
    Extensibility,
    XcdrVersion,
    encapsulation_id,
    parse_encapsulation,
    payload_end,
)
from .errors import (
    CANNOT_CONSTRUCT_ERRORS,
    CdrBoundsError,
    CdrError,
    CdrInvalidDataError,
    CdrTruncatedError,
    CdrUnknownEnumeratorError,
    CdrUnsupportedEncodingError,
)
from .fixed import decode_fixed, encode_fixed, fixed_byte_count
from .key_hash import KeyHashWriter, compute_key_hash
from .reader import CdrReader, EmHeader
from .writer import CdrWriter

API_LEVEL = 5


def require_api(required: int) -> None:
    """Verify the installed zidl_cdr runtime satisfies generated code's API level."""
    if not isinstance(required, int) or isinstance(required, bool):
        raise RuntimeError(f"invalid zidl_cdr API level requirement: {required!r}")
    if required < 1 or required > API_LEVEL:
        raise RuntimeError(
            f"zidl Python CDR API {required} required; runtime provides {API_LEVEL}"
        )


__all__ = [
    "API_LEVEL",
    "CANNOT_CONSTRUCT_ERRORS",
    "Float128",
    "ByteOrder",
    "CdrBoundsError",
    "CdrError",
    "CdrInvalidDataError",
    "CdrReader",
    "CdrTruncatedError",
    "CdrUnknownEnumeratorError",
    "CdrUnsupportedEncodingError",
    "CdrWriter",
    "ENCAP_CDR1_BE",
    "ENCAP_CDR1_LE",
    "ENCAP_CDR2_BE",
    "ENCAP_CDR2_LE",
    "ENCAP_D_CDR2_BE",
    "ENCAP_D_CDR2_LE",
    "ENCAP_PL_CDR2_BE",
    "ENCAP_PL_CDR2_LE",
    "ENCAP_PL_CDR_BE",
    "ENCAP_PL_CDR_LE",
    "EmHeader",
    "Encapsulation",
    "Extensibility",
    "KeyHashWriter",
    "XcdrVersion",
    "compute_key_hash",
    "decode_fixed",
    "encode_fixed",
    "encapsulation_id",
    "fixed_byte_count",
    "parse_encapsulation",
    "payload_end",
    "require_api",
]
