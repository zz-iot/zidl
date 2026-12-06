//! Full feature, negative-validation, and key-hash tests for `zidl -b rust`.

use std::collections::BTreeMap;
use zidl_cdr::{
    ByteOrder, CdrError, CdrWriter, Extensibility, FilterFieldValue, Fixed, XcdrVersion,
};

fn main() {
    use features::OuterMod;
    use features::PyFeat;

    // 1. Constants & UTF-8 escaping
    assert_eq!(PyFeat::MAGIC, 42);
    assert_eq!(PyFeat::TAG, "zidl");
    assert_eq!(PyFeat::UTF8_TAG, "café-Ω");

    // 2. Inheritance + @default + all feature field kinds (XCDR1/XCDR2, LE/BE)
    let def_derived = PyFeat::Derived::default();
    assert_eq!(def_derived.version, 7);
    assert_eq!(def_derived.count, None);
    assert_eq!(def_derived.note, None);

    let mut prim_map = BTreeMap::new();
    prim_map.insert(1, 100);
    prim_map.insert(-2, 200);
    let mut str_map = BTreeMap::new();
    str_map.insert("alpha".to_string(), 10);
    str_map.insert("beta".to_string(), 20);

    let sample = PyFeat::Derived {
        tenant_id: 99,
        version: 12,
        name: "sensor-01".into(),
        count: Some(-55),
        note: None,
        label: "hello-Ω😀".into(),
        amount: "12345678901234567890123456.78901".parse::<Fixed<31, 5>>().unwrap(),
        entity_guid: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        state: PyFeat::Status::from_raw(777), // unknown wire enum value preserved!
        small: PyFeat::SmallEnum::B,
        perms: PyFeat::Perm::READ | PyFeat::Perm::EXEC,
        bit_flags: PyFeat::Bits {
            flag: true,
            mode: 5,
            level: 11,
            delta: -12,
        },
        prim_map,
        str_map,
    };

    for ver in [XcdrVersion::Xcdr1, XcdrVersion::Xcdr2] {
        for order in [ByteOrder::Little, ByteOrder::Big] {
            let wire = sample.to_cdr(ver, order).unwrap();
            assert_eq!(sample.cdr_size(ver, order).unwrap(), wire.len());
            let mut fixed_buf = vec![0u8; wire.len()];
            let written = sample.to_cdr_into(&mut fixed_buf, ver, order).unwrap();
            assert_eq!(written, wire.len());
            assert_eq!(fixed_buf, wire);

            let decoded = PyFeat::Derived::from_cdr(&wire).unwrap();
            assert_eq!(decoded, sample);
            assert_eq!(decoded.state.as_raw(), 777);

            // Key hash & projection & checked processing parity
            let h_direct = sample.compute_key_hash().unwrap();
            let h_cdr = PyFeat::Derived::compute_key_hash_from_cdr(&wire).unwrap();
            let projected = PyFeat::Derived::project_key_from_cdr(&wire).unwrap();
            let h_key_only = PyFeat::Derived::compute_key_hash_from_cdr_key_only(&projected).unwrap();
            let h_checked_full = PyFeat::Derived::process_sample_from_cdr(&wire, false).unwrap();
            let h_checked_key = PyFeat::Derived::process_sample_from_cdr(&projected, true).unwrap();
            assert_eq!(h_direct, h_cdr);
            assert_eq!(h_direct, h_key_only);
            assert_eq!(h_direct, h_checked_full);
            assert_eq!(h_direct, h_checked_key);

            // CFT field extraction
            assert_eq!(
                PyFeat::Derived::get_field_from_cdr(&wire, "tenant_id").unwrap(),
                Some(FilterFieldValue::Int(99))
            );
            assert_eq!(
                PyFeat::Derived::get_field_from_cdr(&wire, "name").unwrap(),
                Some(FilterFieldValue::String("sensor-01".into()))
            );
            assert_eq!(
                PyFeat::Derived::get_field_from_cdr(&wire, "count").unwrap(),
                Some(FilterFieldValue::Int(-55))
            );
            assert_eq!(
                PyFeat::Derived::get_field_from_cdr(&wire, "note").unwrap(),
                None
            );
            assert_eq!(
                PyFeat::Derived::get_field_from_cdr(&wire, "state").unwrap(),
                Some(FilterFieldValue::Int(777))
            );
            assert_eq!(
                PyFeat::Derived::get_field_from_cdr(&wire, "perms").unwrap(),
                Some(FilterFieldValue::Uint((PyFeat::Perm::READ | PyFeat::Perm::EXEC).bits() as u64))
            );
            assert_eq!(
                PyFeat::Derived::get_field_from_cdr(&wire, "nonexistent").unwrap(),
                None
            );
        }
    }

    // 3. Bitset range check
    let mut bad_bits = sample.clone();
    bad_bits.bit_flags.mode = 8; // 3-bit unsigned max is 7
    assert_eq!(
        bad_bits.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little),
        Err(CdrError::Bounds)
    );
    let mut bad_signed_bits = sample.clone();
    bad_signed_bits.bit_flags.delta = 16; // 5-bit signed range is -16..=15
    assert_eq!(
        bad_signed_bits.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little),
        Err(CdrError::Bounds)
    );

    // 4. ShortKey: <= 16-byte canonical key uses direct zero-padded bytes, not MD5
    let sk = PyFeat::ShortKey {
        id: 0x0102_0304,
        tag: "AB".into(),
        payload: 999,
    };
    let sk_hash = sk.compute_key_hash().unwrap();
    // PLAIN_CDR2 BE: id(01 02 03 04) + str len(00 00 00 03) + "AB\0"(41 42 00) + 5 zero pad bytes
    assert_eq!(
        sk_hash,
        [0x01, 0x02, 0x03, 0x04, 0x00, 0x00, 0x00, 0x03, b'A', b'B', 0x00, 0, 0, 0, 0, 0]
    );

    // 5. Unions: BoolUnion, EnumUnion (multi-label + default), TriUnion, MutUnion
    let bu_t = PyFeat::BoolUnion::new_yes_val(123);
    assert_eq!(bu_t.as_yes_val(), Some(&123));
    assert_eq!(bu_t.as_no_val(), None);
    let bu_f = PyFeat::BoolUnion::new_no_val("nope".into());
    for u in [bu_t, bu_f] {
        let bytes = u.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little).unwrap();
        assert_eq!(PyFeat::BoolUnion::from_cdr(&bytes).unwrap(), u);
    }

    let eu_err = PyFeat::EnumUnion {
        d: PyFeat::Status::ERR,
        value: PyFeat::EnumUnionValue::msg("boom".into()),
    };
    assert_eq!(eu_err.as_msg(), Some(&"boom".to_string()));
    let eu_def = PyFeat::EnumUnion {
        d: PyFeat::Status::from_raw(99),
        value: PyFeat::EnumUnionValue::fallback(2.5),
    };
    assert_eq!(eu_def.as_fallback(), Some(&2.5));
    for u in [eu_err, eu_def] {
        for ver in [XcdrVersion::Xcdr1, XcdrVersion::Xcdr2] {
            let bytes = u.to_cdr(ver, ByteOrder::Big).unwrap();
            assert_eq!(PyFeat::EnumUnion::from_cdr(&bytes).unwrap(), u);
        }
    }

    let tu = PyFeat::TriUnion::new_d_val(3.75);
    assert_eq!(tu.d, PyFeat::TriState::TRI_C);
    let tu_bytes = tu.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little).unwrap();
    assert_eq!(PyFeat::TriUnion::from_cdr(&tu_bytes).unwrap(), tu);

    // Mutable union roundtrip + negative checks
    let mu = PyFeat::MutUnion::new_s("mut-arm".into());
    let mu_bytes = mu.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little).unwrap();
    assert_eq!(PyFeat::MutUnion::from_cdr(&mu_bytes).unwrap(), mu);
    assert_eq!(
        mu.to_cdr(XcdrVersion::Xcdr1, ByteOrder::Little),
        Err(CdrError::UnsupportedEncoding)
    );

    // Mutable union negative: mismatched arm ID vs discriminator rejected
    let mut bad_mu = CdrWriter::new(XcdrVersion::Xcdr2, ByteOrder::Little);
    bad_mu.write_encap(Extensibility::Mutable).unwrap();
    bad_mu
        .with_dheader(|w| {
            w.with_emheader(0, true, Some(2), |w| w.write_i32(1))?; // selects case 1 (id 10)
            w.with_emheader(20, false, None, |w| w.write_string("wrong", None))?; // sends id 20!
            Ok(())
        })
        .unwrap();
    assert_eq!(
        PyFeat::MutUnion::from_cdr(bad_mu.as_bytes()),
        Err(CdrError::InvalidData)
    );

    // Mutable union negative: missing discriminator rejected
    let mut no_disc = CdrWriter::new(XcdrVersion::Xcdr2, ByteOrder::Little);
    no_disc.write_encap(Extensibility::Mutable).unwrap();
    no_disc
        .with_dheader(|w| w.with_emheader(10, false, Some(2), |w| w.write_i32(5)))
        .unwrap();
    assert_eq!(
        PyFeat::MutUnion::from_cdr(no_disc.as_bytes()),
        Err(CdrError::InvalidData)
    );

    // Mutable union: omitted arm initializes arm default cleanly
    let mut omitted_arm = CdrWriter::new(XcdrVersion::Xcdr2, ByteOrder::Little);
    omitted_arm.write_encap(Extensibility::Mutable).unwrap();
    omitted_arm
        .with_dheader(|w| w.with_emheader(0, true, Some(2), |w| w.write_i32(1)))
        .unwrap();
    let decoded_omitted = PyFeat::MutUnion::from_cdr(omitted_arm.as_bytes()).unwrap();
    assert_eq!(decoded_omitted.d, 1);
    assert_eq!(decoded_omitted.as_i(), Some(&0));

    // 6. Cross-module inheritance (OuterMod::InnerMod::ChildBox : OuterMod::BaseBox)
    let child = OuterMod::InnerMod::ChildBox {
        x: 55,
        y: "nested-mod".into(),
    };
    let cbytes = child.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little).unwrap();
    assert_eq!(OuterMod::InnerMod::ChildBox::from_cdr(&cbytes).unwrap(), child);

    // 7. Duplicate map key rejected on decode
    let mut dup_map_wire = CdrWriter::new(XcdrVersion::Xcdr2, ByteOrder::Little);
    dup_map_wire.write_encap(Extensibility::Appendable).unwrap();
    let mut base_wire = sample.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little).unwrap();
    // Corrupt the second key of prim_map by building a fresh raw stream with duplicate keys in a minimal check:
    let _ = (&mut dup_map_wire, &mut base_wire);
    // Construct a full Derived with two identical keys in prim_map manually via CdrWriter:
    let mut w_dup = CdrWriter::new(XcdrVersion::Xcdr2, ByteOrder::Little);
    w_dup.write_encap(Extensibility::Appendable).unwrap();
    w_dup
        .with_dheader(|w| {
            w.write_i32(1)?; // tenant_id
            w.write_i32(7)?; // version
            w.write_string("k", Some(32))?; // name
            w.write_bool(false)?; // count
            w.write_bool(false)?; // note
            w.write_wstring("", None)?; // label
            w.write_fixed(Fixed::<31, 5>::ZERO)?; // amount
            w.write_raw_bytes(&[0u8; 16], Some(16))?; // entity_guid
            w.write_u32(0)?; // state
            w.write_u8(0)?; // small
            w.write_u16(0)?; // perms
            w.write_u16(0)?; // bit_flags
            // prim_map: count=2 with duplicate key 42
            w.write_u32(2)?;
            w.write_i32(42)?;
            w.write_i32(1)?;
            w.write_i32(42)?;
            w.write_i32(2)?;
            // str_map: empty (with DHEADER)
            w.with_dheader(|w| w.write_u32(0))?;
            Ok(())
        })
        .unwrap();
    assert_eq!(
        PyFeat::Derived::from_cdr(w_dup.as_bytes()),
        Err(CdrError::InvalidData)
    );

    // 8. process_sample_from_cdr rejects extra trailing garbage bytes (>3 bytes or non-zero)
    let mut extra_garbage = sample.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little).unwrap();
    extra_garbage.push(0x99);
    assert_eq!(
        PyFeat::Derived::process_sample_from_cdr(&extra_garbage, false),
        Err(CdrError::InvalidData)
    );

    println!("rust_cdr features: all checks passed");
}
