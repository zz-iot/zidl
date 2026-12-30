import java.nio.*;
import java.util.*;
public class CollectionTest {
    static void reject(String type, String method, ByteBuffer b, Class<?> error, int position) throws Exception {
        int limit = b.limit();
        try { FrameTest.call(type, method, b, 0, 2); throw new AssertionError("accepted malformed collection"); }
        catch (RuntimeException e) { if (e.getClass() != error) throw new AssertionError(type + ": expected " + error.getSimpleName(), e); }
        FrameTest.check(b.position() == position); FrameTest.check(b.limit() == limit);
    }
    static Object get(Object value, String field) throws Exception { return value.getClass().getMethod("get_" + field).invoke(value); }
    public static void main(String[] args) throws Exception {
        FrameTest.prefix = args[0];
        reject("Numbers", "skip", FrameTest.wire(-1, 11), IllegalArgumentException.class, 4);
        for (String method : new String[]{"deserializeFrom", "deserializeKey", "skip", "deserializeSelected", "deserializeSelectedAll"}) {
            reject("Numbers", method, FrameTest.wire(-1, 11), IllegalArgumentException.class, 4);
            reject("Numbers", method, ByteBuffer.allocate(3), BufferUnderflowException.class, 0);
            reject("Numbers", method, FrameTest.wire(Integer.MAX_VALUE), BufferUnderflowException.class, 4);
            // Over the bound, a decoder can't construct the value (XTypes 1.3
            // Table 18); a skip, and a selected decode that leaves the
            // member out, are structural and cross it.
            if (method.equals("skip") || method.equals("deserializeSelected")) {
                ByteBuffer over = FrameTest.wire(3, 7, 8, 9);
                FrameTest.call("Bounded", method, over, 0, 2); FrameTest.check(!over.hasRemaining());
            } else reject("Bounded", method, FrameTest.wire(3, 7, 8, 9), io.zidl.cdr.CdrCannotConstructException.class, 4);
            reject("Words", method, FrameTest.wire(4, 1, 1, 0, 11), BufferUnderflowException.class, 8);
            reject("Words", method, FrameTest.wire(-1, 1), BufferUnderflowException.class, 4);
            reject("WordArray", method, FrameTest.wire(0, 1, 0, 11), BufferUnderflowException.class, 4);
        }
        for (String method : new String[]{"deserializeFrom", "skip"}) {
            reject("Dict", method, FrameTest.wire(8, 1, 1, 0, 11), BufferUnderflowException.class, 12);
            reject("BoundedMap", method, FrameTest.wire(-1), IllegalArgumentException.class, 4);
            reject("BoundedMap", method, FrameTest.wire(3), method.equals("skip") ? BufferUnderflowException.class : io.zidl.cdr.CdrCannotConstructException.class, 4);
            reject("Dict", method, FrameTest.wire(4, Integer.MAX_VALUE), BufferUnderflowException.class, 8);
            reject("Dict", method, FrameTest.wire(16, Integer.MAX_VALUE, 1, 0, 7, 11), BufferUnderflowException.class, 20);
            reject("NestedValues", method, FrameTest.wire(8, 1, Integer.MAX_VALUE), BufferUnderflowException.class, 12);
        }
        ByteBuffer empty = FrameTest.wire(4, 3, 11);
        Object empties = FrameTest.call("EmptyValues", "deserializeFrom", empty, 0, 2);
        FrameTest.check(((List<?>) get(empties, "values")).size() == 3);
        FrameTest.check(get(empties, "tail").equals(11));
        ByteBuffer words = FrameTest.wire(12, 1, 1, 0, 11);
        Object value = FrameTest.call("Words", "deserializeFrom", words, 0, 2);
        FrameTest.check(((List<?>)get(value, "values")).equals(Collections.singletonList("")));
        FrameTest.check(get(value, "tail").equals(11));
        for (int version : new int[]{1,2}) {
            ByteBuffer wire = version == 1 ? FrameTest.wire(1, 1, 0, 11) : FrameTest.wire(12, 1, 1, 0, 11);
            FrameTest.call("Words", "skip", wire, 0, version); FrameTest.check(wire.position() == wire.limit());
        }
        ByteBuffer dict = FrameTest.wire(16, 1, 1, 0, 7, 11);
        Object dictValue = FrameTest.call("Dict", "deserializeFrom", dict, 0, 2);
        FrameTest.check(get(dictValue, "values").equals(Collections.singletonMap("",7)));
        FrameTest.check(get(dictValue, "tail").equals(11));
        for (int mode = 0; mode < 3; mode++) {
            ByteBuffer b = mode == 1 ? ByteBuffer.allocateDirect(32) : ByteBuffer.allocate(32);
            b.order(ByteOrder.LITTLE_ENDIAN); b.position(8);
            b.putInt(12).putInt(1).putInt(1).putInt(0).putInt(11); b.position(5);
            if (mode == 2) b = b.asReadOnlyBuffer();
            FrameTest.call("Words", "deserializeFrom", b, 4, 2);
            FrameTest.check(b.position() == 28); FrameTest.check(b.limit() == 32);
        }
        ByteBuffer nested = FrameTest.wire(16, 1, 2, 7, 8, 11);
        Object nestedValue = FrameTest.call("NestedValues", "deserializeFrom", nested, 0, 2);
        FrameTest.check(get(nestedValue, "tail").equals(11));
        FrameTest.check(((List<?>)get(nestedValue, "values")).get(0).equals(Arrays.asList(7,8)));

        // Optional array members (final, mutable, inherited) — present and absent across XCDR1 & XCDR2.
        for (int version : new int[]{1, 2}) {
            Class<?> optCls = Class.forName(FrameTest.prefix + "OptionalArrays");
            Object opt = optCls.getDeclaredConstructor().newInstance();
            optCls.getMethod("set_arr", int[].class).invoke(opt, (Object) new int[]{10, 20, 30});
            optCls.getMethod("set_grid", int[][].class).invoke(opt, (Object) new int[][]{{1, 2}, {3, 4}});
            optCls.getMethod("set_words", String[].class).invoke(opt, (Object) new String[]{"hi", "there"});
            optCls.getMethod("set_tail", int.class).invoke(opt, 99);
            ByteBuffer ob = ByteBuffer.allocate(256).order(ByteOrder.LITTLE_ENDIAN);
            optCls.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(opt, ob, 0, version);
            ob.flip();
            Object dec = FrameTest.call("OptionalArrays", "deserializeFrom", ob, 0, version);
            FrameTest.check(!ob.hasRemaining());
            FrameTest.check(Arrays.equals((int[]) get(dec, "arr"), new int[]{10, 20, 30}));
            FrameTest.check(Arrays.deepEquals((int[][]) get(dec, "grid"), new int[][]{{1, 2}, {3, 4}}));
            FrameTest.check(Arrays.equals((String[]) get(dec, "words"), new String[]{"hi", "there"}));
            FrameTest.check(get(dec, "tail").equals(99));

            // Absent optional arrays decode to null.
            Object optNull = optCls.getDeclaredConstructor().newInstance();
            optCls.getMethod("set_tail", int.class).invoke(optNull, 77);
            ob.clear();
            optCls.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(optNull, ob, 0, version);
            ob.flip();
            Object decNull = FrameTest.call("OptionalArrays", "deserializeFrom", ob, 0, version);
            FrameTest.check(!ob.hasRemaining());
            FrameTest.check(get(decNull, "arr") == null && get(decNull, "grid") == null && get(decNull, "words") == null);
            FrameTest.check(get(decNull, "tail").equals(77));

            // Mutable struct with optional array member (XCDR2 only).
            if (version == 2) {
                Class<?> mutCls = Class.forName(FrameTest.prefix + "MutableOptionalArrays");
                Object mut = mutCls.getDeclaredConstructor().newInstance();
                mutCls.getMethod("set_arr", int[].class).invoke(mut, (Object) new int[]{4, 5});
                mutCls.getMethod("set_tail", int.class).invoke(mut, 42);
                ob.clear();
                mutCls.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(mut, ob, 0, version);
                ob.flip();
                Object decMut = FrameTest.call("MutableOptionalArrays", "deserializeFrom", ob, 0, version);
                FrameTest.check(!ob.hasRemaining());
                FrameTest.check(Arrays.equals((int[]) get(decMut, "arr"), new int[]{4, 5}));
                FrameTest.check(get(decMut, "tail").equals(42));
            }

            // Inherited base-struct optional array member.
            Class<?> derCls = Class.forName(FrameTest.prefix + "DerivedOptionalArray");
            Object der = derCls.getDeclaredConstructor().newInstance();
            derCls.getMethod("set_base_arr", int[].class).invoke(der, (Object) new int[]{7, 8});
            derCls.getMethod("set_tail", int.class).invoke(der, 13);
            ob.clear();
            derCls.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(der, ob, 0, version);
            ob.flip();
            Object decDer = FrameTest.call("DerivedOptionalArray", "deserializeFrom", ob, 0, version);
            FrameTest.check(!ob.hasRemaining());
            FrameTest.check(Arrays.equals((int[]) get(decDer, "base_arr"), new int[]{7, 8}));
            FrameTest.check(get(decDer, "tail").equals(13));

            // Maps with array values (primitive 1D, string 1D, primitive 2D).
            Class<?> mapCls = Class.forName(FrameTest.prefix + "ArrayMaps");
            Object am = mapCls.getDeclaredConstructor().newInstance();
            Map<String, int[]> ints = new LinkedHashMap<>();
            ints.put("a", new int[]{1, 2, 3});
            Map<Integer, String[]> strs = new LinkedHashMap<>();
            strs.put(7, new String[]{"foo", "bar"});
            Map<String, int[][]> grids = new LinkedHashMap<>();
            grids.put("g", new int[][]{{5, 6}, {7, 8}});
            mapCls.getMethod("set_ints", Map.class).invoke(am, ints);
            mapCls.getMethod("set_strs", Map.class).invoke(am, strs);
            mapCls.getMethod("set_grids", Map.class).invoke(am, grids);
            ob.clear();
            mapCls.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(am, ob, 0, version);
            ob.flip();
            Object decAm = FrameTest.call("ArrayMaps", "deserializeFrom", ob, 0, version);
            FrameTest.check(!ob.hasRemaining());
            @SuppressWarnings("unchecked")
            Map<String, int[]> decInts = (Map<String, int[]>) get(decAm, "ints");
            @SuppressWarnings("unchecked")
            Map<Integer, String[]> decStrs = (Map<Integer, String[]>) get(decAm, "strs");
            @SuppressWarnings("unchecked")
            Map<String, int[][]> decGrids = (Map<String, int[][]>) get(decAm, "grids");
            FrameTest.check(Arrays.equals(decInts.get("a"), new int[]{1, 2, 3}));
            FrameTest.check(Arrays.equals(decStrs.get(7), new String[]{"foo", "bar"}));
            FrameTest.check(Arrays.deepEquals(decGrids.get("g"), new int[][]{{5, 6}, {7, 8}}));

            // char, wchar, @bit_bound(8) enum, and @bit_bound(16) enum union discriminators
            // must serialize and deserialize at their exact 1- or 2-byte wire widths.
            Class<?> cuCls = Class.forName(FrameTest.prefix + "CharDiscUnion");
            Object cu = cuCls.getDeclaredConstructor().newInstance();
            cuCls.getMethod("set_byte_val", byte.class).invoke(cu, (byte) 0x5a);
            ob.clear();
            cuCls.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(cu, ob, 0, version);
            FrameTest.check(ob.position() == 2); // 1-byte char + 1-byte octet
            ob.flip();
            Object decCu = FrameTest.call("CharDiscUnion", "deserializeFrom", ob, 0, version);
            FrameTest.check(!ob.hasRemaining() && get(decCu, "byte_val").equals((byte) 0x5a));

            Class<?> wuCls = Class.forName(FrameTest.prefix + "WcharDiscUnion");
            Object wu = wuCls.getDeclaredConstructor().newInstance();
            wuCls.getMethod("set_byte_val", byte.class).invoke(wu, (byte) 0x3c);
            ob.clear();
            wuCls.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(wu, ob, 0, version);
            FrameTest.check(ob.position() == (version == 2 ? 7 : 3)); // [4-byte DHEADER] + 2-byte wchar + 1-byte octet
            ob.flip();
            Object decWu = FrameTest.call("WcharDiscUnion", "deserializeFrom", ob, 0, version);
            FrameTest.check(!ob.hasRemaining() && get(decWu, "byte_val").equals((byte) 0x3c));

            Class<?> e8Cls = Class.forName(FrameTest.prefix + "SmallEnumUnion");
            Object e8 = e8Cls.getDeclaredConstructor().newInstance();
            e8Cls.getMethod("set_byte_val", byte.class).invoke(e8, (byte) 0x77);
            ob.clear();
            e8Cls.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(e8, ob, 0, version);
            FrameTest.check(ob.position() == 2); // 1-byte @bit_bound(8) enum + 1-byte octet
            ob.flip();
            Object decE8 = FrameTest.call("SmallEnumUnion", "deserializeFrom", ob, 0, version);
            FrameTest.check(!ob.hasRemaining() && get(decE8, "byte_val").equals((byte) 0x77));

            Class<?> e16Cls = Class.forName(FrameTest.prefix + "MedEnumUnion");
            Object e16 = e16Cls.getDeclaredConstructor().newInstance();
            e16Cls.getMethod("set_byte_val", byte.class).invoke(e16, (byte) 0x29);
            ob.clear();
            e16Cls.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(e16, ob, 0, version);
            FrameTest.check(ob.position() == (version == 2 ? 7 : 3)); // [4-byte DHEADER] + 2-byte @bit_bound(16) enum + 1-byte octet
            ob.flip();
            Object decE16 = FrameTest.call("MedEnumUnion", "deserializeFrom", ob, 0, version);
            FrameTest.check(!ob.hasRemaining() && get(decE16, "byte_val").equals((byte) 0x29));

            // @optional char, wchar, and all other boxed primitives + sequence<char>/sequence<wchar>
            Class<?> ocCls = Class.forName(FrameTest.prefix + "OptionalCharsAndScalars");
            Object oc = ocCls.getDeclaredConstructor().newInstance();
            ocCls.getMethod("set_id", int.class).invoke(oc, 7);
            ocCls.getMethod("set_opt_ch", Character.class).invoke(oc, Character.valueOf('Z'));
            ocCls.getMethod("set_opt_wch", Character.class).invoke(oc, Character.valueOf('\u03a9'));
            ocCls.getMethod("set_opt_i8", Byte.class).invoke(oc, Byte.valueOf((byte) -5));
            ocCls.getMethod("set_opt_i16", Short.class).invoke(oc, Short.valueOf((short) -123));
            ocCls.getMethod("set_opt_i32", Integer.class).invoke(oc, Integer.valueOf(-456));
            ocCls.getMethod("set_chars", List.class).invoke(oc, Arrays.asList('a', 'b'));
            ocCls.getMethod("set_wchars", List.class).invoke(oc, Arrays.asList('x', '\u03a9'));
            ob.clear();
            ocCls.getMethod("serialize", ByteBuffer.class, int.class, int.class).invoke(oc, ob, 0, version);
            ob.flip();
            Object decOc = FrameTest.call("OptionalCharsAndScalars", "deserializeFrom", ob, 0, version);
            FrameTest.check(!ob.hasRemaining());
            FrameTest.check(get(decOc, "opt_ch").equals(Character.valueOf('Z')));
            FrameTest.check(get(decOc, "opt_wch").equals(Character.valueOf('\u03a9')));
            FrameTest.check(get(decOc, "opt_i8").equals(Byte.valueOf((byte) -5)));
            FrameTest.check(get(decOc, "opt_i16").equals(Short.valueOf((short) -123)));
            FrameTest.check(get(decOc, "opt_i32").equals(Integer.valueOf(-456)));
            FrameTest.check(get(decOc, "chars").equals(Arrays.asList('a', 'b')));
            FrameTest.check(get(decOc, "wchars").equals(Arrays.asList('x', '\u03a9')));
        }

        System.out.println("Java CDR collection bounds passed");
    }
}
