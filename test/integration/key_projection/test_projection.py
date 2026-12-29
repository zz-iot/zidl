"""Verify Python generated recursive key-only projection against independent vectors."""

from __future__ import annotations

import pathlib
import sys


def main() -> int:
    runtime_src = sys.argv[1]
    gen_dir = sys.argv[2]
    vectors_path = pathlib.Path(sys.argv[3])
    sys.path.insert(0, runtime_src)
    sys.path.insert(0, gen_dir)

    import zidl_cdr
    import shapes

    P = shapes.Projection

    def mutable(key: str) -> P.MDerived:
        return P.MDerived(ignored=99, key=key, tail=77)

    f = P.FDerived(ignored=99, id=42, middle=88, tail=77)
    a = P.ADerived(ignored=99, id=42, tail=77)
    m = mutable("blue")
    values = {
        "FDerived": f,
        "ADerived": a,
        "MDerived": m,
        "RootBridge": P.RootBridge(item=P.Bridge(before=11, inner=f, after=22), ignored=66),
        "RootInherited": P.RootInherited(item=P.InheritedBridge(before=11, inner=f, after=22), ignored=66),
        "RootMut": P.RootMut(item=P.MutBridge(before=11, inner=m, after=22), token=33, ignored=66),
        "RootArray": P.RootArray(
            values=[
                P.AppBridge(before=11, inner=mutable("blue")),
                P.AppBridge(before=33, inner=mutable("orange")),
            ],
            ignored=66,
        ),
        "RootSeq": P.RootSeq(
            values=[
                P.MutBridge(before=11, inner=mutable("blue"), after=22),
                P.MutBridge(before=33, inner=mutable("orange"), after=44),
            ],
            dynamic_values=[
                P.MutBridge(before=11, inner=mutable("blue"), after=22),
                P.MutBridge(before=33, inner=mutable("orange"), after=44),
            ],
            ignored=66,
        ),
    }

    checked = 0
    for line in vectors_path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        name, ver_s, be_s, full_hex, key_hex, hash_hex = line.split()
        version = int(ver_s)
        order = zidl_cdr.ByteOrder.BIG if be_s == "1" else zidl_cdr.ByteOrder.LITTLE
        obj = values[name]
        cls = type(obj)
        expected_hash = bytes.fromhex(hash_hex)

        assert obj.compute_key_hash() == expected_hash, f"object hash mismatch for {name}"

        for key_only, expected_hex in ((False, full_hex), (True, key_hex)):
            expected = bytes.fromhex(expected_hex)
            w = zidl_cdr.CdrWriter(version=version, order=order)
            w.write_encap_header(cls.EXTENSIBILITY)
            if key_only:
                obj.serialize_key(w)
            else:
                obj.serialize(w)
            encoded = w.to_bytes()
            assert encoded == expected, (
                f"wire bytes mismatch for {name} v{version} be={be_s} key={key_only}:\n"
                f"  got:      {encoded.hex()}\n"
                f"  expected: {expected.hex()}"
            )
            r = zidl_cdr.CdrReader.from_bytes(expected)
            decoded = cls.deserialize_key(r) if key_only else cls.deserialize(r)
            assert r.remaining == 0, f"reader extent mismatch for {name} key={key_only}"
            assert decoded.compute_key_hash() == expected_hash, f"decoded hash mismatch for {name}"
            assert cls.process_sample_from_cdr(expected, key_only=key_only) == expected_hash
            cb_hash = (
                cls.compute_key_hash_from_cdr_key_only(expected)
                if key_only
                else cls.compute_key_hash_from_cdr(expected)
            )
            assert cb_hash == expected_hash, f"callback hash mismatch for {name}"

            # Truncated payloads must be rejected cleanly, but in XCDR1 a
            # top-level appendable sample has no frame: one ending after its
            # keys, where a member does, is a writer's type with fewer members
            # (XTypes 1.3 §7.2.4.4.8), and keeps the key hash.
            frameless = version == 1 and not key_only and cls.EXTENSIBILITY == zidl_cdr.Extensibility.APPENDABLE
            for n in range(4, len(expected)):
                try:
                    got = cls.process_sample_from_cdr(expected[:n], key_only=key_only)
                except zidl_cdr.CdrError:
                    continue
                assert frameless and got == expected_hash, f"accepted truncated {name} key={key_only} len={n}"
        checked += 1

    assert checked == 24, f"expected 24 vectors (LE + BE), checked {checked}"
    print("Python key projection: all vectors passed (24 vectors)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
