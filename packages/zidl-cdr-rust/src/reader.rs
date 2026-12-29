//! Bounded, zero-copy XCDR1 / XCDR2 deserializer over `&'a [u8]`.

use alloc::string::String;
use alloc::vec::Vec;

use crate::constants::{parse_encapsulation, payload_end, ByteOrder, Encapsulation, XcdrVersion};
use crate::error::{CdrError, Result};
use crate::fixed::{decode_fixed_mantissa, fixed_byte_count, Fixed};
use crate::writer::CdrPrimitive;

/// A mutable member's header and validated payload end offset.
///
/// In XCDR1 it is a parameter header; `lc` is then 4 (an explicit length).
#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)]
pub struct EmHeader {
    pub member_id: u32,
    pub must_understand: bool,
    pub lc: u8,
    pub payload_bytes: u32,
    pub end: usize,
}

/// Bounded, alignment-tracking XCDR1/XCDR2 deserializer borrowing `&'a [u8]`.
///
/// Failed reads leave `pos()` unchanged.
#[derive(Clone, Debug)]
pub struct CdrReader<'a> {
    data: &'a [u8],
    pos: usize,
    end: usize,
    origin: usize,
    version: XcdrVersion,
    order: ByteOrder,
    encapsulation: Option<Encapsulation>,
}

impl<'a> CdrReader<'a> {
    /// Construct a reader over a complete CDR message starting with a 4-byte encapsulation header.
    pub fn from_bytes(data: &'a [u8]) -> Result<Self> {
        let encap = parse_encapsulation(data)?;
        Ok(Self {
            data,
            pos: 4,
            end: payload_end(data),
            origin: 4,
            version: encap.version,
            order: encap.order,
            encapsulation: Some(encap),
        })
    }

    /// Construct a reader over raw CDR bytes without parsing an encapsulation header.
    pub fn new(data: &'a [u8], version: XcdrVersion, order: ByteOrder) -> Self {
        Self {
            data,
            pos: 0,
            end: data.len(),
            origin: 0,
            version,
            order,
            encapsulation: None,
        }
    }

    /// Construct a reader with explicit cursor, origin, and limit bounds.
    pub fn with_bounds(
        data: &'a [u8],
        version: XcdrVersion,
        order: ByteOrder,
        pos: usize,
        origin: usize,
        end: usize,
    ) -> Result<Self> {
        if pos < origin || end > data.len() || pos > end {
            return Err(CdrError::InvalidData);
        }
        Ok(Self {
            data,
            pos,
            end,
            origin,
            version,
            order,
            encapsulation: None,
        })
    }

    #[inline]
    pub const fn version(&self) -> XcdrVersion {
        self.version
    }

    #[inline]
    pub const fn order(&self) -> ByteOrder {
        self.order
    }

    #[inline]
    pub const fn encapsulation(&self) -> Option<Encapsulation> {
        self.encapsulation
    }

    #[inline]
    pub const fn pos(&self) -> usize {
        self.pos
    }

    #[inline]
    pub const fn end(&self) -> usize {
        self.end
    }

    #[inline]
    pub const fn remaining(&self) -> usize {
        self.end - self.pos
    }

    #[inline]
    fn align_pad(&self, boundary: usize) -> usize {
        if boundary <= 1 {
            return 0;
        }
        let cap = self.version.align_cap();
        let eff = if boundary < cap { boundary } else { cap };
        let rem = (self.pos - self.origin) % eff;
        if rem == 0 {
            0
        } else {
            eff - rem
        }
    }

    /// Advance past alignment padding to `min(boundary, align_cap)` relative to `origin`.
    pub fn align(&mut self, boundary: usize) -> Result<()> {
        let pad = self.align_pad(boundary);
        if pad > self.remaining() {
            return Err(CdrError::Truncated);
        }
        self.pos += pad;
        Ok(())
    }

    /// Skip `count` raw bytes within the active frame.
    pub fn skip(&mut self, count: usize) -> Result<()> {
        if count > self.remaining() {
            return Err(CdrError::Truncated);
        }
        self.pos += count;
        Ok(())
    }

    /// Reject XCDR1; kept for code generated before API 4.
    #[inline]
    pub fn require_xcdr2_mutable(&self) -> Result<()> {
        if self.version != XcdrVersion::Xcdr2 {
            return Err(CdrError::UnsupportedEncoding);
        }
        Ok(())
    }

    /// Accept 0..=3 trailing zero alignment octets (RTPS 4-byte padding).
    /// Rejects >3 trailing bytes or any non-zero trailing byte without advancing `pos`.
    pub fn check_trailing_padding(&mut self) -> Result<()> {
        let rem = self.remaining();
        if rem == 0 {
            return Ok(());
        }
        if rem > 3 {
            return Err(CdrError::InvalidData);
        }
        for &b in &self.data[self.pos..self.end] {
            if b != 0 {
                return Err(CdrError::InvalidData);
            }
        }
        self.pos = self.end;
        Ok(())
    }

    // ── Primitives ────────────────────────────────────────────────────────────

    #[inline]
    fn read_scalar_bytes<const N: usize>(&mut self) -> Result<[u8; N]> {
        let pad = self.align_pad(N);
        let need = pad.checked_add(N).ok_or(CdrError::Truncated)?;
        if need > self.remaining() {
            return Err(CdrError::Truncated);
        }
        let start = self.pos + pad;
        let mut out = [0u8; N];
        out.copy_from_slice(&self.data[start..start + N]);
        self.pos = start + N;
        Ok(out)
    }

    #[inline]
    pub fn read_bool(&mut self) -> Result<bool> {
        if self.pos >= self.end {
            return Err(CdrError::Truncated);
        }
        let b = self.data[self.pos];
        match b {
            0 => {
                self.pos += 1;
                Ok(false)
            }
            1 => {
                self.pos += 1;
                Ok(true)
            }
            _ => Err(CdrError::InvalidData),
        }
    }

    #[inline]
    pub fn read_i8(&mut self) -> Result<i8> {
        Ok(self.read_u8()? as i8)
    }

    #[inline]
    pub fn read_u8(&mut self) -> Result<u8> {
        if self.pos >= self.end {
            return Err(CdrError::Truncated);
        }
        let v = self.data[self.pos];
        self.pos += 1;
        Ok(v)
    }

    #[inline]
    pub fn read_char(&mut self) -> Result<u8> {
        self.read_u8()
    }

    #[inline]
    pub fn read_wchar(&mut self) -> Result<u16> {
        self.read_u16()
    }

    #[inline]
    pub fn read_i16(&mut self) -> Result<i16> {
        let b = self.read_scalar_bytes::<2>()?;
        Ok(match self.order {
            ByteOrder::Little => i16::from_le_bytes(b),
            ByteOrder::Big => i16::from_be_bytes(b),
        })
    }

    #[inline]
    pub fn read_u16(&mut self) -> Result<u16> {
        let b = self.read_scalar_bytes::<2>()?;
        Ok(match self.order {
            ByteOrder::Little => u16::from_le_bytes(b),
            ByteOrder::Big => u16::from_be_bytes(b),
        })
    }

    #[inline]
    pub fn read_i32(&mut self) -> Result<i32> {
        let b = self.read_scalar_bytes::<4>()?;
        Ok(match self.order {
            ByteOrder::Little => i32::from_le_bytes(b),
            ByteOrder::Big => i32::from_be_bytes(b),
        })
    }

    #[inline]
    pub fn read_u32(&mut self) -> Result<u32> {
        let b = self.read_scalar_bytes::<4>()?;
        Ok(match self.order {
            ByteOrder::Little => u32::from_le_bytes(b),
            ByteOrder::Big => u32::from_be_bytes(b),
        })
    }

    #[inline]
    pub fn read_i64(&mut self) -> Result<i64> {
        let b = self.read_scalar_bytes::<8>()?;
        Ok(match self.order {
            ByteOrder::Little => i64::from_le_bytes(b),
            ByteOrder::Big => i64::from_be_bytes(b),
        })
    }

    #[inline]
    pub fn read_u64(&mut self) -> Result<u64> {
        let b = self.read_scalar_bytes::<8>()?;
        Ok(match self.order {
            ByteOrder::Little => u64::from_le_bytes(b),
            ByteOrder::Big => u64::from_be_bytes(b),
        })
    }

    #[inline]
    pub fn read_f32(&mut self) -> Result<f32> {
        let b = self.read_scalar_bytes::<4>()?;
        Ok(match self.order {
            ByteOrder::Little => f32::from_le_bytes(b),
            ByteOrder::Big => f32::from_be_bytes(b),
        })
    }

    #[inline]
    pub fn read_f64(&mut self) -> Result<f64> {
        let b = self.read_scalar_bytes::<8>()?;
        Ok(match self.order {
            ByteOrder::Little => f64::from_le_bytes(b),
            ByteOrder::Big => f64::from_be_bytes(b),
        })
    }

    /// Read an IEEE binary128 value without changing its bits.
    pub fn read_f128(&mut self) -> Result<crate::Float128> {
        let mut bytes = self.read_scalar_bytes::<16>()?;
        if self.order == ByteOrder::Little {
            bytes.reverse();
        }
        Ok(crate::Float128(bytes))
    }

    /// Read an exact `Fixed<D, S>` from packed BCD (alignment 1).
    pub fn read_fixed<const D: u8, const S: u8>(&mut self) -> Result<Fixed<D, S>> {
        let n = fixed_byte_count(D, S)?;
        if n > self.remaining() {
            return Err(CdrError::Truncated);
        }
        let mantissa = decode_fixed_mantissa(D, S, &self.data[self.pos..self.pos + n])?;
        self.pos += n;
        Fixed::from_mantissa(mantissa)
    }

    // ── Raw bytes & bulk primitives ───────────────────────────────────────────

    /// Borrow `count` raw bytes directly from the underlying slice (zero-copy).
    pub fn read_raw_bytes(&mut self, count: usize) -> Result<&'a [u8]> {
        if count > self.remaining() {
            return Err(CdrError::Truncated);
        }
        let slice = &self.data[self.pos..self.pos + count];
        self.pos += count;
        Ok(slice)
    }

    /// Borrow an octet sequence (`u32` count + raw bytes) directly from the input slice.
    pub fn read_octet_slice(&mut self, bound: Option<usize>) -> Result<&'a [u8]> {
        let saved = self.pos;
        let count = match self.read_count(bound, 1) {
            Ok(c) => c,
            Err(e) => {
                self.pos = saved;
                return Err(e);
            }
        };
        match self.read_raw_bytes(count) {
            Ok(s) => Ok(s),
            Err(e) => {
                self.pos = saved;
                Err(e)
            }
        }
    }

    /// Read an owned octet sequence (`Vec<u8>`).
    pub fn read_octet_sequence(&mut self, bound: Option<usize>) -> Result<Vec<u8>> {
        Ok(self.read_octet_slice(bound)?.to_vec())
    }

    /// Read a `u32` collection count and validate against `bound` and remaining bytes.
    ///
    /// Leaves `pos` unchanged on error.
    pub fn read_count(&mut self, bound: Option<usize>, elem_min_size: usize) -> Result<usize> {
        let saved = self.pos;
        let count = self.read_u32()? as usize;
        if let Some(max) = bound {
            if count > max {
                self.pos = saved;
                return Err(CdrError::Bounds);
            }
        }
        if elem_min_size > 0 {
            let min_bytes = match count.checked_mul(elem_min_size) {
                Some(b) => b,
                None => {
                    self.pos = saved;
                    return Err(CdrError::Truncated);
                }
            };
            if min_bytes > self.remaining() {
                self.pos = saved;
                return Err(CdrError::Truncated);
            }
        }
        Ok(count)
    }

    /// Read `count` contiguous primitive elements into a `Vec<T>`.
    ///
    /// Empty counts (`0`) consume no alignment padding. Validates bounds and
    /// all bytes (including strict `bool`) before advancing `pos`.
    pub fn read_primitive_vec<T: CdrPrimitive>(&mut self, count: usize) -> Result<Vec<T>> {
        if count == 0 {
            return Ok(Vec::new());
        }
        let pad = self.align_pad(T::WIRE_SIZE);
        let body_bytes = count.checked_mul(T::WIRE_SIZE).ok_or(CdrError::Truncated)?;
        let need = pad.checked_add(body_bytes).ok_or(CdrError::Truncated)?;
        if need > self.remaining() {
            return Err(CdrError::Truncated);
        }
        let start = self.pos + pad;
        let mut out = Vec::with_capacity(count);
        for i in 0..count {
            let off = start + i * T::WIRE_SIZE;
            out.push(T::decode_exact(
                &self.data[off..off + T::WIRE_SIZE],
                self.order,
            )?);
        }
        self.pos = start + body_bytes;
        Ok(out)
    }

    /// Read a fixed-size `[T; N]` array of primitive elements without heap allocation.
    pub fn read_primitive_array<T: CdrPrimitive + Default, const N: usize>(
        &mut self,
    ) -> Result<[T; N]> {
        let mut out = [T::default(); N];
        if N == 0 {
            return Ok(out);
        }
        let pad = self.align_pad(T::WIRE_SIZE);
        let body_bytes = N.checked_mul(T::WIRE_SIZE).ok_or(CdrError::Truncated)?;
        let need = pad.checked_add(body_bytes).ok_or(CdrError::Truncated)?;
        if need > self.remaining() {
            return Err(CdrError::Truncated);
        }
        let start = self.pos + pad;
        for (i, slot) in out.iter_mut().enumerate() {
            let off = start + i * T::WIRE_SIZE;
            *slot = T::decode_exact(&self.data[off..off + T::WIRE_SIZE], self.order)?;
        }
        self.pos = start + body_bytes;
        Ok(out)
    }

    // ── Strings & Wstrings ────────────────────────────────────────────────────

    fn string_span(&mut self, bound: Option<usize>) -> Result<(usize, usize)> {
        let saved = self.pos;
        let count = match self.read_u32() {
            Ok(c) => c as usize,
            Err(e) => {
                self.pos = saved;
                return Err(e);
            }
        };
        if count == 0 {
            self.pos = saved;
            return Err(CdrError::InvalidData);
        }
        if count > self.remaining() {
            self.pos = saved;
            return Err(CdrError::Truncated);
        }
        let start = self.pos;
        let end = start + count;
        if self.data[end - 1] != 0 {
            self.pos = saved;
            return Err(CdrError::InvalidData);
        }
        let content_len = count - 1;
        if let Some(max) = bound {
            if content_len > max {
                self.pos = saved;
                return Err(CdrError::Bounds);
            }
        }
        if self.data[start..end - 1].contains(&0) {
            self.pos = saved;
            return Err(CdrError::InvalidData);
        }
        Ok((start, end))
    }

    /// Borrow a validated UTF-8 CDR string directly from the input slice (zero-copy).
    ///
    /// Rejects zero length, missing NUL, embedded NUL, over-bound length, and invalid UTF-8
    /// without advancing `pos`.
    pub fn read_str(&mut self, bound: Option<usize>) -> Result<&'a str> {
        let saved = self.pos;
        let (start, end) = self.string_span(bound)?;
        match core::str::from_utf8(&self.data[start..end - 1]) {
            Ok(s) => {
                self.pos = end;
                Ok(s)
            }
            Err(_) => {
                self.pos = saved;
                Err(CdrError::InvalidData)
            }
        }
    }

    /// Read an owned validated UTF-8 CDR `String`.
    pub fn read_string(&mut self, bound: Option<usize>) -> Result<String> {
        Ok(String::from(self.read_str(bound)?))
    }

    /// Skip a CDR string after validating its length, NUL termination, and bounds.
    pub fn skip_string(&mut self) -> Result<()> {
        let (_, end) = self.string_span(None)?;
        self.pos = end;
        Ok(())
    }

    fn wstring_span(&mut self, bound: Option<usize>) -> Result<(usize, usize)> {
        let saved = self.pos;
        let byte_count = match self.read_u32() {
            Ok(c) => c as usize,
            Err(e) => {
                self.pos = saved;
                return Err(e);
            }
        };
        if (byte_count & 1) != 0 {
            self.pos = saved;
            return Err(CdrError::InvalidData);
        }
        if byte_count > self.remaining() {
            self.pos = saved;
            return Err(CdrError::Truncated);
        }
        if let Some(max) = bound {
            if (byte_count / 2) > max {
                self.pos = saved;
                return Err(CdrError::Bounds);
            }
        }
        Ok((self.pos, self.pos + byte_count))
    }

    /// Read raw UTF-16 code units from a CDR `wstring` (preserves unpaired surrogates).
    ///
    /// `bound` is checked in UTF-16 code units.
    pub fn read_wstring_units(&mut self, bound: Option<usize>) -> Result<Vec<u16>> {
        let (start, end) = self.wstring_span(bound)?;
        let unit_count = (end - start) / 2;
        let mut out = Vec::with_capacity(unit_count);
        for i in 0..unit_count {
            let off = start + i * 2;
            let pair = [self.data[off], self.data[off + 1]];
            let unit = match self.order {
                ByteOrder::Little => u16::from_le_bytes(pair),
                ByteOrder::Big => u16::from_be_bytes(pair),
            };
            out.push(unit);
        }
        self.pos = end;
        Ok(out)
    }

    /// Read a CDR `wstring` decoded as a valid UTF-8 `String` (rejects unpaired surrogates).
    pub fn read_wstring(&mut self, bound: Option<usize>) -> Result<String> {
        let saved = self.pos;
        let units = self.read_wstring_units(bound)?;
        match String::from_utf16(&units) {
            Ok(s) => Ok(s),
            Err(_) => {
                self.pos = saved;
                Err(CdrError::InvalidData)
            }
        }
    }

    /// Skip a CDR `wstring` after validating its byte count and alignment.
    pub fn skip_wstring(&mut self) -> Result<()> {
        let (_, end) = self.wstring_span(None)?;
        self.pos = end;
        Ok(())
    }

    // ── DHEADER / EMHEADER / @optional framing ────────────────────────────────

    /// Read a 4-byte DHEADER and return the validated absolute end offset.
    pub fn read_dheader_end(&mut self) -> Result<usize> {
        let saved = self.pos;
        let size = match self.read_u32() {
            Ok(s) => s as usize,
            Err(e) => {
                self.pos = saved;
                return Err(e);
            }
        };
        if size > self.remaining() {
            self.pos = saved;
            return Err(CdrError::Truncated);
        }
        Ok(self.pos + size)
    }

    /// Bound reads inside `f` to a DHEADER frame, advancing `pos` to `frame_end` on exit.
    pub fn dheader_scope<T, F>(&mut self, f: F) -> Result<T>
    where
        F: FnOnce(&mut Self) -> Result<T>,
    {
        let frame_end = self.read_dheader_end()?;
        let parent_end = self.end;
        self.end = frame_end;
        let res = f(self);
        self.end = parent_end;
        self.pos = frame_end;
        res
    }

    /// Bound reads inside `f` to a DHEADER frame when `version == XcdrVersion::Xcdr2`.
    pub fn dheader_scope_if_xcdr2<T, F>(&mut self, f: F) -> Result<T>
    where
        F: FnOnce(&mut Self) -> Result<T>,
    {
        if self.version == XcdrVersion::Xcdr2 {
            self.dheader_scope(f)
        } else {
            f(self)
        }
    }

    /// Read a mutable struct or union: a DHEADER frame in XCDR2, a parameter list in
    /// XCDR1, which [`Self::read_member`] reads to its end.
    pub fn mutable_scope<T, F>(&mut self, f: F) -> Result<T>
    where
        F: FnOnce(&mut Self) -> Result<T>,
    {
        if self.version == XcdrVersion::Xcdr2 {
            self.dheader_scope(f)
        } else {
            f(self)
        }
    }

    /// Skip a mutable struct or union in either version.
    pub fn skip_mutable(&mut self) -> Result<()> {
        if self.version == XcdrVersion::Xcdr2 {
            return self.dheader_scope(|_| Ok(()));
        }
        while let Some(header) = self.read_member()? {
            self.pos = header.end;
        }
        Ok(())
    }

    /// XCDR1 (XTypes 1.3 §7.4.1.2): accepts short headers and padded lengths; skips
    /// PID_IGNORE, implementation-specific parameters and reserved IDs without
    /// FLAG_MUST_UNDERSTAND. `None` after PID_LIST_END.
    fn read_parameter(&mut self) -> Result<Option<EmHeader>> {
        let saved = self.pos;
        let res = (|| -> Result<Option<EmHeader>> {
            loop {
                self.align(4)?;
                let pid = self.read_u16()?;
                let mut size = u32::from(self.read_u16()?);
                let short_id = pid & 0x3FFF;
                if short_id == 0x3F02 {
                    return Ok(None);
                }
                let mut implementation = (pid & 0x8000) != 0;
                let mut must_understand = (pid & 0x4000) != 0;
                let mut member_id = u32::from(short_id);
                if short_id == 0x3F01 {
                    if size != 8 {
                        return Err(CdrError::InvalidData);
                    }
                    let word = self.read_u32()?;
                    size = self.read_u32()?;
                    implementation = (word & 0x8000_0000) != 0;
                    must_understand = (word & 0x4000_0000) != 0;
                    member_id = word & 0x0FFF_FFFF;
                } else if short_id > 0x3F00 {
                    if short_id != 0x3F03 && must_understand && !implementation {
                        return Err(CdrError::InvalidData);
                    }
                    implementation = true;
                }
                let size_usize = size as usize;
                if size_usize > self.remaining() {
                    return Err(CdrError::Truncated);
                }
                if implementation {
                    self.pos += size_usize;
                    continue;
                }
                return Ok(Some(EmHeader {
                    member_id,
                    must_understand,
                    lc: 4,
                    payload_bytes: size,
                    end: self.pos + size_usize,
                }));
            }
        })();
        if res.is_err() {
            self.pos = saved;
        }
        res
    }

    /// Read the next member header of the current mutable type.
    ///
    /// XCDR2 returns `Ok(None)` when the DHEADER frame ends cleanly (including 0..=3
    /// trailing alignment padding bytes); XCDR1 after PID_LIST_END. Leaves `pos`
    /// unchanged on error.
    pub fn read_member(&mut self) -> Result<Option<EmHeader>> {
        if self.version != XcdrVersion::Xcdr2 {
            return self.read_parameter();
        }
        if self.pos == self.end {
            return Ok(None);
        }
        let saved = self.pos;
        let pad = self.align_pad(4);
        if pad > self.remaining() {
            return Err(CdrError::Truncated);
        }
        self.pos += pad;
        if self.pos == self.end {
            return Ok(None);
        }

        let res = (|| -> Result<EmHeader> {
            let word = self.read_u32()?;
            let must_understand = (word >> 31) != 0;
            let lc = ((word >> 28) & 0x7) as u8;
            let member_id = word & 0x0FFF_FFFF;

            let payload: u32 = match lc {
                0..=3 => 1u32 << lc,
                4 => self.read_u32()?,
                5..=7 => {
                    if self.remaining() < 4 {
                        return Err(CdrError::Truncated);
                    }
                    let b = [
                        self.data[self.pos],
                        self.data[self.pos + 1],
                        self.data[self.pos + 2],
                        self.data[self.pos + 3],
                    ];
                    let nextint = match self.order {
                        ByteOrder::Little => u32::from_le_bytes(b),
                        ByteOrder::Big => u32::from_be_bytes(b),
                    };
                    let shift: u32 = match lc {
                        5 => 0,
                        6 => 2,
                        _ => 3,
                    };
                    let total = ((nextint as u64) << shift) + 4;
                    u32::try_from(total).map_err(|_| CdrError::InvalidData)?
                }
                _ => unreachable!(),
            };

            let payload_usize = payload as usize;
            if payload_usize > self.remaining() {
                return Err(CdrError::Truncated);
            }
            Ok(EmHeader {
                member_id,
                must_understand,
                lc,
                payload_bytes: payload,
                end: self.pos + payload_usize,
            })
        })();

        match res {
            Ok(hdr) => Ok(Some(hdr)),
            Err(e) => {
                self.pos = saved;
                Err(e)
            }
        }
    }

    /// Bound reads inside `f` to a single member and advance `pos` to `header.end` on
    /// exit; in XCDR1 the value aligns from its own origin.
    pub fn member_scope<T, F>(&mut self, header: EmHeader, f: F) -> Result<T>
    where
        F: FnOnce(&mut Self) -> Result<T>,
    {
        if header.end > self.end || self.pos > header.end {
            return Err(CdrError::InvalidData);
        }
        let parent_end = self.end;
        let parent_origin = self.origin;
        self.end = header.end;
        if self.version != XcdrVersion::Xcdr2 {
            self.origin = self.pos;
        }
        let res = f(self);
        self.end = parent_end;
        self.origin = parent_origin;
        self.pos = header.end;
        res
    }

    /// Skip an EMHEADER member (advancing directly to `header.end`).
    pub fn skip_member(&mut self, header: EmHeader) -> Result<()> {
        if header.end > self.end || self.pos > header.end {
            return Err(CdrError::InvalidData);
        }
        self.pos = header.end;
        Ok(())
    }

    /// Read an `@optional` member header (XCDR2 presence bool or XCDR1 short/extended PID).
    ///
    /// Calls `f` only when the member is present, bounded to its value frame on XCDR1
    /// with alignment origin reset to the start of the optional value.
    pub fn optional_scope<T, F>(&mut self, member_id: u32, f: F) -> Result<Option<T>>
    where
        F: FnOnce(&mut Self) -> Result<T>,
    {
        if self.version == XcdrVersion::Xcdr2 {
            let present = self.read_bool()?;
            return if present { Ok(Some(f(self)?)) } else { Ok(None) };
        }

        if member_id > 0x0FFF_FFFF {
            return Err(CdrError::InvalidData);
        }
        let saved = self.pos;
        let header_res = (|| -> Result<(usize, usize)> {
            self.align(4)?;
            let pid = self.read_u16()?;
            let mut size = self.read_u16()? as u32;
            if (pid & 0x8000) != 0 {
                return Err(CdrError::InvalidData);
            }
            let mut actual = (pid & 0x3FFF) as u32;
            if actual == 0x3F01 {
                if size != 8 {
                    return Err(CdrError::InvalidData);
                }
                let word = self.read_u32()?;
                if (word & 0x8000_0000) != 0 {
                    return Err(CdrError::InvalidData);
                }
                actual = word & 0x0FFF_FFFF;
                size = self.read_u32()?;
            } else if actual > 0x3F00 {
                return Err(CdrError::InvalidData);
            }
            if actual != member_id {
                return Err(CdrError::InvalidData);
            }
            let size_usize = size as usize;
            if size_usize > self.remaining() {
                return Err(CdrError::Truncated);
            }
            Ok((self.pos, self.pos + size_usize))
        })();

        let (value_start, value_end) = match header_res {
            Ok(bounds) => bounds,
            Err(e) => {
                self.pos = saved;
                return Err(e);
            }
        };

        if value_start == value_end {
            return Ok(None);
        }

        let parent_origin = self.origin;
        let parent_end = self.end;
        self.origin = value_start;
        self.end = value_end;
        let res = f(self);
        self.origin = parent_origin;
        self.end = parent_end;
        self.pos = value_end;
        res.map(Some)
    }
}
