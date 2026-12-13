import sys
from pathlib import Path

sys.path[:0] = sys.argv[1:3]

from wide import Data as Wide
from zidl_cdr import Binary128, ByteOrder, XcdrVersion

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

# Mutable, XCDR2 little-endian: the key member's EMHEADER carries M_FLAG
# (XTypes 1.3 7.2.2.4.4.4.8), the optional member's does not.
mutable_expected = bytes.fromhex(next(vectors))
mutable = Wide.Mutable(keyValue=nan, optionalValue=zero)
assert mutable.to_cdr(version=XcdrVersion.XCDR2, order=ByteOrder.LITTLE) == mutable_expected
assert Wide.Mutable.from_cdr(mutable_expected) == mutable
