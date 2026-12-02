"""Integration test for @standalone context managers, @static ops, and
struct/sequence/scalar in/out/inout marshaling through the Python abi3 bridge.
"""
from __future__ import annotations

import sys

from mypkg.rich import Rich


def check(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(f"FAIL: {msg}")


def main() -> int:
    print("Python abi3 rich (@standalone + struct/seq marshaling) test:")

    check(Rich.Session.active_count() == 0, "initial active_count == 0")

    cfg = Rich.Config(name="alpha", threads=4, run_mode=Rich.Mode.MODE_ACTIVE, token=b"\xde\xad\xbe\xef")
    with Rich.Session.create(cfg) as sess:
        check(sess is not None, "Session.create returned Session")
        check(Rich.Session.active_count() == 1, "active_count == 1 inside with")

        got = Rich.Config()
        check(sess.get_config(got) == Rich.RC_OK, "get_config returned OK")
        check(got.name == "alpha", f"got.name == {got.name!r}")
        check(got.threads == 4, f"got.threads == {got.threads}")
        check(got.run_mode == Rich.Mode.MODE_ACTIVE, f"got.run_mode == {got.run_mode!r}")
        check(got.token == b"\xde\xad\xbe\xef", f"got.token == {got.token!r}")

        # Update config
        check(
            sess.set_config(Rich.Config(name="beta", threads=8, run_mode=Rich.Mode.MODE_ERROR, token=b"ok"))
            == Rich.RC_OK,
            "set_config returned OK",
        )
        got2 = Rich.Config()
        check(sess.get_config(got2) == Rich.RC_OK, "get_config 2 returned OK")
        check(got2.name == "beta" and got2.threads == 8 and got2.run_mode == Rich.Mode.MODE_ERROR and got2.token == b"ok",
              "updated config round-tripped")

        # StringSeq in -> out (reversed)
        out_strs: list[str] = []
        check(sess.echo_strings(["one", "two", "three"], out_strs) == Rich.RC_OK, "echo_strings OK")
        check(out_strs == ["three", "two", "one"], f"echo_strings mismatch: {out_strs!r}")

        # LongSeq inout
        nums = [1, 2, 3, -5]
        check(sess.double_longs(nums) == Rich.RC_OK, "double_longs OK")
        check(nums == [2, 4, 6, -10], f"double_longs mismatch: {nums!r}")

        # Scalar inout + string out
        ctr = [32]
        lbl = [""]
        check(sess.bump(ctr, lbl) == Rich.RC_OK, "bump OK")
        check(ctr == [42], f"bump counter mismatch: {ctr!r}")
        check(lbl == ["count=42"], f"bump label mismatch: {lbl!r}")

    # Exiting `with` ran @finalizer release() and retired the handle.
    check(Rich.Session.active_count() == 0, "active_count == 0 after with")
    check(sess.destroy() == Rich.RC_ALREADY_DELETED, "retired session returns RC_ALREADY_DELETED")

    # Explicit destroy() without `with`.
    sess2 = Rich.Session.create(Rich.Config(name="manual", threads=1, run_mode=Rich.Mode.MODE_IDLE, token=b""))
    assert sess2 is not None
    check(Rich.Session.active_count() == 1, "active_count == 1 for sess2")
    check(sess2.destroy() == Rich.RC_OK, "explicit destroy OK")
    check(Rich.Session.active_count() == 0, "active_count == 0 after explicit destroy")
    check(sess2.destroy() == Rich.RC_ALREADY_DELETED, "second destroy returns RC_ALREADY_DELETED")

    print("All Python abi3 rich integration tests passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
