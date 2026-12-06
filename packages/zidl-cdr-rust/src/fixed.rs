//! Exact lossless OMG IDL `fixed<D, S>` packed-BCD type backed by `i128`.
//!
//! IDL `fixed<D, S>` allows `1 <= D <= 31` decimal digits and `0 <= S <= D`.
//! `i128` holds 38 full decimal digits (`10^31 - 1 << i128::MAX`), so every
//! valid IDL fixed-point value is represented without rounding or precision loss.

use core::fmt;
use core::str::FromStr;

use crate::error::{CdrError, Result};

/// Wire byte length for IDL `fixed<digits, scale>`: `(digits / 2) + 1`.
pub const fn fixed_byte_count(digits: u8, scale: u8) -> Result<usize> {
    if digits < 1 || digits > 31 || scale > digits {
        return Err(CdrError::InvalidData);
    }
    Ok((digits as usize / 2) + 1)
}

/// Compute `10^exp` as `i128` for `0 <= exp <= 31`.
pub(crate) const fn pow10_i128(exp: u8) -> i128 {
    let mut v: i128 = 1;
    let mut i = 0;
    while i < exp {
        v *= 10;
        i += 1;
    }
    v
}

/// Exact lossless OMG IDL `fixed<D, S>` decimal value.
///
/// Stores the unscaled signed integer `mantissa` representing `mantissa * 10^(-S)`,
/// guaranteed to satisfy `|mantissa| < 10^D`.
#[derive(Copy, Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Fixed<const D: u8, const S: u8> {
    mantissa: i128,
}

impl<const D: u8, const S: u8> Default for Fixed<D, S> {
    #[inline]
    fn default() -> Self {
        Self::ZERO
    }
}

impl<const D: u8, const S: u8> Fixed<D, S> {
    /// Zero value (`0`).
    pub const ZERO: Self = Self { mantissa: 0 };

    /// Wire byte length `(D / 2) + 1`.
    pub const WIRE_BYTES: usize = {
        assert!(D >= 1 && D <= 31 && S <= D, "invalid Fixed<D, S> parameters");
        (D as usize / 2) + 1
    };

    /// Maximum positive unscaled mantissa `10^D - 1`.
    pub const MAX_MANTISSA: i128 = {
        assert!(D >= 1 && D <= 31 && S <= D, "invalid Fixed<D, S> parameters");
        pow10_i128(D) - 1
    };

    /// Construct from an unscaled `i128` mantissa (`value = mantissa * 10^-S`).
    /// Returns `CdrError::Bounds` if `|mantissa| >= 10^D`.
    pub const fn from_mantissa(mantissa: i128) -> Result<Self> {
        if D < 1 || D > 31 || S > D {
            return Err(CdrError::InvalidData);
        }
        let max = pow10_i128(D) - 1;
        if mantissa > max || mantissa < -max {
            return Err(CdrError::Bounds);
        }
        Ok(Self { mantissa })
    }

    /// Return the unscaled signed mantissa (`value = mantissa * 10^-S`).
    #[inline]
    pub const fn mantissa(self) -> i128 {
        self.mantissa
    }

    /// Approximate conversion to `f64`.
    pub fn to_f64(self) -> f64 {
        (self.mantissa as f64) / (pow10_i128(S) as f64)
    }

    /// Encode into CDR packed BCD bytes (`out.len()` must be `>= Self::WIRE_BYTES`).
    /// Returns the number of bytes written (`Self::WIRE_BYTES`).
    pub fn encode_bcd_into(self, out: &mut [u8]) -> Result<usize> {
        encode_fixed_mantissa_into(D, S, self.mantissa, out)
    }

    /// Decode from CDR packed BCD bytes with strict nibble, sign, and padding checks.
    pub fn decode_bcd(bytes: &[u8]) -> Result<Self> {
        let mantissa = decode_fixed_mantissa(D, S, bytes)?;
        Ok(Self { mantissa })
    }
}

impl<const D: u8, const S: u8> fmt::Display for Fixed<D, S> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.mantissa < 0 {
            f.write_str("-")?;
        }
        let abs = self.mantissa.unsigned_abs();
        if S == 0 {
            write!(f, "{}", abs)
        } else {
            let divisor = pow10_i128(S) as u128;
            let whole = abs / divisor;
            let frac = abs % divisor;
            write!(f, "{}.{:0width$}", whole, frac, width = S as usize)
        }
    }
}

impl<const D: u8, const S: u8> FromStr for Fixed<D, S> {
    type Err = CdrError;

    /// Parse a decimal string (e.g. `"-123.45"`, `"0.5"`, `"+42"`, `"1e2"`).
    /// Rejects values with fractional precision finer than `S` or more than `D` digits.
    fn from_str(s: &str) -> Result<Self> {
        if D < 1 || D > 31 || S > D {
            return Err(CdrError::InvalidData);
        }
        let s = s.trim();
        if s.is_empty() {
            return Err(CdrError::InvalidData);
        }
        let bytes = s.as_bytes();
        let mut idx = 0;
        let negative = match bytes[0] {
            b'-' => {
                idx = 1;
                true
            }
            b'+' => {
                idx = 1;
                false
            }
            _ => false,
        };
        if idx >= bytes.len() {
            return Err(CdrError::InvalidData);
        }

        // Split optional exponent ('e' or 'E').
        let (mant_part, exp_val): (&[u8], i32) =
            if let Some(e_pos) = bytes[idx..].iter().position(|&b| b == b'e' || b == b'E') {
                let e_idx = idx + e_pos;
                let exp_str = core::str::from_utf8(&bytes[e_idx + 1..])
                    .map_err(|_| CdrError::InvalidData)?;
                if exp_str.is_empty() {
                    return Err(CdrError::InvalidData);
                }
                let exp: i32 = exp_str.parse().map_err(|_| CdrError::InvalidData)?;
                (&bytes[idx..e_idx], exp)
            } else {
                (&bytes[idx..], 0)
            };

        if mant_part.is_empty() {
            return Err(CdrError::InvalidData);
        }

        // Collect raw ASCII digits and decimal point position.
        let mut digits_buf = [0u8; 64];
        let mut num_digits = 0usize;
        let mut dot_pos: Option<usize> = None;
        let mut saw_any_digit = false;
        let mut trailing_zeros_after_sig = 0usize;
        let mut leading_zero_phase = true;

        for &b in mant_part {
            if b == b'.' {
                if dot_pos.is_some() {
                    return Err(CdrError::InvalidData);
                }
                dot_pos = Some(num_digits + trailing_zeros_after_sig);
            } else if b.is_ascii_digit() {
                saw_any_digit = true;
                let d = b - b'0';
                if leading_zero_phase {
                    if d == 0 {
                        if dot_pos.is_some() {
                            // Leading zero in fractional part shifts exponent by -1 via total frac count
                            // Tracked cleanly by keeping fractional digits or counting directly.
                        }
                    } else {
                        leading_zero_phase = false;
                    }
                }
                if !leading_zero_phase {
                    if d == 0 {
                        trailing_zeros_after_sig += 1;
                    } else {
                        // Flush pending interior zeros.
                        if num_digits + trailing_zeros_after_sig + 1 > digits_buf.len() {
                            return Err(CdrError::Bounds);
                        }
                        for _ in 0..trailing_zeros_after_sig {
                            digits_buf[num_digits] = 0;
                            num_digits += 1;
                        }
                        trailing_zeros_after_sig = 0;
                        digits_buf[num_digits] = d;
                        num_digits += 1;
                    }
                }
            } else {
                return Err(CdrError::InvalidData);
            }
        }
        let _ = dot_pos;

        if !saw_any_digit {
            return Err(CdrError::InvalidData);
        }
        if num_digits == 0 {
            return Ok(Self::ZERO);
        }

        // Recompute exact effective exponent from the original mant_part.
        // Find index of decimal point (or end) and index of last non-zero digit.
        let mut raw_dot: Option<usize> = None;
        let mut total_raw_digits = 0usize;
        let mut last_nz_digit_idx = 0usize;
        for &b in mant_part {
            if b == b'.' {
                raw_dot = Some(total_raw_digits);
            } else {
                if b != b'0' {
                    last_nz_digit_idx = total_raw_digits;
                }
                total_raw_digits += 1;
            }
        }
        let int_digits = raw_dot.unwrap_or(total_raw_digits);
        // Position of last non-zero digit relative to decimal point:
        // e.g. "12.340": int_digits=2, last_nz_digit_idx=3 -> place = 2 - 1 - 3 = -2.
        let place: i64 = (int_digits as i64) - 1 - (last_nz_digit_idx as i64);
        let eff_exp: i64 = place + (exp_val as i64);
        let shift: i64 = eff_exp + (S as i64);
        if shift < 0 {
            return Err(CdrError::Bounds);
        }
        if (num_digits as i64) + shift > (D as i64) {
            return Err(CdrError::Bounds);
        }

        let mut val: i128 = 0;
        for &d in &digits_buf[..num_digits] {
            val = val * 10 + (d as i128);
        }
        val *= pow10_i128(shift as u8);
        if negative {
            val = -val;
        }
        Self::from_mantissa(val)
    }
}

/// Encode a signed unscaled mantissa into CDR packed BCD bytes.
///
/// Negative zero normalizes to positive sign nibble `0xC`.
pub fn encode_fixed_mantissa_into(
    digits: u8,
    scale: u8,
    mantissa: i128,
    out: &mut [u8],
) -> Result<usize> {
    let n = fixed_byte_count(digits, scale)?;
    if out.len() < n {
        return Err(CdrError::Overflow);
    }
    let max = pow10_i128(digits) - 1;
    if mantissa > max || mantissa < -max {
        return Err(CdrError::Bounds);
    }

    for b in &mut out[..n] {
        *b = 0;
    }
    out[n - 1] = if mantissa < 0 { 0x0D } else { 0x0C };

    let mut rem = mantissa.unsigned_abs();
    let mut nibble = n * 2 - 1;
    for _ in 0..digits {
        nibble -= 1;
        let d = (rem % 10) as u8;
        rem /= 10;
        let byte_idx = nibble / 2;
        if nibble % 2 == 0 {
            out[byte_idx] |= d << 4;
        } else {
            out[byte_idx] |= d;
        }
    }
    Ok(n)
}

/// Decode CDR packed BCD bytes into a signed unscaled `i128` mantissa.
///
/// Validates leading pad nibble (must be 0 when `digits` is even), BCD digit
/// nibbles (`0..=9`), and sign nibble (`0xC` positive or `0xD` negative).
pub fn decode_fixed_mantissa(digits: u8, scale: u8, bytes: &[u8]) -> Result<i128> {
    let n = fixed_byte_count(digits, scale)?;
    if bytes.len() < n {
        return Err(CdrError::Truncated);
    }

    let pad: usize = if digits % 2 == 0 { 1 } else { 0 };
    if pad == 1 && (bytes[0] >> 4) != 0 {
        return Err(CdrError::InvalidData);
    }

    let mut mag: i128 = 0;
    for i in 0..(digits as usize) {
        let nibble = pad + i;
        let b = bytes[nibble / 2];
        let d = if nibble % 2 == 0 { b >> 4 } else { b & 0x0F };
        if d > 9 {
            return Err(CdrError::InvalidData);
        }
        mag = mag * 10 + (d as i128);
    }

    let sign_nibble = bytes[n - 1] & 0x0F;
    let negative = match sign_nibble {
        0x0C => false,
        0x0D => true,
        _ => return Err(CdrError::InvalidData),
    };

    if negative && mag != 0 {
        Ok(-mag)
    } else {
        Ok(mag)
    }
}
