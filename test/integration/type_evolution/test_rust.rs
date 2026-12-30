// Generated Rust codecs against the type-evolution vectors (README.md).
use evolution::TypeEvolution::*;
use zidl_cdr::{payload_end, CdrReader, CdrWriter, Result};

fn hex(s: &str) -> Vec<u8> {
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
}

macro_rules! write_again {
    ($t:ty, $v:expr, $r:expr) => {{
        let mut w = CdrWriter::new($r.version(), $r.order());
        // A decoded value always writes again, so an error is the decoder's.
        w.write_encap(<$t>::EXTENSIBILITY).expect("write again");
        $v.serialize(&mut w).expect("write again");
        Ok(w.into_bytes())
    }};
}

// Decodes `data` as the named type, whole or selected, and writes it again
// with its representation.
macro_rules! types {
    ($($t:ident $($selected:ident)?),* $(,)?) => {
        fn round_trip(name: &str, data: &[u8], selected: bool) -> Option<Result<Vec<u8>>> {
            match name {
                $(stringify!($t) => {
                    if selected && !stringify!($($selected)?).eq("selected") {
                        return None;
                    }
                    Some((|| -> Result<Vec<u8>> {
                        let mut r = CdrReader::from_bytes(data)?;
                        let v = types!(@decode $t r selected $($selected)?);
                        write_again!($t, v, r)
                    })())
                })*
                _ => panic!("unknown type {name}"),
            }
        }
    };
    (@decode $t:ident $r:ident $s:ident selected) => {
        if $s { <$t>::deserialize_selected(&mut $r, u64::MAX)? } else { <$t>::deserialize(&mut $r)? }
    };
    (@decode $t:ident $r:ident $s:ident) => {
        <$t>::deserialize(&mut $r)?
    };
}

types!(
    App1 selected, App2 selected, App3 selected, App5 selected, AppD selected, AppE selected, AppN selected,
    ArrApp1 selected, ArrApp2 selected, ArrApp3 selected, DerA selected,
    FHoldApp1 selected, FHoldApp2 selected, FHoldApp3 selected,
    HoldApp1 selected, HoldApp2 selected, HoldApp3 selected,
    MapApp1 selected, MapApp2 selected, MapApp3 selected,
    MDer, MHold1, MHold2, MHold3, MUnR selected, MUnW selected,
    MutE, MutN, MutR, MutR2, MutRD, MutW, MutWlite, MutWmu,
    PadAR selected, PadAW selected, PadW selected, SeqApp1 selected, SeqApp2 selected, SeqApp3 selected,
    UnDR selected, UnR selected, UnW selected,
    EnW selected, EnR selected, BmW selected, BmR selected, UnKW selected, UnKR selected,
    StrW selected, StrR selected, UnSW selected, UnSR selected,
    TcW selected, TcR selected, MapKeyW selected, MapKeyR selected, UnTcR selected, UnSTR selected, UnAW selected, UnAR selected,
    MutTcW, MutTcR, TcMoreW selected, TcMoreR selected,
);

fn main() {
    let path = std::env::args().nth(1).expect("vectors.txt");
    let text = std::fs::read_to_string(path).unwrap();
    let mut count = 0;
    for line in text.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        let (name, version, writer, reader) = (f[0], f[1], f[2], f[3]);
        let data = hex(f[4]);
        // The writer's own type reads its value whole: the input up to its
        // padding, which no options bits mark when written again.
        let mut own = data[..payload_end(&data)].to_vec();
        own[2] = 0;
        own[3] = 0;
        assert_eq!(round_trip(writer, &data, false).unwrap().unwrap(), own, "{name} v{version}: {writer}");
        for selected in [false, true] {
            let Some(result) = round_trip(reader, &data, selected) else { continue };
            if f[5] == "ERR" {
                assert!(result.is_err(), "{name} v{version}: {reader} selected={selected} accepted");
            } else {
                let got = result.unwrap_or_else(|e| panic!("{name} v{version}: {reader} selected={selected}: {e:?}"));
                assert_eq!(got, hex(f[5]), "{name} v{version}: {reader} selected={selected}");
            }
        }
        count += 1;
    }
    assert!(count > 40);
    println!("type evolution Rust: all checks passed");
}
