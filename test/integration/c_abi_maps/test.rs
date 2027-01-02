//! Rust's C-ABI binding round-trips maps.idl's maps through the Zig provider
//! (provider.zig), as test.c does from C.

use maps::Mp::*;
use std::collections::BTreeMap;

extern "C" {
    fn test_maps_echo() -> *mut core::ffi::c_void;
    fn test_maps_allocator_is_clean() -> bool;
    fn test_maps_count_c_allocations();
}

fn dict(pairs: &[(&str, &str)]) -> Dict {
    pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
}

fn person(name: &str, age: i32) -> Person {
    Person { name: name.into(), age }
}

fn main() {
    // The bindings are built with --rust-c-api-cdr-allocator: from here on,
    // the C values they allocate are counted.
    unsafe { test_maps_count_c_allocations() };
    let echo = unsafe { Echo::from_raw_handle(test_maps_echo()) }.expect("provider handle");

    for d in [dict(&[("one", "1"), ("two", "2"), ("", "empty key")]), Dict::new()] {
        let mut io = d.clone();
        let mut out = Dict::new();
        assert_eq!(echo.echo_dict(&d, &mut io, &mut out), d);
        assert_eq!(out, d);
        // The provider adds "added" => "yes".
        let mut want = d.clone();
        want.insert("added".into(), "yes".into());
        assert_eq!(io, want);
    }

    let h = Holder {
        d: dict(&[("k", "v")]),
        p: BTreeMap::from([(1, person("one", 10)), (-2, person("minus two", 20))]),
        counts: BTreeMap::from([(3, 9), (4, 16)]),
    };
    let mut io = h.clone();
    let mut out = Holder::default();
    assert_eq!(echo.echo_holder(&h, &mut io, &mut out), h);
    assert_eq!(out, h);
    let mut want = h.clone();
    want.d.insert("added".into(), "yes".into());
    want.p.insert(99, person("new", 1));
    want.counts.insert(7, 49);
    assert_eq!(io, want);
    assert_eq!(echo.echo_holder(&Holder::default(), &mut Holder::default(), &mut out), Holder::default());

    for (c, added) in [
        (Choice::new_d(dict(&[("a", "b")])), Choice::new_d(dict(&[("a", "b"), ("added", "yes")]))),
        (
            Choice::new_scores(BTreeMap::from([("x".to_string(), -1)])),
            Choice::new_scores(BTreeMap::from([("x".to_string(), -1), ("added".to_string(), 1)])),
        ),
        (Choice::new_n(41), Choice::new_n(42)),
    ] {
        let mut io = c.clone();
        let mut out = Choice::default();
        assert_eq!(echo.echo_choice(&c, &mut io, &mut out), c);
        assert_eq!(out, c);
        assert_eq!(io, added);
    }

    drop(echo);
    assert!(unsafe { test_maps_allocator_is_clean() }, "a C ABI block or provider result leaked");
    println!("rust c_abi_maps: all checks passed");
}
