"""An exception is generated as its final struct, deriving from Exception:
it encodes as its inline twin does and keeps its members' annotations."""

from __future__ import annotations

import sys


def main() -> int:
    sys.path.insert(0, sys.argv[1])
    sys.path.insert(0, sys.argv[2])

    import zidl_cdr
    import fixture

    X = fixture.X

    def fault() -> X.Fault:
        return X.Fault(code=5, msg="bad", detail=X.Leaf(8, "why"), at=X.Leaf(7, "here"), trail=[1, 2, 3], seven=7)

    def inline() -> X.FaultInline:
        return X.FaultInline(code=5, msg="bad", detail=X.Leaf(8, "why"), at=X.Leaf(7, "here"), trail=[1, 2, 3], seven=7)

    for version in (zidl_cdr.XcdrVersion.XCDR1, zidl_cdr.XcdrVersion.XCDR2):
        for order in (zidl_cdr.ByteOrder.LITTLE, zidl_cdr.ByteOrder.BIG):
            for got, want in ((fault(), inline()), (X.Fault(), X.FaultInline())):
                data = got.to_cdr(version=version, order=order)
                assert data == want.to_cdr(version=version, order=order), (version, order, got)
                assert X.Fault.from_cdr(data) == got, (version, order, got)

    # @default and @optional, as a struct's members take them.
    assert X.Fault().seven == 7 and X.Fault().detail is None
    try:
        raise fault()
    except X.Fault as e:
        assert isinstance(e, Exception) and e.code == 5
    print("external Python: all checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
