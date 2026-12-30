package io.zidl.cdr;

import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.ByteBuffer;

/** Stateless Java CDR buffer operations. Byte order belongs to the caller. */
public final class Cdr {
    public static final int API_LEVEL = 6;

    /** Initialize an array of binary128 fields to positive zero. */
    public static <T> T[] zeroF128Array(T[] array) {
        if (array instanceof Float128[]) {
            java.util.Arrays.fill((Float128[]) array, Float128.ZERO);
        } else {
            for (Object child : array) zeroF128Array((Object[]) child);
        }
        return array;
    }

    /** Read a binary128 value from the current aligned position. */
    public static Float128 readF128(ByteBuffer buf) {
        if (buf.remaining() < 16) throw new java.nio.BufferUnderflowException();
        long first = buf.getLong();
        long second = buf.getLong();
        if (buf.order() == java.nio.ByteOrder.LITTLE_ENDIAN) return new Float128(second, first);
        return new Float128(first, second);
    }

    /** Write a binary128 value at the current aligned position. */
    public static void writeF128(ByteBuffer buf, Float128 value) {
        if (value == null) throw new IllegalArgumentException("null binary128 value");
        if (buf.remaining() < 16) throw new java.nio.BufferOverflowException();
        if (buf.order() == java.nio.ByteOrder.LITTLE_ENDIAN) buf.putLong(value.low).putLong(value.high);
        else buf.putLong(value.high).putLong(value.low);
    }

    public static void skipF128(ByteBuffer buf) {
        if (buf.remaining() < 16) throw new java.nio.BufferUnderflowException();
        buf.position(buf.position() + 16);
    }

    /** Read {@code count} contiguous binary128 values from the current aligned position. */
    public static Float128[] readF128Array(ByteBuffer buf, int count) {
        if (count < 0) throw new IllegalArgumentException("negative binary128 count");
        if ((long) count * 16L > buf.remaining()) throw new java.nio.BufferUnderflowException();
        Float128[] out = new Float128[count];
        if (buf.order() == java.nio.ByteOrder.LITTLE_ENDIAN) {
            for (int i = 0; i < count; i++) {
                long low = buf.getLong();
                long high = buf.getLong();
                out[i] = new Float128(high, low);
            }
        } else {
            for (int i = 0; i < count; i++) {
                long high = buf.getLong();
                long low = buf.getLong();
                out[i] = new Float128(high, low);
            }
        }
        return out;
    }

    /** Write {@code count} contiguous binary128 values at the current aligned position. */
    public static void writeF128Array(ByteBuffer buf, Float128[] values, int count) {
        if (count < 0) throw new IllegalArgumentException("negative binary128 count");
        if (values == null) throw new IllegalArgumentException("null binary128 array");
        if (values.length < count) throw new IllegalArgumentException("binary128 array shorter than count");
        if ((long) count * 16L > buf.remaining()) throw new java.nio.BufferOverflowException();
        for (int i = 0; i < count; i++) {
            if (values[i] == null) throw new IllegalArgumentException("null binary128 value");
        }
        if (buf.order() == java.nio.ByteOrder.LITTLE_ENDIAN) {
            for (int i = 0; i < count; i++) {
                Float128 v = values[i];
                buf.putLong(v.low).putLong(v.high);
            }
        } else {
            for (int i = 0; i < count; i++) {
                Float128 v = values[i];
                buf.putLong(v.high).putLong(v.low);
            }
        }
    }

    /** Write all contiguous binary128 values from {@code values} at the current aligned position. */
    public static void writeF128Array(ByteBuffer buf, Float128[] values) {
        if (values == null) throw new IllegalArgumentException("null binary128 array");
        writeF128Array(buf, values, values.length);
    }

    /** Read {@code count} contiguous binary128 values into a mutable list. */
    public static java.util.List<Float128> readF128List(ByteBuffer buf, int count) {
        if (count < 0) throw new IllegalArgumentException("negative binary128 count");
        if ((long) count * 16L > buf.remaining()) throw new java.nio.BufferUnderflowException();
        java.util.ArrayList<Float128> out = new java.util.ArrayList<>(count);
        if (buf.order() == java.nio.ByteOrder.LITTLE_ENDIAN) {
            for (int i = 0; i < count; i++) {
                long low = buf.getLong();
                long high = buf.getLong();
                out.add(new Float128(high, low));
            }
        } else {
            for (int i = 0; i < count; i++) {
                long high = buf.getLong();
                long low = buf.getLong();
                out.add(new Float128(high, low));
            }
        }
        return out;
    }

    /** Write a list of contiguous binary128 values at the current aligned position. */
    public static void writeF128List(ByteBuffer buf, java.util.List<Float128> values) {
        if (values == null) throw new IllegalArgumentException("null binary128 list");
        int count = values.size();
        if ((long) count * 16L > buf.remaining()) throw new java.nio.BufferOverflowException();
        for (Float128 v : values) {
            if (v == null) throw new IllegalArgumentException("null binary128 value");
        }
        if (buf.order() == java.nio.ByteOrder.LITTLE_ENDIAN) {
            for (Float128 v : values) buf.putLong(v.low).putLong(v.high);
        } else {
            for (Float128 v : values) buf.putLong(v.high).putLong(v.low);
        }
    }

    /** Skip {@code count} contiguous binary128 values from the current aligned position. */
    public static void skipF128Array(ByteBuffer buf, int count) {
        if (count < 0) throw new IllegalArgumentException("negative binary128 count");
        long bytes = (long) count * 16L;
        if (bytes > buf.remaining()) throw new java.nio.BufferUnderflowException();
        buf.position(buf.position() + (int) bytes);
    }

    private Cdr() {}

    public static void requireApi(int required) {
        if (required < 1 || required > API_LEVEL)
            throw new LinkageError("zidl Java CDR API " + required + " required; runtime provides " + API_LEVEL);
    }

    public static void align(java.nio.ByteBuffer _buf, int _cdrBase, int _align) {
        if (_align <= 1) return;
        int _p = (_buf.position() - _cdrBase) % _align;
        if (_p != 0) _buf.position(_buf.position() + (_align - _p));
    }

    public static void alignKey(java.nio.ByteBuffer _buf, int _cdrBase, int _align) {
        int _padding = (_align - (_buf.position() - _cdrBase) % _align) % _align;
        for (int _i = 0; _i < _padding; _i++) _buf.put((byte)0);
    }

    public static int stringEnd(java.nio.ByteBuffer _buf, int _cdrBase) {
        long _offset = (long)_buf.position() - _cdrBase;
        if (_offset < 0) throw new IllegalArgumentException("invalid CDR base");
        int _pad = (int)((4 - _offset % 4) % 4);
        if (_buf.remaining() < _pad || _buf.remaining() - _pad < 4) throw new java.nio.BufferUnderflowException();
        _buf.position(_buf.position() + _pad);
        long _len = Integer.toUnsignedLong(_buf.getInt());
        if (_len == 0) throw new IllegalArgumentException("zero CDR string length");
        if (_len > _buf.remaining()) throw new java.nio.BufferUnderflowException();
        int _end = _buf.position() + (int)_len;
        if (_buf.get(_end - 1) != 0) throw new IllegalArgumentException("missing CDR string terminator");
        return _end;
    }

    public static void writeString(java.nio.ByteBuffer _buf, int _cdrBase, String _s) {
        long _offset = (long)_buf.position() - _cdrBase;
        if (_offset < 0) throw new IllegalArgumentException("invalid CDR base");
        int _pad = (int)((4 - _offset % 4) % 4);
        byte[] _bytes = _s.getBytes(java.nio.charset.StandardCharsets.UTF_8);
        if ((long)_pad + 4 + _bytes.length + 1 > _buf.remaining()) throw new java.nio.BufferOverflowException();
        _buf.position(_buf.position() + _pad);
        _buf.putInt(_bytes.length + 1); _buf.put(_bytes); _buf.put((byte)0);
    }

    public static String readString(java.nio.ByteBuffer _buf, int _cdrBase) {
        int _end = stringEnd(_buf, _cdrBase);
        byte[] _bytes = new byte[_end - _buf.position() - 1];
        _buf.get(_bytes); _buf.position(_end);
        return new String(_bytes, java.nio.charset.StandardCharsets.UTF_8);
    }

    /** {@code string<N>}: a reader can't construct a longer value. */
    public static String readString(java.nio.ByteBuffer _buf, int _cdrBase, int _bound) {
        int _end = stringEnd(_buf, _cdrBase);
        if (_end - _buf.position() - 1 > _bound) throw new CdrCannotConstructException("string exceeds bound");
        byte[] _bytes = new byte[_end - _buf.position() - 1];
        _buf.get(_bytes); _buf.position(_end);
        return new String(_bytes, java.nio.charset.StandardCharsets.UTF_8);
    }

    /**
     * {@code @try_construct(TRIM)} (XTypes 1.3 Table 11): the string cut to at
     * most {@code _bound} UTF-8 bytes, before a character it would split.
     */
    public static String readStringTrimmed(java.nio.ByteBuffer _buf, int _cdrBase, int _bound) {
        int _end = stringEnd(_buf, _cdrBase);
        int _start = _buf.position();
        int _len = _end - _start - 1;
        if (_len > _bound) {
            _len = _bound;
            while (_len > 0 && (_buf.get(_start + _len) & 0xC0) == 0x80) _len--;
        }
        byte[] _bytes = new byte[_len];
        _buf.get(_bytes); _buf.position(_end);
        return new String(_bytes, java.nio.charset.StandardCharsets.UTF_8);
    }

    /** The enumerator {@code valueOf} gives for {@code v}; one it doesn't name can't be constructed. */
    public static <E> E knownEnumerator(java.util.function.IntFunction<E> valueOf, int v) {
        try {
            return valueOf.apply(v);
        } catch (RuntimeException unknown) {
            throw new CdrCannotConstructException("no enumerator has value " + v);
        }
    }

    /** {@code @try_construct(USE_DEFAULT)} discriminator: an unknown value becomes {@code fallback}. */
    public static <E> E knownEnumeratorOr(java.util.function.IntFunction<E> valueOf, int v, E fallback) {
        try {
            return valueOf.apply(v);
        } catch (RuntimeException unknown) {
            return fallback;
        }
    }

    /** A wide string cut to at most {@code bound} UTF-16 units, before a surrogate pair it would split. */
    public static String trimUtf16(String s, int bound) {
        if (s.length() <= bound) return s;
        int keep = bound;
        if (keep > 0 && Character.isLowSurrogate(s.charAt(keep)) && Character.isHighSurrogate(s.charAt(keep - 1))) keep--;
        return s.substring(0, keep);
    }

    public static void skipString(java.nio.ByteBuffer _buf, int _cdrBase) {
        _buf.position(stringEnd(_buf, _cdrBase));
    }
    public static int beginOptionalWrite(java.nio.ByteBuffer b, int base, int version, int id, boolean mu, boolean present) {
        if (version == 2) { b.put(present ? (byte)1 : (byte)0); return -1; }
        align(b, base, 4); b.putShort((short)0x7f01); b.putShort((short)8);
        b.putInt(id | (mu ? 0x40000000 : 0)); int offset = b.position(); b.putInt(0); return offset;
    }

    public static void endOptionalWrite(java.nio.ByteBuffer b, int offset) {
        if (offset >= 0) b.putInt(offset, b.position() - offset - 4);
    }

    public static final class OptionalScope {
        public final java.nio.ByteBuffer buffer;
        public final int base, limit, end;
        public final boolean present;
        OptionalScope(java.nio.ByteBuffer b, int origin, int parentLimit, int valueEnd, boolean exists) {
            buffer = b; base = origin; limit = parentLimit; end = valueEnd; present = exists;
        }
        public void close() { closeOptional(buffer, limit, end); }
    }

    public static OptionalScope beginOptionalRead(java.nio.ByteBuffer b, int base, int version, int id) {
        if (version == 2) {
            byte flag = b.get(); if (flag != 0 && flag != 1) throw new IllegalArgumentException("invalid optional presence");
            return new OptionalScope(b, base, b.limit(), -1, flag != 0);
        }
        align(b, base, 4); int pid = Short.toUnsignedInt(b.getShort());
        long size = Short.toUnsignedInt(b.getShort()); int actual = pid & 0x3fff;
        if ((pid & 0x8000) != 0) throw new IllegalArgumentException("optional implementation extension");
        if (actual == 0x3f01) {
            if (size != 8) throw new IllegalArgumentException("invalid optional extended header");
            int word = b.getInt(); if ((word & 0x80000000) != 0) throw new IllegalArgumentException("optional implementation extension");
            actual = word & 0x0fffffff; size = Integer.toUnsignedLong(b.getInt());
        } else if (actual > 0x3f00) throw new IllegalArgumentException("reserved optional member ID");
        if (actual != id) throw new IllegalArgumentException("unexpected optional member ID");
        if (size > b.remaining()) throw new java.nio.BufferUnderflowException();
        int start = b.position(), end = start + (int)size, limit = b.limit(); b.limit(end);
        return new OptionalScope(b, start, limit, end, size != 0);
    }

    public static void writeWstring(java.nio.ByteBuffer _buf, int _cdrBase, String _s) {
        if (_s.length() > Integer.MAX_VALUE / 2) throw new IllegalArgumentException("wide string length overflow");
        alignKey(_buf, _cdrBase, 4); _buf.putInt(_s.length() * 2);
        for (int _i = 0; _i < _s.length(); _i++) _buf.putChar(_s.charAt(_i));
    }

    public static int wstringBytes(java.nio.ByteBuffer _buf, int _cdrBase) {
        int _pad = (4 - (_buf.position() - _cdrBase) % 4) % 4;
        if (_pad > _buf.remaining()) throw new java.nio.BufferUnderflowException();
        _buf.position(_buf.position() + _pad); int _bytes = _buf.getInt();
        if ((_bytes & 1) != 0) throw new IllegalArgumentException("odd wide string byte count");
        if (_bytes < 0 || _bytes > _buf.remaining()) throw new java.nio.BufferUnderflowException();
        return _bytes;
    }

    public static String readWstring(java.nio.ByteBuffer _buf, int _cdrBase) {
        int _bytes = wstringBytes(_buf, _cdrBase); char[] _units = new char[_bytes / 2];
        for (int _i = 0; _i < _units.length; _i++) _units[_i] = _buf.getChar();
        return new String(_units);
    }

    public static void skipWstring(java.nio.ByteBuffer _buf, int _cdrBase) {
        int _bytes = wstringBytes(_buf, _cdrBase); _buf.position(_buf.position() + _bytes);
    }

    public static int readFrameEnd(java.nio.ByteBuffer _buf, int _cdrBase) {
        long _offset = (long)_buf.position() - _cdrBase;
        if (_offset < 0) throw new IllegalArgumentException("invalid CDR base");
        int _pad = (int)((4 - _offset % 4) % 4);
        if (_buf.remaining() < _pad || _buf.remaining() - _pad < 4) throw new java.nio.BufferUnderflowException();
        _buf.position(_buf.position() + _pad);
        long _size = Integer.toUnsignedLong(_buf.getInt());
        if (_size > _buf.remaining()) throw new java.nio.BufferUnderflowException();
        return _buf.position() + (int)_size;
    }

    public static int readCount(java.nio.ByteBuffer _buf, int _cdrBase, int _bound) {
        long _offset = (long)_buf.position() - _cdrBase;
        if (_offset < 0) throw new IllegalArgumentException("invalid CDR base");
        int _pad = (int)((4 - _offset % 4) % 4);
        if (_buf.remaining() < _pad || _buf.remaining() - _pad < 4) throw new java.nio.BufferUnderflowException();
        _buf.position(_buf.position() + _pad);
        long _count = Integer.toUnsignedLong(_buf.getInt());
        if (_count > Integer.MAX_VALUE) throw new IllegalArgumentException("CDR collection count exceeds Java's int range");
        if (_count > _bound) throw new CdrCannotConstructException("CDR collection count exceeds IDL bound");
        return (int)_count;
    }

    private static int fixedByteCount(int digits, int scale) {
        if (digits < 1 || digits > 31 || scale < 0 || scale > digits)
            throw new IllegalArgumentException("invalid CDR fixed-point digits or scale");
        return digits / 2 + 1;
    }

    private static double fixedScaleFactor(int scale) {
        double factor = 1;
        for (int i = 0; i < scale; i++) factor *= 10;
        return factor;
    }

    public static void writeFixed(ByteBuffer buffer, int digits, int scale, double value) {
        int length = fixedByteCount(digits, scale);
        if (Double.isNaN(value)) throw new IllegalArgumentException("invalid CDR fixed-point value");

        // Match the native double mapping: round the magnitude and saturate at the wire limit.
        BigInteger limit = BigInteger.TEN.pow(digits);
        double rounded = Math.abs(value) * fixedScaleFactor(scale) + 0.5;
        BigInteger integer = rounded >= limit.doubleValue()
            ? limit.subtract(BigInteger.ONE)
            : new BigDecimal(rounded).toBigInteger();
        String decimal = integer.toString();
        byte[] bcd = new byte[length];
        bcd[length - 1] = (byte)(value < 0 && integer.signum() != 0 ? 0xD : 0xC);
        int nibble = length * 2 - 1 - decimal.length();
        for (int i = 0; i < decimal.length(); i++, nibble++) {
            int digit = decimal.charAt(i) - '0';
            int packedDigit = nibble % 2 == 0 ? digit << 4 : digit;
            bcd[nibble / 2] = (byte)(bcd[nibble / 2] | packedDigit);
        }
        buffer.put(bcd);
    }

    public static double readFixed(ByteBuffer buffer, int digits, int scale) {
        int length = fixedByteCount(digits, scale);
        byte[] bcd = new byte[length];
        buffer.get(bcd);
        int padding = digits % 2 == 0 ? 1 : 0;
        if (padding != 0 && (bcd[0] & 0xF0) != 0)
            throw new IllegalArgumentException("invalid CDR fixed-point padding");
        char[] decimal = new char[digits];
        for (int i = 0; i < digits; i++) {
            int nibble = padding + i;
            int packed = bcd[nibble / 2] & 0xFF;
            int digit = nibble % 2 == 0 ? packed >>> 4 : packed & 0xF;
            if (digit > 9) throw new IllegalArgumentException("invalid CDR fixed-point digit");
            decimal[i] = (char)('0' + digit);
        }
        int sign = bcd[length - 1] & 0xF;
        if (sign != 0xC && sign != 0xD)
            throw new IllegalArgumentException("invalid CDR fixed-point sign");
        double value = new BigInteger(new String(decimal)).doubleValue() / fixedScaleFactor(scale);
        return sign == 0xD ? -value : value;
    }

    public static byte[] computeKeyHash(java.nio.ByteBuffer _buf) { return computeKeyHash(_buf, false); }

    public static byte[] computeKeyHash(java.nio.ByteBuffer _buf, boolean _forceMd5) {
        int _len = _buf.position();
        byte[] _key = new byte[_len];
        _buf.position(0); _buf.get(_key);
        if (!_forceMd5 && _len <= 16) {
            byte[] _out = new byte[16];
            System.arraycopy(_key, 0, _out, 0, _len);
            return _out;
        }
        try { return java.security.MessageDigest.getInstance("MD5").digest(_key); }
        catch (java.security.NoSuchAlgorithmException _e) { throw new IllegalStateException(_e); }
    }

    /**
     * Where a sample's serialized data ends (XTypes 1.3 7.6.3.1.2): the low two
     * bits of the options' second byte count the padding after it. Only a
     * 4-aligned payload can carry padding; a writer that sets the bits without
     * padding leaves an unaligned payload, which is taken whole. API 5.
     */
    public static int payloadEnd(byte[] payload) {
        int n = payload.length;
        if (n < 4 || n % 4 != 0) return n;
        int pad = payload[3] & 3;
        return n - 4 >= pad ? n - pad : n;
    }

    public static int detectXcdr(byte[] _payload) {
        int _id = ((_payload[0] & 0xFF) << 8) | (_payload[1] & 0xFF);
        if (_id == 0x0001 || _id == 0x0003) return 1;
        if (_id == 0x0007 || _id == 0x0009 || _id == 0x000b) return 2;
        throw new IllegalArgumentException("zidl: unsupported CDR encapsulation id 0x" + Integer.toHexString(_id));
    }

    public static void closeOptional(java.nio.ByteBuffer buffer, int limit, int end) {
        buffer.limit(limit); if (end >= 0) buffer.position(end);
    }

    // Mutable structs and unions in either version: a DHEADER and EMHEADERs in
    // XCDR2, a parameter list in XCDR1 (XTypes 1.3 §7.4.1.2, §7.4.3.5.3). In
    // XCDR1 each member's value has its own alignment origin: the position
    // after beginMemberWrite or nextMember.

    /** The DHEADER to patch in XCDR2; -1 in XCDR1. */
    public static int beginMutableWrite(java.nio.ByteBuffer b, int base, int version) {
        if (version != 2) return -1;
        align(b, base, 4); int offset = b.position(); b.putInt(0); return offset;
    }

    /** Patches the DHEADER, or ends the XCDR1 list with PID_LIST_END. */
    public static void endMutableWrite(java.nio.ByteBuffer b, int base, int frame) {
        if (frame >= 0) { b.putInt(frame, b.position() - frame - 4); return; }
        align(b, base, 4); b.putShort((short)0x7f02); b.putShort((short)0);
    }

    /** {@code lc} 0–3 is the XCDR2 length code of a 1-, 2-, 4- or 8-byte value,
     * else 4. Returns the length to patch with endMemberWrite, or -1. XCDR1
     * writes an extended parameter header with an exact length. */
    public static int beginMemberWrite(java.nio.ByteBuffer b, int base, int version, int id, boolean mu, int lc) {
        if (id < 0 || id > 0x0fffffff) throw new IllegalArgumentException("member ID out of range");
        if (version != 2) return beginOptionalWrite(b, base, 1, id, mu, true);
        align(b, base, 4);
        int flag = mu ? 0x80000000 : 0;
        if (lc >= 0 && lc <= 3) { b.putInt(flag | (lc << 28) | id); return -1; }
        b.putInt(flag | 0x40000000 | id); int offset = b.position(); b.putInt(0); return offset;
    }

    public static void endMemberWrite(java.nio.ByteBuffer b, int offset) {
        endOptionalWrite(b, offset);
    }

    /** The list's end: the DHEADER's in XCDR2, the buffer's limit in XCDR1. */
    public static int beginMutableRead(java.nio.ByteBuffer b, int base, int version) {
        return version == 2 ? readFrameEnd(b, base) : b.limit();
    }

    /** The next member before {@code end}: upper 32 bits its header (bit 31
     * must-understand, bits 0–27 its ID), lower 32 bits its value's end; -1
     * after the last. XCDR1 readers accept short headers and padded lengths,
     * and skip PID_IGNORE and implementation-specific parameters. */
    public static long nextMember(java.nio.ByteBuffer b, int base, int version, int end) {
        if (version == 2) return b.position() < end ? readMember(b, base) : -1;
        while (true) {
            align(b, base, 4);
            int pid = Short.toUnsignedInt(b.getShort()), shortId = pid & 0x3fff;
            long size = Short.toUnsignedInt(b.getShort());
            if (shortId == 0x3f02) return -1;
            boolean impl = (pid & 0x8000) != 0, mu = (pid & 0x4000) != 0;
            int id = shortId;
            if (shortId == 0x3f01) {
                if (size != 8) throw new IllegalArgumentException("invalid extended parameter header");
                int word = b.getInt(); size = Integer.toUnsignedLong(b.getInt());
                impl = (word & 0x80000000) != 0; mu = (word & 0x40000000) != 0; id = word & 0x0fffffff;
            } else if (shortId > 0x3f00) {
                if (shortId != 0x3f03 && mu && !impl) throw new IllegalArgumentException("unknown must-understand parameter");
                impl = true;
            }
            if (size > b.remaining()) throw new java.nio.BufferUnderflowException();
            int valueEnd = b.position() + (int)size;
            if (impl) { b.position(valueEnd); continue; }
            return ((long)((mu ? 0x80000000 : 0) | id) << 32) | Integer.toUnsignedLong(valueEnd);
        }
    }

    /** Whether a member's value was read to its end; an XCDR1 length may
     * include up to 3 bytes of padding. */
    public static boolean memberComplete(java.nio.ByteBuffer b, int version, int end) {
        int left = end - b.position();
        return left == 0 || (version != 2 && left > 0 && left < 4);
    }

    public static void skipMutable(java.nio.ByteBuffer b, int base, int version) {
        int end = beginMutableRead(b, base, version);
        if (version == 2) { b.position(end); return; }
        for (long m; (m = nextMember(b, base, version, end)) != -1; ) b.position((int)m);
    }

    /** Upper 32 bits: EMHEADER; lower 32 bits: payload end. -1 means trailing padding. */
    public static long readMember(java.nio.ByteBuffer buffer, int base) {
        int pad = (4 - (buffer.position() - base) % 4) % 4;
        if (pad > buffer.remaining()) throw new java.nio.BufferUnderflowException();
        buffer.position(buffer.position() + pad);
        if (!buffer.hasRemaining()) return -1;
        int word = buffer.getInt(), lc = (word >>> 28) & 7;
        long payload;
        if (lc < 4) payload = 1L << lc;
        else if (lc == 4) payload = Integer.toUnsignedLong(buffer.getInt());
        else {
            if (buffer.remaining() < 4) throw new java.nio.BufferUnderflowException();
            long count = Integer.toUnsignedLong(buffer.getInt(buffer.position()));
            payload = 4 + count * (lc == 5 ? 1L : lc == 6 ? 4L : 8L);
        }
        if (payload > 0xFFFFFFFFL) throw new IllegalArgumentException("EMHEADER size overflow");
        if (payload > buffer.remaining()) throw new java.nio.BufferUnderflowException();
        int end = buffer.position() + (int)payload;
        return ((long)word << 32) | Integer.toUnsignedLong(end);
    }
}
