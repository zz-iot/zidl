#!/usr/bin/env python3
"""Known-answer checks for the Python backend against xcdr_known_answer/vectors.txt."""

from __future__ import annotations

from pathlib import Path
import sys


def main() -> int:
    if len(sys.argv) != 4:
        print("usage: test_python.py <zidl_cdr_src_dir> <generated_dir> <vectors.txt>", file=sys.stderr)
        return 2
    runtime_src, gen_dir, vectors_path = sys.argv[1], sys.argv[2], Path(sys.argv[3])
    sys.path.insert(0, runtime_src)
    sys.path.insert(0, gen_dir)

    import zidl_cdr  # noqa: E402
    from ka import KA  # noqa: E402

    vectors: dict[tuple[str, int], bytes] = {}
    for line in vectors_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if parts[0] == "data":
            ver = 1 if parts[2] == "xcdr1" else 2
            vectors[(parts[1], ver)] = bytes.fromhex(parts[3])

    def encode(v: object, xcdr: int) -> bytes:
        w = zidl_cdr.CdrWriter(version=xcdr, order=zidl_cdr.ByteOrder.LITTLE)
        v.serialize(w)  # type: ignore[attr-defined]
        return w.to_bytes()

    def decode(cls: type, data: bytes, xcdr: int) -> object:
        r = zidl_cdr.CdrReader(data, version=xcdr, order=zidl_cdr.ByteOrder.LITTLE)
        v = cls.deserialize(r)  # type: ignore[attr-defined]
        if r.remaining != 0:
            raise AssertionError(f"trailing bytes: {r.remaining}")
        return v

    def check(name: str, cls: type, sample: object, xcdr: int, *, compare_bytes: bool) -> None:
        reference = vectors[(name, xcdr)]
        ours = encode(sample, xcdr)
        if compare_bytes:
            assert ours == reference, (
                f"{name} xcdr{xcdr} mismatch:\n  ours={ours.hex()}\n  ref ={reference.hex()}"
            )
        got = decode(cls, reference, xcdr)
        assert got == sample, f"{name} xcdr{xcdr} decoded value mismatch:\n  got={got!r}\n  exp={sample!r}"
        assert encode(got, xcdr) == ours, f"{name} xcdr{xcdr} re-encode mismatch"
        # In XCDR1 a top-level appendable sample has no frame: a prefix ending
        # where a member does is a writer's type with fewer members (XTypes 1.3
        # §7.2.4.4.8), and its value, the rest defaulted, encodes over it.
        for cut in range(len(reference)):
            try:
                got = decode(cls, reference[:cut], xcdr)
            except (zidl_cdr.CdrError, AssertionError):
                continue
            assert xcdr == 1 and cls.EXTENSIBILITY == zidl_cdr.Extensibility.APPENDABLE, (
                f"{name} xcdr{xcdr} accepted truncated {cut}-byte prefix")
            assert encode(got, xcdr)[:cut] == reference[:cut], f"{name} xcdr{xcdr} {cut}-byte prefix"

    def make_u(d: int) -> KA.U:
        u = KA.U()
        if d == 1:
            u.i = 7
        else:
            u.s = "u"
        return u

    prims = KA.Prims(
        s_long=[1, -2, 3],
        s_octet=bytes([1, 2, 3]),
        s_bool=[True, False],
        s_ll=[1, -1],
        s_dbl=[1.5],
        s_short=[7, -8, 9],
        a_long=[[1, 2], [3, 4]],
    )
    non_prims = KA.NonPrims(
        s_str=["a", "bc"],
        s_bstr=["xy", "z"],
        s_ubstr=["uv", "", "w"],
        s_enum=[KA.Color.GREEN, KA.Color.BLUE],
        s_bm=[KA.Flags.F0 | KA.Flags.F2, KA.Flags.F1],
        s_struct=[KA.Named("n1", 1), KA.Named("n2", 2)],
        s_astruct=[KA.NamedA("x")],
        s_union=[make_u(1), make_u(2)],
        t_seq=["t"],
    )
    nested = KA.Nested(
        s_seq=[[1, 2], [3]],
        s_tseq=[[4], []],
        s_seq_str=[["a"], ["b", "c"]],
        s_seq_struct=[[KA.Named("q", 1)]],
        s_arr=[[1, 2, 3], [4, 5, 6]],
        s_barr=[[7, 8, 9]],
    )
    arrays = KA.Arrays(
        a_str=["p", "q"],
        a_enum=[KA.Color.BLUE, KA.Color.RED],
        a_struct=[KA.Named("s1", 1), KA.Named("s2", 2)],
        a_str2=[["w", "x"], ["y", "z"]],
        a_tarr=[[1, 2, 3], [4, 5, 6]],
        a_seq=[[1], [2, 3]],
    )
    app = KA.App(
        np=non_prims,
        extra=[KA.Named("e", 5)],
    )
    mut = KA.Mut(
        s_str=["m"],
        s_long=[1, 2],
        s_octet=bytes([9]),
        s_ll=[5],
        s_short=[3],
        s_struct=[KA.Named("k", 4)],
        name="nm",
        a_long=[6, 7],
        a_struct=[KA.Named("a", 1), KA.Named("b", 2)],
        nest=nested,
    )

    for x in (1, 2):
        check("Prims", KA.Prims, prims, x, compare_bytes=True)
        check("NonPrims", KA.NonPrims, non_prims, x, compare_bytes=True)
        check("Nested", KA.Nested, nested, x, compare_bytes=True)
        check("Arrays", KA.Arrays, arrays, x, compare_bytes=True)
        check("App", KA.App, app, x, compare_bytes=True)
    check("Mut", KA.Mut, mut, 2, compare_bytes=False)
    print("xcdr_known_answer Python: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
