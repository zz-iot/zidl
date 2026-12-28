//! Rust's C-ABI binding round-trips mirrors.idl's types through the Zig
//! provider (provider.zig), as test.c does from C.

use mirrors::Mir::*;
use zidl_cdr::Float128;

extern "C" {
    fn test_mirrors_echo() -> *mut core::ffi::c_void;
    fn test_mirrors_allocator_is_clean() -> bool;
    fn test_mirrors_count_c_allocations();
}

fn inner(s: &str, n: i32) -> Inner {
    Inner { s: s.into(), n }
}

fn inners(n: i32) -> Vec<Inner> {
    (0..n).map(|i| inner(if i % 2 == 1 { "odd" } else { "even" }, i * 10)).collect()
}

/// Every case of Mixed, and both labels of the case that has two.
fn mixeds() -> Vec<Mixed> {
    vec![
        Mixed::new_a(-17),
        Mixed::new_in_struct(inner("inside", 2)),
        Mixed { d: 3, value: MixedValue::in_struct(inner("inside", 3)) },
        Mixed::new_s("a string case".into()),
        Mixed::new_inners(inners(3)),
        Mixed::new_nums(vec![-3, -2, 1, 6]),
        Mixed::new_q(Float128::from_bits(0x3fff_8000u128 << 96)),
        Mixed::new_in_plain(Plain { a: 77, b: 0xab }),
        Mixed::new_empty(Nothing::default()),
        Mixed { d: 200, value: MixedValue::h([1, 2, 3]) },
    ]
}

fn holder(optionals: bool) -> Holder {
    let mut h = Holder {
        name: "holder".into(),
        one_mixed: Mixed::new_in_struct(inner("one", 1)),
        by_kind: ByKind::new_pair([inner("left", 1), inner("right", 2)]),
        the_flag: Flag::new_yes("yes!".into()),
        the_scalar: Scalar::new_d(2.5),
        the_plain: Plain { a: 5, b: 6 },
        aliased: inner("alias", 4),
        inners: inners(2),
        mixeds: mixeds(),
        mixed_seq: mixeds(),
        names: vec!["first".into(), "second".into()],
        mixed_pair: [Mixed::new_nums(vec![9]), Mixed { d: 200, value: MixedValue::h([7, 8, 9]) }],
        ..Default::default()
    };
    if optionals {
        h.id = Some(9);
        h.maybe_inner = Some(inner("maybe", 3));
        h.maybe_s = Some("maybe s".into());
        h.maybe_nums = Some(vec![1, 2]);
        h.maybe_mixed = Some(Mixed::new_s("maybe mixed".into()));
        h.maybe_kind = Some(Kind::K_C);
        h.maybe_mixeds = Some(mixeds());
    }
    h
}

fn node(depth: u32, v: i32) -> Node {
    Node {
        v,
        label: if depth == 0 { "leaf" } else { "branch" }.into(),
        kids: if depth == 0 { vec![] } else { vec![node(depth - 1, v * 2), node(depth - 1, v * 2 + 1)] },
    }
}

fn wide_child(optionals: bool) -> WideChild {
    let one = Float128::from_bits(0x3fffu128 << 112);
    WideChild {
        v: one,
        tag: "child".into(),
        wides: vec![
            Wide { v: Float128::from_bits(0x3f00u128 << 112), tag: "one".into() },
            Wide { v: Float128::from_bits(0x3f80u128 << 112), tag: "two".into() },
        ],
        qs: optionals.then(|| [Float128::from_bits(0x4000u128 << 112), Float128::from_bits(0xc001u128 << 112)]),
    }
}

// UTF-16 beyond ASCII: a BMP character and a surrogate pair (two units).
const WIDE_TEXT: &str = "wide \u{3a9} \u{1d11e}";

fn texts(optionals: bool, d: i32) -> Texts {
    Texts {
        wcode: "four".into(), // at the bound
        wtext: WIDE_TEXT.into(),
        wpair: ["left".into(), "\u{e9}t\u{e9}".into()],
        wcodes: ["ab".into(), "\u{1d11e}".into()], // a pair, under the bound of 3
        maybe_wcode: optionals.then(|| "maybe".into()),
        maybe_wtext: optionals.then(|| "perhaps \u{3a9}".into()),
        wlist: vec!["one".into(), "\u{4e8c}".into()],
        wcase: match d {
            1 => WideCase::new_wcode("f\u{fc}r".into()),
            2 => WideCase::new_wtext(WIDE_TEXT.into()),
            _ => WideCase::new_plain(42),
        },
    }
}

fn bounded(optionals: bool, d: i32) -> Bounded {
    Bounded {
        code: "full".into(),
        few: vec![-3, -2, 1],
        few_inners: inners(2),
        codes: ["ab".into(), "xyz".into()],
        maybe_code: optionals.then(|| "maybe".into()),
        pair: [inner("left", 5), inner("right", 6)],
        nested: vec![vec![-3, -2], vec![-3]],
        r#box: match d {
            1 => Boxed::new_code("abcd".into()),
            2 => Boxed::new_pair([inner("p0", 1), inner("p1", 2)]),
            _ => Boxed::new_few(inners(2)),
        },
    }
}

/// Every @external member set, the @optional ones too with `optionals`
/// (`depth` more links through `next`); `choice` selects Pointed's case.
fn ext(optionals: bool, choice: i32, depth: u32) -> Ext {
    Ext {
        held: Box::new(inner("held", 4)),
        name: Box::new("named".into()),
        code: Box::new("four".into()),
        nums: Box::new(vec![-3, -2, 1]),
        trio: Box::new([-1, 0, 7]),
        wide: Box::new(Float128::from_bits(0x3fffu128 << 112)),
        wpair: Box::new([Float128::from_bits(0x4000u128 << 112), Float128::from_bits(0xc001u128 << 112)]),
        maybe: optionals.then(|| Box::new(inner("maybe", 9))),
        count: optionals.then_some(12),
        choice: match choice {
            1 => Pointed::new_one(inner("one", 1)),
            2 => Pointed::new_text("text".into()),
            3 => Pointed::new_plain(42),
            5 => Pointed::new_halves([Float128::from_bits(0x3f00u128 << 112), Float128::from_bits(0x3f80u128 << 112)]),
            _ => Pointed::new_wides(vec![Float128::from_bits(0x4000u128 << 112), Float128::from_bits(0xc001u128 << 112)]),
        },
        next: (optionals && depth > 0).then(|| Box::new(ext(optionals, choice % 5 + 1, depth - 1))),
        solo: Lone { only: optionals.then(|| Box::new(inner("only", 2))), tail: 3 },
    }
}

fn main() {
    // The bindings are built with --rust-c-api-cdr-allocator: from here on,
    // the C values they allocate are counted.
    unsafe { test_mirrors_count_c_allocations() };
    let echo = unsafe { Echo::from_raw_handle(test_mirrors_echo()) }.expect("provider handle");

    for m in mixeds() {
        let mut io = m.clone();
        let mut out = Mixed::default();
        assert_eq!(echo.echo_mixed(&m, &mut io, &mut out), m);
        assert_eq!(out, m);
        // The provider adds one to case `a`.
        match m.as_a() {
            Some(a) => assert_eq!(io.as_a(), Some(&(a + 1))),
            None => assert_eq!(io, m),
        }
    }

    for b in [
        ByKind::new_m(Mixed::new_inners(inners(2))),
        ByKind::new_pair([inner("l", 1), inner("r", 2)]),
        ByKind { d: Kind::K_C, value: ByKindValue::None },
    ] {
        assert_eq!(echo.echo_by_kind(&b), b);
    }
    for f in [Flag::new_yes("yes".into()), Flag::new_no(42)] {
        assert_eq!(echo.echo_flag(&f), f);
    }
    for s in [Scalar::new_i(-5), Scalar::new_d(-0.25)] {
        assert_eq!(echo.echo_scalar(&s), s);
    }

    for optionals in [true, false] {
        let h = holder(optionals);
        let mut io = h.clone();
        let mut out = Holder::default();
        assert_eq!(echo.echo_holder(&h, &mut io, &mut out), h);
        assert_eq!(out, h);
        // The provider adds one to the plain member and to the base's id,
        // which it sets to 1 when unset.
        assert_eq!(io.the_plain.a, h.the_plain.a + 1);
        assert_eq!(io.id, Some(h.id.map_or(1, |id| id + 1)));
        io.the_plain.a = h.the_plain.a;
        io.id = h.id;
        assert_eq!(io, h);

        let w = wide_child(optionals);
        let mut io = w.clone();
        let mut out = WideChild::default();
        assert_eq!(echo.echo_wide(&w, &mut io, &mut out), w);
        assert_eq!(out, w);
        // The provider doubles the base's value: 1 becomes 2.
        assert_eq!(io.v, Float128::from_bits(0x4000u128 << 112));
        io.v = w.v;
        assert_eq!(io, w);
    }

    let n = node(3, 1);
    assert_eq!(echo.echo_node(&n), n);
    let b = Bag { k: 7, xs: inners(3) };
    assert_eq!(echo.echo_bag(&b), b);

    // Bounded strings and sequences, and an array typedef of mirrors.
    for optionals in [true, false] {
        for d in 1..=3 {
            let b = bounded(optionals, d);
            let mut io = b.clone();
            let mut out = Bounded::default();
            assert_eq!(echo.echo_bounded(&b, &mut io, &mut out), b);
            assert_eq!(out, b);
            // The provider adds one to the first bounded element.
            assert_eq!(io.few[0], b.few[0] + 1);
            io.few[0] = b.few[0];
            assert_eq!(io, b);
        }
    }

    // Wide strings, bounded and not, in every place a string goes.
    let nm = Names { wcode: "f\u{fc}r".into(), wtext: WIDE_TEXT.into(), tail: 77 };
    assert_eq!(echo.echo_names(&nm), nm);
    for optionals in [true, false] {
        for d in 1..=3 {
            let t = texts(optionals, d);
            let mut io = t.clone();
            let mut out = Texts::default();
            assert_eq!(echo.echo_texts(&t, &mut io, &mut out), t);
            assert_eq!(out, t);
            // The provider upper-cases the inout's first unit.
            assert_eq!(io.wcode, "Four");
            io.wcode = t.wcode.clone();
            assert_eq!(io, t);
        }
    }

    // @external members and cases: C points at each value.
    for optionals in [true, false] {
        for choice in 1..=5 {
            let e = ext(optionals, choice, 2);
            let mut io = e.clone();
            let mut out = Ext::default();
            assert_eq!(echo.echo_ext(&e, &mut io, &mut out), e);
            assert_eq!(out, e);
            // The provider adds one to what io's held points at.
            assert_eq!(io.held.n, e.held.n + 1);
            io.held.n = e.held.n;
            assert_eq!(io, e);
        }
    }

    drop(echo);
    assert!(unsafe { test_mirrors_allocator_is_clean() });
    println!("rust c_abi_mirrors: all checks passed");
}
