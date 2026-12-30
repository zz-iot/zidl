//! Pure-Rust, zero-dependency, `#![forbid(unsafe_code)]` OMG XCDR1/XCDR2
//! serialization runtime for `zidl -b rust` generated code.

#![forbid(unsafe_code)]
#![cfg_attr(not(feature = "std"), no_std)]

extern crate alloc;

pub mod constants;
pub mod error;
pub mod fixed;
pub mod key_hash;
mod md5;
pub mod reader;
pub mod writer;

pub use constants::{
    encapsulation_id, parse_encapsulation, payload_end, ByteOrder, Encapsulation, Extensibility, XcdrVersion,
    ENCAP_CDR1_BE, ENCAP_CDR1_LE, ENCAP_CDR2_BE, ENCAP_CDR2_LE, ENCAP_D_CDR2_BE, ENCAP_D_CDR2_LE,
    ENCAP_PL_CDR2_BE, ENCAP_PL_CDR2_LE, ENCAP_PL_CDR_BE, ENCAP_PL_CDR_LE,
};
pub use error::{trim_utf16, trim_utf8, CdrError, Result};
pub use fixed::{decode_fixed_mantissa, encode_fixed_mantissa_into, fixed_byte_count, Fixed};
pub use key_hash::{compute_key_hash, KeyHashOutput, KeyHashWriter};
/// IEEE 754 binary128 bits in most-significant-byte-first order.
#[repr(transparent)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Float128(pub [u8; 16]);

impl Float128 {
    pub const ZERO: Self = Self([0; 16]);

    pub const fn from_bits(bits: u128) -> Self {
        Self(bits.to_be_bytes())
    }

    pub const fn to_bits(self) -> u128 {
        u128::from_be_bytes(self.0)
    }
}

pub use reader::{CdrReader, EmHeader};
pub use writer::{CdrOutput, CdrPrimitive, CdrWriter, CountingOutput, FixedOutput, VecOutput};

/// Typed scalar/string field value extracted from CDR for DDS content filtering (CFT / QueryCondition).
#[derive(Clone, Debug, PartialEq)]
pub enum FilterFieldValue {
    Bool(bool),
    Int(i64),
    Uint(u64),
    Float32(f32),
    Float(f64),
    Float128(crate::Float128),
    String(alloc::string::String),
}

/// Runtime API compatibility level (independent of crate release version).
pub const API_LEVEL: u32 = 5;

/// Compile-time API compatibility check emitted by `zidl -b rust` generated modules:
///
/// ```
/// const _: () = zidl_cdr::require_api::<1>();
/// ```
///
/// Too-high or zero API levels fail compilation:
///
/// ```compile_fail
/// const _: () = zidl_cdr::require_api::<999>();
/// ```
///
/// ```compile_fail
/// const _: () = zidl_cdr::require_api::<0>();
/// ```
///
/// Borrow-checker lifetime guarantees on `CdrReader` and `FixedOutput`:
///
/// ```compile_fail
/// // Reader cannot outlive its backing buffer.
/// use zidl_cdr::{ByteOrder, CdrReader, XcdrVersion};
/// let reader = {
///     let buf = vec![0u8; 8];
///     CdrReader::new(&buf, XcdrVersion::Xcdr2, ByteOrder::Little)
/// };
/// let _ = reader.remaining();
/// ```
///
/// ```compile_fail
/// // Borrowed &str from CdrReader cannot outlive the backing buffer.
/// use zidl_cdr::{ByteOrder, CdrReader, XcdrVersion};
/// let s: &str = {
///     let buf = vec![4, 0, 0, 0, b'a', b'b', b'c', 0];
///     let mut r = CdrReader::new(&buf, XcdrVersion::Xcdr2, ByteOrder::Little);
///     r.read_str(None).unwrap()
/// };
/// let _ = s.len();
/// ```
///
/// ```compile_fail
/// // Two FixedOutput writers cannot borrow the same mutable buffer simultaneously.
/// use zidl_cdr::{ByteOrder, CdrWriter, XcdrVersion};
/// let mut buf = [0u8; 16];
/// let mut w1 = CdrWriter::new_fixed(&mut buf, XcdrVersion::Xcdr2, ByteOrder::Little);
/// let mut w2 = CdrWriter::new_fixed(&mut buf, XcdrVersion::Xcdr2, ByteOrder::Little);
/// w1.write_u32(1).unwrap();
/// w2.write_u32(2).unwrap();
/// ```
pub const fn require_api<const MIN_LEVEL: u32>() {
    assert!(
        MIN_LEVEL >= 1 && MIN_LEVEL <= API_LEVEL,
        "zidl_cdr runtime API_LEVEL does not satisfy required API level"
    );
}

/// Dynamic API compatibility check mirroring `require_api::<MIN_LEVEL>()`.
pub const fn check_api(min_level: u32) -> Result<()> {
    if min_level >= 1 && min_level <= API_LEVEL {
        Ok(())
    } else {
        Err(CdrError::UnsupportedEncoding)
    }
}
