//! XCDR1 / XCDR2 serialization writer supporting growable, fixed-buffer,
//! counting, and streaming output targets with zero unsafe code.

use alloc::vec::Vec;

use crate::constants::{encapsulation_id, ByteOrder, Extensibility, XcdrVersion};
use crate::error::{CdrError, Result};
use crate::fixed::{encode_fixed_mantissa_into, Fixed};

/// Sealed trait for output targets used by [`CdrWriter`].
pub trait CdrOutput {
    /// Total bytes written (or counted) so far.
    fn len(&self) -> usize;

    /// True if no bytes have been written yet.
    #[inline]
    fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// True when this output only counts bytes without storing them.
    #[inline]
    fn is_counting(&self) -> bool {
        false
    }

    /// True when this output is append-only/streaming and cannot patch earlier
    /// offsets (e.g. [`crate::KeyHashOutput`]).
    #[inline]
    fn is_streaming(&self) -> bool {
        false
    }

    /// Verify that `additional` more bytes can be written without mutating state.
    fn check_space(&self, additional: usize) -> Result<()>;

    /// Append a single byte.
    fn write_byte(&mut self, b: u8) -> Result<()>;

    /// Append a slice of bytes.
    fn write_bytes(&mut self, bytes: &[u8]) -> Result<()>;

    /// Append `count` zero bytes (used for alignment padding).
    fn write_zeros(&mut self, count: usize) -> Result<()>;

    /// Overwrite 4 bytes at `offset` (for DHEADER / EMHEADER / XCDR1 optional length).
    fn patch_u32_bytes(&mut self, offset: usize, bytes: [u8; 4]) -> Result<()>;
}

/// Growable `Vec<u8>` output target.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct VecOutput {
    buf: Vec<u8>,
}

impl VecOutput {
    #[inline]
    pub const fn new() -> Self {
        Self { buf: Vec::new() }
    }

    #[inline]
    pub fn with_capacity(capacity: usize) -> Self {
        Self {
            buf: Vec::with_capacity(capacity),
        }
    }

    #[inline]
    pub fn as_slice(&self) -> &[u8] {
        &self.buf
    }

    #[inline]
    pub fn into_vec(self) -> Vec<u8> {
        self.buf
    }
}

impl CdrOutput for VecOutput {
    #[inline]
    fn len(&self) -> usize {
        self.buf.len()
    }

    #[inline]
    fn check_space(&self, additional: usize) -> Result<()> {
        self.buf
            .len()
            .checked_add(additional)
            .ok_or(CdrError::Overflow)?;
        Ok(())
    }

    #[inline]
    fn write_byte(&mut self, b: u8) -> Result<()> {
        self.buf.push(b);
        Ok(())
    }

    #[inline]
    fn write_bytes(&mut self, bytes: &[u8]) -> Result<()> {
        self.buf.extend_from_slice(bytes);
        Ok(())
    }

    #[inline]
    fn write_zeros(&mut self, count: usize) -> Result<()> {
        if count > 0 {
            let new_len = self.buf.len().checked_add(count).ok_or(CdrError::Overflow)?;
            self.buf.resize(new_len, 0);
        }
        Ok(())
    }

    #[inline]
    fn patch_u32_bytes(&mut self, offset: usize, bytes: [u8; 4]) -> Result<()> {
        let end = offset.checked_add(4).ok_or(CdrError::InvalidData)?;
        if end > self.buf.len() {
            return Err(CdrError::InvalidData);
        }
        self.buf[offset..end].copy_from_slice(&bytes);
        Ok(())
    }
}

/// Fixed-capacity mutable slice output target (zero heap allocation).
///
/// Ideal for DDS write loans (`loan_raw` / `publish_loan_raw`) and stack buffers.
/// Empty slices (`&mut []`) are distinct from counting mode and simply have
/// capacity 0.
#[derive(Debug)]
pub struct FixedOutput<'a> {
    buf: &'a mut [u8],
    len: usize,
}

impl<'a> FixedOutput<'a> {
    #[inline]
    pub fn new(buf: &'a mut [u8]) -> Self {
        Self { buf, len: 0 }
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.buf.len()
    }

    #[inline]
    pub fn remaining(&self) -> usize {
        self.buf.len() - self.len
    }

    #[inline]
    pub fn written(&self) -> &[u8] {
        &self.buf[..self.len]
    }
}

impl CdrOutput for FixedOutput<'_> {
    #[inline]
    fn len(&self) -> usize {
        self.len
    }

    #[inline]
    fn check_space(&self, additional: usize) -> Result<()> {
        if additional > self.buf.len() - self.len {
            return Err(CdrError::Overflow);
        }
        Ok(())
    }

    #[inline]
    fn write_byte(&mut self, b: u8) -> Result<()> {
        if self.len >= self.buf.len() {
            return Err(CdrError::Overflow);
        }
        self.buf[self.len] = b;
        self.len += 1;
        Ok(())
    }

    #[inline]
    fn write_bytes(&mut self, bytes: &[u8]) -> Result<()> {
        self.check_space(bytes.len())?;
        let end = self.len + bytes.len();
        self.buf[self.len..end].copy_from_slice(bytes);
        self.len = end;
        Ok(())
    }

    #[inline]
    fn write_zeros(&mut self, count: usize) -> Result<()> {
        self.check_space(count)?;
        let end = self.len + count;
        self.buf[self.len..end].fill(0);
        self.len = end;
        Ok(())
    }

    #[inline]
    fn patch_u32_bytes(&mut self, offset: usize, bytes: [u8; 4]) -> Result<()> {
        let end = offset.checked_add(4).ok_or(CdrError::InvalidData)?;
        if end > self.len {
            return Err(CdrError::InvalidData);
        }
        self.buf[offset..end].copy_from_slice(&bytes);
        Ok(())
    }
}

/// Zero-allocation counting output target.
///
/// Tracks exact serialized byte length and alignment without writing bytes.
#[derive(Copy, Clone, Debug, Default, PartialEq, Eq)]
pub struct CountingOutput {
    len: usize,
}

impl CountingOutput {
    #[inline]
    pub const fn new() -> Self {
        Self { len: 0 }
    }
}

impl CdrOutput for CountingOutput {
    #[inline]
    fn len(&self) -> usize {
        self.len
    }

    #[inline]
    fn is_counting(&self) -> bool {
        true
    }

    #[inline]
    fn check_space(&self, additional: usize) -> Result<()> {
        self.len.checked_add(additional).ok_or(CdrError::Overflow)?;
        Ok(())
    }

    #[inline]
    fn write_byte(&mut self, _b: u8) -> Result<()> {
        self.len = self.len.checked_add(1).ok_or(CdrError::Overflow)?;
        Ok(())
    }

    #[inline]
    fn write_bytes(&mut self, bytes: &[u8]) -> Result<()> {
        self.len = self
            .len
            .checked_add(bytes.len())
            .ok_or(CdrError::Overflow)?;
        Ok(())
    }

    #[inline]
    fn write_zeros(&mut self, count: usize) -> Result<()> {
        self.len = self.len.checked_add(count).ok_or(CdrError::Overflow)?;
        Ok(())
    }

    #[inline]
    fn patch_u32_bytes(&mut self, offset: usize, _bytes: [u8; 4]) -> Result<()> {
        let end = offset.checked_add(4).ok_or(CdrError::InvalidData)?;
        if end > self.len {
            return Err(CdrError::InvalidData);
        }
        Ok(())
    }
}

/// Sealed trait for CDR primitive scalar types usable in bulk slice/array operations.
pub trait CdrPrimitive: Copy + Sized + private::Sealed {
    /// Wire size of a single element in bytes.
    const WIRE_SIZE: usize;

    /// Write a single value into `w` without re-checking alignment (caller aligned once).
    fn write_unaligned<O: CdrOutput>(self, w: &mut CdrWriter<O>) -> Result<()>;

    /// Read a single value from `bytes` (length == `WIRE_SIZE`) in `order`.
    fn decode_exact(bytes: &[u8], order: ByteOrder) -> Result<Self>;
}

mod private {
    pub trait Sealed {}
    impl Sealed for bool {}
    impl Sealed for u8 {}
    impl Sealed for i8 {}
    impl Sealed for u16 {}
    impl Sealed for i16 {}
    impl Sealed for u32 {}
    impl Sealed for i32 {}
    impl Sealed for u64 {}
    impl Sealed for i64 {}
    impl Sealed for f32 {}
    impl Sealed for f64 {}
    impl Sealed for crate::Float128 {}
}

impl CdrPrimitive for crate::Float128 {
    const WIRE_SIZE: usize = 16;

    #[inline]
    fn write_unaligned<O: CdrOutput>(self, w: &mut CdrWriter<O>) -> Result<()> {
        let mut bytes = self.0;
        if w.order == ByteOrder::Little {
            bytes.reverse();
        }
        w.output.write_bytes(&bytes)
    }

    #[inline]
    fn decode_exact(bytes: &[u8], order: ByteOrder) -> Result<Self> {
        let mut bits: [u8; 16] = bytes.try_into().map_err(|_| CdrError::Truncated)?;
        if order == ByteOrder::Little {
            bits.reverse();
        }
        Ok(Self(bits))
    }
}

impl CdrPrimitive for bool {
    const WIRE_SIZE: usize = 1;

    #[inline]
    fn write_unaligned<O: CdrOutput>(self, w: &mut CdrWriter<O>) -> Result<()> {
        w.output.write_byte(u8::from(self))
    }

    #[inline]
    fn decode_exact(bytes: &[u8], _order: ByteOrder) -> Result<Self> {
        match bytes[0] {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(CdrError::InvalidData),
        }
    }
}

impl CdrPrimitive for u8 {
    const WIRE_SIZE: usize = 1;

    #[inline]
    fn write_unaligned<O: CdrOutput>(self, w: &mut CdrWriter<O>) -> Result<()> {
        w.output.write_byte(self)
    }

    #[inline]
    fn decode_exact(bytes: &[u8], _order: ByteOrder) -> Result<Self> {
        Ok(bytes[0])
    }
}

impl CdrPrimitive for i8 {
    const WIRE_SIZE: usize = 1;

    #[inline]
    fn write_unaligned<O: CdrOutput>(self, w: &mut CdrWriter<O>) -> Result<()> {
        w.output.write_byte(self as u8)
    }

    #[inline]
    fn decode_exact(bytes: &[u8], _order: ByteOrder) -> Result<Self> {
        Ok(bytes[0] as i8)
    }
}

macro_rules! impl_cdr_primitive_multibyte {
    ($ty:ty, $size:expr) => {
        impl CdrPrimitive for $ty {
            const WIRE_SIZE: usize = $size;

            #[inline]
            fn write_unaligned<O: CdrOutput>(self, w: &mut CdrWriter<O>) -> Result<()> {
                let bytes = match w.order {
                    ByteOrder::Little => self.to_le_bytes(),
                    ByteOrder::Big => self.to_be_bytes(),
                };
                w.output.write_bytes(&bytes)
            }

            #[inline]
            fn decode_exact(bytes: &[u8], order: ByteOrder) -> Result<Self> {
                let mut arr = [0u8; $size];
                arr.copy_from_slice(&bytes[..$size]);
                Ok(match order {
                    ByteOrder::Little => <$ty>::from_le_bytes(arr),
                    ByteOrder::Big => <$ty>::from_be_bytes(arr),
                })
            }
        }
    };
}

impl_cdr_primitive_multibyte!(u16, 2);
impl_cdr_primitive_multibyte!(i16, 2);
impl_cdr_primitive_multibyte!(u32, 4);
impl_cdr_primitive_multibyte!(i32, 4);
impl_cdr_primitive_multibyte!(u64, 8);
impl_cdr_primitive_multibyte!(i64, 8);
impl_cdr_primitive_multibyte!(f32, 4);
impl_cdr_primitive_multibyte!(f64, 8);

/// Alignment-tracking XCDR1/XCDR2 serializer generic over its [`CdrOutput`].
#[derive(Clone, Debug)]
pub struct CdrWriter<O: CdrOutput = VecOutput> {
    pub(crate) output: O,
    version: XcdrVersion,
    order: ByteOrder,
    origin: usize,
}

impl CdrWriter<VecOutput> {
    /// Create a growable writer targeting XCDR2 little-endian by default.
    #[inline]
    pub const fn new(version: XcdrVersion, order: ByteOrder) -> Self {
        Self::with_output(VecOutput::new(), version, order)
    }

    /// Create a growable writer with pre-reserved capacity.
    #[inline]
    pub fn with_capacity(capacity: usize, version: XcdrVersion, order: ByteOrder) -> Self {
        Self::with_output(VecOutput::with_capacity(capacity), version, order)
    }

    /// Borrow the serialized bytes accumulated so far.
    #[inline]
    pub fn as_bytes(&self) -> &[u8] {
        self.output.as_slice()
    }

    /// Consume the writer and return the serialized byte buffer.
    #[inline]
    pub fn into_bytes(self) -> Vec<u8> {
        self.output.into_vec()
    }
}

impl<'a> CdrWriter<FixedOutput<'a>> {
    /// Create a fixed-buffer writer over `buf` (zero heap allocation).
    #[inline]
    pub fn new_fixed(buf: &'a mut [u8], version: XcdrVersion, order: ByteOrder) -> Self {
        Self::with_output(FixedOutput::new(buf), version, order)
    }

    /// Borrow the bytes written into the fixed buffer so far.
    #[inline]
    pub fn written(&self) -> &[u8] {
        self.output.written()
    }
}

impl CdrWriter<CountingOutput> {
    /// Create a zero-allocation counting writer.
    #[inline]
    pub const fn new_counting(version: XcdrVersion, order: ByteOrder) -> Self {
        Self::with_output(CountingOutput::new(), version, order)
    }
}

impl<O: CdrOutput> CdrWriter<O> {
    /// Create a writer over an explicit [`CdrOutput`] target.
    #[inline]
    pub const fn with_output(output: O, version: XcdrVersion, order: ByteOrder) -> Self {
        Self {
            output,
            version,
            order,
            origin: 0,
        }
    }

    /// Borrow the underlying output target.
    #[inline]
    pub const fn output(&self) -> &O {
        &self.output
    }

    /// Consume the writer and return the underlying output target.
    #[inline]
    pub fn into_output(self) -> O {
        self.output
    }

    #[inline]
    pub const fn version(&self) -> XcdrVersion {
        self.version
    }

    #[inline]
    pub const fn order(&self) -> ByteOrder {
        self.order
    }

    /// Total bytes written (including any encapsulation header).
    #[inline]
    pub fn len(&self) -> usize {
        self.output.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.output.is_empty()
    }

    /// Byte position relative to the current CDR alignment origin.
    #[inline]
    pub fn payload_pos(&self) -> usize {
        self.output.len() - self.origin
    }

    /// True if backed by a counting output.
    #[inline]
    pub fn is_counting(&self) -> bool {
        self.output.is_counting()
    }

    /// True if backed by a streaming output that cannot patch earlier offsets.
    #[inline]
    pub fn is_streaming(&self) -> bool {
        self.output.is_streaming()
    }

    /// Create a fresh [`CountingOutput`] writer sharing this writer's version and byte order
    /// (used to pre-size canonical key-collection DHEADERs on streaming writers).
    #[inline]
    pub const fn sub_counter(&self) -> CdrWriter<CountingOutput> {
        CdrWriter::new_counting(self.version, self.order)
    }

    #[inline]
    fn align_pad(&self, boundary: usize) -> usize {
        if boundary <= 1 {
            return 0;
        }
        let cap = self.version.align_cap();
        let eff = if boundary < cap { boundary } else { cap };
        let rem = (self.output.len() - self.origin) % eff;
        if rem == 0 {
            0
        } else {
            eff - rem
        }
    }

    /// Pad with zero bytes to `min(boundary, align_cap)` relative to `origin`.
    #[inline]
    pub fn align(&mut self, boundary: usize) -> Result<()> {
        let pad = self.align_pad(boundary);
        if pad > 0 {
            self.output.write_zeros(pad)?;
        }
        Ok(())
    }

    #[inline]
    fn encode_u32(&self, v: u32) -> [u8; 4] {
        match self.order {
            ByteOrder::Little => v.to_le_bytes(),
            ByteOrder::Big => v.to_be_bytes(),
        }
    }

    // ── Encapsulation ─────────────────────────────────────────────────────────

    /// Write the 4-byte encapsulation header and reset the alignment origin.
    pub fn write_encap_header(
        &mut self,
        extensibility: Extensibility,
        pl_cdr: bool,
        options: u16,
    ) -> Result<()> {
        let encap = encapsulation_id(self.version, self.order, extensibility, pl_cdr)?;
        let header = [
            (encap >> 8) as u8,
            encap as u8,
            (options >> 8) as u8,
            options as u8,
        ];
        self.output.write_bytes(&header)?;
        self.origin = self.output.len();
        Ok(())
    }

    /// Convenience wrapper writing a standard encapsulation header with zero options.
    #[inline]
    pub fn write_encap(&mut self, extensibility: Extensibility) -> Result<()> {
        self.write_encap_header(extensibility, false, 0)
    }

    /// Reject XCDR1; kept for code generated before API 4.
    #[inline]
    pub fn require_xcdr2_mutable(&self) -> Result<()> {
        if self.version != XcdrVersion::Xcdr2 {
            return Err(CdrError::UnsupportedEncoding);
        }
        Ok(())
    }

    // ── Primitives ────────────────────────────────────────────────────────────

    #[inline]
    pub fn write_bool(&mut self, value: bool) -> Result<()> {
        self.output.write_byte(u8::from(value))
    }

    #[inline]
    pub fn write_i8(&mut self, value: i8) -> Result<()> {
        self.output.write_byte(value as u8)
    }

    #[inline]
    pub fn write_u8(&mut self, value: u8) -> Result<()> {
        self.output.write_byte(value)
    }

    #[inline]
    pub fn write_char(&mut self, value: u8) -> Result<()> {
        self.output.write_byte(value)
    }

    #[inline]
    pub fn write_wchar(&mut self, value: u16) -> Result<()> {
        self.write_u16(value)
    }

    #[inline]
    fn write_scalar<const N: usize>(&mut self, bytes: [u8; N]) -> Result<()> {
        let pad = self.align_pad(N);
        let total = pad.checked_add(N).ok_or(CdrError::Overflow)?;
        self.output.check_space(total)?;
        if pad > 0 {
            self.output.write_zeros(pad)?;
        }
        self.output.write_bytes(&bytes)
    }

    #[inline]
    pub fn write_i16(&mut self, value: i16) -> Result<()> {
        let b = match self.order {
            ByteOrder::Little => value.to_le_bytes(),
            ByteOrder::Big => value.to_be_bytes(),
        };
        self.write_scalar(b)
    }

    #[inline]
    pub fn write_u16(&mut self, value: u16) -> Result<()> {
        let b = match self.order {
            ByteOrder::Little => value.to_le_bytes(),
            ByteOrder::Big => value.to_be_bytes(),
        };
        self.write_scalar(b)
    }

    #[inline]
    pub fn write_i32(&mut self, value: i32) -> Result<()> {
        let b = match self.order {
            ByteOrder::Little => value.to_le_bytes(),
            ByteOrder::Big => value.to_be_bytes(),
        };
        self.write_scalar(b)
    }

    #[inline]
    pub fn write_u32(&mut self, value: u32) -> Result<()> {
        self.write_scalar(self.encode_u32(value))
    }

    #[inline]
    pub fn write_i64(&mut self, value: i64) -> Result<()> {
        let b = match self.order {
            ByteOrder::Little => value.to_le_bytes(),
            ByteOrder::Big => value.to_be_bytes(),
        };
        self.write_scalar(b)
    }

    #[inline]
    pub fn write_u64(&mut self, value: u64) -> Result<()> {
        let b = match self.order {
            ByteOrder::Little => value.to_le_bytes(),
            ByteOrder::Big => value.to_be_bytes(),
        };
        self.write_scalar(b)
    }

    #[inline]
    pub fn write_f32(&mut self, value: f32) -> Result<()> {
        let b = match self.order {
            ByteOrder::Little => value.to_le_bytes(),
            ByteOrder::Big => value.to_be_bytes(),
        };
        self.write_scalar(b)
    }

    #[inline]
    pub fn write_f64(&mut self, value: f64) -> Result<()> {
        let b = match self.order {
            ByteOrder::Little => value.to_le_bytes(),
            ByteOrder::Big => value.to_be_bytes(),
        };
        self.write_scalar(b)
    }

    /// Write an IEEE binary128 value without changing its bits.
    pub fn write_f128(&mut self, value: crate::Float128) -> Result<()> {
        let mut bytes = value.0;
        if self.order == ByteOrder::Little {
            bytes.reverse();
        }
        self.write_scalar(bytes)
    }

    /// Write an exact `Fixed<D, S>` as packed BCD (alignment 1).
    pub fn write_fixed<const D: u8, const S: u8>(&mut self, value: Fixed<D, S>) -> Result<()> {
        let mut buf = [0u8; 16];
        let n = encode_fixed_mantissa_into(D, S, value.mantissa(), &mut buf)?;
        self.output.write_bytes(&buf[..n])
    }

    // ── Raw bytes & bulk primitives ───────────────────────────────────────────

    /// Write raw bytes directly (optionally enforcing an exact fixed length).
    pub fn write_raw_bytes(&mut self, data: &[u8], fixed_len: Option<usize>) -> Result<()> {
        if let Some(expected) = fixed_len {
            if data.len() != expected {
                return Err(CdrError::Bounds);
            }
        }
        self.output.write_bytes(data)
    }

    /// Write an octet sequence (`u32` count + raw bytes), optionally bounded.
    pub fn write_octet_sequence(&mut self, data: &[u8], bound: Option<usize>) -> Result<()> {
        if let Some(max) = bound {
            if data.len() > max {
                return Err(CdrError::Bounds);
            }
        }
        let len_u32 = u32::try_from(data.len()).map_err(|_| CdrError::Bounds)?;
        let pad = self.align_pad(4);
        let total = pad
            .checked_add(4)
            .and_then(|v| v.checked_add(data.len()))
            .ok_or(CdrError::Overflow)?;
        self.output.check_space(total)?;
        if pad > 0 {
            self.output.write_zeros(pad)?;
        }
        self.output.write_bytes(&self.encode_u32(len_u32))?;
        if !data.is_empty() {
            self.output.write_bytes(data)?;
        }
        Ok(())
    }

    /// Write a contiguous slice of primitive values without a length prefix.
    ///
    /// Empty slices emit no alignment padding.
    pub fn write_primitive_slice<T: CdrPrimitive>(&mut self, values: &[T]) -> Result<()> {
        if values.is_empty() {
            return Ok(());
        }
        let pad = self.align_pad(T::WIRE_SIZE);
        let body_bytes = values
            .len()
            .checked_mul(T::WIRE_SIZE)
            .ok_or(CdrError::Overflow)?;
        let total = pad.checked_add(body_bytes).ok_or(CdrError::Overflow)?;
        self.output.check_space(total)?;
        if pad > 0 {
            self.output.write_zeros(pad)?;
        }
        for &v in values {
            v.write_unaligned(self)?;
        }
        Ok(())
    }

    /// Write a `u32` collection length prefix, optionally validating against `bound`.
    pub fn write_count(&mut self, count: usize, bound: Option<usize>) -> Result<()> {
        if let Some(max) = bound {
            if count > max {
                return Err(CdrError::Bounds);
            }
        }
        let count_u32 = u32::try_from(count).map_err(|_| CdrError::Bounds)?;
        self.write_u32(count_u32)
    }

    // ── Strings & Wstrings ────────────────────────────────────────────────────

    /// Write a CDR UTF-8 string (`u32` length including NUL, bytes, trailing `0x00`).
    ///
    /// Rejects embedded NUL bytes and strings exceeding `bound` (in UTF-8 bytes).
    pub fn write_string(&mut self, value: &str, bound: Option<usize>) -> Result<()> {
        let bytes = value.as_bytes();
        if let Some(max) = bound {
            if bytes.len() > max {
                return Err(CdrError::Bounds);
            }
        }
        if bytes.contains(&0) {
            return Err(CdrError::InvalidData);
        }
        if bytes.len() >= u32::MAX as usize {
            return Err(CdrError::Bounds);
        }
        let wire_len = (bytes.len() + 1) as u32;
        let pad = self.align_pad(4);
        let total = pad
            .checked_add(4)
            .and_then(|v| v.checked_add(bytes.len()))
            .and_then(|v| v.checked_add(1))
            .ok_or(CdrError::Overflow)?;
        self.output.check_space(total)?;
        if pad > 0 {
            self.output.write_zeros(pad)?;
        }
        self.output.write_bytes(&self.encode_u32(wire_len))?;
        if !bytes.is_empty() {
            self.output.write_bytes(bytes)?;
        }
        self.output.write_byte(0)
    }

    /// Write raw UTF-16 code units as a CDR `wstring` (`u32` byte count, units, no NUL/BOM).
    ///
    /// `bound` is checked in UTF-16 code units.
    pub fn write_wstring_units(&mut self, units: &[u16], bound: Option<usize>) -> Result<()> {
        if let Some(max) = bound {
            if units.len() > max {
                return Err(CdrError::Bounds);
            }
        }
        if units.len() > (u32::MAX as usize) / 2 {
            return Err(CdrError::Bounds);
        }
        let byte_len = (units.len() * 2) as u32;
        let pad = self.align_pad(4);
        let total = pad
            .checked_add(4)
            .and_then(|v| v.checked_add(byte_len as usize))
            .ok_or(CdrError::Overflow)?;
        self.output.check_space(total)?;
        if pad > 0 {
            self.output.write_zeros(pad)?;
        }
        self.output.write_bytes(&self.encode_u32(byte_len))?;
        for &u in units {
            let b = match self.order {
                ByteOrder::Little => u.to_le_bytes(),
                ByteOrder::Big => u.to_be_bytes(),
            };
            self.output.write_bytes(&b)?;
        }
        Ok(())
    }

    /// Write a Rust `&str` as a CDR `wstring` (UTF-16 encoded in stream byte order, no NUL/BOM).
    ///
    /// `bound` is checked in UTF-16 code units.
    pub fn write_wstring(&mut self, value: &str, bound: Option<usize>) -> Result<()> {
        let unit_count = value.encode_utf16().count();
        if let Some(max) = bound {
            if unit_count > max {
                return Err(CdrError::Bounds);
            }
        }
        if unit_count > (u32::MAX as usize) / 2 {
            return Err(CdrError::Bounds);
        }
        let byte_len = (unit_count * 2) as u32;
        let pad = self.align_pad(4);
        let total = pad
            .checked_add(4)
            .and_then(|v| v.checked_add(byte_len as usize))
            .ok_or(CdrError::Overflow)?;
        self.output.check_space(total)?;
        if pad > 0 {
            self.output.write_zeros(pad)?;
        }
        self.output.write_bytes(&self.encode_u32(byte_len))?;
        for u in value.encode_utf16() {
            let b = match self.order {
                ByteOrder::Little => u.to_le_bytes(),
                ByteOrder::Big => u.to_be_bytes(),
            };
            self.output.write_bytes(&b)?;
        }
        Ok(())
    }

    // ── DHEADER / EMHEADER / @optional framing ────────────────────────────────

    /// Reserve a 4-byte XCDR2 DHEADER slot and return its byte offset.
    pub fn reserve_dheader(&mut self) -> Result<usize> {
        let pad = self.align_pad(4);
        let total = pad.checked_add(4).ok_or(CdrError::Overflow)?;
        self.output.check_space(total)?;
        if pad > 0 {
            self.output.write_zeros(pad)?;
        }
        let offset = self.output.len();
        self.output.write_bytes(&[0u8; 4])?;
        Ok(offset)
    }

    /// Patch a previously reserved DHEADER (or EMHEADER NEXTINT) at `offset`.
    pub fn patch_dheader(&mut self, offset: usize) -> Result<()> {
        let start = offset.checked_add(4).ok_or(CdrError::InvalidData)?;
        if start > self.output.len() {
            return Err(CdrError::InvalidData);
        }
        let size = self.output.len() - start;
        let size_u32 = u32::try_from(size).map_err(|_| CdrError::Overflow)?;
        self.output
            .patch_u32_bytes(offset, self.encode_u32(size_u32))
    }

    /// Write a DHEADER-framed body using reserve + patch.
    pub fn with_dheader<F>(&mut self, f: F) -> Result<()>
    where
        F: FnOnce(&mut Self) -> Result<()>,
    {
        let offset = self.reserve_dheader()?;
        f(self)?;
        self.patch_dheader(offset)
    }

    /// Write a DHEADER-framed body when `version == XcdrVersion::Xcdr2`; no-op framing on XCDR1.
    pub fn with_dheader_if_xcdr2<F>(&mut self, f: F) -> Result<()>
    where
        F: FnOnce(&mut Self) -> Result<()>,
    {
        if self.version == XcdrVersion::Xcdr2 {
            self.with_dheader(f)
        } else {
            f(self)
        }
    }

    /// Write a pre-counted DHEADER value (used with [`Self::sub_counter`] on streaming key-hash writers).
    pub fn write_counted_dheader(&mut self, counter: &CdrWriter<CountingOutput>) -> Result<()> {
        let size = u32::try_from(counter.len()).map_err(|_| CdrError::Overflow)?;
        self.write_u32(size)
    }

    /// Write a fixed-length XCDR2 EMHEADER (`lc` in `0..=3`: 1, 2, 4, or 8 bytes).
    pub fn write_emheader_fixed(
        &mut self,
        member_id: u32,
        must_understand: bool,
        lc: u8,
    ) -> Result<()> {
        self.require_xcdr2_mutable()?;
        if member_id > 0x0FFF_FFFF || lc > 3 {
            return Err(CdrError::InvalidData);
        }
        let word = ((u32::from(must_understand)) << 31) | ((lc as u32) << 28) | member_id;
        self.write_u32(word)
    }

    /// Write an LC4 XCDR2 EMHEADER + reserved 4-byte NEXTINT slot, returning NEXTINT offset.
    pub fn reserve_emheader(&mut self, member_id: u32, must_understand: bool) -> Result<usize> {
        self.require_xcdr2_mutable()?;
        if member_id > 0x0FFF_FFFF {
            return Err(CdrError::InvalidData);
        }
        let pad = self.align_pad(4);
        let total = pad.checked_add(8).ok_or(CdrError::Overflow)?;
        self.output.check_space(total)?;
        if pad > 0 {
            self.output.write_zeros(pad)?;
        }
        let word = ((u32::from(must_understand)) << 31) | (4u32 << 28) | member_id;
        self.output.write_bytes(&self.encode_u32(word))?;
        let nextint_offset = self.output.len();
        self.output.write_bytes(&[0u8; 4])?;
        Ok(nextint_offset)
    }

    /// Patch the NEXTINT of a previously reserved LC4 EMHEADER.
    #[inline]
    pub fn patch_emheader(&mut self, nextint_offset: usize) -> Result<()> {
        self.patch_dheader(nextint_offset)
    }

    /// Write a mutable struct or union (XTypes 1.3 §7.4.3.5.3, §7.4.1.2): a DHEADER
    /// frame in XCDR2; in XCDR1 a parameter list ended by PID_LIST_END carrying
    /// FLAG_MUST_UNDERSTAND.
    pub fn with_mutable<F>(&mut self, f: F) -> Result<()>
    where
        F: FnOnce(&mut Self) -> Result<()>,
    {
        if self.version == XcdrVersion::Xcdr2 {
            return self.with_dheader(f);
        }
        f(self)?;
        self.align(4)?;
        self.write_u16(0x7F02)?;
        self.write_u16(0)
    }

    /// Write one member of a mutable type: an EMHEADER in XCDR2 (`fixed_lc = Some(0..=3)`
    /// or `None` for LC4); in XCDR1 a parameter header, where `fixed_lc` doesn't apply.
    pub fn with_emheader<F>(
        &mut self,
        member_id: u32,
        must_understand: bool,
        fixed_lc: Option<u8>,
        f: F,
    ) -> Result<()>
    where
        F: FnOnce(&mut Self) -> Result<()>,
    {
        if self.version != XcdrVersion::Xcdr2 {
            return self.with_parameter(member_id, must_understand, f);
        }
        if let Some(lc) = fixed_lc {
            self.write_emheader_fixed(member_id, must_understand, lc)?;
            f(self)
        } else {
            let offset = self.reserve_emheader(member_id, must_understand)?;
            f(self)?;
            self.patch_emheader(offset)
        }
    }

    /// Write an `@optional` member for `@final`/`@appendable` structs.
    ///
    /// - XCDR2: writes a boolean presence flag; calls `f` only when `present` is true.
    /// - XCDR1: writes an extended parameter header (`0x7F01`, length 8, member_id/MU,
    ///   value length), resets the alignment origin for the value body, calls `f` only when
    ///   `present` is true, patches the value length, and restores the parent origin.
    pub fn with_optional<F>(
        &mut self,
        member_id: u32,
        must_understand: bool,
        present: bool,
        f: F,
    ) -> Result<()>
    where
        F: FnOnce(&mut Self) -> Result<()>,
    {
        if self.version == XcdrVersion::Xcdr2 {
            self.write_bool(present)?;
            if present {
                f(self)?;
            }
            return Ok(());
        }

        self.with_parameter(member_id, must_understand, |w| if present { f(w) } else { Ok(()) })
    }

    /// Write an XCDR1 extended parameter header with an exact length; the value
    /// aligns from its own origin.
    fn with_parameter<F>(&mut self, member_id: u32, must_understand: bool, f: F) -> Result<()>
    where
        F: FnOnce(&mut Self) -> Result<()>,
    {
        if member_id > 0x0FFF_FFFF {
            return Err(CdrError::InvalidData);
        }
        let pad = self.align_pad(4);
        let total = pad.checked_add(12).ok_or(CdrError::Overflow)?;
        self.output.check_space(total)?;
        if pad > 0 {
            self.output.write_zeros(pad)?;
        }
        let pid_bytes = match self.order {
            ByteOrder::Little => 0x7F01u16.to_le_bytes(),
            ByteOrder::Big => 0x7F01u16.to_be_bytes(),
        };
        let hdr_len_bytes = match self.order {
            ByteOrder::Little => 8u16.to_le_bytes(),
            ByteOrder::Big => 8u16.to_be_bytes(),
        };
        let ext_id = member_id | ((u32::from(must_understand)) << 30);
        self.output.write_bytes(&pid_bytes)?;
        self.output.write_bytes(&hdr_len_bytes)?;
        self.output.write_bytes(&self.encode_u32(ext_id))?;
        let length_offset = self.output.len();
        self.output.write_bytes(&[0u8; 4])?;

        let old_origin = self.origin;
        self.origin = self.output.len();
        let res = f(self);
        self.origin = old_origin;
        res?;
        self.patch_dheader(length_offset)
    }
}
