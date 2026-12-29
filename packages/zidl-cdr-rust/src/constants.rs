//! CDR/XCDR version, byte-order, extensibility, and encapsulation constants.

use crate::error::{CdrError, Result};

/// CDR / XCDR encoding version.
#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum XcdrVersion {
    Xcdr1 = 1,
    Xcdr2 = 2,
}

impl XcdrVersion {
    /// Maximum primitive alignment cap in bytes (8 for XCDR1, 4 for XCDR2).
    #[inline]
    pub const fn align_cap(self) -> usize {
        match self {
            XcdrVersion::Xcdr1 => 8,
            XcdrVersion::Xcdr2 => 4,
        }
    }
}

/// Wire byte order (endianness).
#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum ByteOrder {
    Big = 0,
    Little = 1,
}

/// XTypes extensibility kind of a top-level or nested type.
#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum Extensibility {
    Final = 0,
    Appendable = 1,
    Mutable = 2,
}

/// Encapsulation representation identifiers (RTPS 2.3 / XTypes 1.3).
pub const ENCAP_CDR1_BE: u16 = 0x0000;
pub const ENCAP_CDR1_LE: u16 = 0x0001;
pub const ENCAP_PL_CDR_BE: u16 = 0x0002;
pub const ENCAP_PL_CDR_LE: u16 = 0x0003;
pub const ENCAP_CDR2_BE: u16 = 0x0006;
pub const ENCAP_CDR2_LE: u16 = 0x0007;
pub const ENCAP_D_CDR2_BE: u16 = 0x0008;
pub const ENCAP_D_CDR2_LE: u16 = 0x0009;
pub const ENCAP_PL_CDR2_BE: u16 = 0x000A;
pub const ENCAP_PL_CDR2_LE: u16 = 0x000B;

/// Decoded 4-byte CDR encapsulation header.
#[derive(Copy, Clone, Debug, PartialEq, Eq, Hash)]
pub struct Encapsulation {
    pub id: u16,
    pub version: XcdrVersion,
    pub order: ByteOrder,
    pub is_pl_cdr: bool,
    pub options: u16,
}

impl Encapsulation {
    /// Maximum alignment cap for this encapsulation's XCDR version.
    #[inline]
    pub const fn align_cap(self) -> usize {
        self.version.align_cap()
    }
}

/// Compute the 16-bit CDR encapsulation identifier for the given parameters.
pub const fn encapsulation_id(
    version: XcdrVersion,
    order: ByteOrder,
    extensibility: Extensibility,
    pl_cdr: bool,
) -> Result<u16> {
    let base: u16 = if pl_cdr {
        match version {
            XcdrVersion::Xcdr1 => 2,
            XcdrVersion::Xcdr2 => return Err(CdrError::UnsupportedEncoding),
        }
    } else {
        match version {
            // XCDR1 serializes a mutable type as a parameter list (XTypes 1.3 Table 35).
            XcdrVersion::Xcdr1 => match extensibility {
                Extensibility::Mutable => 2,
                Extensibility::Final | Extensibility::Appendable => 0,
            },
            XcdrVersion::Xcdr2 => match extensibility {
                Extensibility::Final => 6,
                Extensibility::Appendable => 8,
                Extensibility::Mutable => 10,
            },
        }
    };
    let le_bit: u16 = match order {
        ByteOrder::Big => 0,
        ByteOrder::Little => 1,
    };
    Ok(base + le_bit)
}

/// Where a sample's serialized data ends (XTypes 1.3 7.6.3.1.2): the low two
/// bits of the options' second byte count the padding after it. Only a
/// 4-aligned payload can carry padding; a writer that sets the bits without
/// padding leaves an unaligned payload, which is taken whole.
pub const fn payload_end(data: &[u8]) -> usize {
    let n = data.len();
    if n < 4 || n % 4 != 0 {
        return n;
    }
    let pad = (data[3] & 3) as usize;
    if n - 4 >= pad { n - pad } else { n }
}

/// Parse and validate a 4-byte CDR encapsulation header.
pub const fn parse_encapsulation(data: &[u8]) -> Result<Encapsulation> {
    if data.len() < 4 {
        return Err(CdrError::Truncated);
    }
    let id = ((data[0] as u16) << 8) | (data[1] as u16);
    let (version, is_pl_cdr) = match id {
        ENCAP_CDR1_BE | ENCAP_CDR1_LE => (XcdrVersion::Xcdr1, false),
        ENCAP_PL_CDR_BE | ENCAP_PL_CDR_LE => (XcdrVersion::Xcdr1, true),
        ENCAP_CDR2_BE
        | ENCAP_CDR2_LE
        | ENCAP_D_CDR2_BE
        | ENCAP_D_CDR2_LE
        | ENCAP_PL_CDR2_BE
        | ENCAP_PL_CDR2_LE => (XcdrVersion::Xcdr2, false),
        _ => return Err(CdrError::InvalidData),
    };
    let order = if id % 2 == 0 {
        ByteOrder::Big
    } else {
        ByteOrder::Little
    };
    let options = ((data[2] as u16) << 8) | (data[3] as u16);
    Ok(Encapsulation {
        id,
        version,
        order,
        is_pl_cdr,
        options,
    })
}
