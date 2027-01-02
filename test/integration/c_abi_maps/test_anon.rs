//! Rust's C-ABI binding passes anon.idl's anonymous maps through its Zig
//! provider (anon_provider.zig), as test_anon.c does from C; the crate
//! compiling is itself the check of the `Seen` listener's bridge.

use anon::An::*;
use std::collections::BTreeMap;

extern "C" {
    fn test_anon_bag() -> *mut core::ffi::c_void;
    fn test_anon_native_is_clean() -> bool;
}

fn main() {
    let bag = unsafe { Bag::from_raw_handle(test_anon_bag()) }.expect("provider handle");
    let m: BTreeMap<String, i32> = BTreeMap::from([("a".into(), 1), ("b".into(), 2)]);
    let mut io = m.clone();
    let mut o = BTreeMap::from([("stale".to_string(), 9)]);
    assert_eq!(bag.swap(&m, &mut io, &mut o), m);
    assert_eq!(o, m);
    let mut want = m.clone();
    want.insert("added".into(), 1);
    assert_eq!(io, want);
    drop((bag, m, io, o, want));
    assert!(unsafe { test_anon_native_is_clean() }, "provider results left allocated");
    println!("rust c_abi_maps anon: all checks passed");
}
