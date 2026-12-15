package io.zidl.cdr;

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
}
