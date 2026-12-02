#!/usr/bin/env python3
"""End-to-end feature tests for zidl -b python generated code + zidl_cdr runtime."""

from __future__ import annotations

from decimal import Decimal
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import sys


def main() -> int:
    if len(sys.argv) != 4:
        print("usage: test_features.py <zidl_cdr_src_dir> <generated_dir> <decl_only_dir>", file=sys.stderr)
        return 2
    runtime_src, gen_dir, decl_dir = sys.argv[1], sys.argv[2], sys.argv[3]

    # 1. Verify --no-typesupport output imports cleanly with NO zidl_cdr on sys.path.
    probe = (
        f"import sys; sys.path.insert(0, {decl_dir!r});"
        "import features;"
        "assert 'zidl_cdr' not in sys.modules;"
        "d = features.PyFeat.Derived();"
        "assert d.version == 7 and d.count is None and len(d.entity_guid) == 16;"
        "assert features.PyFeat.MAGIC == 42 and features.PyFeat.TAG == 'zidl'"
    )
    subprocess.run([sys.executable, "-I", "-B", "-c", probe], check=True, env=dict(os.environ, PATH=""))

    # 2. Exercise full CDR + key-hash + CFT + negative cases.
    sys.path.insert(0, runtime_src)
    sys.path.insert(0, gen_dir)

    import zidl_cdr  # noqa: E402
    from features import PyFeat  # noqa: E402

    # Defaults + inheritance
    d0 = PyFeat.Derived()
    assert d0.tenant_id == 0
    assert d0.version == 7
    assert d0.count is None
    assert d0.note is None
    assert d0.entity_guid == b"\x00" * 16

    sample = PyFeat.Derived(
        tenant_id=101,
        version=9,
        name="alpha",
        count=55,
        note=None,
        label="hello-\u2603-\U0001F600",
        amount=Decimal("-12345678901234567890123456.78901"),
        entity_guid=bytes(range(16)),
        state=PyFeat.Status(99),  # unknown wire enum value!
        small=PyFeat.SmallEnum.B,
        perms=PyFeat.Perm.READ | PyFeat.Perm.EXEC,
        bit_flags=PyFeat.Bits(flag=True, mode=5, level=12),
        prim_map={1: 10, 2: 20},
        str_map={"k1": 100, "k2": 200},
    )

    for version in (zidl_cdr.XcdrVersion.XCDR1, zidl_cdr.XcdrVersion.XCDR2):
        for order in (zidl_cdr.ByteOrder.LITTLE, zidl_cdr.ByteOrder.BIG):
            raw = sample.to_cdr(version=version, order=order)
            decoded = PyFeat.Derived.from_cdr(raw)
            assert decoded == sample
            assert int(decoded.state) == 99
            assert str(decoded.amount) == "-12345678901234567890123456.78901"

            # Canonical key hash agreement across all entry points (full, from_cdr, key_only, checked).
            kh = sample.compute_key_hash()
            assert len(kh) == 16
            assert PyFeat.Derived.HAS_KEY is True
            assert PyFeat.Derived.KEY_HASH_FORCE_MD5 is True
            assert PyFeat.Derived.compute_key_hash_from_cdr(raw) == kh
            proj = PyFeat.Derived.project_key_from_cdr(raw)
            assert PyFeat.Derived.compute_key_hash_from_cdr_key_only(proj) == kh
            assert PyFeat.Derived.process_sample_from_cdr(raw, key_only=False) == kh
            assert PyFeat.Derived.process_sample_from_cdr(proj, key_only=True) == kh

            # Checked admission accepts 0..3 zero alignment padding bytes and rejects garbage.
            assert PyFeat.Derived.process_sample_from_cdr(raw + b"\x00\x00", key_only=False) == kh
            for bad_tail in (b"\x01", b"\x00\x00\x00\x00"):
                try:
                    PyFeat.Derived.process_sample_from_cdr(raw + bad_tail, key_only=False)
                    raise AssertionError("expected trailing-byte rejection")
                except zidl_cdr.CdrInvalidDataError:
                    pass

            # CFT get_field_from_cdr
            assert PyFeat.Derived.get_field_from_cdr(raw, "tenant_id") == 101
            assert PyFeat.Derived.get_field_from_cdr(raw, "name") == "alpha"
            assert PyFeat.Derived.get_field_from_cdr(raw, "count") == 55
            assert PyFeat.Derived.get_field_from_cdr(raw, "note") is None
            assert PyFeat.Derived.get_field_from_cdr(raw, "state") == 99
            assert PyFeat.Derived.get_field_from_cdr(raw, "unknown_field") is None

    # Short key (<= 16 bytes max): zero-padded, NOT MD5!
    sk = PyFeat.ShortKey(id=0x12345678, tag="BLUE", payload=999)
    assert PyFeat.ShortKey.KEY_HASH_FORCE_MD5 is False
    expected_sk_hash = bytes([0x12, 0x34, 0x56, 0x78, 0, 0, 0, 5, ord("B"), ord("L"), ord("U"), ord("E"), 0, 0, 0, 0])
    assert sk.compute_key_hash() == expected_sk_hash
    # Verify Derived key hash matches independent MD5 of canonical PLAIN_CDR2 BE bytes.
    kw_expected = struct.pack(">iI", 101, 6) + b"alpha\x00"
    assert sample.compute_key_hash() == hashlib.md5(kw_expected).digest()

    # Unions: BoolUnion, EnumUnion (appendable + default + multi-label), MutUnion (mutable)
    bu = PyFeat.BoolUnion()
    bu.no_val = "nope"
    assert bu.discriminator is False and bu.no_val == "nope"
    try:
        _ = bu.yes_val
        raise AssertionError("inactive arm should raise AttributeError")
    except AttributeError:
        pass
    assert PyFeat.BoolUnion.from_cdr(bu.to_cdr()) == bu

    eu = PyFeat.EnumUnion(PyFeat.Status(77), 3.5)
    assert eu.fallback == 3.5
    for ver in (1, 2):
        eu_dec = PyFeat.EnumUnion.from_cdr(eu.to_cdr(version=ver))
        assert eu_dec == eu and int(eu_dec.discriminator) == 77 and eu_dec.fallback == 3.5

    mu = PyFeat.MutUnion()
    mu.s = "mutable-arm"
    assert PyFeat.MutUnion.from_cdr(mu.to_cdr(version=2)) == mu
    try:
        mu.to_cdr(version=1)
        raise AssertionError("XCDR1 mutable union must fail")
    except zidl_cdr.CdrUnsupportedEncodingError:
        pass

    # Map duplicate key rejection
    w = zidl_cdr.CdrWriter(version=2, order=zidl_cdr.ByteOrder.LITTLE)
    w.write_encap_header(PyFeat.Derived.EXTENSIBILITY)
    with w.dheader():
        w.write_i32(1)  # tenant_id
        w.write_i32(7)  # version
        w.write_string("x")  # name
        w.write_bool(False)  # count
        w.write_bool(False)  # note
        w.write_wstring("")  # label
        w.write_fixed(31, 5, Decimal(0))  # amount
        w.write_raw_bytes(b"\x00" * 16)  # guid
        w.write_u32(0)  # status
        w.write_u8(0)  # small
        w.write_u16(0)  # perms
        w.write_u8(0)  # bits
        # prim_map with duplicate key 5
        w.write_u32(2)
        w.write_i32(5)
        w.write_i32(1)
        w.write_i32(5)
        w.write_i32(2)
        with w.dheader():
            w.write_u32(0)
    try:
        PyFeat.Derived.from_cdr(w.to_bytes())
        raise AssertionError("duplicate map key should be rejected")
    except zidl_cdr.CdrInvalidDataError:
        pass

    print("python_cdr features: all checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
