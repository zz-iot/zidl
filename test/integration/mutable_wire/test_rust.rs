// Generated Rust mutable codecs against the independent vectors (README.md).
use shapes::MutableWire::{Choice, ChoiceValue, Holder, Leaf, Sample, Wrapper};
use zidl_cdr::{parse_encapsulation, CdrError, CdrReader, CdrWriter, Result};

fn hex(s: &str) -> Vec<u8> {
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
}

trait Codec: Sized {
    fn decode(r: &mut CdrReader<'_>, key: bool) -> Result<Self>;
    fn encode(&self, w: &mut CdrWriter<zidl_cdr::VecOutput>, key: bool) -> Result<()>;
    fn encode_fixed(&self, w: &mut CdrWriter<zidl_cdr::FixedOutput<'_>>, key: bool) -> Result<()>;
    fn count(&self, w: &mut CdrWriter<zidl_cdr::CountingOutput>, key: bool) -> Result<()>;
    fn skip(r: &mut CdrReader<'_>) -> Result<()>;
    const EXT: zidl_cdr::Extensibility;
}

macro_rules! codec {
    ($t:ty, $de_key:path, $ser_key:ident) => {
        impl Codec for $t {
            fn decode(r: &mut CdrReader<'_>, key: bool) -> Result<Self> {
                if key { $de_key(r) } else { <$t>::deserialize(r) }
            }
            fn encode(&self, w: &mut CdrWriter<zidl_cdr::VecOutput>, key: bool) -> Result<()> {
                if key { self.$ser_key(w) } else { self.serialize(w) }
            }
            fn encode_fixed(&self, w: &mut CdrWriter<zidl_cdr::FixedOutput<'_>>, key: bool) -> Result<()> {
                if key { self.$ser_key(w) } else { self.serialize(w) }
            }
            fn count(&self, w: &mut CdrWriter<zidl_cdr::CountingOutput>, key: bool) -> Result<()> {
                if key { self.$ser_key(w) } else { self.serialize(w) }
            }
            fn skip(r: &mut CdrReader<'_>) -> Result<()> {
                <$t>::__skip_cdr(r)
            }
            const EXT: zidl_cdr::Extensibility = <$t>::EXTENSIBILITY;
        }
    };
}
codec!(Sample, Sample::deserialize_key, serialize_key);
codec!(Holder, Holder::deserialize_key, serialize_key);
codec!(Wrapper, Wrapper::deserialize_key, serialize_key);
codec!(Leaf, Leaf::deserialize_key, serialize_key);
// Unions have no key-only form; the vectors never ask for one.
codec!(Choice, Choice::deserialize, serialize);

fn decode<T: Codec>(data: &[u8], key: bool) -> Result<T> {
    let mut r = CdrReader::from_bytes(data)?;
    let v = T::decode(&mut r, key)?;
    assert_eq!(r.remaining(), 0, "reader stopped early");
    Ok(v)
}

// Each input decodes to a value writing `exact` again (growable, fixed and
// counting outputs), skips whole, and fails to decode when truncated; every
// insufficient fixed capacity fails and an exact one succeeds.
fn check<T: Codec>(name: &str, key: bool, exact: &[u8], other: &[u8]) {
    let encap = parse_encapsulation(exact).unwrap();
    for data in [exact, other] {
        let v: T = decode(data, key).unwrap_or_else(|e| panic!("{name}: decode {e:?}"));
        let mut w = CdrWriter::new(encap.version, encap.order);
        w.write_encap(T::EXT).unwrap();
        v.encode(&mut w, key).unwrap();
        assert_eq!(w.as_bytes(), exact, "{name}: wire bytes");
        let mut c = CdrWriter::new_counting(encap.version, encap.order);
        c.write_encap(T::EXT).unwrap();
        v.count(&mut c, key).unwrap();
        assert_eq!(c.len(), exact.len(), "{name}: counted size");
        for cap in 0..=exact.len() {
            let mut storage = vec![0u8; cap];
            let mut f = CdrWriter::new_fixed(&mut storage, encap.version, encap.order);
            let res = f.write_encap(T::EXT).and_then(|_| v.encode_fixed(&mut f, key));
            if cap < exact.len() {
                assert!(res.is_err(), "{name}: wrote into {cap} bytes");
            } else {
                res.unwrap_or_else(|e| panic!("{name}: fixed write {e:?}"));
                assert_eq!(f.written(), exact, "{name}: fixed wire bytes");
            }
        }
        if !key {
            let mut r = CdrReader::from_bytes(data).unwrap();
            T::skip(&mut r).unwrap();
            assert_eq!(r.remaining(), 0, "{name}: skip");
        }
        for n in 4..data.len() {
            assert!(decode::<T>(&data[..n], key).is_err(), "{name}: accepted truncation at {n}");
        }
    }
}

fn dispatch(name: &str, exact: &[u8], other: &[u8]) {
    match name {
        "Sample" => check::<Sample>(name, false, exact, other),
        "SampleKey" => check::<Sample>(name, true, exact, other),
        "Holder" => check::<Holder>(name, false, exact, other),
        "Choice" => check::<Choice>(name, false, exact, other),
        "Wrapper" => check::<Wrapper>(name, false, exact, other),
        _ => panic!("unknown vector {name}"),
    }
}

fn main() {
    let mut exact = std::collections::HashMap::new();
    let mut rows = 0;
    for line in include_str!("vectors.txt").lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        let e = hex(f[4]);
        dispatch(f[0], &e, &hex(f[5]));
        exact.insert((f[0], f[1], f[2], f[3]), e);
        rows += 1;
    }
    assert_eq!(rows, 48);
    let mut refs = 0;
    for line in include_str!("reference.txt").lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        dispatch(f[0], &exact[&(f[0], f[1], f[2], f[3])], &hex(f[4]));
        refs += 1;
    }
    assert_eq!(refs, 36);

    // A decoded XCDR1 sample has its values, including an array union arm.
    let wrapper: Wrapper = decode(&exact[&("Wrapper", "6", "1", "0")], false).unwrap();
    assert_eq!(wrapper.pick.value, ChoiceValue::grid([0x0102030405060708, 9]));
    assert!(wrapper.other.is_none());

    // PID_IGNORE is skipped even with FLAG_MUST_UNDERSTAND.
    let ignored = hex("00030000037f0400deadbeef0000010001000000010008000000000000000040023f0000");
    let leaf: Leaf = decode(&ignored, false).unwrap();
    assert_eq!((leaf.tag, leaf.value), (1, 2.0));

    // An unknown must-understand member makes a sample unreadable.
    let unknown = hex("0003000000000100010000003452040000000000027f0000");
    assert_eq!(decode::<Leaf>(&unknown, false).unwrap_err(), CdrError::InvalidData);

    println!("Rust mutable wire vectors passed");
}
