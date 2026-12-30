//! Full feature, negative-validation, and key-hash tests for `zidl -b rust`.

use std::collections::BTreeMap;
use zidl_cdr::{
    ByteOrder, CdrError, CdrWriter, Extensibility, Fixed, XcdrVersion,
};

fn test_selection() {
    use features::PyFeat::*;
    use zidl_cdr::CdrReader;

    let frame = Frame {
        camera_id: 123,
        jpeg_data: vec![42; 49152],
        version: 6,
        flag: true,
    };
    let key = Frame {
        camera_id: 123,
        version: 6,
        ..Frame::default()
    };
    assert_eq!(Frame::KEY_FIELD_MASK, 0b0101);
    assert_eq!(Frame::field_index("version"), Some(2));
    assert_eq!(Frame::field_index("missing"), None);
    assert_eq!(Projection::KEY_FIELD_MASK, 0);
    assert_eq!(Projection::field_index("from"), Some(8));
    assert_eq!(Derived::field_index("name"), None);

    for version in [XcdrVersion::Xcdr1, XcdrVersion::Xcdr2] {
        for order in [ByteOrder::Big, ByteOrder::Little] {
            let mut raw = frame.to_cdr(version, order).unwrap();
            let project = |mask| {
                let mut r = CdrReader::from_bytes(&raw).unwrap();
                let value = Frame::deserialize_selected(&mut r, mask).unwrap();
                assert_eq!(r.remaining(), 0);
                value
            };
            assert_eq!(project(0), Frame::default());
            assert_eq!(project(Frame::KEY_FIELD_MASK), key);
            assert_eq!(project(u64::MAX), frame);
            let hash = frame.compute_key_hash().unwrap();
            assert_eq!(Frame::compute_key_hash_from_cdr(&raw), Ok(hash));
            let mut w = CdrWriter::new(version, order);
            w.write_encap(Frame::EXTENSIBILITY).unwrap();
            frame.serialize_key(&mut w).unwrap();
            assert_eq!(Frame::project_key_from_cdr(&raw).unwrap(), w.as_bytes());
            assert_eq!(Frame::process_sample_from_cdr(w.as_bytes(), true), Ok(hash));

            // The unselected boolean need not be valid. Checked admission must reject it.
            *raw.last_mut().unwrap() = 2;
            let select =
                |mask| Frame::deserialize_selected(&mut CdrReader::from_bytes(&raw).unwrap(), mask);
            assert_eq!(select(Frame::KEY_FIELD_MASK), Ok(key.clone()));
            assert_eq!(
                select(1 << Frame::field_index("flag").unwrap()),
                Err(CdrError::InvalidData)
            );
            assert_eq!(
                Frame::process_sample_from_cdr(&raw, false),
                Err(CdrError::InvalidData)
            );
            raw.truncate(raw.len() - 4);
            assert_eq!(
                Frame::deserialize_selected(&mut CdrReader::from_bytes(&raw).unwrap(), 1),
                Err(CdrError::Truncated)
            );

            // The final member follows nested collections, optional values and union arms.
            for present in [false, true] {
                let obj = Projection {
                    lead: 3,
                    values: if present { vec![1.25, 2.5] } else { vec![] },
                    details: vec![
                        Detail {
                            note: Some("ok".into()),
                            label: "Ω".into(),
                            ..Detail::default()
                        },
                        Detail::default(),
                    ],
                    matrix: [[1, 2], [3, 4]],
                    entries: BTreeMap::from([("x".into(), vec![4, 3]), ("y".into(), vec![])]),
                    choice: BoolUnion::new_no_val("ignored".into()),
                    state: EnumUnion::new_msg("warning".into()),
                    counter: present.then_some(1234),
                    from: 99,
                };
                let mut wire = obj.to_cdr(version, order).unwrap();
                wire.extend_from_slice(b"tail");
                let project = |mask| {
                    let mut r = CdrReader::from_bytes(&wire).unwrap();
                    let value = Projection::deserialize_selected(&mut r, mask).unwrap();
                    assert_eq!(r.read_raw_bytes(4).unwrap(), b"tail");
                    value
                };
                assert_eq!(project(0), Projection::default());
                assert_eq!(
                    project(1 << 8),
                    Projection {
                        from: 99,
                        ..Projection::default()
                    }
                );
                assert_eq!(project(u64::MAX), obj);
            }
        }
    }

    let envelope = Envelope {
        item: MutableValue { value: 10 },
        choice: MutUnion::new_s("mut".into()),
        tail: 12,
    };
    let wire = envelope
        .to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little)
        .unwrap();
    let mut r = CdrReader::from_bytes(&wire).unwrap();
    assert_eq!(
        Envelope::deserialize_selected(&mut r, 4).unwrap(),
        Envelope {
            tail: 12,
            ..Envelope::default()
        }
    );

    let mut wire = frame.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little).unwrap();
    // A member the selection skips is skipped structurally: the count over
    // its bound fails only on the bytes it names, which aren't there.
    wire[8..12].copy_from_slice(&49153u32.to_le_bytes());
    assert_eq!(
        Frame::deserialize_selected(&mut CdrReader::from_bytes(&wire).unwrap(), 1),
        Err(CdrError::Truncated)
    );

    let mut wire = ShortKey {
        id: 7,
        tag: "abcd".into(),
        payload: 0,
    }
    .to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little)
    .unwrap();
    // Replace the NUL with a fifth character and use the first padding byte as NUL.
    wire[16] = b'e';
    wire[8..12].copy_from_slice(&6u32.to_le_bytes());
    // Selecting nothing skips the string, structurally; reading it checks
    // its bound.
    assert_eq!(
        ShortKey::deserialize_selected(&mut CdrReader::from_bytes(&wire).unwrap(), 0),
        Ok(ShortKey::default())
    );
    assert_eq!(
        ShortKey::deserialize(&mut CdrReader::from_bytes(&wire).unwrap()),
        Err(CdrError::Bounds)
    );

    // TRIM keeps whole characters, and the dropped tail has to be valid
    // UTF-16 too, as an untrimmed read.
    let trimmed = [0, 7, 0, 0, 6, 0, 0, 0, b'a', 0, b'b', 0, b'c', 0];
    assert_eq!(
        TrimWide::deserialize(&mut CdrReader::from_bytes(&trimmed).unwrap()).map(|v| v.w),
        Ok("ab".to_string())
    );
    let malformed = [0, 7, 0, 0, 6, 0, 0, 0, b'a', 0, b'b', 0, 0x00, 0xd8];
    assert_eq!(
        TrimWide::deserialize(&mut CdrReader::from_bytes(&malformed).unwrap()).map(|v| v.w),
        Err(CdrError::InvalidData)
    );

    let mut wire = Projection::default()
        .to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little)
        .unwrap();
    let size = wire.len() as u32 - 8 + 4;
    wire[4..8].copy_from_slice(&size.to_le_bytes());
    wire.extend_from_slice(b"moretail");
    let mut r = CdrReader::from_bytes(&wire).unwrap();
    assert_eq!(
        Projection::deserialize_selected(&mut r, 0).unwrap(),
        Projection::default()
    );
    assert_eq!(r.read_raw_bytes(4).unwrap(), b"tail");

    // A frame holding only `lead` is a writer's type with only that member:
    // the rest take their defaults (XTypes 1.3 §7.2.4.4.8, Table 19).
    wire[4..8].copy_from_slice(&1u32.to_le_bytes());
    assert_eq!(
        Projection::deserialize_selected(&mut CdrReader::from_bytes(&wire).unwrap(), 1 << 8).unwrap(),
        Projection::default()
    );
    // One that ends inside a member is malformed.
    wire[4..8].copy_from_slice(&2u32.to_le_bytes());
    assert_eq!(
        Projection::deserialize_selected(&mut CdrReader::from_bytes(&wire).unwrap(), 0),
        Err(CdrError::Truncated)
    );
}

fn main() {
    test_selection();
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
        state: PyFeat::Status::UNKNOWN,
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
            // Inheritance falls back to full decoding even for an empty mask.
            let mut reader = zidl_cdr::CdrReader::from_bytes(&wire).unwrap();
            assert_eq!(PyFeat::Derived::deserialize_selected(&mut reader, 0).unwrap(), sample);
            // A reader can't construct an enum value its type doesn't name
            // (XTypes 1.3 Table 18), though a writer can send one.
            let unknown = PyFeat::Derived { state: PyFeat::Status::from_raw(777), ..sample.clone() };
            assert!(PyFeat::Derived::from_cdr(&unknown.to_cdr(ver, order).unwrap()).is_err());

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
        d: PyFeat::Status::UNKNOWN,
        value: PyFeat::EnumUnionValue::fallback(2.5),
    };
    assert_eq!(eu_def.as_fallback(), Some(&2.5));
    let eu_unknown = PyFeat::EnumUnion {
        d: PyFeat::Status::from_raw(99),
        value: PyFeat::EnumUnionValue::fallback(2.5),
    };
    for ver in [XcdrVersion::Xcdr1, XcdrVersion::Xcdr2] {
        assert!(PyFeat::EnumUnion::from_cdr(&eu_unknown.to_cdr(ver, ByteOrder::Big).unwrap()).is_err());
    }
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
    for order in [ByteOrder::Little, ByteOrder::Big] {
        let mu1 = mu.to_cdr(XcdrVersion::Xcdr1, order).unwrap();
        assert!(mu1[1] == 2 || mu1[1] == 3, "PL_CDR encapsulation");
        assert_eq!(PyFeat::MutUnion::from_cdr(&mu1).unwrap(), mu);
    }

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
