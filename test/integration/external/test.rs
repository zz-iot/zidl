//! @external members in generated Rust: a `Box`, never empty, which changes
//! how a member is held but not how it is encoded. Each external type is
//! checked against its inline twin's bytes in both encodings and byte orders.

use fixture::X;
use zidl_cdr::{ByteOrder, XcdrVersion};

const VERSIONS: [XcdrVersion; 2] = [XcdrVersion::Xcdr1, XcdrVersion::Xcdr2];
const ORDERS: [ByteOrder; 2] = [ByteOrder::Little, ByteOrder::Big];

// Encodes `$v`, decodes it to an equal value that encodes the same, and fails
// (without panicking) every decode cut short. In XCDR1 a top-level appendable
// sample has no frame: one ending where a member does is a writer's type with
// fewer members (XTypes 1.3 §7.2.4.4.8), their external values allocated, and
// its value encodes over it.
macro_rules! round_trip {
    ($t:ty, $v:expr, $ver:expr, $ord:expr) => {{
        let v: &$t = &$v;
        let a = v.to_cdr($ver, $ord).unwrap();
        let out = <$t>::from_cdr(&a).unwrap();
        assert_eq!(&out, v);
        assert_eq!(out.to_cdr($ver, $ord).unwrap(), a);
        for cut in 4..a.len() {
            if let Ok(partial) = <$t>::from_cdr(&a[..cut]) {
                assert!(
                    $ver == XcdrVersion::Xcdr1 && <$t>::EXTENSIBILITY == zidl_cdr::Extensibility::Appendable,
                    "{} cut at {}", stringify!($t), cut
                );
                assert_eq!(&partial.to_cdr($ver, $ord).unwrap()[..cut], &a[..cut], "{} cut at {}", stringify!($t), cut);
            }
        }
    }};
}

macro_rules! equal_wire {
    ($te:ty, $ext:expr, $ti:ty, $inl:expr, $ver:expr, $ord:expr) => {{
        let ext: $te = $ext;
        let inl: $ti = $inl;
        assert_eq!(ext.to_cdr($ver, $ord).unwrap(), inl.to_cdr($ver, $ord).unwrap(), "{}", stringify!($te));
        round_trip!($te, ext, $ver, $ord);
    }};
}

fn leaf(v: i32, label: &str) -> X::Leaf {
    X::Leaf { v, label: label.into() }
}

fn test_same_wire(ver: XcdrVersion, ord: ByteOrder) {
    let (a, b) = (leaf(7, "seven"), leaf(-1, ""));
    equal_wire!(X::FinalExt, X::FinalExt { a: Box::new(a.clone()), b: 3 }, X::FinalInline, X::FinalInline { a: a.clone(), b: 3 }, ver, ord);
    equal_wire!(
        X::AppExt,
        X::AppExt { a: Box::new(a.clone()), b: Some(Box::new(b.clone())) },
        X::AppInline,
        X::AppInline { a: a.clone(), b: Some(b.clone()) },
        ver,
        ord
    );
    equal_wire!(X::AppExt, X::AppExt { a: Box::new(a.clone()), b: None }, X::AppInline, X::AppInline { a: a.clone(), b: None }, ver, ord);
    equal_wire!(
        X::MutExt,
        X::MutExt { a: Box::new(a.clone()), b: Some(Box::new(b.clone())), c: Box::new(vec![a.clone(), b.clone()]) },
        X::MutInline,
        X::MutInline { a: a.clone(), b: Some(b.clone()), c: vec![a.clone(), b.clone()] },
        ver,
        ord
    );
    equal_wire!(X::KeyedExt, X::KeyedExt { k: Box::new(a.clone()), data: 9 }, X::KeyedInline, X::KeyedInline { k: a.clone(), data: 9 }, ver, ord);
    equal_wire!(X::CaseExt, X::CaseExt::new_big(a.clone()), X::CaseInline, X::CaseInline::new_big(a.clone()), ver, ord);
    equal_wire!(X::CaseExt, X::CaseExt::new_small(5), X::CaseInline, X::CaseInline::new_small(5), ver, ord);
    equal_wire!(X::MutCaseExt, X::MutCaseExt::new_big(a.clone()), X::MutCaseInline, X::MutCaseInline::new_big(a.clone()), ver, ord);
}

fn test_arrays(ver: XcdrVersion, ord: ByteOrder) {
    let leaves = [leaf(1, "one"), leaf(2, "two")];
    let grid = [[1, 2, 3], [4, 5, 6]];
    equal_wire!(
        X::ArrExt,
        X::ArrExt { a: Box::new(grid), s: Box::new("hi".into()), l: Some(Box::new(leaves.clone())) },
        X::ArrInline,
        X::ArrInline { a: grid, s: "hi".into(), l: Some(leaves.clone()) },
        ver,
        ord
    );
    equal_wire!(
        X::ArrExt,
        X::ArrExt { a: Box::new(grid), s: Box::new("hi".into()), l: None },
        X::ArrInline,
        X::ArrInline { a: grid, s: "hi".into(), l: None },
        ver,
        ord
    );
    equal_wire!(X::ArrCaseExt, X::ArrCaseExt::new_pair(leaves.clone()), X::ArrCaseInline, X::ArrCaseInline::new_pair(leaves.clone()), ver, ord);
}

fn test_recursion(ver: XcdrVersion, ord: ByteOrder) {
    // Node -> Wrap -> Node -> Wrap -> Node(leaf), and a three-long list.
    let deep = X::Node::new_as_leaf(leaf(3, "deep"));
    let inner = X::Node::new_as_wrap(X::Wrap { child: Box::new(deep) });
    let outer = X::Node::new_as_wrap(X::Wrap { child: Box::new(inner) });
    round_trip!(X::Node, outer, ver, ord);
    let got = X::Node::from_cdr(&outer.to_cdr(ver, ord).unwrap()).unwrap();
    let label = &got.as_as_wrap().unwrap().child.as_as_wrap().unwrap().child.as_as_leaf().unwrap().label;
    assert_eq!(label, "deep");

    let list = X::List {
        v: 1,
        next: Some(Box::new(X::List { v: 2, next: Some(Box::new(X::List { v: 3, next: None })) })),
    };
    round_trip!(X::List, list, ver, ord);
}

fn test_key_hash() {
    let a = leaf(7, "seven");
    let ke = X::KeyedExt { k: Box::new(a.clone()), data: 9 };
    let ki = X::KeyedInline { k: a, data: 1 };
    let want = ki.compute_key_hash().unwrap();
    assert_eq!(ke.compute_key_hash().unwrap(), want);
    let raw = ke.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little).unwrap();
    assert_eq!(X::KeyedExt::compute_key_hash_from_cdr(&raw).unwrap(), want);
}

fn test_left_out() {
    let (ver, ord) = (XcdrVersion::Xcdr2, ByteOrder::Little);
    // MutPartial is MutExt without `a`: `a` decodes to its default.
    let partial = X::MutPartial { c: vec![leaf(1, "c")] };
    let me = X::MutExt::from_cdr(&partial.to_cdr(ver, ord).unwrap()).unwrap();
    assert_eq!(*me.a, X::Leaf::default());
    assert!(me.b.is_none());
    assert_eq!(*me.c, vec![leaf(1, "c")]);

    // Discriminator 1 and no case member: `big` decodes to its default.
    let mut none = X::MutCaseNone::default();
    none.d = 1;
    let picked = X::MutCaseExt::from_cdr(&none.to_cdr(ver, ord).unwrap()).unwrap();
    assert_eq!(picked.d, 1);
    assert_eq!(picked.as_big(), Some(&X::Leaf::default()));

    // An external default case takes only the discriminators no other case does.
    none.d = 2;
    let by_default = X::MutDefaultExt::from_cdr(&none.to_cdr(ver, ord).unwrap()).unwrap();
    assert_eq!((by_default.d, by_default.as_small()), (2, Some(&0)));
    none.d = 9;
    let other = X::MutDefaultExt::from_cdr(&none.to_cdr(ver, ord).unwrap()).unwrap();
    assert_eq!((other.d, other.as_big()), (9, Some(&X::Leaf::default())));
}

// A case whose member is longer than it reads decodes as its inline twin's.
fn test_longer_case() {
    let longer = X::MutCaseLonger::new_big(X::LeafLonger { v: 1, label: "x".into(), extra: 5 });
    let raw = longer.to_cdr(XcdrVersion::Xcdr2, ByteOrder::Little).unwrap();
    let ext = X::MutCaseExt::from_cdr(&raw).map(|u| u.as_big().cloned());
    let inline = X::MutCaseInline::from_cdr(&raw).map(|u| u.as_big().cloned());
    assert_eq!(ext, inline);
}

// An exception is generated as a final struct with its members, and is an
// error.
fn test_exception(ver: XcdrVersion, ord: ByteOrder) {
    let (at, why) = (leaf(7, "here"), leaf(8, "why"));
    equal_wire!(
        X::Fault,
        X::Fault { code: 5, msg: "bad".into(), detail: Some(why.clone()), at: Box::new(at.clone()), trail: vec![1, 2, 3], seven: 7 },
        X::FaultInline,
        X::FaultInline { code: 5, msg: "bad".into(), detail: Some(why.clone()), at: at.clone(), trail: vec![1, 2, 3], seven: 7 },
        ver,
        ord
    );
    let fault = X::Fault::default();
    assert_eq!(fault.seven, 7);
    equal_wire!(X::Fault, fault, X::FaultInline, X::FaultInline::default(), ver, ord);
    let err: &dyn std::error::Error = &X::Fault::default();
    assert!(err.to_string().starts_with("X::Fault("));
}

fn main() {
    for ver in VERSIONS {
        for ord in ORDERS {
            test_same_wire(ver, ord);
            test_arrays(ver, ord);
            test_recursion(ver, ord);
            test_exception(ver, ord);
        }
    }
    test_key_hash();
    test_left_out();
    test_longer_case();
    println!("external Rust: all checks passed");
}
