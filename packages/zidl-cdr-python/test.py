#!/usr/bin/env python3
"""Unit, independent wire-vector, negative, and reproducible-packaging tests for zidl-cdr-python."""

from __future__ import annotations

from decimal import Decimal
import hashlib
import os
from pathlib import Path
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile

PACKAGE = Path(__file__).resolve().parent
SRC_ROOT = PACKAGE / "src"
if str(SRC_ROOT) not in sys.path:
    sys.path.insert(0, str(SRC_ROOT))

import zidl_cdr  # noqa: E402
from zidl_cdr import (  # noqa: E402
    API_LEVEL,
    ByteOrder,
    CdrBoundsError,
    CdrInvalidDataError,
    CdrReader,
    CdrTruncatedError,
    CdrUnsupportedEncodingError,
    CdrWriter,
    ENCAP_CDR1_BE,
    ENCAP_CDR1_LE,
    ENCAP_CDR2_BE,
    ENCAP_CDR2_LE,
    ENCAP_D_CDR2_BE,
    ENCAP_D_CDR2_LE,
    ENCAP_PL_CDR2_BE,
    ENCAP_PL_CDR2_LE,
    ENCAP_PL_CDR_BE,
    ENCAP_PL_CDR_LE,
    Extensibility,
    KeyHashWriter,
    XcdrVersion,
    compute_key_hash,
    decode_fixed,
    encode_fixed,
    encapsulation_id,
    fixed_byte_count,
    parse_encapsulation,
    require_api,
)


def _wire_u32_le(*words: int) -> bytes:
    return b"".join(struct.pack("<I", w & 0xFFFFFFFF) for w in words)


class TryConstructTests(unittest.TestCase):
    def test_trimmed_strings_keep_whole_characters(self) -> None:
        for order in (ByteOrder.LITTLE, ByteOrder.BIG):
            w = CdrWriter(version=XcdrVersion.XCDR2, order=order)
            w.write_string("ab\u00e9")
            w.write_wstring("a\U0001F600")
            w.write_string("abcd")
            w.write_wstring("ab")
            r = CdrReader(w.to_bytes(), version=XcdrVersion.XCDR2, order=order)
            self.assertEqual(r.read_string_trimmed(3), "ab")
            self.assertEqual(r.read_wstring_trimmed(2), "a")
            start = r.pos
            self.assertEqual(r.read_string_trimmed(2), "ab")
            self.assertEqual(r.read_wstring_trimmed(4), "ab")
            r.rewind(start)
            self.assertEqual(r.read_string_trimmed(8), "abcd")
            with self.assertRaises(ValueError):
                r.rewind(r.end + 1)

    def test_trimmed_string_rejects_malformed_tail(self) -> None:
        # The dropped tail has to be valid UTF-8 too, as an untrimmed read.
        data = struct.pack("<I", 5) + b"ab\xff\xff\x00"
        r = CdrReader(data, version=XcdrVersion.XCDR2, order=ByteOrder.LITTLE)
        start = r.pos
        with self.assertRaises(CdrInvalidDataError):
            r.read_string_trimmed(2)
        self.assertEqual(r.pos, start)

    def test_cannot_construct_errors(self) -> None:
        self.assertTrue(issubclass(zidl_cdr.CdrUnknownEnumeratorError, CdrInvalidDataError))
        self.assertEqual(zidl_cdr.CANNOT_CONSTRUCT_ERRORS, (CdrBoundsError, zidl_cdr.CdrUnknownEnumeratorError))


class ApiAndEncapsulationTests(unittest.TestCase):
    def test_require_api(self) -> None:
        self.assertEqual(API_LEVEL, 5)
        require_api(5)
        require_api(4)
        require_api(3)
        require_api(2)
        require_api(1)
        for bad in (0, -1, API_LEVEL + 1, True, False):
            with self.assertRaises(RuntimeError):
                require_api(bad)  # type: ignore[arg-type]

    def test_encapsulation_roundtrip_and_errors(self) -> None:
        expected = [
            (XcdrVersion.XCDR1, ByteOrder.BIG, Extensibility.FINAL, False, ENCAP_CDR1_BE),
            (XcdrVersion.XCDR1, ByteOrder.LITTLE, Extensibility.FINAL, False, ENCAP_CDR1_LE),
            (XcdrVersion.XCDR1, ByteOrder.BIG, Extensibility.MUTABLE, True, ENCAP_PL_CDR_BE),
            (XcdrVersion.XCDR1, ByteOrder.LITTLE, Extensibility.MUTABLE, True, ENCAP_PL_CDR_LE),
            (XcdrVersion.XCDR2, ByteOrder.BIG, Extensibility.FINAL, False, ENCAP_CDR2_BE),
            (XcdrVersion.XCDR2, ByteOrder.LITTLE, Extensibility.FINAL, False, ENCAP_CDR2_LE),
            (XcdrVersion.XCDR2, ByteOrder.BIG, Extensibility.APPENDABLE, False, ENCAP_D_CDR2_BE),
            (XcdrVersion.XCDR2, ByteOrder.LITTLE, Extensibility.APPENDABLE, False, ENCAP_D_CDR2_LE),
            (XcdrVersion.XCDR2, ByteOrder.BIG, Extensibility.MUTABLE, False, ENCAP_PL_CDR2_BE),
            (XcdrVersion.XCDR2, ByteOrder.LITTLE, Extensibility.MUTABLE, False, ENCAP_PL_CDR2_LE),
        ]
        for ver, order, ext, pl, expected_id in expected:
            self.assertEqual(encapsulation_id(ver, order, ext, pl_cdr=pl), expected_id)
            raw = bytes(((expected_id >> 8) & 0xFF, expected_id & 0xFF, 0, 0))
            parsed = parse_encapsulation(raw)
            self.assertEqual(parsed.id, expected_id)
            self.assertEqual(parsed.version, ver)
            self.assertEqual(parsed.order, order)
            self.assertEqual(parsed.is_pl_cdr, pl)

        # XCDR1 serializes a mutable type as a parameter list.
        self.assertEqual(encapsulation_id(XcdrVersion.XCDR1, ByteOrder.LITTLE, Extensibility.MUTABLE), ENCAP_PL_CDR_LE)
        self.assertEqual(encapsulation_id(XcdrVersion.XCDR1, ByteOrder.BIG, Extensibility.MUTABLE), ENCAP_PL_CDR_BE)
        with self.assertRaises(CdrUnsupportedEncodingError):
            encapsulation_id(XcdrVersion.XCDR2, ByteOrder.LITTLE, Extensibility.MUTABLE, pl_cdr=True)
        for n in range(4):
            with self.assertRaises(CdrTruncatedError):
                parse_encapsulation(b"\x00" * n)
        for bad_id in (0x0004, 0x0005, 0x000C, 0xFFFF):
            with self.assertRaises(CdrInvalidDataError):
                parse_encapsulation(bytes((bad_id >> 8, bad_id & 0xFF, 0, 0)))


class PrimitiveAndAlignmentTests(unittest.TestCase):
    def test_xcdr1_vs_xcdr2_alignment_and_origin_reset(self) -> None:
        # u8 followed by u64: XCDR1 pads 7 bytes (align 8); XCDR2 pads 3 bytes (align 4).
        for version, expected_len, pad_bytes in (
            (XcdrVersion.XCDR1, 4 + 1 + 7 + 8, b"\x00" * 7),
            (XcdrVersion.XCDR2, 4 + 1 + 3 + 8, b"\x00" * 3),
        ):
            for order in (ByteOrder.LITTLE, ByteOrder.BIG):
                w = CdrWriter(version=version, order=order)
                w.write_encap_header()
                w.write_u8(0xAB)
                w.write_u64(0x0102030405060708)
                raw = w.to_bytes()
                self.assertEqual(len(raw), expected_len)
                self.assertEqual(raw[5 : 5 + len(pad_bytes)], pad_bytes)
                r = CdrReader.from_bytes(raw)
                self.assertEqual(r.read_u8(), 0xAB)
                self.assertEqual(r.read_u64(), 0x0102030405060708)
                self.assertEqual(r.remaining, 0)

    def test_all_primitives_and_bounds(self) -> None:
        for version in (XcdrVersion.XCDR1, XcdrVersion.XCDR2):
            for order in (ByteOrder.LITTLE, ByteOrder.BIG):
                w = CdrWriter(version=version, order=order)
                w.write_encap_header()
                w.write_bool(True)
                w.write_bool(False)
                w.write_i8(-128)
                w.write_u8(255)
                w.write_char("Z")
                w.write_wchar("\u03A9")
                w.write_i16(-32768)
                w.write_u16(65535)
                w.write_i32(-2147483648)
                w.write_u32(4294967295)
                w.write_i64(-(1 << 63))
                w.write_u64((1 << 64) - 1)
                w.write_f32(1.5)
                w.write_f64(-3.25)
                raw = w.to_bytes()

                r = CdrReader.from_bytes(raw)
                self.assertIs(r.read_bool(), True)
                self.assertIs(r.read_bool(), False)
                self.assertEqual(r.read_i8(), -128)
                self.assertEqual(r.read_u8(), 255)
                self.assertEqual(r.read_char(), "Z")
                self.assertEqual(r.read_wchar(), "\u03A9")
                self.assertEqual(r.read_i16(), -32768)
                self.assertEqual(r.read_u16(), 65535)
                self.assertEqual(r.read_i32(), -2147483648)
                self.assertEqual(r.read_u32(), 4294967295)
                self.assertEqual(r.read_i64(), -(1 << 63))
                self.assertEqual(r.read_u64(), (1 << 64) - 1)
                self.assertEqual(r.read_f32(), 1.5)
                self.assertEqual(r.read_f64(), -3.25)
                self.assertEqual(r.remaining, 0)

    def test_primitive_validation_and_negative_inputs(self) -> None:
        w = CdrWriter()
        with self.assertRaises(CdrInvalidDataError):
            w.write_bool(1)  # type: ignore[arg-type]
        with self.assertRaises(CdrInvalidDataError):
            w.write_u8(True)
        with self.assertRaises(CdrBoundsError):
            w.write_u8(256)
        with self.assertRaises(CdrBoundsError):
            w.write_i8(-129)
        with self.assertRaises(CdrBoundsError):
            w.write_u32(-1)
        with self.assertRaises(CdrInvalidDataError):
            w.write_char("ab")
        with self.assertRaises(CdrInvalidDataError):
            w.write_wchar("\U0001F600")

        # Strict bool bytes: only 0x00 and 0x01 allowed.
        for bad_byte in (2, 127, 255):
            r = CdrReader(bytes((bad_byte,)))
            with self.assertRaises(CdrInvalidDataError):
                r.read_bool()
            self.assertEqual(r.pos, 0)

        # Truncation checks on u64.
        for n in range(8):
            r = CdrReader(b"\x00" * n)
            with self.assertRaises(CdrTruncatedError):
                r.read_u64()
            self.assertEqual(r.pos, 0)

    def test_bulk_primitive_arrays_and_octet_sequences(self) -> None:
        for order in (ByteOrder.LITTLE, ByteOrder.BIG):
            w = CdrWriter(version=XcdrVersion.XCDR2, order=order)
            w.write_encap_header()
            w.write_u8(1)
            # Empty array must not insert alignment padding.
            w.write_primitive_array("i", [])
            self.assertEqual(w.payload_pos, 1)
            w.write_primitive_array("i", [10, -20, 30])
            w.write_primitive_array("?", [True, False, True])
            w.write_octet_sequence(b"\xde\xad\xbe\xef", bound=4)
            w.write_raw_bytes(b"ABCD", fixed_len=4)
            raw = w.to_bytes()

            r = CdrReader.from_bytes(raw)
            self.assertEqual(r.read_u8(), 1)
            self.assertEqual(r.read_primitive_array("i", 0), [])
            self.assertEqual(r.pos, 5)
            self.assertEqual(r.read_primitive_array("i", 3), [10, -20, 30])
            self.assertEqual(r.read_primitive_array("?", 3), [True, False, True])
            self.assertEqual(r.read_octet_sequence(bound=4), b"\xde\xad\xbe\xef")
            self.assertEqual(r.read_raw_bytes(4), b"ABCD")
            self.assertEqual(r.remaining, 0)

        # Reject invalid bool in bulk bool array without advancing cursor.
        r = CdrReader(b"\x01\x02\x00")
        with self.assertRaises(CdrInvalidDataError):
            r.read_primitive_array("?", 3)
        self.assertEqual(r.pos, 0)

        # Collection count validation prevents oversized allocation and rolls back pos.
        r = CdrReader(_wire_u32_le(1000))
        with self.assertRaises(CdrTruncatedError):
            r.read_count(elem_min_size=1)
        self.assertEqual(r.pos, 0)
        with self.assertRaises(CdrBoundsError):
            r.read_count(bound=5, elem_min_size=1)
        self.assertEqual(r.pos, 0)


class StringAndWstringTests(unittest.TestCase):
    def test_string_wire_bytes_and_errors(self) -> None:
        w = CdrWriter(version=XcdrVersion.XCDR2, order=ByteOrder.LITTLE)
        w.write_string("")
        w.write_string("é", bound=2)
        self.assertEqual(
            w.to_bytes(),
            bytes.fromhex("010000000000000003000000c3a900"),
        )
        r = CdrReader(w.to_bytes())
        self.assertEqual(r.read_string(), "")
        self.assertEqual(r.read_string(bound=2), "é")
        self.assertEqual(r.remaining, 0)

        r_skip = CdrReader(w.to_bytes())
        r_skip.skip_string()
        r_skip.skip_string()
        self.assertEqual(r_skip.remaining, 0)

        # Zero length, missing NUL, truncated, over-bound, invalid UTF-8 all roll back pos.
        for bad_bytes, exc_type, bound in (
            (_wire_u32_le(0), CdrInvalidDataError, None),
            (_wire_u32_le(2) + b"ab", CdrInvalidDataError, None),
            (_wire_u32_le(5) + b"abc", CdrTruncatedError, None),
            (_wire_u32_le(4) + b"abc\x00", CdrBoundsError, 2),
            (_wire_u32_le(3) + b"\xff\xfe\x00", CdrInvalidDataError, None),
        ):
            r = CdrReader(bad_bytes)
            with self.assertRaises(exc_type):
                r.read_string(bound=bound)
            self.assertEqual(r.pos, 0)

    def test_wstring_wire_bytes_and_errors(self) -> None:
        # Matches HelperTest.java: UTF-16 code units, byte count, no NUL, lone surrogate preserved.
        for order in (ByteOrder.LITTLE, ByteOrder.BIG):
            w = CdrWriter(version=XcdrVersion.XCDR2, order=order)
            w.write_wstring("")
            w.write_wstring("A\ud800", bound=2)
            w.write_wstring("😀", bound=2)
            raw = w.to_bytes()
            r = CdrReader(raw, order=order)
            self.assertEqual(r.read_wstring(), "")
            self.assertEqual(r.read_wstring(bound=2), "A\ud800")
            self.assertEqual(r.read_wstring(bound=2), "😀")
            self.assertEqual(r.remaining, 0)

            r_skip = CdrReader(raw, order=order)
            r_skip.skip_wstring()
            r_skip.skip_wstring()
            r_skip.skip_wstring()
            self.assertEqual(r_skip.remaining, 0)

        # Odd byte count rejected; cursor rolled back.
        r = CdrReader(_wire_u32_le(3) + b"\x00\x00\x00")
        with self.assertRaises(CdrInvalidDataError):
            r.read_wstring()
        self.assertEqual(r.pos, 0)


class FixedPointTests(unittest.TestCase):
    def test_independent_bcd_vectors_and_31_digit_exactness(self) -> None:
        # Independent vectors matching HelperTest.java and cdr_fixed_test.zig.
        cases = [
            (5, 2, Decimal("123.45"), "12345c"),
            (8, 2, Decimal("-1234.56"), "000123456d"),
            (5, 2, Decimal("-0.00"), "00000c"),
            (5, 2, Decimal("12"), "01200c"),
            (
                31,
                0,
                Decimal("1000000000000000019884624838656"),
                "1000000000000000019884624838656c",
            ),
            (
                31,
                5,
                Decimal("-99999999999999999999999999.99999"),
                "9999999999999999999999999999999d",
            ),
            (
                31,
                0,
                Decimal("9999999999999999999999999999999"),
                "9999999999999999999999999999999c",
            ),
        ]
        for digits, scale, value, expected_hex in cases:
            expected = bytes.fromhex(expected_hex)
            self.assertEqual(fixed_byte_count(digits, scale), len(expected))
            encoded = encode_fixed(digits, scale, value)
            self.assertEqual(encoded, expected)
            decoded = decode_fixed(expected, digits, scale)
            self.assertEqual(decoded, Decimal("0") if value == 0 else value)
            # Confirm 31-digit string equality (no default 28-digit rounding).
            if digits == 31:
                self.assertEqual(str(decoded), str(value))

    def test_fixed_negative_cases(self) -> None:
        for digits, scale in ((0, 0), (32, 0), (3, 4), (-1, 0), (5, -1)):
            with self.assertRaises(CdrInvalidDataError):
                encode_fixed(digits, scale, Decimal("1"))
            with self.assertRaises(CdrInvalidDataError):
                decode_fixed(b"\x00" * 16, digits, scale)

        for bad_val in (Decimal("NaN"), Decimal("Infinity"), Decimal("-Infinity")):
            with self.assertRaises(CdrInvalidDataError):
                encode_fixed(5, 2, bad_val)

        with self.assertRaises(CdrBoundsError):
            encode_fixed(5, 2, Decimal("1000.00"))
        with self.assertRaises(CdrBoundsError):
            encode_fixed(5, 2, Decimal("1.234"))

        # All invalid sign nibbles (!= 0xC, 0xD) rejected.
        for sign in range(16):
            if sign in (0x0C, 0x0D):
                continue
            with self.assertRaises(CdrInvalidDataError):
                decode_fixed(bytes((0x10 | sign,)), 1, 0)

        # Invalid BCD digit nibble and non-zero even-digit padding nibble rejected.
        with self.assertRaises(CdrInvalidDataError):
            decode_fixed(b"\xac", 1, 0)
        with self.assertRaises(CdrInvalidDataError):
            decode_fixed(b"\x11\x2c", 2, 0)
        with self.assertRaises(CdrTruncatedError):
            decode_fixed(b"\x12\x34", 5, 2)


class FramingAndOptionalTests(unittest.TestCase):
    def test_emheader_all_length_codes_and_negative_cases(self) -> None:
        for lc in range(8):
            size = (1 << lc) if lc < 4 else (3 if lc == 4 else 4 + (2 if lc == 5 else 8 if lc == 6 else 16))
            buf = bytearray()
            word = (lc << 28) | 0x80000009
            buf.extend(struct.pack("<I", word))
            if lc == 4:
                buf.extend(struct.pack("<I", size))
            start = len(buf)
            if lc > 4:
                buf.extend(struct.pack("<I", 2))
                buf.extend(b"\x00" * (size - 4))
            else:
                buf.extend(b"\x00" * size)

            r = CdrReader(bytes(buf), version=XcdrVersion.XCDR2, order=ByteOrder.LITTLE)
            hdr = r.read_member()
            assert hdr is not None
            self.assertEqual(hdr.member_id, 9)
            self.assertTrue(hdr.must_understand)
            self.assertEqual(hdr.lc, lc)
            self.assertEqual(hdr.payload_bytes, size)
            self.assertEqual(hdr.end, start + size)
            self.assertEqual(r.pos, start)
            with r.member_scope(hdr):
                self.assertEqual(r.remaining, size)
            self.assertEqual(r.pos, start + size)
            self.assertIsNone(r.read_member())

        # Trailing 1..3 alignment padding bytes yield None.
        r_pad = CdrReader(b"\x00\x00\x00\x00", pos=1)
        self.assertIsNone(r_pad.read_member())
        self.assertEqual(r_pad.pos, 4)

        # HelperTest.java negative EMHEADER cases.
        for bad_wire, exc_type in (
            (_wire_u32_le(0x40000009), CdrTruncatedError),
            (_wire_u32_le(0x50000009), CdrTruncatedError),
            (_wire_u32_le(0x60000009, 0xFFFFFFFF), CdrInvalidDataError),
            (_wire_u32_le(0x40000009, 0xFFFFFFFF), CdrTruncatedError),
            (_wire_u32_le(0x20000009), CdrTruncatedError),
        ):
            r = CdrReader(bad_wire)
            with self.assertRaises(exc_type):
                r.read_member()

        # The raw EMHEADER helpers and require_xcdr2_mutable stay XCDR2-only.
        w1 = CdrWriter(version=XcdrVersion.XCDR1)
        with self.assertRaises(CdrUnsupportedEncodingError):
            w1.write_emheader_fixed(1, False, 2)
        with self.assertRaises(CdrUnsupportedEncodingError):
            CdrReader(b"", version=XcdrVersion.XCDR1).require_xcdr2_mutable()

    def test_xcdr1_parameter_lists(self) -> None:
        # Writers: an extended header with an exact length, a new alignment
        # origin for the value, and PID_LIST_END with FLAG_MUST_UNDERSTAND.
        for order, prefix in ((ByteOrder.LITTLE, "<"), (ByteOrder.BIG, ">")):
            w = CdrWriter(version=XcdrVersion.XCDR1, order=order)
            w.write_u8(7)
            with w.mutable():
                with w.emheader(3, True, fixed_lc=0):
                    w.write_u8(9)
                with w.emheader(4):
                    w.write_u64(5)
            expected = (b"\x07\x00\x00\x00"
                        + struct.pack(f"{prefix}HHIIB3x", 0x7F01, 8, 0x40000003, 1, 9)
                        + struct.pack(f"{prefix}HHIIQ", 0x7F01, 8, 4, 8, 5)
                        + struct.pack(f"{prefix}HH", 0x7F02, 0))
            self.assertEqual(w.to_bytes(), expected)
            r = CdrReader(expected, version=XcdrVersion.XCDR1, order=order, pos=1)
            with r.mutable_scope():
                hdr = r.read_member()
                assert hdr is not None
                self.assertEqual((hdr.member_id, hdr.must_understand, hdr.lc, hdr.payload_bytes), (3, True, 4, 1))
                with r.member_scope(hdr):
                    self.assertEqual(r.read_u8(), 9)
                self.assertEqual(r.pos, 17)
                hdr = r.read_member()
                assert hdr is not None
                with r.member_scope(hdr):
                    self.assertEqual(r.read_u64(), 5)
                self.assertIsNone(r.read_member())
            self.assertEqual(r.remaining, 0)
            r = CdrReader(expected, version=XcdrVersion.XCDR1, order=order, pos=1)
            r.skip_mutable()
            self.assertEqual(r.remaining, 0)

        # Readers: implementation-specific parameters, PID_IGNORE (even with
        # FLAG_MUST_UNDERSTAND) and reserved IDs without it are skipped; a
        # short header names a member; PID_LIST_END needs no flag.
        lenient = (struct.pack("<HHI", 0x8005, 4, 0xDDCCBBAA)
                   + struct.pack("<HHII", 0x7F01, 8, 0x80000007, 2) + b"\xee\xff\x00\x00"
                   + struct.pack("<HH", 0x7F03, 0)
                   + struct.pack("<HH", 0x3F04, 0)
                   + struct.pack("<HH", 0x0005, 2) + b"\x11\x22\x00\x00"
                   + struct.pack("<HH", 0x3F02, 0))
        r = CdrReader(lenient, version=XcdrVersion.XCDR1)
        hdr = r.read_member()
        assert hdr is not None
        self.assertEqual((hdr.member_id, hdr.must_understand, hdr.payload_bytes, hdr.end), (5, False, 2, 38))
        r.skip(4)
        self.assertIsNone(r.read_member())
        self.assertEqual(r.remaining, 0)

        for bad, exc_type in (
            (struct.pack("<HHI", 0x7F01, 4, 0), CdrInvalidDataError),
            (struct.pack("<HH", 0x7F04, 0), CdrInvalidDataError),
            (struct.pack("<HH", 0x0005, 8) + b"\x00", CdrTruncatedError),
            (struct.pack("<HH", 0x0005, 0), CdrTruncatedError),
        ):
            r = CdrReader(bad, version=XcdrVersion.XCDR1)
            with self.assertRaises(exc_type):
                while r.read_member() is not None:
                    pass
            if exc_type is CdrInvalidDataError:
                self.assertEqual(r.pos, 0)
        with self.assertRaises(CdrInvalidDataError):
            with CdrWriter(version=XcdrVersion.XCDR1).emheader(0x10000000):
                pass

    def test_optional_xcdr1_and_xcdr2(self) -> None:
        for version in (XcdrVersion.XCDR1, XcdrVersion.XCDR2):
            for order in (ByteOrder.LITTLE, ByteOrder.BIG):
                w = CdrWriter(version=version, order=order)
                w.write_encap_header()
                w.write_u8(1)
                with w.optional(True, member_id=5, must_understand=False) as present:
                    self.assertTrue(present)
                    w.write_u64(0x1122334455667788)
                with w.optional(False, member_id=6) as present:
                    self.assertFalse(present)
                w.write_u32(42)

                r = CdrReader.from_bytes(w.to_bytes())
                self.assertEqual(r.read_u8(), 1)
                with r.optional_scope(5) as present:
                    self.assertTrue(present)
                    self.assertEqual(r.read_u64(), 0x1122334455667788)
                with r.optional_scope(6) as present:
                    self.assertFalse(present)
                self.assertEqual(r.read_u32(), 42)
                self.assertEqual(r.remaining, 0)

        # XCDR1 short-form optional header + bounded read restoration on error.
        short_wire = struct.pack("<HHI", 5, 4, 7) + struct.pack("<I", 11)
        r = CdrReader(short_wire, version=XcdrVersion.XCDR1, order=ByteOrder.LITTLE)
        with self.assertRaises(CdrTruncatedError):
            with r.optional_scope(5) as present:
                self.assertTrue(present)
                r.read_u64()
        # Scope exit restores parent limit and advances to optional value end (offset 8).
        self.assertEqual(r.pos, 8)
        self.assertEqual(r.end, 12)
        self.assertEqual(r.read_u32(), 11)

        # XCDR1 extended header with vendor bit or mismatched member ID rejected.
        bad_id = _wire_u32_le(0x00087F01, 9, 4, 7)
        with self.assertRaises(CdrInvalidDataError):
            with CdrReader(bad_id, version=XcdrVersion.XCDR1).optional_scope(5):
                pass
        vendor_bit = _wire_u32_le(0x00048005, 7)
        with self.assertRaises(CdrInvalidDataError):
            with CdrReader(vendor_bit, version=XcdrVersion.XCDR1).optional_scope(5):
                pass

    def test_dheader_scope_bounds_and_trailing_padding(self) -> None:
        frame = _wire_u32_le(4, 7, 11)
        r = CdrReader(frame)
        with self.assertRaises(CdrTruncatedError):
            with r.dheader_scope():
                self.assertEqual(r.read_u32(), 7)
                r.read_u32()
        # Scope exit restores parent limit and advances to frame end (offset 8).
        self.assertEqual(r.pos, 8)
        self.assertEqual(r.end, 12)
        self.assertEqual(r.read_u32(), 11)
        r.check_trailing_padding()

        # Trailing 0..3 zero bytes pass; non-zero or >=4 bytes fail.
        for n in range(4):
            rt = CdrReader(b"\x00" * n)
            rt.check_trailing_padding()
            self.assertEqual(rt.remaining, 0)
        with self.assertRaises(CdrInvalidDataError):
            CdrReader(b"\x00\x01").check_trailing_padding()
        with self.assertRaises(CdrInvalidDataError):
            CdrReader(b"\x00\x00\x00\x00").check_trailing_padding()


class KeyHashTests(unittest.TestCase):
    def test_canonical_key_hash_vectors(self) -> None:
        # Matches packages/zidl-cdr/src/cdr_keys.zig test vector.
        kw = KeyHashWriter()
        kw.write_u32(0x12345678)
        kw.write_string("BLUE")
        self.assertEqual(
            kw.to_bytes(),
            bytes([0x12, 0x34, 0x56, 0x78, 0, 0, 0, 5, ord("B"), ord("L"), ord("U"), ord("E"), 0]),
        )
        self.assertEqual(
            kw.final(force_md5=False),
            kw.to_bytes() + b"\x00\x00\x00",
        )
        self.assertEqual(
            kw.final(force_md5=True),
            bytes.fromhex("374b96e2e727237f016cc4cebb6eb71e"),
        )
        # Matches HelperTest.java vector.
        self.assertEqual(
            compute_key_hash(b"\x01\x02\x03", force_md5=True),
            bytes.fromhex("5289df737df57326fcdd22597afb1fac"),
        )
        # >16 bytes automatically uses MD5 even when force_md5=False.
        long_key = b"0123456789abcdefX"
        self.assertEqual(
            compute_key_hash(long_key, force_md5=False),
            hashlib.md5(long_key).digest(),
        )


class KnownAnswerVectorTests(unittest.TestCase):
    """Verify zidl_cdr against independent reference encodings in xcdr_known_answer/vectors.txt."""

    def _load_vectors(self) -> dict[tuple[str, str], bytes]:
        vectors_path = PACKAGE.parents[1] / "test/integration/xcdr_known_answer/vectors.txt"
        if not vectors_path.exists():
            self.skipTest("running from standalone source archive without repo vectors.txt")
        out: dict[tuple[str, str], bytes] = {}
        for line in vectors_path.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if parts[0] == "data":
                out[(parts[1], parts[2])] = bytes.fromhex(parts[3])
        return out

    def test_prims_xcdr1_and_xcdr2(self) -> None:
        vectors = self._load_vectors()
        for ver_name, ver in (("xcdr1", XcdrVersion.XCDR1), ("xcdr2", XcdrVersion.XCDR2)):
            expected = vectors[("Prims", ver_name)]
            w = CdrWriter(version=ver, order=ByteOrder.LITTLE)
            # s_long=[1, -2, 3], s_octet=[1, 2, 3], s_bool=[True, False],
            # s_ll=[1, -1], s_dbl=[1.5], s_short=[7, -8, 9], a_long=[[1, 2], [3, 4]]
            w.write_u32(3)
            w.write_primitive_array("i", [1, -2, 3])
            w.write_octet_sequence(b"\x01\x02\x03")
            w.write_u32(2)
            w.write_primitive_array("?", [True, False])
            w.write_u32(2)
            w.write_primitive_array("q", [1, -1])
            w.write_u32(1)
            w.write_primitive_array("d", [1.5])
            w.write_u32(3)
            w.write_primitive_array("h", [7, -8, 9])
            w.write_primitive_array("i", [1, 2, 3, 4])
            self.assertEqual(w.to_bytes(), expected)

            r = CdrReader(expected, version=ver, order=ByteOrder.LITTLE)
            self.assertEqual(r.read_primitive_array("i", r.read_count(elem_min_size=4)), [1, -2, 3])
            self.assertEqual(r.read_octet_sequence(), b"\x01\x02\x03")
            self.assertEqual(r.read_primitive_array("?", r.read_count(elem_min_size=1)), [True, False])
            self.assertEqual(r.read_primitive_array("q", r.read_count(elem_min_size=8)), [1, -1])
            self.assertEqual(r.read_primitive_array("d", r.read_count(elem_min_size=8)), [1.5])
            self.assertEqual(r.read_primitive_array("h", r.read_count(elem_min_size=2)), [7, -8, 9])
            self.assertEqual(r.read_primitive_array("i", 4), [1, 2, 3, 4])
            self.assertEqual(r.remaining, 0)

    def test_arrays_xcdr1_and_xcdr2(self) -> None:
        vectors = self._load_vectors()
        for ver_name, ver in (("xcdr1", XcdrVersion.XCDR1), ("xcdr2", XcdrVersion.XCDR2)):
            expected = vectors[("Arrays", ver_name)]
            w = CdrWriter(version=ver, order=ByteOrder.LITTLE)
            # a_str=["p", "q"]
            with w.dheader_if_xcdr2():
                w.write_string("p")
                w.write_string("q")
            # a_enum=[BLUE(2), RED(0)]
            with w.dheader_if_xcdr2():
                w.write_u32(2)
                w.write_u32(0)
            # a_struct=[("s1", 1), ("s2", 2)]
            with w.dheader_if_xcdr2():
                w.write_string("s1")
                w.write_i32(1)
                w.write_string("s2")
                w.write_i32(2)
            # a_str2=[["w","x"],["y","z"]]
            with w.dheader_if_xcdr2():
                for s in ("w", "x", "y", "z"):
                    w.write_string(s)
            # a_tarr=[[1,2,3],[4,5,6]] (flattened primitive array -> no DHEADER)
            w.write_primitive_array("i", [1, 2, 3, 4, 5, 6])
            # a_seq=[[1], [2, 3]]
            with w.dheader_if_xcdr2():
                w.write_u32(1)
                w.write_primitive_array("i", [1])
                w.write_u32(2)
                w.write_primitive_array("i", [2, 3])
            self.assertEqual(w.to_bytes(), expected)

    def test_mut_reference_lc4_5_6_7_decode(self) -> None:
        vectors = self._load_vectors()
        raw = vectors[("Mut", "xcdr2")]
        r = CdrReader(raw, version=XcdrVersion.XCDR2, order=ByteOrder.LITTLE)
        seen_ids: list[int] = []
        seen_lcs: set[int] = set()
        decoded: dict[int, object] = {}
        with r.dheader_scope():
            while (hdr := r.read_member()) is not None:
                seen_ids.append(hdr.member_id)
                seen_lcs.add(hdr.lc)
                with r.member_scope(hdr):
                    if hdr.member_id == 1:
                        with r.dheader_scope():
                            n = r.read_count()
                            decoded[1] = [r.read_string() for _ in range(n)]
                    elif hdr.member_id == 2:
                        decoded[2] = r.read_primitive_array("i", r.read_count(elem_min_size=4))
                    elif hdr.member_id == 3:
                        decoded[3] = r.read_octet_sequence()
                    elif hdr.member_id == 4:
                        decoded[4] = r.read_primitive_array("q", r.read_count(elem_min_size=8))
                    elif hdr.member_id == 5:
                        decoded[5] = r.read_primitive_array("h", r.read_count(elem_min_size=2))
                    elif hdr.member_id == 7:
                        decoded[7] = r.read_string()
                    elif hdr.member_id == 8:
                        decoded[8] = r.read_primitive_array("i", 2)
                    # Leave members 6, 9, 10 unread to also exercise member_scope auto-skip.
        self.assertEqual(r.remaining, 0)
        self.assertEqual(seen_ids, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
        # Reference Mut vector exercises all four variable length codes 4, 5, 6, 7.
        self.assertEqual(seen_lcs, {4, 5, 6, 7})
        self.assertEqual(decoded[1], ["m"])
        self.assertEqual(decoded[2], [1, 2])
        self.assertEqual(decoded[3], b"\x09")
        self.assertEqual(decoded[4], [5])
        self.assertEqual(decoded[5], [3])
        self.assertEqual(decoded[7], "nm")
        self.assertEqual(decoded[8], [6, 7])


class PackagingReproducibilityTests(unittest.TestCase):
    def test_reproducible_wheel_and_source_rebuild(self) -> None:
        env = dict(os.environ, PATH="")
        with tempfile.TemporaryDirectory(prefix="python-cdr-pkg-") as temp:
            d = Path(temp)
            whl1 = d / "a.whl"
            whl2 = d / "b.whl"
            for out in (whl1, whl2):
                subprocess.run(
                    [sys.executable, str(PACKAGE / "build.py"), "wheel", "--version", "1.2.3", "--output", str(out)],
                    check=True,
                    env=env,
                )
            self.assertEqual(whl1.read_bytes(), whl2.read_bytes())

            with zipfile.ZipFile(whl1) as zf:
                meta = zf.read("zidl_cdr-1.2.3.dist-info/METADATA")
                self.assertIn(b"Version: 1.2.3\n", meta)
                self.assertIn(f"X-Zidl-Cdr-Api-Level: {API_LEVEL}\n".encode("ascii"), meta)
                self.assertTrue(zf.read("zidl_cdr-1.2.3.dist-info/LICENSE"))
                self.assertIn("zidl_cdr/py.typed", zf.namelist())

            sdist = d / "src.tar.gz"
            subprocess.run(
                [sys.executable, str(PACKAGE / "build.py"), "source", "--version", "1.2.3", "--output", str(sdist)],
                check=True,
                env=env,
            )
            with tarfile.open(sdist) as tf:
                tf.extractall(d / "extracted", filter="data")
            rebuilt = d / "rebuilt.whl"
            subprocess.run(
                [
                    sys.executable,
                    str(d / "extracted/zidl-cdr-python-1.2.3/build.py"),
                    "wheel",
                    "--output",
                    str(rebuilt),
                ],
                check=True,
                env=env,
            )
            self.assertEqual(
                hashlib.sha256(whl1.read_bytes()).digest(),
                hashlib.sha256(rebuilt.read_bytes()).digest(),
            )

            # Verify direct import from the built wheel in an isolated interpreter.
            probe = (
                "import zidl_cdr;"
                "zidl_cdr.require_api(1);"
                "w = zidl_cdr.CdrWriter();"
                "w.write_encap_header();"
                "w.write_string('hello');"
                "r = zidl_cdr.CdrReader.from_bytes(w.to_bytes());"
                "assert r.read_string() == 'hello'"
            )
            subprocess.run(
                [sys.executable, "-I", "-c", f"import sys; sys.path.insert(0, {str(whl1)!r}); {probe}"],
                check=True,
                env=env,
            )


class EdgeCaseRegressionTests(unittest.TestCase):
    def test_reject_typed_and_strided_memoryviews(self) -> None:
        import array

        typed = memoryview(array.array("I", [1, 2]))
        strided = memoryview(b"abcdefgh")[::2]
        w = CdrWriter()
        for bad in (typed, strided):
            with self.assertRaises(CdrInvalidDataError):
                w.write_octet_sequence(bad)
            with self.assertRaises(CdrInvalidDataError):
                w.write_raw_bytes(bad)
            with self.assertRaises(CdrInvalidDataError):
                CdrReader(bad)
            with self.assertRaises(CdrInvalidDataError):
                parse_encapsulation(bad)
            with self.assertRaises(CdrInvalidDataError):
                decode_fixed(bad, 2, 0)

    def test_fixed_extreme_exponents_fast_reject_and_zero(self) -> None:
        self.assertEqual(encode_fixed(1, 0, Decimal("0e1000000000")), b"\x0c")
        self.assertEqual(encode_fixed(1, 0, Decimal("-0e-1000000000")), b"\x0c")
        self.assertEqual(encode_fixed(4, 2, Decimal("1.2000")), encode_fixed(4, 2, Decimal("1.20")))
        with self.assertRaises(CdrBoundsError):
            encode_fixed(1, 0, Decimal("1e1000000000"))
        with self.assertRaises(CdrBoundsError):
            encode_fixed(1, 0, Decimal("1e-1000000000"))


def main() -> int:
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    result = unittest.TextTestRunner(verbosity=1).run(suite)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
