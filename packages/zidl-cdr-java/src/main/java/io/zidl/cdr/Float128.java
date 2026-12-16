package io.zidl.cdr;

import java.util.Locale;

/** Immutable IEEE 754 binary128 bits, with the most significant word first. */
public final class Float128 implements java.io.Serializable {
    private static final long serialVersionUID = 1L;
    public static final Float128 ZERO = new Float128(0, 0);
    public final long high;
    public final long low;

    public Float128(long high, long low) {
        this.high = high;
        this.low = low;
    }

    /** Create a Float128 from 16 bytes in most-significant-byte-first order. */
    public static Float128 fromBytes(byte[] bytes) {
        if (bytes == null) throw new IllegalArgumentException("null binary128 bytes");
        if (bytes.length != 16) throw new IllegalArgumentException("binary128 requires exactly 16 bytes");
        long hi = 0;
        long lo = 0;
        for (int i = 0; i < 8; i++) {
            hi = (hi << 8) | (bytes[i] & 0xFFL);
            lo = (lo << 8) | (bytes[i + 8] & 0xFFL);
        }
        return new Float128(hi, lo);
    }

    /** Return a new 16-byte array in most-significant-byte-first order. */
    public byte[] toBytes() {
        byte[] out = new byte[16];
        for (int i = 0; i < 8; i++) {
            int shift = (7 - i) * 8;
            out[i] = (byte) (high >>> shift);
            out[i + 8] = (byte) (low >>> shift);
        }
        return out;
    }

    @Override
    public boolean equals(Object other) {
        if (!(other instanceof Float128)) return false;
        Float128 value = (Float128) other;
        return high == value.high && low == value.low;
    }

    @Override
    public int hashCode() {
        return 31 * Long.hashCode(high) + Long.hashCode(low);
    }

    @Override
    public String toString() {
        return String.format(Locale.ROOT, "Float128(0x%016X%016X)", high, low);
    }
}
