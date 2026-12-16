"""Portable IEEE 754 binary128 storage."""

class Float128(bytes):
    """An immutable, most-significant-byte-first binary128 bit pattern."""

    __slots__ = ()

    def __new__(cls, value: bytes = b"\x00" * 16) -> "Float128":
        if not isinstance(value, bytes):
            raise TypeError("Float128 requires bytes")
        if len(value) != 16:
            raise ValueError("Float128 requires exactly 16 bytes")
        return super().__new__(cls, value)

    @classmethod
    def from_bits(cls, bits: int) -> "Float128":
        return cls(bits.to_bytes(16, "big"))

    def to_bits(self) -> int:
        return int.from_bytes(self, "big")
