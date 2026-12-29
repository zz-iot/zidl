//! Known-answer checks for `zidl -b rust` against `xcdr_known_answer/vectors.txt`.

use std::collections::BTreeMap;
use std::env;
use std::fs;
use zidl_cdr::{ByteOrder, CdrReader, CdrWriter, XcdrVersion};

fn hex_to_bytes(hex: &str) -> Vec<u8> {
    assert_eq!(hex.len() % 2, 0);
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
        .collect()
}

fn bytes_to_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn check<T>(
    vectors: &BTreeMap<(String, u8), Vec<u8>>,
    name: &str,
    sample: &T,
    ver: XcdrVersion,
    compare_bytes: bool,
    appendable: bool,
    encode: fn(&T, XcdrVersion) -> Vec<u8>,
    decode: fn(&[u8], XcdrVersion) -> zidl_cdr::Result<T>,
) where
    T: PartialEq + std::fmt::Debug,
{
    let ver_num: u8 = if ver == XcdrVersion::Xcdr1 { 1 } else { 2 };
    let reference = vectors
        .get(&(name.to_string(), ver_num))
        .unwrap_or_else(|| panic!("missing vector ({name}, xcdr{ver_num})"));
    let ours = encode(sample, ver);
    if compare_bytes {
        assert_eq!(
            ours,
            *reference,
            "{name} xcdr{ver_num} mismatch:\n  ours={}\n  ref ={}",
            bytes_to_hex(&ours),
            bytes_to_hex(reference)
        );
    }
    let got = decode(reference, ver)
        .unwrap_or_else(|e| panic!("{name} xcdr{ver_num} decode failed: {e:?}"));
    assert_eq!(got, *sample, "{name} xcdr{ver_num} decoded value mismatch");
    let reencoded = encode(&got, ver);
    assert_eq!(reencoded, ours, "{name} xcdr{ver_num} re-encode mismatch");

    // Every strict prefix fails to decode cleanly, but in XCDR1 a top-level
    // appendable sample has no frame: one ending where a member does is a
    // writer's type with fewer members (XTypes 1.3 §7.2.4.4.8), and its value,
    // the rest defaulted, encodes over it.
    for cut in 0..reference.len() {
        if let Ok(got) = decode(&reference[..cut], ver) {
            assert!(
                ver == XcdrVersion::Xcdr1 && appendable,
                "{name} xcdr{ver_num} accepted truncated {cut}-byte prefix"
            );
            assert_eq!(&encode(&got, ver)[..cut], &reference[..cut], "{name} xcdr{ver_num} {cut}-byte prefix");
        }
    }
}

macro_rules! check_type {
    ($vectors:expr, $name:expr, $ty:ty, $sample:expr, $ver:expr, $cmp:expr) => {{
        fn enc(v: &$ty, ver: XcdrVersion) -> Vec<u8> {
            let mut w = CdrWriter::new(ver, ByteOrder::Little);
            v.serialize(&mut w).unwrap();
            let out = w.into_bytes();
            // Also verify CountingOutput + FixedOutput agree byte-for-byte.
            let mut cw = CdrWriter::new_counting(ver, ByteOrder::Little);
            v.serialize(&mut cw).unwrap();
            assert_eq!(cw.len(), out.len(), "counting length mismatch for {}", $name);
            let mut buf = vec![0xAAu8; out.len()];
            let mut fw = CdrWriter::new_fixed(&mut buf, ver, ByteOrder::Little);
            v.serialize(&mut fw).unwrap();
            assert_eq!(fw.written(), out.as_slice(), "fixed output mismatch for {}", $name);
            out
        }
        fn dec(bytes: &[u8], ver: XcdrVersion) -> zidl_cdr::Result<$ty> {
            let mut r = CdrReader::new(bytes, ver, ByteOrder::Little);
            let v = <$ty>::deserialize(&mut r)?;
            if r.remaining() != 0 {
                return Err(zidl_cdr::CdrError::InvalidData);
            }
            Ok(v)
        }
        check($vectors, $name, $sample, $ver, $cmp, <$ty>::EXTENSIBILITY == zidl_cdr::Extensibility::Appendable, enc, dec);
    }};
}

fn main() {
    let args: Vec<String> = env::args().collect();
    assert_eq!(args.len(), 2, "usage: test_rust <vectors.txt>");
    let text = fs::read_to_string(&args[1]).expect("read vectors.txt");

    let mut vectors: BTreeMap<(String, u8), Vec<u8>> = BTreeMap::new();
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts[0] == "data" {
            let ver = if parts[2] == "xcdr1" { 1 } else { 2 };
            vectors.insert((parts[1].to_string(), ver), hex_to_bytes(parts[3]));
        }
    }

    use ka::KA;

    let prims = KA::Prims {
        s_long: vec![1, -2, 3],
        s_octet: vec![1, 2, 3],
        s_bool: vec![true, false],
        s_ll: vec![1, -1],
        s_dbl: vec![1.5],
        s_short: vec![7, -8, 9],
        a_long: [[1, 2], [3, 4]],
    };

    let non_prims = KA::NonPrims {
        s_str: vec!["a".into(), "bc".into()],
        s_bstr: vec!["xy".into(), "z".into()],
        s_ubstr: vec!["uv".into(), "".into(), "w".into()],
        s_enum: vec![KA::Color::GREEN, KA::Color::BLUE],
        s_bm: vec![KA::Flags::F0 | KA::Flags::F2, KA::Flags::F1],
        s_struct: vec![
            KA::Named { label: "n1".into(), id: 1 },
            KA::Named { label: "n2".into(), id: 2 },
        ],
        s_astruct: vec![KA::NamedA { label: "x".into() }],
        s_union: vec![KA::U::new_i(7), KA::U::new_s("u".into())],
        t_seq: vec!["t".into()],
    };

    let nested = KA::Nested {
        s_seq: vec![vec![1, 2], vec![3]],
        s_tseq: vec![vec![4], vec![]],
        s_seq_str: vec![vec!["a".into()], vec!["b".into(), "c".into()]],
        s_seq_struct: vec![vec![KA::Named { label: "q".into(), id: 1 }]],
        s_arr: vec![[1, 2, 3], [4, 5, 6]],
        s_barr: vec![[7, 8, 9]],
    };

    let arrays = KA::Arrays {
        a_str: ["p".into(), "q".into()],
        a_enum: [KA::Color::BLUE, KA::Color::RED],
        a_struct: [
            KA::Named { label: "s1".into(), id: 1 },
            KA::Named { label: "s2".into(), id: 2 },
        ],
        a_str2: [["w".into(), "x".into()], ["y".into(), "z".into()]],
        a_tarr: [[1, 2, 3], [4, 5, 6]],
        a_seq: [vec![1], vec![2, 3]],
    };

    let app = KA::App {
        np: non_prims.clone(),
        extra: vec![KA::Named { label: "e".into(), id: 5 }],
    };

    let mut_val = KA::Mut {
        s_str: vec!["m".into()],
        s_long: vec![1, 2],
        s_octet: vec![9],
        s_ll: vec![5],
        s_short: vec![3],
        s_struct: vec![KA::Named { label: "k".into(), id: 4 }],
        name: "nm".into(),
        a_long: [6, 7],
        a_struct: [
            KA::Named { label: "a".into(), id: 1 },
            KA::Named { label: "b".into(), id: 2 },
        ],
        nest: nested.clone(),
    };

    for ver in [XcdrVersion::Xcdr1, XcdrVersion::Xcdr2] {
        check_type!(&vectors, "Prims", KA::Prims, &prims, ver, true);
        check_type!(&vectors, "NonPrims", KA::NonPrims, &non_prims, ver, true);
        check_type!(&vectors, "Nested", KA::Nested, &nested, ver, true);
        check_type!(&vectors, "Arrays", KA::Arrays, &arrays, ver, true);
        check_type!(&vectors, "App", KA::App, &app, ver, true);
    }
    check_type!(&vectors, "Mut", KA::Mut, &mut_val, XcdrVersion::Xcdr2, false);

    // Malformed tiny sample claiming 0xffffffff elements in sequence<Named> must fail
    // immediately with CdrError::Truncated instead of attempting a multi-GiB allocation.
    let mut malformed = vec![0x00, 0x01, 0x00, 0x00]; // CDR_LE XCDR1 encap
    // s_str count=0, s_enum count=0, s_struct count=0xffffffff (with 0 remaining bytes)
    malformed.extend_from_slice(&0u32.to_le_bytes());
    malformed.extend_from_slice(&0u32.to_le_bytes());
    malformed.extend_from_slice(&u32::MAX.to_le_bytes());
    assert_eq!(
        KA::NonPrims::from_cdr(&malformed),
        Err(zidl_cdr::CdrError::Truncated)
    );

    println!("xcdr_known_answer Rust: all checks passed");
}
