"""Canonical RTPS/XTypes key-hash writer (PLAIN_CDR2 big-endian + MD5)."""

from __future__ import annotations

import hashlib

from .constants import ByteOrder, XcdrVersion
from .writer import CdrWriter


def compute_key_hash(
    serialized_key: bytes | bytearray | memoryview,
    *,
    force_md5: bool = False,
) -> bytes:
    """Finalize a 16-byte RTPS key hash from canonical PLAIN_CDR2 BE key bytes."""
    view = memoryview(serialized_key)
    if force_md5 or len(view) > 16:
        return hashlib.md5(view).digest()
    return bytes(view) + (b"\x00" * (16 - len(view)))


class KeyHashWriter(CdrWriter):
    """CdrWriter configured for canonical PLAIN_CDR2 big-endian key serialization."""

    __slots__ = ()

    def __init__(self) -> None:
        super().__init__(version=XcdrVersion.XCDR2, order=ByteOrder.BIG)

    def final(self, *, force_md5: bool = False) -> bytes:
        """Return the 16-byte RTPS key hash."""
        return compute_key_hash(self._buf, force_md5=force_md5)
