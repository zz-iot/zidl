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


class CdrUnsupportedEncodingError(CdrError):
    """Requested or encountered CDR encapsulation/encoding is unsupported."""
