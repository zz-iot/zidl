package io.zidl.cdr;

import java.nio.*;
import java.util.Arrays;

public final class CdrTest {
    private static void check(boolean value) { if (!value) throw new AssertionError(); }

    private static void reject(byte[] bytes, Class<?> expected, int position) {
        ByteBuffer buffer = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN);
        try { Cdr.readString(buffer, 0); throw new AssertionError("accepted malformed string"); }
        catch (RuntimeException error) { check(error.getClass() == expected); }
        check(buffer.position() == position); check(buffer.limit() == bytes.length);
    }

    private static ByteBuffer list(int... bytes) {
        byte[] out = new byte[bytes.length];
        for (int i = 0; i < bytes.length; i++) out[i] = (byte)bytes[i];
        return ByteBuffer.wrap(out).order(ByteOrder.LITTLE_ENDIAN);
    }

    private static void rejectMember(ByteBuffer buffer) {
        try { Cdr.nextMember(buffer, 0, 1, buffer.limit()); throw new AssertionError("accepted malformed parameter"); }
        catch (IllegalArgumentException error) { check(true); }
    }

    // XCDR1 parameter lists: implementation-specific parameters, PID_IGNORE
    // and reserved IDs without FLAG_MUST_UNDERSTAND are skipped; short and
    // extended headers both name a member; malformed headers are refused.
    private static void parameterLists() {
        ByteBuffer b = list(
            0x05, 0x80, 0x04, 0x00, 0xaa, 0xbb, 0xcc, 0xdd,
            0x01, 0x7f, 0x08, 0x00, 0x07, 0x00, 0x00, 0x80, 0x02, 0x00, 0x00, 0x00, 0xee, 0xff, 0, 0,
            0x03, 0x7f, 0x00, 0x00,
            0x04, 0x3f, 0x00, 0x00,
            0x01, 0x7f, 0x08, 0x00, 0x56, 0x34, 0x12, 0x40, 0x01, 0x00, 0x00, 0x00, 0x99, 0, 0, 0,
            0x05, 0x00, 0x02, 0x00, 0x11, 0x22, 0, 0,
            0x02, 0x3f, 0x00, 0x00);
        long first = Cdr.nextMember(b, 0, 1, b.limit());
        check((int)(first >>> 32) == (0x80000000 | 0x123456) && (int)first == 45 && b.position() == 44);
        b.position(45);
        long second = Cdr.nextMember(b, 0, 1, b.limit());
        check((int)(second >>> 32) == 5 && (int)second == 54);
        b.position(54);
        check(Cdr.nextMember(b, 0, 1, b.limit()) == -1 && b.position() == b.limit());
        check(Cdr.memberComplete(b, 1, b.position()) && !Cdr.memberComplete(b, 1, b.position() + 4));
        b.position(1);
        check(Cdr.memberComplete(b, 1, 4) && !Cdr.memberComplete(b, 2, 4));
        rejectMember(list(0x01, 0x7f, 0x04, 0x00, 0, 0, 0, 0));
        rejectMember(list(0x04, 0x7f, 0x00, 0x00));
        try { Cdr.nextMember(list(0x05, 0x00, 0x08, 0x00, 0), 0, 1, 5); throw new AssertionError("accepted a parameter past its list"); }
        catch (BufferUnderflowException error) { check(true); }
        try { Cdr.beginMemberWrite(ByteBuffer.allocate(16), 0, 1, 0x10000000, false, 4); throw new AssertionError("accepted a member ID past 28 bits"); }
        catch (IllegalArgumentException error) { check(true); }
        ByteBuffer w = ByteBuffer.allocate(32).order(ByteOrder.LITTLE_ENDIAN);
        int frame = Cdr.beginMutableWrite(w, 0, 1);
        int member = Cdr.beginMemberWrite(w, 0, 1, 3, true, 0);
        w.put((byte)9);
        Cdr.endMemberWrite(w, member);
        Cdr.endMutableWrite(w, 0, frame);
        check(Arrays.equals(Arrays.copyOf(w.array(), w.position()), new byte[]{
            0x01, 0x7f, 0x08, 0x00, 0x03, 0x00, 0x00, 0x40, 0x01, 0x00, 0x00, 0x00, 0x09, 0, 0, 0, 0x02, 0x7f, 0x00, 0x00}));
        check(Cdr.detectXcdr(new byte[]{0, 3, 0, 0}) == 1);
    }

    /** {@code @try_construct(TRIM)} keeps whole characters; bounds can't construct. */
    private static void tryConstruct() {
        ByteBuffer b = ByteBuffer.allocate(32).order(java.nio.ByteOrder.LITTLE_ENDIAN);
        b.putInt(5).put(new byte[]{'a', 'b', (byte) 0xc3, (byte) 0xa9, 0});
        b.flip();
        check(Cdr.readStringTrimmed(b.duplicate().order(java.nio.ByteOrder.LITTLE_ENDIAN), 0, 3).equals("ab"));
        check(Cdr.readStringTrimmed(b.duplicate().order(java.nio.ByteOrder.LITTLE_ENDIAN), 0, 8).equals("ab\u00e9"));
        check(Cdr.readString(b.duplicate().order(java.nio.ByteOrder.LITTLE_ENDIAN), 0, 4).equals("ab\u00e9"));
        try { Cdr.readString(b.duplicate().order(java.nio.ByteOrder.LITTLE_ENDIAN), 0, 3); throw new AssertionError("over bound"); }
        catch (CdrCannotConstructException expected) { }
        check(Cdr.trimUtf16("a\ud83d\ude00", 2).equals("a"));
        check(Cdr.trimUtf16("abc", 2).equals("ab"));
        check(Cdr.trimUtf16("a", 2).equals("a"));
        java.util.function.IntFunction<String> named = v -> { if (v != 1) throw new RuntimeException("unknown"); return "one"; };
        check(Cdr.knownEnumerator(named, 1).equals("one"));
        check(Cdr.knownEnumeratorOr(named, 2, "fallback").equals("fallback"));
        try { Cdr.knownEnumerator(named, 2); throw new AssertionError("unknown enumerator"); }
        catch (CdrCannotConstructException expected) { }
        ByteBuffer c = ByteBuffer.allocate(4).order(java.nio.ByteOrder.LITTLE_ENDIAN);
        c.putInt(3).flip();
        try { Cdr.readCount(c, 0, 2); throw new AssertionError("over bound"); }
        catch (CdrCannotConstructException expected) { }
        ByteBuffer huge = ByteBuffer.allocate(4).order(java.nio.ByteOrder.LITTLE_ENDIAN);
        huge.putInt(-1).flip();
        try { Cdr.readCount(huge, 0, Integer.MAX_VALUE); throw new AssertionError("over int range"); }
        catch (CdrCannotConstructException wrong) { throw new AssertionError("int range is not a type bound"); }
        catch (IllegalArgumentException expected) { }
    }

    public static void main(String[] args) {
        Cdr.requireApi(1);
        Cdr.requireApi(2);
        Cdr.requireApi(3);
        Cdr.requireApi(4);
        Cdr.requireApi(5);
        Cdr.requireApi(6);
        try { Cdr.requireApi(7); throw new AssertionError("accepted newer API"); }
        catch (LinkageError error) { check(error.getMessage().contains("runtime provides 6")); }
        tryConstruct();
        check(Cdr.payloadEnd(new byte[]{0, 1, 0, 3, 1, 0, 0, 0, 9, 0, 0, 0}) == 9);
        check(Cdr.payloadEnd(new byte[]{0, 1, 0, 0, 1, 0, 0, 0, 9, 0, 0, 0}) == 12);
        check(Cdr.payloadEnd(new byte[]{0, 1, 0, 3, 1, 0, 0, 0, 9}) == 9);
        check(Cdr.payloadEnd(new byte[]{0, 1, 0, 3}) == 4);
        parameterLists();
        byte[] bytes = new byte[12]; Arrays.fill(bytes, (byte)127);
        ByteBuffer buffer = ByteBuffer.wrap(bytes).order(ByteOrder.BIG_ENDIAN);
        buffer.position(5); Cdr.align(buffer,4,4);
        check(buffer.position() == 8); check(buffer.order() == ByteOrder.BIG_ENDIAN);
        for (byte b : bytes) check(b == 127);
        buffer.position(5); Cdr.alignKey(buffer,4,4);
        check(bytes[4] == 127 && bytes[5] == 0 && bytes[6] == 0 && bytes[7] == 0 && bytes[8] == 127);
        ByteBuffer readOnly = buffer.asReadOnlyBuffer(); readOnly.position(5);
        Cdr.align(readOnly,4,4); check(readOnly.position() == 8);
        readOnly.position(5);
        try { Cdr.alignKey(readOnly,4,4); throw new AssertionError(); }
        catch (ReadOnlyBufferException expected) { }
        reject(new byte[]{0,0,0,0}, IllegalArgumentException.class,4);
        reject(new byte[]{-1,-1,-1,-1}, BufferUnderflowException.class,4);
        reject(new byte[]{2,0,0,0,120,1}, IllegalArgumentException.class,4);
        reject(new byte[]{2,0,0,0,120}, BufferUnderflowException.class,4);
        reject(new byte[]{1,0,0}, BufferUnderflowException.class,0);
        for (int mode = 0; mode < 3; mode++) {
            ByteBuffer wire = mode == 1 ? ByteBuffer.allocateDirect(32) : ByteBuffer.allocate(32);
            wire.order(ByteOrder.LITTLE_ENDIAN); wire.position(5);
            Cdr.writeString(wire,4,"é"); check(wire.position() == 15);
            wire.limit(15); wire.position(5);
            if (mode == 2) wire = wire.asReadOnlyBuffer().order(ByteOrder.LITTLE_ENDIAN);
            check(Cdr.readString(wire,4).equals("é")); check(wire.position() == 15);
            wire.position(5); Cdr.skipString(wire,4); check(wire.position() == 15);
        }
        byte[] shortBytes = new byte[8]; Arrays.fill(shortBytes,(byte)127);
        ByteBuffer shortBuffer = ByteBuffer.wrap(shortBytes); shortBuffer.position(1);
        try { Cdr.writeString(shortBuffer,0,"x"); throw new AssertionError(); }
        catch (BufferOverflowException expected) { }
        check(shortBuffer.position() == 1);
        for (byte b : shortBytes) check(b == 127);
        for (ByteOrder order : new ByteOrder[]{ByteOrder.BIG_ENDIAN,ByteOrder.LITTLE_ENDIAN}) {
            ByteBuffer wire = ByteBuffer.allocate(16).order(order);
            Cdr.writeString(wire,0,"é"); check(wire.order() == order);
            wire.flip(); check(Cdr.readString(wire,0).equals("é")); check(wire.order() == order);
        }
        ByteBuffer invalidUtf8 = ByteBuffer.wrap(new byte[]{2,0,0,0,(byte)0xc3,0}).order(ByteOrder.LITTLE_ENDIAN);
        check(Cdr.readString(invalidUtf8,0).equals("\ufffd"));
        ByteBuffer surrogate = ByteBuffer.allocate(6).order(ByteOrder.LITTLE_ENDIAN);
        Cdr.writeString(surrogate,0,"\ud800");
        check(Arrays.equals(surrogate.array(),new byte[]{2,0,0,0,63,0}));
        byte[] f128Bytes = new byte[]{
            0x3f,(byte)0xff,0x01,0x23,0x45,0x67,(byte)0x89,(byte)0xab,
            (byte)0xcd,(byte)0xef,0x10,0x20,0x30,0x40,0x50,0x60
        };
        Float128 f128 = Float128.fromBytes(f128Bytes);
        check(f128.high == 0x3fff0123456789abL && f128.low == 0xcdef102030405060L);
        check(Arrays.equals(f128.toBytes(), f128Bytes));
        check(f128.toString().equals("Float128(0x3FFF0123456789ABCDEF102030405060)"));
        check(Float128.ZERO.toString().equals("Float128(0x00000000000000000000000000000000)"));
        check(f128.equals(new Float128(f128.high, f128.low)) && f128.hashCode() == new Float128(f128.high, f128.low).hashCode());
        check(!f128.equals(Float128.ZERO) && !f128.equals("not-a-float128"));
        // Verify toBytes returns a defensive copy.
        byte[] copy = f128.toBytes();
        copy[0] = 0;
        check(f128.toBytes()[0] == 0x3f);
        try { Float128.fromBytes(null); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Float128.fromBytes(new byte[15]); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Float128.fromBytes(new byte[17]); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        ByteBuffer f128Buf = ByteBuffer.allocate(16).order(ByteOrder.LITTLE_ENDIAN);
        try { Cdr.writeF128(f128Buf, null); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        check(f128Buf.position() == 0);

        // Bulk Float128 array/list/skip operations (both byte orders + atomicity).
        Float128 f128b = new Float128(0x8000000000000000L, 1L);
        Float128[] arr = new Float128[]{f128, f128b, Float128.ZERO};
        java.util.List<Float128> list = Arrays.asList(f128, f128b, Float128.ZERO);
        for (ByteOrder order : new ByteOrder[]{ByteOrder.BIG_ENDIAN, ByteOrder.LITTLE_ENDIAN}) {
            ByteBuffer bulk = ByteBuffer.allocate(64).order(order);
            Cdr.writeF128Array(bulk, arr);
            check(bulk.position() == 48);
            bulk.flip();
            Float128[] decodedArr = Cdr.readF128Array(bulk, 3);
            check(bulk.position() == 48 && Arrays.equals(decodedArr, arr));
            bulk.position(0);
            Cdr.skipF128Array(bulk, 3);
            check(bulk.position() == 48);

            // 3-arg writeF128Array with count < arr.length and count == 0.
            bulk.clear();
            Cdr.writeF128Array(bulk, arr, 2);
            check(bulk.position() == 32);
            Cdr.writeF128Array(bulk, arr, 0);
            check(bulk.position() == 32);
            bulk.flip();
            check(Arrays.equals(Cdr.readF128Array(bulk, 0), new Float128[0]));
            check(Arrays.equals(Cdr.readF128Array(bulk, 2), new Float128[]{f128, f128b}));
            check(bulk.position() == 32);
            Cdr.skipF128Array(bulk, 0);
            check(bulk.position() == 32);

            // Bulk list round-trip and mutability.
            bulk.clear();
            Cdr.writeF128List(bulk, list);
            check(bulk.position() == 48);
            bulk.flip();
            java.util.List<Float128> decodedList = Cdr.readF128List(bulk, 3);
            check(bulk.position() == 48 && decodedList.equals(list));
            decodedList.add(Float128.ZERO);
            check(decodedList.size() == 4);
            java.util.List<Float128> emptyList = Cdr.readF128List(bulk, 0);
            check(emptyList.isEmpty());
            emptyList.add(f128);
            check(emptyList.size() == 1);

            // Verify bulk wire bytes match scalar writeF128.
            ByteBuffer scalarWire = ByteBuffer.allocate(48).order(order);
            for (Float128 v : arr) Cdr.writeF128(scalarWire, v);
            ByteBuffer bulkWire = ByteBuffer.allocate(48).order(order);
            Cdr.writeF128Array(bulkWire, arr);
            check(Arrays.equals(scalarWire.array(), bulkWire.array()));
        }

        // Validation and atomicity on error (position and buffer bytes preserved).
        byte[] sentinel = new byte[32];
        Arrays.fill(sentinel, (byte) 0x5a);
        ByteBuffer guarded = ByteBuffer.wrap(sentinel).order(ByteOrder.LITTLE_ENDIAN);
        try { Cdr.writeF128Array(guarded, null); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Cdr.writeF128Array(guarded, null, 0); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Cdr.writeF128Array(guarded, arr, -1); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Cdr.writeF128Array(guarded, arr, 4); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Cdr.writeF128Array(guarded, arr); throw new AssertionError(); }
        catch (BufferOverflowException expected) { }
        try { Cdr.writeF128Array(guarded, new Float128[]{f128, null}, 2); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Cdr.writeF128List(guarded, null); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Cdr.writeF128List(guarded, list); throw new AssertionError(); }
        catch (BufferOverflowException expected) { }
        try { Cdr.writeF128List(guarded, Arrays.asList(f128, null)); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        check(guarded.position() == 0);
        for (byte b : sentinel) check(b == (byte) 0x5a);

        try { Cdr.readF128Array(guarded, -1); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Cdr.readF128Array(guarded, 3); throw new AssertionError(); }
        catch (BufferUnderflowException expected) { }
        try { Cdr.readF128Array(guarded, Integer.MAX_VALUE); throw new AssertionError(); }
        catch (BufferUnderflowException expected) { }
        try { Cdr.readF128List(guarded, -1); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Cdr.readF128List(guarded, 3); throw new AssertionError(); }
        catch (BufferUnderflowException expected) { }
        try { Cdr.readF128List(guarded, Integer.MAX_VALUE); throw new AssertionError(); }
        catch (BufferUnderflowException expected) { }
        try { Cdr.skipF128Array(guarded, -1); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        try { Cdr.skipF128Array(guarded, 3); throw new AssertionError(); }
        catch (BufferUnderflowException expected) { }
        try { Cdr.skipF128Array(guarded, Integer.MAX_VALUE); throw new AssertionError(); }
        catch (BufferUnderflowException expected) { }
        check(guarded.position() == 0);
        System.out.println("Java CDR runtime API 3 passed");
    }
}
