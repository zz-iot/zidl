import java.lang.reflect.*;
import java.nio.*;
import java.nio.file.*;
import java.util.*;

// Generated Java codecs against the type-evolution vectors (README.md), all
// little-endian, as Java codecs write.
public final class EvolutionTest {
    static String prefix;
    static Class<?> type(String name) throws Exception { return Class.forName(prefix + name); }
    static void check(boolean v, String why) { if (!v) throw new AssertionError(why); }
    static byte[] hex(String s) {
        byte[] b = new byte[s.length() / 2];
        for (int i = 0; i < b.length; i++) b[i] = (byte)Integer.parseInt(s.substring(2 * i, 2 * i + 2), 16);
        return b;
    }

    /** Decodes `bytes` as the named type, whole or selected. */
    static Object decode(String name, byte[] bytes, int version, boolean selected) throws Exception {
        ByteBuffer b = ByteBuffer.wrap(bytes).asReadOnlyBuffer().order(ByteOrder.LITTLE_ENDIAN);
        b.limit(io.zidl.cdr.Cdr.payloadEnd(bytes));
        b.position(4);
        return selected
            ? type(name).getMethod("deserializeSelected", ByteBuffer.class, int.class, int.class, long.class).invoke(null, b, 4, version, -1L)
            : type(name).getMethod("deserializeFrom", ByteBuffer.class, int.class, int.class).invoke(null, b, 4, version);
    }

    /** Decodes `bytes` and writes the value again with their header. */
    static byte[] roundTrip(String name, byte[] bytes, int version, boolean selected) throws Exception {
        Object o = decode(name, bytes, version, selected);
        ByteBuffer w = ByteBuffer.allocate(1024).order(ByteOrder.LITTLE_ENDIAN);
        w.put(bytes, 0, 2);
        w.put((byte)0);
        w.put((byte)0);
        o.getClass().getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(o, w, 4, version);
        return Arrays.copyOf(w.array(), w.position());
    }

    static boolean selectable(String name) throws Exception {
        for (Method m : type(name).getMethods()) if (m.getName().equals("deserializeSelected")) return true;
        return false;
    }

    public static void main(String[] args) throws Exception {
        prefix = args[1];
        int count = 0;
        for (String line : Files.readAllLines(Paths.get(args[0]))) {
            String[] f = line.trim().split("\\s+");
            String name = f[0], writer = f[2], reader = f[3];
            int version = Integer.parseInt(f[1]);
            byte[] in = hex(f[4]);
            String what = name + " v" + version + ": ";
            // The writer's own type reads its value whole: the input up to its
            // padding, which no options bits mark when written again.
            byte[] own = Arrays.copyOf(in, io.zidl.cdr.Cdr.payloadEnd(in));
            own[2] = 0;
            own[3] = 0;
            check(Arrays.equals(roundTrip(writer, in, version, false), own), what + writer);
            for (boolean selected : selectable(reader) ? new boolean[]{false, true} : new boolean[]{false}) {
                String mode = what + reader + " selected=" + selected;
                if (f[5].equals("ERR")) {
                    try {
                        decode(reader, in, version, selected);
                    } catch (InvocationTargetException e) {
                        check(e.getCause() instanceof RuntimeException, mode + ": " + e.getCause());
                        continue;
                    }
                    throw new AssertionError(mode + " accepted");
                }
                check(Arrays.equals(roundTrip(reader, in, version, selected), hex(f[5])), mode);
            }
            count++;
        }
        check(count > 40, "vector count");
        // A writer can't send a string over its bound either.
        Object over = type("StrR").getConstructor().newInstance();
        type("StrR").getMethod("set_s", String.class).invoke(over, "abcde");
        for (int version = 1; version <= 2; version++) {
            ByteBuffer w = ByteBuffer.allocate(1024).order(ByteOrder.LITTLE_ENDIAN);
            try {
                over.getClass().getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(over, w, 0, version);
                throw new AssertionError("over-bound string serialized");
            } catch (InvocationTargetException e) {
                check(e.getCause() instanceof IllegalArgumentException, "over-bound string: " + e.getCause());
            }
        }
        System.out.println("type evolution Java: all checks passed");
    }
}
