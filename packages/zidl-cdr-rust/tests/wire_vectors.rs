//! Independent wire-vector, negative-input, cursor-rollback, fixed-point,
//! and multi-output-mode parity tests for `zidl-cdr`.

extern crate alloc;

use alloc::format;
use alloc::string::String;
use alloc::vec;
use alloc::vec::Vec;

use zidl_cdr::{
    check_api, compute_key_hash, decode_fixed_mantissa, encode_fixed_mantissa_into,
    encapsulation_id, fixed_byte_count, parse_encapsulation, require_api, ByteOrder, CdrError,
    CdrOutput, CdrReader, CdrWriter, Extensibility, Fixed, KeyHashWriter, XcdrVersion, API_LEVEL,
    ENCAP_CDR1_BE, ENCAP_CDR1_LE, ENCAP_CDR2_BE, ENCAP_CDR2_LE, ENCAP_D_CDR2_BE, ENCAP_D_CDR2_LE,
    ENCAP_PL_CDR2_BE, ENCAP_PL_CDR2_LE, ENCAP_PL_CDR_BE, ENCAP_PL_CDR_LE,
};

fn hex_to_bytes(hex: &str) -> Vec<u8> {
    assert_eq!(hex.len() % 2, 0);
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
        .collect()
}

fn bytes_to_hex(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

fn wire_u32_le(words: &[u32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(words.len() * 4);
    for &w in words {
        out.extend_from_slice(&w.to_le_bytes());
    }
    out
}

#[test]
fn api_level_checks() {
    assert_eq!(API_LEVEL, 4);
    const _: () = require_api::<4>();
    const _: () = require_api::<3>();
    const _: () = require_api::<2>();
    const _: () = require_api::<1>();
    assert_eq!(check_api(1), Ok(()));
    assert_eq!(check_api(0), Err(CdrError::UnsupportedEncoding));
    assert_eq!(check_api(API_LEVEL + 1), Err(CdrError::UnsupportedEncoding));
}

#[test]
fn encapsulation_roundtrip_and_errors() {
    let cases = [
        (XcdrVersion::Xcdr1, ByteOrder::Big, Extensibility::Final, false, ENCAP_CDR1_BE),
        (XcdrVersion::Xcdr1, ByteOrder::Little, Extensibility::Final, false, ENCAP_CDR1_LE),
        (XcdrVersion::Xcdr1, ByteOrder::Big, Extensibility::Mutable, true, ENCAP_PL_CDR_BE),
        (XcdrVersion::Xcdr1, ByteOrder::Little, Extensibility::Mutable, true, ENCAP_PL_CDR_LE),
        (XcdrVersion::Xcdr2, ByteOrder::Big, Extensibility::Final, false, ENCAP_CDR2_BE),
        (XcdrVersion::Xcdr2, ByteOrder::Little, Extensibility::Final, false, ENCAP_CDR2_LE),
        (XcdrVersion::Xcdr2, ByteOrder::Big, Extensibility::Appendable, false, ENCAP_D_CDR2_BE),
        (XcdrVersion::Xcdr2, ByteOrder::Little, Extensibility::Appendable, false, ENCAP_D_CDR2_LE),
        (XcdrVersion::Xcdr2, ByteOrder::Big, Extensibility::Mutable, false, ENCAP_PL_CDR2_BE),
        (XcdrVersion::Xcdr2, ByteOrder::Little, Extensibility::Mutable, false, ENCAP_PL_CDR2_LE),
    ];

    for (ver, order, ext, pl, expected_id) in cases {
        assert_eq!(encapsulation_id(ver, order, ext, pl), Ok(expected_id));
        let raw = [(expected_id >> 8) as u8, expected_id as u8, 0x12, 0x34];
        let parsed = parse_encapsulation(&raw).unwrap();
        assert_eq!(parsed.id, expected_id);
        assert_eq!(parsed.version, ver);
        assert_eq!(parsed.order, order);
        assert_eq!(parsed.is_pl_cdr, pl);
        assert_eq!(parsed.options, 0x1234);
    }

    // XCDR1 serializes a mutable type as a parameter list.
    assert_eq!(
        encapsulation_id(XcdrVersion::Xcdr1, ByteOrder::Little, Extensibility::Mutable, false),
        Ok(ENCAP_PL_CDR_LE)
    );
    assert_eq!(
        encapsulation_id(XcdrVersion::Xcdr1, ByteOrder::Big, Extensibility::Mutable, false),
        Ok(ENCAP_PL_CDR_BE)
    );
    assert_eq!(
        encapsulation_id(XcdrVersion::Xcdr2, ByteOrder::Little, Extensibility::Mutable, true),
        Err(CdrError::UnsupportedEncoding)
    );

    for n in 0..4 {
        let short = vec![0u8; n];
        assert_eq!(parse_encapsulation(&short), Err(CdrError::Truncated));
    }
    for bad_id in [0x0004u16, 0x0005, 0x000C, 0xFFFF] {
        let raw = [(bad_id >> 8) as u8, bad_id as u8, 0, 0];
        assert_eq!(parse_encapsulation(&raw), Err(CdrError::InvalidData));
    }
}

#[test]
fn xcdr1_vs_xcdr2_alignment_and_origin_reset_across_all_outputs() {
    // u8 followed by u64:
    // - XCDR1 aligns u64 to 8 relative to payload start -> 7 zero pad bytes.
    // - XCDR2 aligns u64 to 4 relative to payload start -> 3 zero pad bytes.
    let configs = [
        (XcdrVersion::Xcdr1, ByteOrder::Little, hex_to_bytes("00010000ab000000000000000807060504030201")),
        (XcdrVersion::Xcdr1, ByteOrder::Big,    hex_to_bytes("00000000ab000000000000000102030405060708")),
        (XcdrVersion::Xcdr2, ByteOrder::Little, hex_to_bytes("00070000ab0000000807060504030201")),
        (XcdrVersion::Xcdr2, ByteOrder::Big,    hex_to_bytes("00060000ab0000000102030405060708")),
    ];

    fn write_sample<O: CdrOutput>(w: &mut CdrWriter<O>) -> zidl_cdr::Result<()> {
        w.write_encap(Extensibility::Final)?;
        w.write_u8(0xAB)?;
        w.write_u64(0x0102_0304_0506_0708)?;
        Ok(())
    }

    for (ver, order, expected) in configs {
        // 1. VecOutput
        let mut w_vec = CdrWriter::new(ver, order);
        write_sample(&mut w_vec).unwrap();
        assert_eq!(w_vec.as_bytes(), expected.as_slice());

        // 2. CountingOutput
        let mut w_cnt = CdrWriter::new_counting(ver, order);
        assert!(w_cnt.is_counting());
        write_sample(&mut w_cnt).unwrap();
        assert_eq!(w_cnt.len(), expected.len());

        // 3. FixedOutput (exact size)
        let mut buf = vec![0xFFu8; expected.len()];
        let mut w_fix = CdrWriter::new_fixed(&mut buf, ver, order);
        assert!(!w_fix.is_counting());
        write_sample(&mut w_fix).unwrap();
        assert_eq!(w_fix.written(), expected.as_slice());

        // 4. Decode and verify
        let mut r = CdrReader::from_bytes(&expected).unwrap();
        assert_eq!(r.version(), ver);
        assert_eq!(r.order(), order);
        assert_eq!(r.read_u8().unwrap(), 0xAB);
        assert_eq!(r.read_u64().unwrap(), 0x0102_0304_0506_0708);
        assert_eq!(r.remaining(), 0);
    }
}

#[test]
fn fixed_output_empty_slice_and_atomic_overflow() {
    // Empty slice is fixed capacity 0, never mistaken for counting mode.
    let mut empty: [u8; 0] = [];
    let mut w_empty = CdrWriter::new_fixed(&mut empty, XcdrVersion::Xcdr2, ByteOrder::Little);
    assert!(!w_empty.is_counting());
    assert_eq!(w_empty.len(), 0);
    assert_eq!(w_empty.write_u8(1), Err(CdrError::Overflow));
    assert_eq!(w_empty.len(), 0);

    // Atomic overflow: u8 at offset 0 followed by u32 needs 3 pad + 4 data = 7 bytes.
    // A 7-byte buffer has only 6 bytes left after u8 -> must fail without advancing len.
    let mut buf = [0xAAu8; 7];
    let mut w = CdrWriter::new_fixed(&mut buf, XcdrVersion::Xcdr2, ByteOrder::Little);
    w.write_u8(0x42).unwrap();
    assert_eq!(w.len(), 1);
    assert_eq!(w.write_u32(0x11223344), Err(CdrError::Overflow));
    assert_eq!(w.len(), 1);
    assert_eq!(buf[1..], [0xAA; 6]);
}

#[test]
fn all_primitives_roundtrip_and_negative_inputs() {
    for ver in [XcdrVersion::Xcdr1, XcdrVersion::Xcdr2] {
        for order in [ByteOrder::Little, ByteOrder::Big] {
            let mut w = CdrWriter::new(ver, order);
            w.write_encap(Extensibility::Final).unwrap();
            w.write_bool(true).unwrap();
            w.write_bool(false).unwrap();
            w.write_i8(i8::MIN).unwrap();
            w.write_u8(u8::MAX).unwrap();
            w.write_char(b'Z').unwrap();
            w.write_wchar(0x03A9).unwrap();
            w.write_i16(i16::MIN).unwrap();
            w.write_u16(u16::MAX).unwrap();
            w.write_i32(i32::MIN).unwrap();
            w.write_u32(u32::MAX).unwrap();
            w.write_i64(i64::MIN).unwrap();
            w.write_u64(u64::MAX).unwrap();
            w.write_f32(1.5).unwrap();
            w.write_f64(-3.25).unwrap();

            let raw = w.into_bytes();
            let mut r = CdrReader::from_bytes(&raw).unwrap();
            assert_eq!(r.read_bool().unwrap(), true);
            assert_eq!(r.read_bool().unwrap(), false);
            assert_eq!(r.read_i8().unwrap(), i8::MIN);
            assert_eq!(r.read_u8().unwrap(), u8::MAX);
            assert_eq!(r.read_char().unwrap(), b'Z');
            assert_eq!(r.read_wchar().unwrap(), 0x03A9);
            assert_eq!(r.read_i16().unwrap(), i16::MIN);
            assert_eq!(r.read_u16().unwrap(), u16::MAX);
            assert_eq!(r.read_i32().unwrap(), i32::MIN);
            assert_eq!(r.read_u32().unwrap(), u32::MAX);
            assert_eq!(r.read_i64().unwrap(), i64::MIN);
            assert_eq!(r.read_u64().unwrap(), u64::MAX);
            assert_eq!(r.read_f32().unwrap(), 1.5);
            assert_eq!(r.read_f64().unwrap(), -3.25);
            assert_eq!(r.remaining(), 0);
        }
    }

    // Strict bool validation: only 0x00 and 0x01 allowed; pos unchanged on error.
    for bad in [2u8, 127, 255] {
        let raw = [bad];
        let mut r = CdrReader::new(&raw, XcdrVersion::Xcdr2, ByteOrder::Little);
        assert_eq!(r.read_bool(), Err(CdrError::InvalidData));
        assert_eq!(r.pos(), 0);
    }

    // Truncation at every byte boundary for u64 leaves pos unchanged.
    for n in 0..8 {
        let raw = vec![0u8; n];
        let mut r = CdrReader::new(&raw, XcdrVersion::Xcdr2, ByteOrder::Little);
        assert_eq!(r.read_u64(), Err(CdrError::Truncated));
        assert_eq!(r.pos(), 0);
    }
}

#[test]
fn bulk_primitives_arrays_and_count_validation() {
    for order in [ByteOrder::Little, ByteOrder::Big] {
        let mut w = CdrWriter::new(XcdrVersion::Xcdr2, order);
        w.write_encap(Extensibility::Final).unwrap();
        w.write_u8(1).unwrap();
        // Empty slice must not insert alignment padding.
        w.write_primitive_slice::<i32>(&[]).unwrap();
        assert_eq!(w.payload_pos(), 1);
        w.write_primitive_slice(&[10i32, -20, 30]).unwrap();
        w.write_primitive_slice(&[true, false, true]).unwrap();
        w.write_octet_sequence(b"hello", Some(8)).unwrap();
        assert_eq!(w.write_octet_sequence(b"too long", Some(4)), Err(CdrError::Bounds));

        let raw = w.into_bytes();
        let mut r = CdrReader::from_bytes(&raw).unwrap();
        assert_eq!(r.read_u8().unwrap(), 1);
        assert_eq!(r.read_primitive_vec::<i32>(0).unwrap(), Vec::<i32>::new());
        assert_eq!(r.pos(), 5);
        assert_eq!(r.read_primitive_array::<i32, 3>().unwrap(), [10, -20, 30]);
        assert_eq!(r.read_primitive_vec::<bool>(3).unwrap(), vec![true, false, true]);
        assert_eq!(r.read_octet_slice(Some(8)).unwrap(), b"hello");
        assert_eq!(r.remaining(), 0);
    }

    // Invalid bool inside bulk array leaves pos unchanged.
    let bad_bools = [1u8, 0, 2];
    let mut r = CdrReader::new(&bad_bools, XcdrVersion::Xcdr2, ByteOrder::Little);
    assert_eq!(r.read_primitive_vec::<bool>(3), Err(CdrError::InvalidData));
    assert_eq!(r.pos(), 0);

    // read_count rejects over-bound and >remaining without advancing pos.
    let huge_count = 1_000_000u32.to_le_bytes();
    let mut r_bound = CdrReader::new(&huge_count, XcdrVersion::Xcdr2, ByteOrder::Little);
    assert_eq!(r_bound.read_count(Some(10), 1), Err(CdrError::Bounds));
    assert_eq!(r_bound.pos(), 0);
    assert_eq!(r_bound.read_count(None, 4), Err(CdrError::Truncated));
    assert_eq!(r_bound.pos(), 0);
}

#[test]
fn strings_and_wstrings_validation_and_zero_copy() {
    for order in [ByteOrder::Little, ByteOrder::Big] {
        let mut w = CdrWriter::new(XcdrVersion::Xcdr2, order);
        w.write_encap(Extensibility::Final).unwrap();
        w.write_string("hello 🌍", Some(16)).unwrap();
        w.write_string("", Some(0)).unwrap();
        w.write_wstring("Ω😀", Some(4)).unwrap();
        // Unpaired surrogate preserved via raw UTF-16 code units.
        w.write_wstring_units(&[0x0041, 0xD800, 0x0042], Some(4)).unwrap();

        assert_eq!(w.write_string("abcde", Some(4)), Err(CdrError::Bounds));
        assert_eq!(w.write_string("a\0b", None), Err(CdrError::InvalidData));
        assert_eq!(w.write_wstring("abc", Some(2)), Err(CdrError::Bounds));

        let raw = w.into_bytes();
        let mut r = CdrReader::from_bytes(&raw).unwrap();
        assert_eq!(r.read_str(Some(16)).unwrap(), "hello 🌍");
        assert_eq!(r.read_string(Some(0)).unwrap(), "");
        assert_eq!(r.read_wstring(Some(4)).unwrap(), "Ω😀");
        // Reading unpaired surrogate as String fails and rolls back pos.
        let before = r.pos();
        assert_eq!(r.read_wstring(Some(4)), Err(CdrError::InvalidData));
        assert_eq!(r.pos(), before);
        // Reading as raw UTF-16 units succeeds losslessly.
        assert_eq!(
            r.read_wstring_units(Some(4)).unwrap(),
            vec![0x0041, 0xD800, 0x0042]
        );
        assert_eq!(r.remaining(), 0);
    }

    // Negative string wire cases: all must roll back pos to 0.
    let bad_strings: &[(&[u8], Option<usize>, CdrError)] = &[
        // Zero length
        (&[0, 0, 0, 0], None, CdrError::InvalidData),
        // Truncated
        (&[5, 0, 0, 0, b'a', b'b'], None, CdrError::Truncated),
        // Missing NUL terminator
        (&[3, 0, 0, 0, b'a', b'b', b'c'], None, CdrError::InvalidData),
        // Embedded NUL byte
        (&[4, 0, 0, 0, b'a', 0, b'b', 0], None, CdrError::InvalidData),
        // Exceeds bound
        (&[5, 0, 0, 0, b'a', b'b', b'c', b'd', 0], Some(3), CdrError::Bounds),
        // Invalid UTF-8
        (&[3, 0, 0, 0, 0xFF, 0xFE, 0], None, CdrError::InvalidData),
    ];
    for &(raw, bound, expected) in bad_strings {
        let mut r = CdrReader::new(raw, XcdrVersion::Xcdr2, ByteOrder::Little);
        assert_eq!(r.read_str(bound), Err(expected));
        assert_eq!(r.pos(), 0);
    }

    // Odd wstring byte count rejected without moving pos.
    let odd_ws = [3u8, 0, 0, 0, 1, 2, 3];
    let mut r = CdrReader::new(&odd_ws, XcdrVersion::Xcdr2, ByteOrder::Little);
    assert_eq!(r.read_wstring_units(None), Err(CdrError::InvalidData));
    assert_eq!(r.pos(), 0);
}

#[test]
fn dheader_emheader_and_unknown_member_skipping() {
    // Appendable XCDR2 struct with DHEADER and trailing future field skipped by older reader.
    let mut w = CdrWriter::new(XcdrVersion::Xcdr2, ByteOrder::Little);
    w.write_encap(Extensibility::Appendable).unwrap();
    w.with_dheader_if_xcdr2(|w| {
        w.write_u32(42)?;
        w.write_string("extra-future-field", None)?;
        Ok(())
    })
    .unwrap();
    w.write_u16(0xBEEF).unwrap();
    let raw = w.into_bytes();

    let mut r = CdrReader::from_bytes(&raw).unwrap();
    let first = r.dheader_scope_if_xcdr2(|r| r.read_u32()).unwrap();
    assert_eq!(first, 42);
    // Reader landed cleanly past the skipped future field at the following u16.
    assert_eq!(r.read_u16().unwrap(), 0xBEEF);
    assert_eq!(r.remaining(), 0);

    // Mutable XCDR2 struct covering LC0..LC4 + unknown member skipping.
    let mut mw = CdrWriter::new(XcdrVersion::Xcdr2, ByteOrder::Little);
    mw.write_encap(Extensibility::Mutable).unwrap();
    mw.with_dheader(|w| {
        w.with_emheader(1, false, Some(0), |w| w.write_u8(0x7F))?;
        w.with_emheader(2, true, Some(1), |w| w.write_u16(0x1234))?;
        w.with_emheader(3, false, Some(2), |w| w.write_u32(0xDEAD_BEEF))?;
        w.with_emheader(4, false, Some(3), |w| w.write_u64(0x0123_4567_89AB_CDEF))?;
        w.with_emheader(99, false, None, |w| w.write_string("unknown-lc4", None))?;
        w.with_emheader(5, false, None, |w| w.write_string("known", None))?;
        Ok(())
    })
    .unwrap();
    let mraw = mw.into_bytes();

    let mut mr = CdrReader::from_bytes(&mraw).unwrap();
    let mut got_1 = 0u8;
    let mut got_2 = 0u16;
    let mut got_3 = 0u32;
    let mut got_4 = 0u64;
    let mut got_5 = String::new();
    mr.dheader_scope(|r| {
        while let Some(hdr) = r.read_member()? {
            match hdr.member_id {
                1 => {
                    assert!(!hdr.must_understand && hdr.lc == 0 && hdr.payload_bytes == 1);
                    got_1 = r.member_scope(hdr, |r| r.read_u8())?;
                }
                2 => {
                    assert!(hdr.must_understand && hdr.lc == 1 && hdr.payload_bytes == 2);
                    got_2 = r.member_scope(hdr, |r| r.read_u16())?;
                }
                3 => {
                    assert!(!hdr.must_understand && hdr.lc == 2 && hdr.payload_bytes == 4);
                    got_3 = r.member_scope(hdr, |r| r.read_u32())?;
                }
                4 => {
                    assert!(!hdr.must_understand && hdr.lc == 3 && hdr.payload_bytes == 8);
                    got_4 = r.member_scope(hdr, |r| r.read_u64())?;
                }
                5 => {
                    assert!(!hdr.must_understand && hdr.lc == 4);
                    got_5 = r.member_scope(hdr, |r| r.read_string(None))?;
                }
                99 => r.skip_member(hdr)?,
                other => panic!("unexpected member id {other}"),
            }
        }
        Ok(())
    })
    .unwrap();
    assert_eq!((got_1, got_2, got_3, got_4), (0x7F, 0x1234, 0xDEAD_BEEF, 0x0123_4567_89AB_CDEF));
    assert_eq!(got_5, "known");
    assert_eq!(mr.remaining(), 0);

    // Independent hand-crafted wire vectors for EMHEADER LC5, LC6, LC7 (NEXTINT peeked, not consumed).
    // LC5 (shift 0): member_id=10, NEXTINT=3 bytes -> payload = 4 + 3 = 7 bytes.
    let mut lc_wire = Vec::new();
    lc_wire.extend_from_slice(&wire_u32_le(&[(5 << 28) | 10, 3]));
    lc_wire.extend_from_slice(&[b'a', b'b', 0, 0]); // 3 payload bytes + 1 align pad before next EMHEADER
    // LC6 (shift 2): member_id=11, NEXTINT=2 u32s -> payload = 4 + 8 = 12 bytes.
    lc_wire.extend_from_slice(&wire_u32_le(&[(6 << 28) | 11, 2, 100, 200]));
    // LC7 (shift 3): member_id=12, NEXTINT=1 u64 -> payload = 4 + 8 = 12 bytes.
    lc_wire.extend_from_slice(&wire_u32_le(&[(7 << 28) | 12, 1, 0x1111_2222, 0x3333_4444]));

    let mut lcr = CdrReader::new(&lc_wire, XcdrVersion::Xcdr2, ByteOrder::Little);
    let h5 = lcr.read_member().unwrap().unwrap();
    assert_eq!((h5.member_id, h5.lc, h5.payload_bytes), (10, 5, 7));
    assert_eq!(lcr.member_scope(h5, |r| r.read_string(None)).unwrap(), "ab");

    let h6 = lcr.read_member().unwrap().unwrap();
    assert_eq!((h6.member_id, h6.lc, h6.payload_bytes), (11, 6, 12));
    let seq6 = lcr
        .member_scope(h6, |r| {
            let n = r.read_count(None, 4)?;
            r.read_primitive_vec::<u32>(n)
        })
        .unwrap();
    assert_eq!(seq6, vec![100, 200]);

    let h7 = lcr.read_member().unwrap().unwrap();
    assert_eq!((h7.member_id, h7.lc, h7.payload_bytes), (12, 7, 12));
    let seq7 = lcr
        .member_scope(h7, |r| {
            let n = r.read_count(None, 8)?;
            r.read_primitive_vec::<u64>(n)
        })
        .unwrap();
    assert_eq!(seq7, vec![0x3333_4444_1111_2222u64]);
    assert_eq!(lcr.read_member().unwrap(), None);

    // LC7 NEXTINT overflow rejected without advancing pos.
    let overflow_lc7 = wire_u32_le(&[(7 << 28) | 1, 0x2000_0000]);
    let mut r_ov = CdrReader::new(&overflow_lc7, XcdrVersion::Xcdr2, ByteOrder::Little);
    assert_eq!(r_ov.read_member(), Err(CdrError::InvalidData));
    assert_eq!(r_ov.pos(), 0);

    // The raw EMHEADER helpers and require_xcdr2_mutable stay XCDR2-only.
    let mut w1 = CdrWriter::new(XcdrVersion::Xcdr1, ByteOrder::Little);
    assert_eq!(w1.reserve_emheader(1, false), Err(CdrError::UnsupportedEncoding));
    let r1 = CdrReader::new(&[0; 8], XcdrVersion::Xcdr1, ByteOrder::Little);
    assert_eq!(r1.require_xcdr2_mutable(), Err(CdrError::UnsupportedEncoding));
}

#[test]
fn xcdr1_parameter_lists() {
    // Writers: an extended header with an exact length, a new alignment origin
    // for the value, and PID_LIST_END with FLAG_MUST_UNDERSTAND.
    for order in [ByteOrder::Little, ByteOrder::Big] {
        let u16b = |v: u16| match order { ByteOrder::Little => v.to_le_bytes(), ByteOrder::Big => v.to_be_bytes() };
        let u32b = |v: u32| match order { ByteOrder::Little => v.to_le_bytes(), ByteOrder::Big => v.to_be_bytes() };
        let u64b = |v: u64| match order { ByteOrder::Little => v.to_le_bytes(), ByteOrder::Big => v.to_be_bytes() };
        let mut expected = vec![7u8, 0, 0, 0];
        for (id, len) in [(0x4000_0003u32, 1u32)] {
            expected.extend_from_slice(&u16b(0x7F01));
            expected.extend_from_slice(&u16b(8));
            expected.extend_from_slice(&u32b(id));
            expected.extend_from_slice(&u32b(len));
        }
        expected.extend_from_slice(&[9, 0, 0, 0]);
        expected.extend_from_slice(&u16b(0x7F01));
        expected.extend_from_slice(&u16b(8));
        expected.extend_from_slice(&u32b(4));
        expected.extend_from_slice(&u32b(8));
        expected.extend_from_slice(&u64b(5));
        expected.extend_from_slice(&u16b(0x7F02));
        expected.extend_from_slice(&u16b(0));

        let mut w = CdrWriter::new(XcdrVersion::Xcdr1, order);
        w.write_u8(7).unwrap();
        w.with_mutable(|w| {
            w.with_emheader(3, true, Some(0), |w| w.write_u8(9))?;
            w.with_emheader(4, false, None, |w| w.write_u64(5))
        })
        .unwrap();
        assert_eq!(w.as_bytes(), &expected[..]);

        let mut r = CdrReader::with_bounds(&expected, XcdrVersion::Xcdr1, order, 1, 0, expected.len()).unwrap();
        r.mutable_scope(|r| {
            let hdr = r.read_member()?.unwrap();
            assert_eq!((hdr.member_id, hdr.must_understand, hdr.lc, hdr.payload_bytes), (3, true, 4, 1));
            r.member_scope(hdr, |r| {
                assert_eq!(r.read_u8()?, 9);
                Ok(())
            })?;
            assert_eq!(r.pos(), 17);
            let hdr = r.read_member()?.unwrap();
            r.member_scope(hdr, |r| {
                assert_eq!(r.read_u64()?, 5);
                Ok(())
            })?;
            assert_eq!(r.read_member()?, None);
            Ok(())
        })
        .unwrap();
        assert_eq!(r.remaining(), 0);
        let mut r = CdrReader::with_bounds(&expected, XcdrVersion::Xcdr1, order, 1, 0, expected.len()).unwrap();
        r.skip_mutable().unwrap();
        assert_eq!(r.remaining(), 0);
    }

    // Readers: implementation-specific parameters, PID_IGNORE (even with
    // FLAG_MUST_UNDERSTAND) and reserved IDs without it are skipped; a short
    // header names a member; PID_LIST_END needs no flag.
    let mut lenient = Vec::new();
    for half in [0x8005u16, 4] {
        lenient.extend_from_slice(&half.to_le_bytes());
    }
    lenient.extend_from_slice(&0xDDCC_BBAAu32.to_le_bytes());
    for half in [0x7F01u16, 8] {
        lenient.extend_from_slice(&half.to_le_bytes());
    }
    for word in [0x8000_0007u32, 2] {
        lenient.extend_from_slice(&word.to_le_bytes());
    }
    lenient.extend_from_slice(&[0xEE, 0xFF, 0, 0]);
    for half in [0x7F03u16, 0, 0x3F04, 0, 0x0005, 2] {
        lenient.extend_from_slice(&half.to_le_bytes());
    }
    lenient.extend_from_slice(&[0x11, 0x22, 0, 0]);
    for half in [0x3F02u16, 0] {
        lenient.extend_from_slice(&half.to_le_bytes());
    }
    let mut r = CdrReader::new(&lenient, XcdrVersion::Xcdr1, ByteOrder::Little);
    let hdr = r.read_member().unwrap().unwrap();
    assert_eq!((hdr.member_id, hdr.must_understand, hdr.payload_bytes, hdr.end), (5, false, 2, 38));
    r.skip(4).unwrap();
    assert_eq!(r.read_member().unwrap(), None);
    assert_eq!(r.remaining(), 0);

    let halves = |hs: &[u16]| hs.iter().flat_map(|h| h.to_le_bytes()).collect::<Vec<u8>>();
    let mut bad_extended = halves(&[0x7F01, 4]);
    bad_extended.extend_from_slice(&[0; 4]);
    let mut overlong = halves(&[0x0005, 8]);
    overlong.push(0);
    for (bad, err) in [
        (bad_extended, CdrError::InvalidData),
        (halves(&[0x7F04, 0]), CdrError::InvalidData),
        (overlong, CdrError::Truncated),
        (halves(&[0x0005, 0]), CdrError::Truncated),
    ] {
        let mut r = CdrReader::new(&bad, XcdrVersion::Xcdr1, ByteOrder::Little);
        let res = (|| {
            while r.read_member()?.is_some() {}
            Ok(())
        })();
        assert_eq!(res, Err(err));
        if err == CdrError::InvalidData {
            assert_eq!(r.pos(), 0);
        }
    }
    let mut w = CdrWriter::new(XcdrVersion::Xcdr1, ByteOrder::Little);
    assert_eq!(w.with_emheader(0x1000_0000, false, None, |_| Ok(())), Err(CdrError::InvalidData));
}

#[test]
fn optional_scopes_xcdr1_and_xcdr2() {
    for ver in [XcdrVersion::Xcdr1, XcdrVersion::Xcdr2] {
        for order in [ByteOrder::Little, ByteOrder::Big] {
            let mut w = CdrWriter::new(ver, order);
            w.write_encap(Extensibility::Final).unwrap();
            w.write_u8(7).unwrap();
            // Present optional u64 (tests XCDR1 alignment origin reset inside optional value).
            w.with_optional(10, true, true, |w| w.write_u64(0xCAFE_BABE_DEAD_BEEF))
                .unwrap();
            // Absent optional string.
            w.with_optional(11, false, false, |w| w.write_string("unused", None))
                .unwrap();
            // Present optional string.
            w.with_optional(12, false, true, |w| w.write_string("present", None))
                .unwrap();

            let raw = w.into_bytes();
            let mut r = CdrReader::from_bytes(&raw).unwrap();
            assert_eq!(r.read_u8().unwrap(), 7);
            assert_eq!(
                r.optional_scope(10, |r| r.read_u64()).unwrap(),
                Some(0xCAFE_BABE_DEAD_BEEF)
            );
            assert_eq!(r.optional_scope(11, |r| r.read_string(None)).unwrap(), None);
            assert_eq!(
                r.optional_scope(12, |r| r.read_string(None)).unwrap(),
                Some(String::from("present"))
            );
            assert_eq!(r.remaining(), 0);
        }
    }

    // XCDR1 short PID header (0x0005, size=4, value=0x12345678) decoded cleanly.
    let mut short_pid = Vec::new();
    short_pid.extend_from_slice(&0x0005u16.to_le_bytes());
    short_pid.extend_from_slice(&4u16.to_le_bytes());
    short_pid.extend_from_slice(&0x1234_5678u32.to_le_bytes());
    let mut r = CdrReader::new(&short_pid, XcdrVersion::Xcdr1, ByteOrder::Little);
    assert_eq!(
        r.optional_scope(5, |r| r.read_u32()).unwrap(),
        Some(0x1234_5678)
    );
    assert_eq!(r.remaining(), 0);

    // Mismatched member_id rolls back pos.
    let mut r_bad = CdrReader::new(&short_pid, XcdrVersion::Xcdr1, ByteOrder::Little);
    assert_eq!(r_bad.optional_scope(6, |r| r.read_u32()), Err(CdrError::InvalidData));
    assert_eq!(r_bad.pos(), 0);
}

#[test]
fn fixed_bcd_independent_vectors_and_31_digit_exactness() {
    assert_eq!(fixed_byte_count(1, 0), Ok(1));
    assert_eq!(fixed_byte_count(4, 2), Ok(3));
    assert_eq!(fixed_byte_count(5, 2), Ok(3));
    assert_eq!(fixed_byte_count(31, 17), Ok(16));
    assert_eq!(fixed_byte_count(0, 0), Err(CdrError::InvalidData));
    assert_eq!(fixed_byte_count(32, 0), Err(CdrError::InvalidData));
    assert_eq!(fixed_byte_count(5, 6), Err(CdrError::InvalidData));

    // Matches zidl/packages/zidl-cdr/src/fixed_test_cases.zig independent hex vectors:
    let vectors: &[(u8, u8, i128, &str)] = &[
        (5, 2, 12345, "12345c"),
        (5, 2, -12345, "12345d"),
        (4, 2, 1234, "01234c"),
        (1, 0, 7, "7c"),
        (3, 1, 0, "000c"),
        (31, 0, 1_234_567_890_123_456_789_012_345_678_901i128, "1234567890123456789012345678901c"),
        (31, 17, -1_234_567_890_123_456_789_012_345_678_901i128, "1234567890123456789012345678901d"),
        (30, 29, 987_654_321_098_765_432_109_876_543_210i128, "0987654321098765432109876543210c"),
        (31, 31, 9_999_999_999_999_999_999_999_999_999_999i128, "9999999999999999999999999999999c"),
    ];

    for &(d, s, mantissa, expected_hex) in vectors {
        let mut buf = [0u8; 16];
        let n = encode_fixed_mantissa_into(d, s, mantissa, &mut buf).unwrap();
        assert_eq!(bytes_to_hex(&buf[..n]), expected_hex);
        let decoded = decode_fixed_mantissa(d, s, &buf[..n]).unwrap();
        assert_eq!(decoded, mantissa);
    }

    // Negative zero in wire BCD decodes cleanly to 0; encoding 0 always emits 0xC.
    assert_eq!(decode_fixed_mantissa(3, 1, &hex_to_bytes("000d")), Ok(0));

    // Typed Fixed<D, S> Display, FromStr, and CdrWriter/CdrReader roundtrip.
    let f1: Fixed<5, 2> = "-123.45".parse().unwrap();
    assert_eq!(f1.mantissa(), -12345);
    assert_eq!(format!("{f1}"), "-123.45");
    let f2: Fixed<31, 17> = "12345678901234.56789012345678901".parse().unwrap();
    assert_eq!(format!("{f2}"), "12345678901234.56789012345678901");
    assert_eq!("-0.00".parse::<Fixed<5, 2>>().unwrap(), Fixed::<5, 2>::ZERO);
    assert_eq!("1.234".parse::<Fixed<5, 2>>(), Err(CdrError::Bounds));
    assert_eq!("1000.00".parse::<Fixed<5, 2>>(), Err(CdrError::Bounds));

    let mut w = CdrWriter::new(XcdrVersion::Xcdr2, ByteOrder::Little);
    w.write_encap(Extensibility::Final).unwrap();
    w.write_fixed(f1).unwrap();
    w.write_fixed(f2).unwrap();
    let raw = w.into_bytes();
    let mut r = CdrReader::from_bytes(&raw).unwrap();
    assert_eq!(r.read_fixed::<5, 2>().unwrap(), f1);
    assert_eq!(r.read_fixed::<31, 17>().unwrap(), f2);
    assert_eq!(r.remaining(), 0);

    // Invalid BCD nibbles / sign / non-zero pad nibble rejected.
    assert_eq!(decode_fixed_mantissa(4, 2, &hex_to_bytes("10234c")), Err(CdrError::InvalidData));
    assert_eq!(decode_fixed_mantissa(5, 2, &hex_to_bytes("12a45c")), Err(CdrError::InvalidData));
    assert_eq!(decode_fixed_mantissa(5, 2, &hex_to_bytes("12345f")), Err(CdrError::InvalidData));
    assert_eq!(decode_fixed_mantissa(5, 2, &hex_to_bytes("1234")), Err(CdrError::Truncated));
}

#[test]
fn rfc1321_md5_and_rtps_key_hash_streaming_parity() {
    // All 7 official RFC 1321 §A.5 MD5 test vectors.
    let rfc_vectors: &[(&[u8], &str)] = &[
        (b"", "d41d8cd98f00b204e9800998ecf8427e"),
        (b"a", "0cc175b9c0f1b6a831c399e269772661"),
        (b"abc", "900150983cd24fb0d6963f7d28e17f72"),
        (b"message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
        (b"abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
        (
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789",
            "d174ab98d277d9f5a5611c2c9f419d9f",
        ),
        (
            b"12345678901234567890123456789012345678901234567890123456789012345678901234567890",
            "57edf4a22be3c955ac49da2e2107b67a",
        ),
    ];

    for &(input, expected_hex) in rfc_vectors {
        let digest = compute_key_hash(input, true);
        assert_eq!(bytes_to_hex(&digest), expected_hex);
    }

    // Short key (<= 16 bytes): right-padded with zeros, no MD5.
    let mut kw_short = KeyHashWriter::new_key_hash();
    kw_short.write_u32(0x1122_3344).unwrap();
    kw_short.write_u16(0x5566).unwrap();
    let short_hash = kw_short.final_hash(false);
    assert_eq!(
        bytes_to_hex(&short_hash),
        "11223344556600000000000000000000"
    );

    // Long key (> 16 bytes) including a canonical key-collection DHEADER via sub_counter:
    // Streaming KeyHashWriter must match VecOutput + compute_key_hash byte-for-byte.
    let mut kw_long = KeyHashWriter::new_key_hash();
    assert!(kw_long.is_streaming());
    assert_eq!(kw_long.reserve_dheader(), Ok(0));
    assert_eq!(kw_long.patch_dheader(0), Err(CdrError::UnsupportedEncoding));

    let mut kw = KeyHashWriter::new_key_hash();
    kw.write_u32(7).unwrap();
    let mut counter = kw.sub_counter();
    counter.write_string("alpha", None).unwrap();
    counter.write_string("beta-gamma-delta", None).unwrap();
    kw.write_counted_dheader(&counter).unwrap();
    kw.write_string("alpha", None).unwrap();
    kw.write_string("beta-gamma-delta", None).unwrap();
    let streamed_hash = kw.final_hash(false);

    let mut vw = CdrWriter::new(XcdrVersion::Xcdr2, ByteOrder::Big);
    vw.write_u32(7).unwrap();
    vw.with_dheader(|w| {
        w.write_string("alpha", None)?;
        w.write_string("beta-gamma-delta", None)?;
        Ok(())
    })
    .unwrap();
    let expected_hash = compute_key_hash(vw.as_bytes(), false);
    assert_eq!(streamed_hash, expected_hash);
}

#[test]
fn trailing_padding_checks() {
    for pad_len in 0..=3 {
        let mut raw = vec![0xAAu8];
        raw.extend(core::iter::repeat(0u8).take(pad_len));
        let mut r = CdrReader::new(&raw, XcdrVersion::Xcdr2, ByteOrder::Little);
        assert_eq!(r.read_u8().unwrap(), 0xAA);
        assert_eq!(r.check_trailing_padding(), Ok(()));
        assert_eq!(r.remaining(), 0);
    }

    // 4 trailing zero bytes rejected without moving pos.
    let raw4 = [0xAAu8, 0, 0, 0, 0];
    let mut r4 = CdrReader::new(&raw4, XcdrVersion::Xcdr2, ByteOrder::Little);
    assert_eq!(r4.read_u8().unwrap(), 0xAA);
    assert_eq!(r4.check_trailing_padding(), Err(CdrError::InvalidData));
    assert_eq!(r4.pos(), 1);

    // Non-zero trailing byte rejected without moving pos.
    let raw_nz = [0xAAu8, 0, 1];
    let mut r_nz = CdrReader::new(&raw_nz, XcdrVersion::Xcdr2, ByteOrder::Little);
    assert_eq!(r_nz.read_u8().unwrap(), 0xAA);
    assert_eq!(r_nz.check_trailing_padding(), Err(CdrError::InvalidData));
    assert_eq!(r_nz.pos(), 1);
}
