"""Structured CDR error hierarchy for zidl_cdr."""

from __future__ import annotations


class CdrError(ValueError):
    """Base error for all CDR serialization and deserialization failures."""


class CdrTruncatedError(CdrError):
    """Input ended before a required field, header, or frame completed."""


class CdrInvalidDataError(CdrError):
    """Wire bytes violate CDR/XCDR structural or value rules."""


class CdrBoundsError(CdrError):
    """A value, sequence, string, map, or fixed-point number violates bounds."""


class CdrUnknownEnumeratorError(CdrInvalidDataError):
    """An enum or union discriminator value the reader's enum doesn't name."""


# Decoding failed on valid data the reader's type can't hold: over a bound,
# or an enumerator it doesn't name (XTypes 1.3 Table 18).
# ``@try_construct(USE_DEFAULT)`` contains these; malformed data still fails.
CANNOT_CONSTRUCT_ERRORS = (CdrBoundsError, CdrUnknownEnumeratorError)


class CdrUnsupportedEncodingError(CdrError):
    """Requested or encountered CDR encapsulation/encoding is unsupported."""
