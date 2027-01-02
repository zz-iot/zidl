"""Python's C-ABI binding round-trips ifaces.idl's values through the Zig
provider (provider.zig), as test.c does from C: an entity inside a value
comes back as the same object (the binding's identity cache), and None as
None, the provider's nil.

argv: the staged module directory and the zidl_cdr Python sources."""

from __future__ import annotations

import ctypes
import sys

sys.path.insert(0, sys.argv[1])
sys.path.insert(0, sys.argv[2])

import ifaces  # noqa: E402
from ifaces import Ci  # noqa: E402

lib = ctypes.PyDLL(ifaces._cmod.__file__)
lib.test_ifaces_registry.restype = ctypes.c_void_p
lib.test_ifaces_nils_seen.restype = ctypes.c_uint32
lib.test_ifaces_allocator_is_clean.restype = ctypes.c_bool
lib.zidl_py_rt_handle_new.restype = ctypes.py_object
lib.zidl_py_rt_handle_new.argtypes = [ctypes.c_void_p]


def named(a: Ci.Node, b: Ci.Node) -> dict[str, Ci.Node | None]:
    return {"a": a, "b": b, "none": None}


def desc(a: Ci.Node, b: Ci.Node) -> Ci.Desc:
    return Ci.Desc(base=a, kids=[b, None], named=named(a, b), pair=[b, None], tag=5)


def same(d: Ci.Desc, a: Ci.Node, b: Ci.Node) -> bool:
    return (
        d.base is a
        and len(d.kids) == 2 and d.kids[0] is b and d.kids[1] is None
        and d.named.keys() == {"a", "b", "none"}
        and d.named["a"] is a and d.named["b"] is b and d.named["none"] is None
        and d.pair[0] is b and d.pair[1] is None and d.tag == 5
    )


def main() -> None:
    # The extension is built with --python-c-api-cdr-allocator: from here
    # on, the C values it allocates are counted.
    lib.test_ifaces_count_c_allocations()
    # The extension's runtime is exported (ZIDL_PY_EXPORT_RUNTIME): wrap the
    # provider's entity the way a factory operation would.
    reg = Ci.Registry(lib.zidl_py_rt_handle_new(lib.test_ifaces_registry()))
    a, b = reg.make(1), reg.make(2)
    assert a is not None and b is not None and a is not b
    assert a.id() == 1 and b.id() == 2

    nils = lib.test_ifaces_nils_seen()
    io, o = desc(a, b), Ci.Desc()
    assert same(reg.echo_desc(desc(a, b), io, o), a, b)
    assert same(o, a, b)
    # None became the provider's nil: pair[1] and named["none"].
    assert lib.test_ifaces_nils_seen() - nils == 2
    assert io.tag == 6 and len(io.kids) == 3 and io.kids[2] is a
    assert len(io.named) == 4 and io.named["base"] is a and io.pair[1] is b

    nodes = named(a, b)
    nio, no = dict(nodes), {"stale": a}
    assert reg.echo_nodes(nodes, nio, no) == nodes
    assert no == nodes
    assert len(nio) == 4 and nio["made"].id() == 42

    one = Ci.Pick(1, a)
    pio, po = Ci.Pick(1, a), Ci.Pick()
    r = reg.echo_pick(one, pio, po)
    assert r.discriminator == 1 and r.one is a and po.one is a
    assert pio.discriminator == 1 and pio.one.id() == 101

    many = Ci.Pick(2, [a, b])
    mio = Ci.Pick(2, [])
    r = reg.echo_pick(many, mio, po)
    assert r.discriminator == 2 and len(r.many) == 2 and r.many[1] is b and po.many[0] is a
    assert len(mio.many) == 1 and mio.many[0].id() == 7

    del a, b, io, o, nodes, nio, no, one, pio, po, many, mio, r
    assert lib.test_ifaces_allocator_is_clean(), "C values left allocated"
    print("python c_abi_interfaces: all checks passed")


main()
