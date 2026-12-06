//! Canonical RTPS/XTypes key-hash writer (PLAIN_CDR2 big-endian + streaming MD5).

use crate::constants::{ByteOrder, XcdrVersion};
use crate::error::{CdrError, Result};
use crate::md5::{md5_digest, Md5};
use crate::writer::{CdrOutput, CdrWriter};

/// Finalize a 16-byte RTPS key hash from canonical PLAIN_CDR2 big-endian key bytes.
///
/// When `serialized_key.len() <= 16` and `!force_md5`, returns the key bytes
/// right-padded with zeros to 16 bytes; otherwise returns the 16-byte MD5 digest.
pub fn compute_key_hash(serialized_key: &[u8], force_md5: bool) -> [u8; 16] {
    if force_md5 || serialized_key.len() > 16 {
        md5_digest(serialized_key)
    } else {
        let mut out = [0u8; 16];
        out[..serialized_key.len()].copy_from_slice(serialized_key);
        out
    }
}

/// Zero-allocation streaming [`CdrOutput`] that captures the first 16 bytes
/// inline and feeds every byte into RFC 1321 MD5.
#[derive(Clone, Debug)]
pub struct KeyHashOutput {
    head: [u8; 16],
    len: usize,
    md5: Md5,
}

impl Default for KeyHashOutput {
    #[inline]
    fn default() -> Self {
        Self::new()
    }
}

impl KeyHashOutput {
    #[inline]
    pub const fn new() -> Self {
        Self {
            head: [0u8; 16],
            len: 0,
            md5: Md5::new(),
        }
    }

    /// Finalize and return the 16-byte RTPS key hash.
    pub fn final_hash(self, force_md5: bool) -> [u8; 16] {
        if force_md5 || self.len > 16 {
            self.md5.finalize()
        } else {
            self.head
        }
    }
}

impl CdrOutput for KeyHashOutput {
    #[inline]
    fn len(&self) -> usize {
        self.len
    }

    #[inline]
    fn is_streaming(&self) -> bool {
        true
    }

    #[inline]
    fn check_space(&self, additional: usize) -> Result<()> {
        self.len.checked_add(additional).ok_or(CdrError::Overflow)?;
        Ok(())
    }

    #[inline]
    fn write_byte(&mut self, b: u8) -> Result<()> {
        let new_len = self.len.checked_add(1).ok_or(CdrError::Overflow)?;
        if self.len < 16 {
            self.head[self.len] = b;
        }
        self.md5.update(&[b]);
        self.len = new_len;
        Ok(())
    }

    #[inline]
    fn write_bytes(&mut self, bytes: &[u8]) -> Result<()> {
        let new_len = self
            .len
            .checked_add(bytes.len())
            .ok_or(CdrError::Overflow)?;
        if self.len < 16 {
            let take = (16 - self.len).min(bytes.len());
            self.head[self.len..self.len + take].copy_from_slice(&bytes[..take]);
        }
        self.md5.update(bytes);
        self.len = new_len;
        Ok(())
    }

    #[inline]
    fn write_zeros(&mut self, mut count: usize) -> Result<()> {
        let new_len = self.len.checked_add(count).ok_or(CdrError::Overflow)?;
        const ZEROS: [u8; 64] = [0u8; 64];
        while count > 0 {
            let chunk = count.min(ZEROS.len());
            self.md5.update(&ZEROS[..chunk]);
            count -= chunk;
        }
        // `head` is already zero-initialized.
        self.len = new_len;
        Ok(())
    }

    #[inline]
    fn patch_u32_bytes(&mut self, _offset: usize, _bytes: [u8; 4]) -> Result<()> {
        Err(CdrError::UnsupportedEncoding)
    }
}

/// Canonical RTPS key-hash writer (`CdrWriter<KeyHashOutput>` configured for XCDR2 big-endian).
pub type KeyHashWriter = CdrWriter<KeyHashOutput>;

impl KeyHashWriter {
    /// Construct a canonical PLAIN_CDR2 big-endian streaming key-hash writer.
    #[inline]
    pub const fn new_key_hash() -> Self {
        CdrWriter::with_output(KeyHashOutput::new(), XcdrVersion::Xcdr2, ByteOrder::Big)
    }

    /// Finalize and return the 16-byte RTPS key hash.
    #[inline]
    pub fn final_hash(self, force_md5: bool) -> [u8; 16] {
        self.into_output().final_hash(force_md5)
    }
}
