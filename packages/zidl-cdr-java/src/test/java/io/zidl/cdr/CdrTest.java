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

    public static void main(String[] args) {
        Cdr.requireApi(1);
        Cdr.requireApi(2);
        Cdr.requireApi(3);
        try { Cdr.requireApi(4); throw new AssertionError("accepted newer API"); }
        catch (LinkageError error) { check(error.getMessage().contains("runtime provides 3")); }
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
