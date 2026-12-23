import java.lang.reflect.*;
import java.nio.*;
import java.nio.file.*;
import java.util.*;

// Generated Java mutable codecs against the independent vectors (README.md):
// the little-endian rows, as Java codecs write little-endian.
public final class MutableTest {
    static String prefix;
    static Class<?> type(String name) throws Exception { return Class.forName(prefix + name); }
    static void check(boolean v, String why) { if (!v) throw new AssertionError(why); }
    static byte[] hex(String s) {
        byte[] b = new byte[s.length() / 2];
        for (int i = 0; i < b.length; i++) b[i] = (byte)Integer.parseInt(s.substring(2 * i, 2 * i + 2), 16);
        return b;
    }
    static ByteBuffer reader(byte[] bytes) {
        ByteBuffer b = ByteBuffer.wrap(bytes).asReadOnlyBuffer().order(ByteOrder.LITTLE_ENDIAN);
        b.position(4);
        return b;
    }
    static Object decode(String name, boolean key, byte[] bytes, int version) throws Exception {
        ByteBuffer b = reader(bytes);
        Object o = type(name).getMethod(key ? "deserializeKeyValue" : "deserializeFrom", ByteBuffer.class, int.class, int.class).invoke(null, b, 4, version);
        check(b.position() == bytes.length && b.limit() == bytes.length, "reader bounds " + name);
        return o;
    }
    static byte[] encode(Object o, boolean key, byte[] header, int version) throws Exception {
        ByteBuffer b = ByteBuffer.allocate(1024).order(ByteOrder.LITTLE_ENDIAN);
        b.put(header, 0, 4);
        o.getClass().getMethod(key ? "serializeKeyValue" : "serialize", ByteBuffer.class, int.class, int.class).invoke(o, b, 4, version);
        return Arrays.copyOf(b.array(), b.position());
    }
    // Each input decodes to a value writing `exact` again, skips whole, and
    // fails to decode when truncated.
    static void check(String name, boolean key, int version, byte[] exact, byte[] other) throws Exception {
        for (byte[] bytes : new byte[][]{exact, other}) {
            Object o = decode(name, key, bytes, version);
            check(Arrays.equals(exact, encode(o, key, exact, version)), "wire bytes " + name + " " + version);
            if (!key) {
                ByteBuffer b = reader(bytes);
                type(name).getMethod("skip", ByteBuffer.class, int.class, int.class).invoke(null, b, 4, version);
                check(b.position() == bytes.length, "skip " + name);
            }
            for (int n = 4; n < bytes.length; n++) {
                try {
                    decode(name, key, Arrays.copyOf(bytes, n), version);
                    throw new AssertionError("accepted truncation " + name + " at " + n);
                } catch (InvocationTargetException e) {
                    check(e.getCause() instanceof RuntimeException, "unexpected decode failure " + e.getCause());
                }
            }
        }
    }
    static Map<String, byte[]> exact = new HashMap<>();
    public static void main(String[] args) throws Exception {
        prefix = args[2];
        int rows = 0;
        for (String line : Files.readAllLines(Paths.get(args[0]))) {
            String[] f = line.split(" +");
            if (!f[3].equals("0")) continue;
            String name = f[0];
            boolean key = name.equals("SampleKey");
            byte[] e = hex(f[4]);
            exact.put(f[0] + " " + f[1] + " " + f[2], e);
            check(key ? "Sample" : name, key, Integer.parseInt(f[2]), e, hex(f[5]));
            rows++;
        }
        check(rows == 24, "vector count");
        int refs = 0;
        for (String line : Files.readAllLines(Paths.get(args[1]))) {
            String[] f = line.split(" +");
            if (!f[3].equals("0")) continue;
            check(f[0], false, Integer.parseInt(f[2]), exact.get(f[0] + " " + f[1] + " " + f[2]), hex(f[4]));
            refs++;
        }
        check(refs == 18, "reference count");

        // A decoded XCDR1 sample has its values, including an array union arm.
        Object wrapper = decode("Wrapper", false, exact.get("Wrapper 6 1"), 1);
        Object pick = wrapper.getClass().getMethod("get_pick").invoke(wrapper);
        check(Arrays.equals((long[])pick.getClass().getMethod("get_grid").invoke(pick), new long[]{0x0102030405060708L, 9}), "array arm");
        check(wrapper.getClass().getMethod("get_other").invoke(wrapper) == null, "absent optional");

        // An unknown must-understand member makes a sample unreadable.
        byte[] unknown = {
            0x00, 0x03, 0x00, 0x00,
            0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
            0x34, 0x52, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x02, 0x7f, 0x00, 0x00,
        };
        try {
            decode("Leaf", false, unknown, 1);
            throw new AssertionError("accepted an unknown must-understand member");
        } catch (InvocationTargetException e) {
            check(e.getCause() instanceof IllegalArgumentException, "must-understand failure " + e.getCause());
        }
        // PID_IGNORE is skipped even with FLAG_MUST_UNDERSTAND.
        byte[] ignored = {
            0x00, 0x03, 0x00, 0x00,
            0x03, 0x7f, 0x04, 0x00, (byte)0xde, (byte)0xad, (byte)0xbe, (byte)0xef,
            0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00,
            0x01, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40,
            0x02, 0x3f, 0x00, 0x00,
        };
        Object leaf = decode("Leaf", false, ignored, 1);
        check((byte)leaf.getClass().getMethod("get_tag").invoke(leaf) == 1, "tag after PID_IGNORE");
        check((double)leaf.getClass().getMethod("get_value").invoke(leaf) == 2.0, "value after PID_IGNORE");
        System.out.println("Java mutable wire vectors passed");
    }
}
