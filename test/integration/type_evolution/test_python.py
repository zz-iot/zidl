#!/usr/bin/env python3
"""Generated Python codecs against the type-evolution vectors (README.md)."""

from __future__ import annotations

import sys


def main() -> int:
    if len(sys.argv) != 4:
        print("usage: test_python.py <zidl_cdr_src> <generated_dir> <vectors.txt>", file=sys.stderr)
        return 2
    sys.path.insert(0, sys.argv[1])
    sys.path.insert(0, sys.argv[2])

    import zidl_cdr  # noqa: E402
    from evolution import TypeEvolution as E  # noqa: E402

    def decode(name: str, data: bytes, selected: bool):
        cls = getattr(E, name)
        r = zidl_cdr.CdrReader.from_bytes(data)
        if selected:
            return cls.deserialize_selected(r, (1 << 64) - 1), r
        return cls.deserialize(r), r

    def round_trip(name: str, data: bytes, selected: bool) -> bytes:
        cls = getattr(E, name)
        v, r = decode(name, data, selected)
        w = zidl_cdr.CdrWriter(version=r.version, order=r.order)
        w.write_encap_header(cls.EXTENSIBILITY)
        v.serialize(w)
        return w.to_bytes()

    count = 0
    for line in open(sys.argv[3]):
        name, version, writer, reader, input_hex, expected_hex = line.split()
        data = bytes.fromhex(input_hex)
        # The writer's own type reads its value whole: the input up to its
        # padding, which no options bits mark when written again.
        end = zidl_cdr.payload_end(data)
        assert round_trip(writer, data, False) == data[:2] + b"\0\0" + data[4:end], f"{name} v{version}: {writer}"
        modes = [False, True] if hasattr(getattr(E, reader), "deserialize_selected") else [False]
        for selected in modes:
            what = f"{name} v{version}: {reader} selected={selected}"
            if expected_hex == "ERR":
                try:
                    decode(reader, data, selected)
                except zidl_cdr.CdrError:
                    continue
                raise AssertionError(f"{what} accepted")
            assert round_trip(reader, data, selected) == bytes.fromhex(expected_hex), what
        count += 1
    assert count > 40, count
    print("type evolution Python: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
