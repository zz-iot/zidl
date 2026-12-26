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
    check(
        (Rich.Flags.FLAG_A, Rich.Flags.FLAG_B, Rich.Flags.FLAG_C, Rich.Flags.FLAG_D) == (1, 1 << 1, 1 << 9, 1 << 10),
        "bitmask values at their @position, else just after the one before",
    )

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

        # Extra struct: char, wchar, wstring, 2D long array, nested array typedef (3x2), octet[4], bitmask, @optional
        ex_in = Rich.Extra(
            ch="\u00e9",
            wch="\u03a9",
            wmsg="hello-\u2603-\U0001F600",
            matrix=[[1, 2], [3, 4]],
            nested_mat=[[1, 2], [3, 4], [5, 6]],
            raw4=b"\x01\x02\x03\x04",
            perm_flags=Rich.Flags.FLAG_A | Rich.Flags.FLAG_B,
            opt_num=14,
        )
        ex_out = Rich.Extra()
        check(sess.roundtrip_extra(ex_in, ex_out) == Rich.RC_OK, "roundtrip_extra OK")
        check(ex_out.ch == "\u00e9", f"extra.ch mismatch: {ex_out.ch!r}")
        check(ex_out.wch == "\u03a9", f"extra.wch mismatch: {ex_out.wch!r}")
        check(ex_out.wmsg == "hello-\u2603-\U0001F600", f"extra.wmsg mismatch: {ex_out.wmsg!r}")
        check(ex_out.matrix == [[2, 3], [4, 5]], f"extra.matrix mismatch: {ex_out.matrix!r}")
        check(ex_out.nested_mat == [[10, 20], [30, 40], [50, 60]], f"extra.nested_mat mismatch: {ex_out.nested_mat!r}")
        check(ex_out.raw4 == b"\x01\x02\x03\x04", f"extra.raw4 mismatch: {ex_out.raw4!r}")
        check(ex_out.perm_flags == (Rich.Flags.FLAG_A | Rich.Flags.FLAG_B), f"extra.perm_flags mismatch: {ex_out.perm_flags!r}")
        check(ex_out.opt_num == 42, f"extra.opt_num mismatch: {ex_out.opt_num!r}")

        # Embedded NUL rejection in both wstring and string (prevents silent truncation & cdr_free size mismatch)
        try:
            sess.roundtrip_extra(
                Rich.Extra(ch="A", wch="B", wmsg="a\x00bc", matrix=[[0, 0], [0, 0]], nested_mat=[[0, 0], [0, 0], [0, 0]], raw4=b"\x00\x00\x00\x00", perm_flags=Rich.Flags(0)),
                Rich.Extra(),
            )
            raise AssertionError("expected ValueError for embedded NUL in wstring")
        except ValueError:
            pass
        try:
            sess.set_config(Rich.Config(name="a\x00bc", threads=1, run_mode=Rich.Mode.MODE_IDLE, token=b""))
            raise AssertionError("expected ValueError for embedded NUL in string")
        except ValueError:
            pass

        # @optional = None round-trip
        ex_none = Rich.Extra(ch="A", wch="B", wmsg="", matrix=[[0, 0], [0, 0]], nested_mat=[[0, 0], [0, 0], [0, 0]], raw4=b"\x00\x00\x00\x00", perm_flags=Rich.Flags(0), opt_num=None)
        ex_none_out = Rich.Extra(opt_num=99)
        check(sess.roundtrip_extra(ex_none, ex_none_out) == Rich.RC_OK, "roundtrip_extra(None) OK")
        check(ex_none_out.opt_num is None, f"extra.opt_num should be None: {ex_none_out.opt_num!r}")

        # Scalar range checks + char/wchar marshaling
        check(
            sess.check_scalars(
                255, -32768, 4000000000, -9000000000000, 18000000000000000000,
                "\u00e9", "\u03a9", Rich.Flags.FLAG_A | Rich.Flags.FLAG_B,
            ) == Rich.RC_OK,
            "check_scalars boundary values OK",
        )
        for bad_args, exc_ty in (
            ((256, 0, 0, 0, 0, "a", "b", Rich.Flags(0)), OverflowError),
            ((-1, 0, 0, 0, 0, "a", "b", Rich.Flags(0)), OverflowError),
            ((0, 40000, 0, 0, 0, "a", "b", Rich.Flags(0)), OverflowError),
            ((0, 0, -1, 0, 0, "a", "b", Rich.Flags(0)), OverflowError),
            ((0, 0, 0, 0, 0, "ab", "b", Rich.Flags(0)), ValueError),
            ((0, 0, 0, 0, 0, "\u03a9", "b", Rich.Flags(0)), ValueError),
            ((0, 0, 0, 0, 0, "a", "ab", Rich.Flags(0)), ValueError),
            ((0, 0, 0, 0, 0, "a", "\U0001F600", Rich.Flags(0)), ValueError),
            ((0, 0, 0, 0, 0, "a", "b", 1 << 20), OverflowError),
        ):
            try:
                sess.check_scalars(*bad_args)
                raise AssertionError(f"expected {exc_ty.__name__} for {bad_args!r}")
            except exc_ty:
                pass

        # Entity out and inout parameters
        cloned_slot: list[Rich.Session | None] = [None]
        check(sess.clone_out(cloned_slot) == Rich.RC_OK, "clone_out OK")
        cloned = cloned_slot[0]
        check(isinstance(cloned, Rich.Session), f"clone_out produced Session, got {cloned!r}")
        assert cloned is not None
        check(Rich.Session.active_count() == 2, "active_count == 2 after clone_out")

        # Mutate cloned threads to 99, then swap_inout with sess (threads=8)
        check(cloned.set_config(Rich.Config(name="cloned", threads=99, run_mode=Rich.Mode.MODE_IDLE, token=b"")) == Rich.RC_OK, "set cloned cfg")
        inout_slot: list[Rich.Session | None] = [cloned]
        check(sess.swap_inout(inout_slot) == Rich.RC_OK, "swap_inout OK")
        check(inout_slot[0] is sess, f"swap_inout updated slot to sess, got {inout_slot[0]!r}")
        got_s = Rich.Config()
        check(sess.get_config(got_s) == Rich.RC_OK and got_s.threads == 99, "sess received cloned threads")
        check(cloned.destroy() == Rich.RC_OK, "destroy cloned OK")
        check(Rich.Session.active_count() == 1, "active_count == 1 after destroying clone")

        # Sequence + struct callback parameter trampoline
        received: list[tuple[list[int], str, int]] = []

        class MyDataListener(Rich.DataListener):
            def on_longs(self, vals: list[int], cfg: Rich.Config) -> None:
                received.append((list(vals), cfg.name, cfg.threads))

        check(sess.set_data_listener(MyDataListener()) == Rich.RC_OK, "set_data_listener OK")
        check(sess.emit_data([10, 20, 30]) == Rich.RC_OK, "emit_data OK")
        check(received == [([10, 20, 30], "beta", 99)], f"data listener mismatch: {received!r}")
        check(sess.set_data_listener(None) == Rich.RC_OK, "clear data listener OK")

        # Failed argument marshaling cleans up earlier prepared heap-allocated struct args (verified under Valgrind).
        try:
            sess.fail_cleanup_test(
                Rich.Config(name="should-not-leak", threads=1, run_mode=Rich.Mode.MODE_ACTIVE, token=b"heap-bytes"),
                256,
            )
            raise AssertionError("expected OverflowError in fail_cleanup_test")
        except OverflowError:
            pass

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
