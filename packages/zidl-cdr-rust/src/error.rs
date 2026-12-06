//! Error types for XCDR1/XCDR2 serialization and deserialization.

use core::fmt;

/// Result alias for `zidl_cdr` operations.
pub type Result<T> = core::result::Result<T, CdrError>;

/// Errors produced by CDR/XCDR encoding, decoding, and validation.
#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)]
pub enum CdrError {
    /// Fixed output buffer ran out of space, or a length/size computation overflowed.
    Overflow,
    /// Input stream ended before a value, padding, or frame completed.
    Truncated,
    /// Wire bytes or caller parameters violate CDR/XCDR rules (bad encapsulation,
    /// non-0/1 boolean, missing/embedded NUL, invalid UTF-8/UTF-16, bad BCD, etc.).
    InvalidData,
    /// Value, string, collection, or fixed-point precision/digits exceeded declared bounds.
    Bounds,
    /// Requested encoding is unsupported (e.g., ordinary XCDR1 `@mutable` or patching
    /// a streaming key-hash writer).
    UnsupportedEncoding,
}

impl fmt::Display for CdrError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CdrError::Overflow => f.write_str("CDR buffer or size overflow"),
            CdrError::Truncated => f.write_str("truncated CDR input"),
            CdrError::InvalidData => f.write_str("invalid CDR data"),
            CdrError::Bounds => f.write_str("CDR value or collection exceeds bounds"),
            CdrError::UnsupportedEncoding => f.write_str("unsupported CDR encoding"),
        }
    }
}

impl core::error::Error for CdrError {}
