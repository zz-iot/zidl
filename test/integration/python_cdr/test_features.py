#!/usr/bin/env python3
"""End-to-end feature tests for zidl -b python generated code + zidl_cdr runtime."""

from __future__ import annotations

import dataclasses
from decimal import Decimal
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import sys


def test_selection(types, cdr):
    from unittest import TestCase
    from unittest.mock import patch

    raises = TestCase().assertRaises
    frame = types.Frame(camera_id=123, jpeg_data=b"x" * 49152, version=6, flag=True)
    assert types.Frame.KEY_FIELD_MASK == 0b0101
    assert types.Frame.field_index("version") == 2
    assert types.Frame.field_index("missing") == -1
    assert types.Projection.field_index("from") == 8
    assert types.Projection.KEY_FIELD_MASK == 0
    assert not hasattr(types.MutableValue, "deserialize_selected")
    collision = types.Collision(id=10, field_index=23)
    assert types.Collision.from_cdr(collision.to_cdr()) == collision
    assert collision.compute_key_hash_from_cdr(collision.to_cdr()) == collision.compute_key_hash()

    def project(sample, mask, version, order):
        raw = sample.to_cdr(version=version, order=order)
        reader = cdr.CdrReader.from_bytes(memoryview(raw + b"sentinel"))
        result = sample.deserialize_selected(reader, mask)
        assert reader.read_raw_bytes(reader.remaining) == b"sentinel"
        return result

    for version in (1, 2):
        for order in (cdr.ByteOrder.BIG, cdr.ByteOrder.LITTLE):
            raw = frame.to_cdr(version=version, order=order)
            key = types.Frame(camera_id=123, version=6)
            writer = cdr.CdrWriter(version=version, order=order)
            writer.write_encap_header(frame.EXTENSIBILITY)
            frame.serialize_key(writer)
            with patch.object(cdr.CdrReader, "read_octet_sequence", side_effect=AssertionError):
                assert project(frame, frame.KEY_FIELD_MASK, version, order) == key
                assert project(frame, 0, version, order) == types.Frame()
                assert frame.compute_key_hash_from_cdr(raw) == frame.compute_key_hash()
                assert frame.project_key_from_cdr(raw) == writer.to_bytes()
            assert project(frame, 0xf, version, order) == frame
            assert frame.process_sample_from_cdr(writer.to_bytes(), True) == frame.compute_key_hash()

            # Structural skips can ignore an invalid boolean, checked admission cannot.
            bad = raw[:-1] + b"\x02"
            assert frame.deserialize_selected(cdr.CdrReader.from_bytes(bad), 1).camera_id == 123
            with raises(cdr.CdrInvalidDataError):
                frame.deserialize_selected(cdr.CdrReader.from_bytes(bad), 1 << frame.field_index("flag"))
            with raises(cdr.CdrInvalidDataError):
                frame.process_sample_from_cdr(bad)
            with raises(cdr.CdrTruncatedError):
                frame.deserialize_selected(cdr.CdrReader.from_bytes(raw[:-4]), 1)

            obj = types.Projection(
                lead=3, values=[1.25, 2.5],
                details=[types.Detail(note="ok", label="Ω"), types.Detail()],
                matrix=[[1, 2], [3, 4]], entries={"x": [4, 3], "y": []},
                choice=types.BoolUnion(False, "ignored"),
                state=types.EnumUnion(types.Status.WARN, "warning"),
                counter=1234, from_=99,
            )
            assert project(obj, 0, version, order) == types.Projection()
            assert project(obj, 1 << 8, version, order) == types.Projection(from_=99)
            assert project(obj, 0x1ff, version, order) == obj
            obj.values = []
            obj.counter = None
            assert project(obj, 1 << 8, version, order).from_ == 99
            # Inherited types use the full codec even for the empty mask.
            derived = types.Derived(tenant_id=17, name="inherited")
            assert derived.field_index("name") == -1
            assert project(derived, 0, version, order) == derived

    # Extra appendable members are skipped within the declared DHEADER.
    raw = bytearray(types.Projection(from_=42).to_cdr())
    struct.pack_into("<I", raw, 4, len(raw) - 8 + 4)
    reader = cdr.CdrReader.from_bytes(raw + b"moretail")
    assert types.Projection.deserialize_selected(reader, 1 << 8).from_ == 42
    assert reader.read_raw_bytes(4) == b"tail"
    # A frame holding only `lead` is a writer's type with only that member:
    # the rest take their defaults (XTypes 1.3 §7.2.4.4.8, Table 19).
    struct.pack_into("<I", raw, 4, 1)
    assert types.Projection.deserialize_selected(cdr.CdrReader.from_bytes(raw), 1 << 8) == types.Projection()
    # One that ends inside a member is malformed.
    struct.pack_into("<I", raw, 4, 2)
    with raises(cdr.CdrTruncatedError):
        types.Projection.deserialize_selected(cdr.CdrReader.from_bytes(raw), 0)

    # Selecting nothing skips the string, structurally; reading it checks
    # its bound.
    raw = bytearray(types.ShortKey(tag="abcd").to_cdr())
    struct.pack_into("<I", raw, 8, 6)
    assert types.ShortKey.deserialize_selected(cdr.CdrReader.from_bytes(raw), 0) == types.ShortKey()
    with raises(cdr.CdrBoundsError):
        types.ShortKey.deserialize(cdr.CdrReader.from_bytes(raw))

    envelope = types.Envelope(types.MutableValue(10), types.MutUnion(1, 11), 12)
    assert project(envelope, 4, 2, cdr.ByteOrder.LITTLE) == types.Envelope(tail=12)
    raw = bytearray(frame.to_cdr())
    # A member the selection skips is skipped structurally: the count over
    # its bound fails only on the bytes it names, which aren't there.
    struct.pack_into("<I", raw, 8, 49153)
    with raises(cdr.CdrTruncatedError):
        frame.deserialize_selected(cdr.CdrReader.from_bytes(raw), 1)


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
        "assert features.PyFeat.MAGIC == 42 and features.PyFeat.TAG == 'zidl';"
        "assert features.PyFeat.UTF8_TAG == 'caf\\u00e9-\\u03a9';"
        "cb = features.OuterMod.InnerMod.ChildBox(x=3, y='ok'); assert cb.x == 3 and cb.y == 'ok';"
        "assert hasattr(features, 'IfaceOnlyMod')"
    )
    subprocess.run([sys.executable, "-I", "-B", "-c", probe], check=True, env=dict(os.environ, PATH=""))

    # 2. Exercise full CDR + key-hash + CFT + negative cases.
    sys.path.insert(0, runtime_src)
    sys.path.insert(0, gen_dir)

    import zidl_cdr  # noqa: E402
    from features import PyFeat, OuterMod, IfaceOnlyMod  # noqa: E402

    test_selection(PyFeat, zidl_cdr)

    # UTF-8 constant preservation
    assert PyFeat.UTF8_TAG == "caf\u00e9-\u03a9"
    assert PyFeat.UTF8_TAG.encode("utf-8") == b"caf\xc3\xa9-\xce\xa9"

    # Nested module inheritance + skipped-interface-only module
    assert IfaceOnlyMod is not None
    child = OuterMod.InnerMod.ChildBox(x=123, y="nested")
    assert OuterMod.InnerMod.ChildBox.from_cdr(child.to_cdr()) == child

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
        state=PyFeat.Status.UNKNOWN,
        small=PyFeat.SmallEnum.B,
        perms=PyFeat.Perm.READ | PyFeat.Perm.EXEC,
        bit_flags=PyFeat.Bits(flag=True, mode=5, level=12, delta=-9),
        prim_map={1: 10, 2: 20},
        str_map={"k1": 100, "k2": 200},
    )

    for version in (zidl_cdr.XcdrVersion.XCDR1, zidl_cdr.XcdrVersion.XCDR2):
        for order in (zidl_cdr.ByteOrder.LITTLE, zidl_cdr.ByteOrder.BIG):
            raw = sample.to_cdr(version=version, order=order)
            decoded = PyFeat.Derived.from_cdr(raw)
            assert decoded == sample
            # A reader can't construct an enum value its type doesn't name
            # (XTypes 1.3 Table 18), though a writer can send one.
            unknown = dataclasses.replace(sample, state=PyFeat.Status(99))
            try:
                PyFeat.Derived.from_cdr(unknown.to_cdr(version=version, order=order))
                raise AssertionError("unknown enum value decoded")
            except zidl_cdr.CdrInvalidDataError:
                pass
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
        try:
            PyFeat.EnumUnion.from_cdr(eu.to_cdr(version=ver))
            raise AssertionError("unknown enum discriminator decoded")
        except zidl_cdr.CdrInvalidDataError:
            pass

    # Default arm setter picks an unclaimed discriminant (never an explicitly claimed label).
    eu_def = PyFeat.EnumUnion()
    eu_def.fallback = 9.25
    assert eu_def.discriminator == PyFeat.Status.UNKNOWN
    assert eu_def.fallback == 9.25
    assert PyFeat.EnumUnion.from_cdr(eu_def.to_cdr()) == eu_def

    tu_def = PyFeat.TriUnion()
    tu_def.d_val = 4.5
    assert tu_def.discriminator == PyFeat.TriState.TRI_C
    assert tu_def.d_val == 4.5
    assert PyFeat.TriUnion.from_cdr(tu_def.to_cdr()) == tu_def

    # Bitset field range validation + signed bitfield sign-extension
    for bad_bits in (
        PyFeat.Bits(flag=False, mode=8, level=0, delta=0),
        PyFeat.Bits(flag=False, mode=-1, level=0, delta=0),
        PyFeat.Bits(flag=False, mode=0, level=0, delta=16),
        PyFeat.Bits(flag=False, mode=0, level=0, delta=-17),
    ):
        try:
            bad_bits.serialize(zidl_cdr.CdrWriter())
            raise AssertionError(f"expected CdrBoundsError for {bad_bits!r}")
        except zidl_cdr.CdrBoundsError:
            pass

    mu = PyFeat.MutUnion()
    mu.s = "mutable-arm"
    assert PyFeat.MutUnion.from_cdr(mu.to_cdr(version=2)) == mu
    for order in (zidl_cdr.ByteOrder.LITTLE, zidl_cdr.ByteOrder.BIG):
        mu1 = mu.to_cdr(version=1, order=order)
        assert mu1[1] in (zidl_cdr.ENCAP_PL_CDR_BE, zidl_cdr.ENCAP_PL_CDR_LE), mu1[:4]
        assert PyFeat.MutUnion.from_cdr(mu1) == mu

    # Mutable union decode rejects mismatched arm member_id for decoded discriminator.
    wm = zidl_cdr.CdrWriter(version=2, order=zidl_cdr.ByteOrder.LITTLE)
    wm.write_encap_header(PyFeat.MutUnion.EXTENSIBILITY)
    with wm.dheader():
        with wm.emheader(0, must_understand=True):
            wm.write_i32(1)  # expects arm id 10 (i)
        with wm.emheader(20, must_understand=False):
            wm.write_string("wrong-arm")  # arm id 20 (s)
    try:
        PyFeat.MutUnion.from_cdr(wm.to_bytes())
        raise AssertionError("mismatched mutable union arm should fail")
    except zidl_cdr.CdrInvalidDataError:
        pass

    # Mutable union decode rejects payloads containing multiple arm members.
    wm2 = zidl_cdr.CdrWriter(version=2, order=zidl_cdr.ByteOrder.LITTLE)
    wm2.write_encap_header(PyFeat.MutUnion.EXTENSIBILITY)
    with wm2.dheader():
        with wm2.emheader(0, must_understand=True):
            wm2.write_i32(1)
        with wm2.emheader(10, must_understand=False):
            wm2.write_i32(42)
        with wm2.emheader(20, must_understand=False):
            wm2.write_string("extra-arm")
    try:
        PyFeat.MutUnion.from_cdr(wm2.to_bytes())
        raise AssertionError("multiple mutable union arms should fail")
    except zidl_cdr.CdrInvalidDataError:
        pass

    # char and wchar discriminator unions (explicit, multi-label, high-byte/BMP, default, mutable)
    for ver in (1, 2):
        cu_default = PyFeat.CharUnion()
        assert cu_default.discriminator == "a" and cu_default.a_val == 0
        assert PyFeat.CharUnion.from_cdr(cu_default.to_cdr(version=ver)) == cu_default

        cu_a = PyFeat.CharUnion("a", 123)
        cu_a_dec = PyFeat.CharUnion.from_cdr(cu_a.to_cdr(version=ver))
        assert cu_a_dec == cu_a and cu_a_dec.a_val == 123

        cu_hi = PyFeat.CharUnion("\xff", "high")
        cu_hi_dec = PyFeat.CharUnion.from_cdr(cu_hi.to_cdr(version=ver))
        assert cu_hi_dec == cu_hi and cu_hi_dec.b_val == "high"
        try:
            _ = cu_hi_dec.a_val
            raise AssertionError("inactive char union arm should raise AttributeError")
        except AttributeError:
            pass

        cu_other = PyFeat.CharUnion()
        cu_other.other = 2.5
        assert cu_other.discriminator == "\x00" and cu_other.other == 2.5
        cu_other_dec = PyFeat.CharUnion.from_cdr(cu_other.to_cdr(version=ver))
        assert cu_other_dec == cu_other and cu_other_dec.other == 2.5

        wu_default = PyFeat.WcharUnion()
        assert wu_default.discriminator == "x" and wu_default.x_val == 0
        assert PyFeat.WcharUnion.from_cdr(wu_default.to_cdr(version=ver)) == wu_default

        wu_omega = PyFeat.WcharUnion("\u03a9", "greek")
        wu_omega_dec = PyFeat.WcharUnion.from_cdr(wu_omega.to_cdr(version=ver))
        assert wu_omega_dec == wu_omega and wu_omega_dec.omega_val == "greek"
        try:
            _ = wu_omega_dec.x_val
            raise AssertionError("inactive wchar union arm should raise AttributeError")
        except AttributeError:
            pass

        wu_other = PyFeat.WcharUnion()
        wu_other.other = 3.5
        assert wu_other.discriminator == "\x00" and wu_other.other == 3.5
        wu_other_dec = PyFeat.WcharUnion.from_cdr(wu_other.to_cdr(version=ver))
        assert wu_other_dec == wu_other and wu_other_dec.other == 3.5

    mwu = PyFeat.MutWcharUnion("\u03a9", "mut-omega")
    mwu_dec = PyFeat.MutWcharUnion.from_cdr(mwu.to_cdr(version=2))
    assert mwu_dec == mwu and mwu_dec.omega_val == "mut-omega"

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
        w.write_u16(0)  # bits (13 bits -> 2 bytes)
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
