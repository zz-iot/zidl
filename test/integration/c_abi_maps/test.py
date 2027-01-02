"""Python's C-ABI binding round-trips maps.idl's maps through the Zig provider
(provider.zig), as test.c does from C.

argv: the staged module directory and the zidl_cdr Python sources."""

from __future__ import annotations

import ctypes
import sys

sys.path.insert(0, sys.argv[1])
sys.path.insert(0, sys.argv[2])

import maps  # noqa: E402
from maps import Mp  # noqa: E402


def echo_handle() -> Mp.Echo:
    # The extension's runtime is exported (ZIDL_PY_EXPORT_RUNTIME): wrap the
    # provider's entity the way a factory operation would.
    lib = ctypes.PyDLL(maps._cmod.__file__)
    # The extension is built with --python-c-api-cdr-allocator: from here
    # on, the C values it allocates are counted.
    lib.test_maps_count_c_allocations()
    lib.test_maps_echo.restype = ctypes.c_void_p
    lib.zidl_py_rt_handle_new.restype = ctypes.py_object
    lib.zidl_py_rt_handle_new.argtypes = [ctypes.c_void_p]
    return Mp.Echo(lib.zidl_py_rt_handle_new(lib.test_maps_echo()))


def main() -> None:
    echo = echo_handle()

    for d in [{"one": "1", "two": "2", "": "empty key"}, {}]:
        io = dict(d)
        out = {"stale": "replaced"}
        assert echo.echo_dict(d, io, out) == d
        assert out == d
        # The provider adds "added" => "yes".
        assert io == {**d, "added": "yes"}

    h = Mp.Holder(
        d={"k": "v"},
        p={1: Mp.Person(name="one", age=10), -2: Mp.Person(name="minus two", age=20)},
        counts={3: 9, 4: 16},
    )
    io = Mp.Holder(d=dict(h.d), p=dict(h.p), counts=dict(h.counts))
    out = Mp.Holder()
    assert echo.echo_holder(h, io, out) == h
    assert out == h
    assert io == Mp.Holder(
        d={**h.d, "added": "yes"},
        p={**h.p, 99: Mp.Person(name="new", age=1)},
        counts={**h.counts, 7: 49},
    )
    assert echo.echo_holder(Mp.Holder(), Mp.Holder(), Mp.Holder()) == Mp.Holder()

    for c, added in [
        (Mp.Choice(1, {"a": "b"}), Mp.Choice(1, {"a": "b", "added": "yes"})),
        (Mp.Choice(2, {"x": -1}), Mp.Choice(2, {"x": -1, "added": 1})),
        (Mp.Choice(5, 41), Mp.Choice(5, 42)),
    ]:
        io = Mp.Choice(c.discriminator, c._value if c.discriminator == 5 else dict(c._value))
        out = Mp.Choice()
        got = echo.echo_choice(c, io, out)
        assert (got.discriminator, got._value) == (c.discriminator, c._value)
        assert (out.discriminator, out._value) == (c.discriminator, c._value)
        assert (io.discriminator, io._value) == (added.discriminator, added._value)

    # A key that doesn't convert fails the call, freeing what was converted.
    try:
        echo.echo_dict({"fine": "x", 7: "not a string key"}, {}, {})
    except TypeError:
        pass
    else:
        raise AssertionError("a non-string key converted")

    lib = ctypes.PyDLL(maps._cmod.__file__)
    lib.test_maps_allocator_is_clean.restype = ctypes.c_bool
    del echo
    assert lib.test_maps_allocator_is_clean()
    print("python c_abi_maps: all checks passed")


main()
