#!/usr/bin/env python3
"""Generated Python mutable codecs against the independent vectors (README.md)."""

from __future__ import annotations

from pathlib import Path
import sys


def main() -> int:
    if len(sys.argv) != 5:
        print("usage: test_python.py <zidl_cdr_src> <generated_dir> <vectors.txt> <reference.txt>", file=sys.stderr)
        return 2
    sys.path.insert(0, sys.argv[1])
    sys.path.insert(0, sys.argv[2])

    import zidl_cdr  # noqa: E402
    from shapes import MutableWire  # noqa: E402

    def decode(cls: type, key: bool, data: bytes) -> object:
        r = zidl_cdr.CdrReader.from_bytes(data)
        v = cls.deserialize_key(r) if key else cls.deserialize(r)  # type: ignore[attr-defined]
        if r.pos != len(data):
            raise AssertionError(f"{cls.__name__}: reader stopped at {r.pos} of {len(data)}")
        return v

    def encode(v: object, key: bool, header: bytes) -> bytes:
        r = zidl_cdr.parse_encapsulation(header)
        w = zidl_cdr.CdrWriter(version=r.version, order=r.order)
        w.write_encap_header(v.EXTENSIBILITY)  # type: ignore[attr-defined]
        (v.serialize_key if key else v.serialize)(w)  # type: ignore[attr-defined]
        return w.to_bytes()

    # Each input decodes to a value writing `exact` again, skips whole, and
    # fails to decode when truncated.
    def check(name: str, key: bool, exact: bytes, other: bytes) -> None:
        cls = getattr(MutableWire, name)
        for data in (exact, other):
            v = decode(cls, key, data)
            if encode(v, key, exact) != exact:
                raise AssertionError(f"{name}: wire bytes")
            if not key:
                r = zidl_cdr.CdrReader.from_bytes(data)
                cls._skip_cdr(r)
                if r.pos != len(data):
                    raise AssertionError(f"{name}: skip stopped at {r.pos}")
            for n in range(4, len(data)):
                try:
                    decode(cls, key, data[:n])
                except zidl_cdr.CdrError:
                    continue
                raise AssertionError(f"{name}: accepted truncation at {n}")

    exact: dict[tuple[str, str, str, str], bytes] = {}
    rows = 0
    for line in Path(sys.argv[3]).read_text(encoding="utf-8").splitlines():
        f = line.split()
        key = f[0] == "SampleKey"
        exact[(f[0], f[1], f[2], f[3])] = bytes.fromhex(f[4])
        check("Sample" if key else f[0], key, bytes.fromhex(f[4]), bytes.fromhex(f[5]))
        rows += 1
    if rows != 48:
        raise AssertionError(f"vector count {rows}")
    refs = 0
    for line in Path(sys.argv[4]).read_text(encoding="utf-8").splitlines():
        f = line.split()
        check(f[0], False, exact[(f[0], f[1], f[2], f[3])], bytes.fromhex(f[4]))
        refs += 1
    if refs != 36:
        raise AssertionError(f"reference count {refs}")

    # A decoded XCDR1 sample has its values, including an array union arm.
    wrapper = decode(MutableWire.Wrapper, False, exact[("Wrapper", "6", "1", "0")])
    if list(wrapper.pick.grid) != [0x0102030405060708, 9] or wrapper.other is not None:  # type: ignore[attr-defined]
        raise AssertionError("Wrapper XCDR1 values")

    # PID_IGNORE is skipped even with FLAG_MUST_UNDERSTAND.
    ignored = bytes.fromhex("00030000" "037f0400deadbeef" "0000010001000000" "010008000000000000000040" "023f0000")
    leaf = decode(MutableWire.Leaf, False, ignored)
    if leaf.tag != 1 or leaf.value != 2.0:  # type: ignore[attr-defined]
        raise AssertionError("Leaf after PID_IGNORE")

    # An unknown must-understand member makes a sample unreadable.
    unknown = bytes.fromhex("00030000" "0000010001000000" "3452040000000000" "027f0000")
    try:
        decode(MutableWire.Leaf, False, unknown)
    except zidl_cdr.CdrInvalidDataError:
        pass
    else:
        raise AssertionError("accepted an unknown must-understand member")

    print("Python mutable wire vectors passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
