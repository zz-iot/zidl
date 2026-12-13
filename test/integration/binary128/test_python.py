import sys
from pathlib import Path

sys.path[:0] = sys.argv[1:3]

from wide import Data as Wide
from zidl_cdr import (
    Binary128, ByteOrder, CdrInvalidDataError, CdrReader, CdrTruncatedError, CdrWriter, XcdrVersion,
)

vectors = iter(Path(sys.argv[3]).read_text().splitlines())
zero = Binary128.from_bits(0x80000000000000000000000000000000)
nan = Binary128.from_bits(0x7FFF80000123456789ABCDEF12345678)
subnormal = Binary128.from_bits(1)
sample = Wide.Sample(marker=0xAB, array=[zero, nan], sequenceValues=[subnormal])
assert sample.value.to_bits() == 0x3FFF0000000000000000000000000001
for version in (XcdrVersion.XCDR1, XcdrVersion.XCDR2):
    for order in (ByteOrder.BIG, ByteOrder.LITTLE):
        expected = bytes.fromhex(next(vectors))
        assert sample.to_cdr(version=version, order=order) == expected
        assert Wide.Sample.from_cdr(expected) == sample
        try:
            Wide.Sample.from_cdr(expected[:-1])
        except CdrTruncatedError:
            pass
        else:
            raise AssertionError("accepted truncated binary128 sequence")

        writer = CdrWriter(version=version, order=order)
        writer.write_u8(0xAB)
        writer.write_f128_array([])
        assert writer.to_bytes() == b"\xab"
        try:
            writer.write_f128_array([nan, bytes(16)])
        except CdrInvalidDataError:
            assert writer.to_bytes() == b"\xab"
        else:
            raise AssertionError("accepted an invalid binary128 array element")
        writer.write_f128_array([nan, zero])
        reader = CdrReader(writer.to_bytes()[:-1], version=version, order=order)
        assert reader.read_u8() == 0xAB
        try:
            reader.read_f128_array(2)
        except CdrTruncatedError:
            assert reader.read_f128() == nan
        else:
            raise AssertionError("accepted a truncated binary128 array")

# Mutable, XCDR2 little-endian: the key member's EMHEADER carries M_FLAG
# (XTypes 1.3 7.2.2.4.4.4.8), the optional member's does not.
mutable_expected = bytes.fromhex(next(vectors))
mutable = Wide.Mutable(keyValue=nan, optionalValue=zero)
assert mutable.to_cdr(version=XcdrVersion.XCDR2, order=ByteOrder.LITTLE) == mutable_expected
assert Wide.Mutable.from_cdr(mutable_expected) == mutable
