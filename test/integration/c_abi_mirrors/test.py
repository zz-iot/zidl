"""Python's C-ABI binding round-trips mirrors.idl's types through the Zig
provider (provider.zig), as test.c does from C.

argv: the staged module directory and the zidl_cdr Python sources."""

from __future__ import annotations

import ctypes
import sys

sys.path.insert(0, sys.argv[1])
sys.path.insert(0, sys.argv[2])

import zidl_cdr  # noqa: E402
import mirrors  # noqa: E402
from mirrors import Mir  # noqa: E402

F128 = zidl_cdr.Float128


def same(got: object, want: object) -> None:
    """Asserts equality, naming the dataclass fields that differ."""
    if got == want:
        return
    fields = getattr(type(want), "__dataclass_fields__", {})
    diffs = [f"{k}: {getattr(got, k, None)!r} != {getattr(want, k)!r}" for k in fields if getattr(got, k, None) != getattr(want, k)]
    raise AssertionError("\n".join(diffs) or f"{got!r} != {want!r}")


def echo_handle() -> Mir.Echo:
    # The extension's runtime is exported (ZIDL_PY_EXPORT_RUNTIME): wrap the
    # provider's entity the way a factory operation would.
    lib = ctypes.PyDLL(mirrors._cmod.__file__)
    # The extension is built with --python-c-api-cdr-allocator: from here
    # on, the C values it allocates are counted.
    lib.test_mirrors_count_c_allocations()
    lib.test_mirrors_echo.restype = ctypes.c_void_p
    lib.zidl_py_rt_handle_new.restype = ctypes.py_object
    lib.zidl_py_rt_handle_new.argtypes = [ctypes.c_void_p]
    return Mir.Echo(lib.zidl_py_rt_handle_new(lib.test_mirrors_echo()))


def inner(s: str, n: int) -> Mir.Inner:
    return Mir.Inner(s=s, n=n)


def inners(n: int) -> list[Mir.Inner]:
    return [inner("odd" if i % 2 else "even", i * 10) for i in range(n)]


def mixeds() -> list[Mir.Mixed]:
    """Every case of Mixed, and both labels of the case that has two."""
    return [
        Mir.Mixed(1, -17),
        Mir.Mixed(2, inner("inside", 2)),
        Mir.Mixed(3, inner("inside", 3)),
        Mir.Mixed(4, "a string case"),
        Mir.Mixed(5, inners(3)),
        Mir.Mixed(6, [-3, -2, 1, 6]),
        Mir.Mixed(7, F128.from_bits(0x3FFF8 << 108)),
        Mir.Mixed(8, Mir.Plain(a=77, b=0xAB)),
        Mir.Mixed(9, Mir.Nothing()),
        Mir.Mixed(200, b"\x01\x02\x03"),
    ]


def holder(optionals: bool) -> Mir.Holder:
    h = Mir.Holder(
        name="holder",
        one_mixed=Mir.Mixed(2, inner("one", 1)),
        by_kind=Mir.ByKind(Mir.Kind.K_B, [inner("left", 1), inner("right", 2)]),
        the_flag=Mir.Flag(True, "yes!"),
        the_scalar=Mir.Scalar(2, 2.5),
        the_plain=Mir.Plain(a=5, b=6),
        aliased=inner("alias", 4),
        inners=inners(2),
        mixeds=mixeds(),
        mixed_seq=mixeds(),
        names=["first", "second"],
        mixed_pair=[Mir.Mixed(6, [9]), Mir.Mixed(200, b"\x07\x08\x09")],
    )
    if optionals:
        h.id = 9
        h.maybe_inner = inner("maybe", 3)
        h.maybe_s = "maybe s"
        h.maybe_nums = [1, 2]
        h.maybe_mixed = Mir.Mixed(4, "maybe mixed")
        h.maybe_kind = Mir.Kind.K_C
        h.maybe_mixeds = mixeds()
    return h


def node(depth: int, v: int) -> Mir.Node:
    kids = [] if depth == 0 else [node(depth - 1, v * 2), node(depth - 1, v * 2 + 1)]
    return Mir.Node(v=v, kids=kids, label="leaf" if depth == 0 else "branch")


def wide_child(optionals: bool) -> Mir.WideChild:
    return Mir.WideChild(
        v=F128.from_bits(0x3FFF << 112),
        tag="child",
        wides=[Mir.Wide(v=F128.from_bits(0x3F00 << 112), tag="one"), Mir.Wide(v=F128.from_bits(0x3F80 << 112), tag="two")],
        qs=[F128.from_bits(0x4000 << 112), F128.from_bits(0xC001 << 112)] if optionals else None,
    )


def bounded(optionals: bool, d: int) -> Mir.Bounded:
    box = {1: Mir.Boxed(1, "abcd"), 2: Mir.Boxed(2, [inner("p0", 1), inner("p1", 2)])}.get(d, Mir.Boxed(3, inners(2)))
    return Mir.Bounded(
        code="full",
        few=[-3, -2, 1],
        few_inners=inners(2),
        codes=["ab", "xyz"],
        maybe_code="maybe" if optionals else None,
        pair=[inner("left", 5), inner("right", 6)],
        nested=[[-3, -2], [-3]],
        box=box,
    )


# UTF-16 beyond ASCII: a BMP character and a surrogate pair (two units).
WIDE_TEXT = "wide \u03a9 \U0001d11e"


def texts(optionals: bool, d: int) -> Mir.Texts:
    wcase = {1: Mir.WideCase(1, "f\u00fcr"), 2: Mir.WideCase(2, WIDE_TEXT)}.get(d, Mir.WideCase(3, 42))
    return Mir.Texts(
        wcode="four",  # at the bound
        wtext=WIDE_TEXT,
        wpair=["left", "\u00e9t\u00e9"],
        wcodes=["ab", "\U0001d11e"],  # a pair, under the bound of 3
        maybe_wcode="maybe" if optionals else None,
        maybe_wtext="perhaps \u03a9" if optionals else None,
        wlist=["one", "\u4e8c"],
        wcase=wcase,
    )


def ext(optionals: bool, choice: int, depth: int) -> Mir.Ext:
    """Every @external member set, the @optional ones too with `optionals`
    (`depth` more links through `next`); `choice` selects Pointed's case."""
    return Mir.Ext(
        held=inner("held", 4),
        name="named",
        code="four",
        nums=[-3, -2, 1],
        trio=[-1, 0, 7],
        wide=F128.from_bits(0x3FFF << 112),
        wpair=[F128.from_bits(0x4000 << 112), F128.from_bits(0xC001 << 112)],
        maybe=inner("maybe", 9) if optionals else None,
        count=12 if optionals else None,
        choice={
            1: Mir.Pointed(1, inner("one", 1)),
            2: Mir.Pointed(2, "text"),
            3: Mir.Pointed(3, 42),
            5: Mir.Pointed(5, [F128.from_bits(0x3F00 << 112), F128.from_bits(0x3F80 << 112)]),
        }.get(choice, Mir.Pointed(4, [F128.from_bits(0x4000 << 112), F128.from_bits(0xC001 << 112)])),
        next=ext(optionals, choice % 5 + 1, depth - 1) if optionals and depth > 0 else None,
        solo=Mir.Lone(only=inner("only", 2) if optionals else None, tail=3),
    )


def main() -> None:
    echo = echo_handle()

    for m in mixeds():
        io = Mir.Mixed(m.discriminator, m._value)
        out = Mir.Mixed()
        assert echo.echo_mixed(m, io, out) == m, m
        assert out == m, (out, m)
        # The provider adds one to case `a`.
        expected = Mir.Mixed(1, m.a + 1) if m.discriminator == 1 else m
        assert io == expected, (io, expected)

    for b in [
        Mir.ByKind(Mir.Kind.K_A, Mir.Mixed(5, inners(2))),
        Mir.ByKind(Mir.Kind.K_B, [inner("l", 1), inner("r", 2)]),
        Mir.ByKind(Mir.Kind.K_C, None),
    ]:
        assert echo.echo_by_kind(b) == b, b
    for f in [Mir.Flag(True, "yes"), Mir.Flag(False, 42)]:
        assert echo.echo_flag(f) == f, f
    for s in [Mir.Scalar(1, -5), Mir.Scalar(2, -0.25)]:
        assert echo.echo_scalar(s) == s, s

    for optionals in [True, False]:
        h = holder(optionals)
        io = holder(optionals)
        out = Mir.Holder()
        same(echo.echo_holder(h, io, out), h)
        same(out, h)
        # The provider adds one to the plain member and to the base's id,
        # which it sets to 1 when unset.
        assert io.the_plain.a == h.the_plain.a + 1
        assert io.id == (1 if h.id is None else h.id + 1)
        io.the_plain.a = h.the_plain.a
        io.id = h.id
        same(io, h)

        w = wide_child(optionals)
        io = wide_child(optionals)
        out = Mir.WideChild()
        same(echo.echo_wide(w, io, out), w)
        same(out, w)
        assert isinstance(out.v, F128)
        # The provider doubles the base's value: 1 becomes 2.
        assert io.v == F128.from_bits(0x4000 << 112)
        io.v = w.v
        same(io, w)

    n = node(3, 1)
    assert echo.echo_node(n) == n
    bag = Mir.Bag(k=7, xs=inners(3))
    assert echo.echo_bag(bag) == bag

    # A value its case can't hold is refused, and the refusal holds no
    # reference to it.
    bad = object()
    before = sys.getrefcount(bad)
    for _ in range(50):
        try:
            echo.echo_flag(Mir.Flag(True, bad))
        except TypeError:
            pass
        else:
            raise AssertionError("a string case took a non-string")
    assert sys.getrefcount(bad) == before, (sys.getrefcount(bad), before)

    # A sequence element that fails to convert after its string did: the
    # string is freed (the allocator check below) and no reference is kept.
    bad_inner = Mir.Inner(s="converted first", n="not a number")
    before = sys.getrefcount(bad_inner)
    for _ in range(50):
        try:
            echo.echo_bag(Mir.Bag(k=1, xs=[inner("ok", 1), bad_inner]))
        except (TypeError, ValueError):
            pass
        else:
            raise AssertionError("a long member took a string")
    assert sys.getrefcount(bad_inner) == before, (sys.getrefcount(bad_inner), before)

    # Bounded strings and sequences, and an array typedef of mirrors.
    for optionals in [True, False]:
        for d in [1, 2, 3]:
            b = bounded(optionals, d)
            io = bounded(optionals, d)
            out = Mir.Bounded()
            same(echo.echo_bounded(b, io, out), b)
            same(out, b)
            # The provider adds one to the first bounded element.
            assert io.few[0] == b.few[0] + 1
            io.few[0] = b.few[0]
            same(io, b)

    # Wide strings, bounded and not, in every place a string goes.
    nm = Mir.Names(wcode="f\u00fcr", wtext=WIDE_TEXT, tail=77)
    same(echo.echo_names(nm), nm)
    for optionals in [True, False]:
        for d in [1, 2, 3]:
            t = texts(optionals, d)
            io = texts(optionals, d)
            out = Mir.Texts()
            same(echo.echo_texts(t, io, out), t)
            same(out, t)
            # The provider upper-cases the inout's first unit.
            assert io.wcode == "Four", io.wcode
            io.wcode = t.wcode
            same(io, t)

    # @external members and cases: C points at each value.
    for optionals in [True, False]:
        for choice in [1, 2, 3, 4, 5]:
            e = ext(optionals, choice, 2)
            io = ext(optionals, choice, 2)
            out = Mir.Ext()
            same(echo.echo_ext(e, io, out), e)
            same(out, e)
            # The provider adds one to what io's held points at.
            assert io.held.n == e.held.n + 1
            io.held.n = e.held.n
            same(io, e)

    lib = ctypes.PyDLL(mirrors._cmod.__file__)
    lib.test_mirrors_allocator_is_clean.restype = ctypes.c_bool
    del echo
    assert lib.test_mirrors_allocator_is_clean()
    print("python c_abi_mirrors: all checks passed")


main()
