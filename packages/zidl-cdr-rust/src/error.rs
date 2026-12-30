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
    /// An enum or union discriminator value the reader's enum doesn't name.
    UnknownEnumerator,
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
            CdrError::UnknownEnumerator => f.write_str("CDR enumerator unknown to the reader's type"),
            CdrError::UnsupportedEncoding => f.write_str("unsupported CDR encoding"),
        }
    }
}

impl core::error::Error for CdrError {}

impl CdrError {
    /// Whether decoding failed on valid data the reader's type can't hold:
    /// over a bound, or an enumerator it doesn't name (XTypes 1.3 Table 18).
    /// `@try_construct(USE_DEFAULT)` contains these; malformed data still fails.
    pub fn cannot_construct(self) -> bool {
        matches!(self, CdrError::Bounds | CdrError::UnknownEnumerator)
    }
}

/// `@try_construct(TRIM)` (XTypes 1.3 Table 11): `s` cut to at most `bound`
/// bytes, before a character it would split.
pub fn trim_utf8(s: &str, bound: usize) -> &str {
    if s.len() <= bound {
        return s;
    }
    let mut end = bound;
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

/// `units` cut to at most `bound` UTF-16 units, before a surrogate pair it
/// would split.
pub fn trim_utf16(units: &[u16], bound: usize) -> &[u16] {
    if units.len() <= bound {
        return units;
    }
    let split = bound > 0 && (units[bound] & 0xfc00) == 0xdc00 && (units[bound - 1] & 0xfc00) == 0xd800;
    &units[..if split { bound - 1 } else { bound }]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trims_keep_whole_characters() {
        assert_eq!(trim_utf8("ab", 4), "ab");
        assert_eq!(trim_utf8("abcd", 2), "ab");
        assert_eq!(trim_utf8("ab\u{e9}", 3), "ab");
        assert_eq!(trim_utf16(&[0x61, 0xd83d, 0xde00], 2), &[0x61]);
        assert_eq!(trim_utf16(&[0x61, 0x62, 0x63], 2), &[0x61, 0x62]);
        assert_eq!(trim_utf16(&[0x61], 2), &[0x61]);
        assert!(CdrError::Bounds.cannot_construct() && CdrError::UnknownEnumerator.cannot_construct());
        assert!(!CdrError::InvalidData.cannot_construct());
    }
}
