//! Rust's C-ABI binding round-trips ifaces.idl's values through the Zig
//! provider (provider.zig), as test.c does from C: an entity inside a value
//! comes back as the same handle, and `Node::nil()` as the provider's nil.

use ifaces::Ci::*;
use std::collections::BTreeMap;

extern "C" {
    fn test_ifaces_registry() -> *mut core::ffi::c_void;
    fn test_ifaces_nils_seen() -> u32;
    fn test_ifaces_allocator_is_clean() -> bool;
    fn test_ifaces_count_c_allocations();
}

fn named(a: &Node, b: &Node) -> Nodes {
    BTreeMap::from([("a".to_string(), a.clone()), ("b".to_string(), b.clone()), ("none".to_string(), Node::nil())])
}

fn desc(a: &Node, b: &Node) -> Desc {
    Desc { base: a.clone(), kids: vec![b.clone(), Node::nil()], named: named(a, b), pair: [b.clone(), Node::nil()], tag: 5 }
}

fn main() {
    // The bindings are built with --rust-c-api-cdr-allocator: from here on,
    // the C values they allocate are counted.
    unsafe { test_ifaces_count_c_allocations() };
    let reg = unsafe { Registry::from_raw_handle(test_ifaces_registry()) }.expect("provider handle");
    let a = reg.make(1).expect("make 1");
    let b = reg.make(2).expect("make 2");
    assert!(a != b && a.id() == 1 && b.id() == 2);

    let nils = unsafe { test_ifaces_nils_seen() };
    let mut io = desc(&a, &b);
    let mut o = Desc::default();
    assert_eq!(reg.echo_desc(&desc(&a, &b), &mut io, &mut o), desc(&a, &b));
    assert_eq!(o, desc(&a, &b));
    // nil stayed the provider's nil: pair[1] and named["none"].
    assert_eq!(unsafe { test_ifaces_nils_seen() } - nils, 2);
    assert!(io.tag == 6 && io.kids.len() == 3 && io.kids[2] == a);
    assert!(io.named.len() == 4 && io.named["base"] == a && io.pair[1] == b);

    let nodes = named(&a, &b);
    let mut nio = nodes.clone();
    let mut no = BTreeMap::from([("stale".to_string(), a.clone())]);
    assert_eq!(reg.echo_nodes(&nodes, &mut nio, &mut no), nodes);
    assert_eq!(no, nodes);
    assert!(nio.len() == 4 && nio["made"].id() == 42);

    let one = Pick::new_one(a.clone());
    let mut pio = one.clone();
    let mut po = Pick::default();
    assert_eq!(reg.echo_pick(&one, &mut pio, &mut po), one);
    assert_eq!(po, one);
    assert_eq!(pio.as_one().map(|n| n.id()), Some(101));

    let many = Pick::new_many(vec![a.clone(), b.clone()]);
    let mut mio = Pick::new_many(Vec::new());
    assert_eq!(reg.echo_pick(&many, &mut mio, &mut po), many);
    assert_eq!(po, many);
    assert_eq!(mio.as_many().map(|v| v.iter().map(Node::id).collect::<Vec<_>>()), Some(vec![7]));

    drop((a, b, io, o, nodes, nio, no, one, pio, po, many, mio));
    assert!(unsafe { test_ifaces_allocator_is_clean() }, "C values left allocated");
    println!("rust c_abi_interfaces: all checks passed");
}
