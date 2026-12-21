import java.nio.*;
import java.util.Arrays;
public class ParityTest {
    private static void rejectBoolean(String method, byte[] wire, int version) throws Exception {
        try {
            FrameTest.call("BooleanValues", method, ByteBuffer.wrap(wire), 0, version);
            throw new AssertionError("accepted invalid boolean in " + method);
        } catch (IllegalArgumentException expected) { }
    }

    private static void checkMethodNames(String prefix) throws Exception {
        Class<?> names = Class.forName(prefix + "MethodNames");
        Object original = names.getConstructor(int.class, int.class, int.class, int.class).newInstance(1, 2, 3, 4);
        ByteBuffer wire = ByteBuffer.allocate(16);
        names.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(original, wire, 0, 2);
        wire.flip();
        int index = (Integer) names.getMethod("fieldIndex", String.class).invoke(null, "deserializeSelected");
        FrameTest.check(index == 1);
        Object projected = names.getMethod("deserializeSelected", ByteBuffer.class, int.class, int.class, long.class)
            .invoke(null, wire, 0, 2, 1L << index);
        FrameTest.check(CollectionTest.get(projected, "deserializeSelected").equals(2));
        FrameTest.check(CollectionTest.get(projected, "serialize").equals(0));
    }

    public static void main(String[] args) throws Exception {
        FrameTest.prefix = args[0];
        checkMethodNames(args[0]);
        Class<?> type = Class.forName(args[0] + "FixedValues");
        // The double 1e30 represents the integer 1000000000000000019884624838656.
        byte[] expected = {
            0x12,0x34,0x5c,0,1,0x23,0x45,0x6d,
            0x10,0,0,0,0,0,0,0,0x01,(byte)0x98,(byte)0x84,0x62,0x48,0x38,0x65,0x6c,
            7,0,0,0
        };
        for (int version : new int[]{1,2}) {
            Object value = type.getConstructor().newInstance();
            type.getMethod("set_small", double.class).invoke(value,123.45);
            type.getMethod("set_large", double.class).invoke(value,-1234.56);
            type.getMethod("set_wide", double.class).invoke(value,1e30);
            type.getMethod("set_tail", int.class).invoke(value,7);
            ByteBuffer b = ByteBuffer.allocate(expected.length);
            type.getMethod("serialize", ByteBuffer.class,int.class,int.class).invoke(value,b,0,version);
            FrameTest.check(Arrays.equals(b.array(),expected));
            b.flip();
            Object decoded = FrameTest.call("FixedValues","deserializeFrom",b,0,version);
            FrameTest.check(CollectionTest.get(decoded,"small").equals(123.45));
            FrameTest.check(CollectionTest.get(decoded,"large").equals(-1234.56));
            FrameTest.check(CollectionTest.get(decoded,"wide").equals(1e30));
            FrameTest.check(CollectionTest.get(decoded,"tail").equals(7));
            FrameTest.check(b.position() == expected.length);
            b.rewind(); FrameTest.call("FixedValues","skip",b,0,version);
            FrameTest.check(b.position() == expected.length);
            for (String method : new String[]{"deserializeFrom", "deserializeSelected", "deserializeSelectedAll", "skip"}) {
                byte[] malformed = expected.clone();
                malformed[23] = 0x6B;
                try {
                    FrameTest.call("FixedValues", method, ByteBuffer.wrap(malformed), 0, version);
                    throw new AssertionError("accepted invalid fixed-point sign");
                } catch (IllegalArgumentException expectedFailure) { }
            }
        }
        byte[] booleans = {1,0,1,0,2,0,0,0,0,1};
        for (int version : new int[]{1,2}) {
            Object decoded = FrameTest.call("BooleanValues", "deserializeFrom", ByteBuffer.wrap(booleans), 0, version);
            FrameTest.check(CollectionTest.get(decoded, "flag").equals(true));
            FrameTest.check(Arrays.equals((boolean[])CollectionTest.get(decoded, "flags"), new boolean[]{false,true}));
            FrameTest.check(CollectionTest.get(decoded, "more").equals(Arrays.asList(false,true)));
            for (String method : new String[]{"deserializeFrom", "deserializeSelected",
                                            "deserializeSelectedAll", "skip"}) {
                for (int index : new int[]{0, 2, 9}) {
                    for (byte invalid : new byte[]{2, (byte)0xFF}) {
                        byte[] malformed = booleans.clone();
                        malformed[index] = invalid;
                        rejectBoolean(method, malformed, version);
                    }
                }
            }
            rejectBoolean("deserializeKey", new byte[]{2}, version);
        }
        Class<?> optional = Class.forName(args[0] + "OptionalValues");
        for (int version : new int[]{1,2}) {
            for (Integer field : new Integer[]{null,7}) {
                Object value = optional.getConstructor().newInstance();
                optional.getMethod("set_value",Integer.class).invoke(value,field);
                optional.getMethod("set_tail",int.class).invoke(value,11);
                ByteBuffer wire = ByteBuffer.allocate(64);
                optional.getMethod("serialize",ByteBuffer.class,int.class,int.class).invoke(value,wire,0,version);
                int end = wire.position(); wire.flip();
                Object decoded = FrameTest.call("OptionalValues","deserializeFrom",wire,0,version);
                FrameTest.check(java.util.Objects.equals(CollectionTest.get(decoded,"value"),field));
                FrameTest.check(CollectionTest.get(decoded,"tail").equals(11));
                FrameTest.check(wire.position() == end);
                wire.rewind(); FrameTest.call("OptionalValues","skip",wire,0,version);
                FrameTest.check(wire.position() == end);
            }
        }
        Class<?> flags = Class.forName(args[0] + "Flags");
        Object bits = flags.getConstructor().newInstance();
        flags.getMethod("set_value",short.class).invoke(bits,(short)0xabc);
        ByteBuffer b = ByteBuffer.allocate(4); b.position(1);
        flags.getMethod("serialize",ByteBuffer.class,int.class,int.class).invoke(bits,b,0,2);
        FrameTest.check(Arrays.equals(b.array(),new byte[]{0,0,(byte)0xbc,0x0a}));
        b.position(1);
        Object decodedBits = FrameTest.call("Flags","deserializeFrom",b,0,2);
        FrameTest.check(((Number)CollectionTest.get(decodedBits,"value")).intValue() == 0xabc);
        System.out.println("Java CDR output parity passed");
    }
}
