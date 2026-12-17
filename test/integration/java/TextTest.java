// Integration test: every string crossing the Java JNI bridge is standard
// UTF-8 on the native side (text.idl, backed by text_native.c).
//
// Compiled and run by `zig build integration-test`.

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Random;

public class TextTest {
    static { System.loadLibrary("text_jni"); }

    static native long nGetEcho();

    static final String EMOJI = "caf\u00e9 \u65e5\u672c \ud83d\ude00!";

    static void check(boolean cond, String msg) {
        if (!cond) throw new AssertionError("FAIL: " + msg);
    }

    static void checkEquals(Object expected, Object actual, String msg) {
        check(expected == null ? actual == null : expected.equals(actual), msg + ": expected " + expected + ", got " + actual);
    }

    static String hex(byte[] bytes) {
        StringBuilder sb = new StringBuilder();
        for (byte b : bytes) sb.append(Character.forDigit((b >> 4) & 15, 16)).append(Character.forDigit(b & 15, 16));
        return sb.toString();
    }

    static String hex(String... strings) {
        StringBuilder sb = new StringBuilder();
        for (String s : strings) sb.append(sb.length() > 0 ? "," : "").append(hex(s.getBytes(StandardCharsets.UTF_8)));
        return sb.toString();
    }

    static void checkToNative(Text.Strings.Echo echo) {
        // Every character but U+0000, in batches; then surrogates, paired
        // and not, at random.
        StringBuilder sb = new StringBuilder();
        for (int c = 1; c <= Character.MAX_CODE_POINT; c++) {
            if (c < 0xD800 || c > 0xDFFF) sb.appendCodePoint(c);
            if (c % 0x8000 == 0x7FFF) {
                String s = sb.toString();
                checkEquals(hex(s), echo.to_hex(s), "characters up to " + c);
                checkEquals(s, echo.from_hex(hex(s)), "characters up to " + c + " read back");
                sb.setLength(0);
            }
        }
        Random random = new Random(1);
        char[] units = { 'a', '\u00e9', '\ud83d', '\udbff', '\ude00', '\udfff' };
        for (int i = 0; i < 20000; i++) {
            char[] text = new char[random.nextInt(6)];
            for (int j = 0; j < text.length; j++) text[j] = units[random.nextInt(units.length)];
            String s = new String(text);
            checkEquals(hex(s), echo.to_hex(s), "surrogates " + Arrays.toString(text));
        }
    }

    static void checkFromNative(Text.Strings.Echo echo) {
        // Bytes around every boundary of well-formed UTF-8. How many U+FFFD
        // an invalid run becomes is not part of the contract.
        int[] bytes = { 0x41, 0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc1, 0xc2, 0xdf, 0xe0, 0xe1,
                        0xed, 0xef, 0xf0, 0xf1, 0xf4, 0xf5, 0xff };
        Random random = new Random(2);
        for (int i = 0; i < 200000; i++) {
            byte[] text = new byte[random.nextInt(7)];
            for (int j = 0; j < text.length; j++) text[j] = (byte)bytes[random.nextInt(bytes.length)];
            checkEquals(new String(text, StandardCharsets.UTF_8).replaceAll("\ufffd+", "\ufffd"),
                        echo.from_hex(hex(text)).replaceAll("\ufffd+", "\ufffd"), "bytes " + hex(text));
        }
    }

    static void checkSpecial(Text.Strings.Echo echo) {
        checkEquals(null, echo.to_hex(null), "a null parameter and result");
        checkEquals("", echo.from_hex(""), "an empty string");
        // A C string cannot hold U+0000: it neither ends the string early
        // nor is lost on the way back.
        checkEquals("61c08062", echo.to_hex("a\0b"), "U+0000");
        checkEquals("a\0b", echo.from_hex("61c08062"), "U+0000 read back");
        for (int n : new int[] { 127, 128, 129, 100000 }) {
            char[] text = new char[n];
            Arrays.fill(text, '\u00e9');
            String s = new String(text) + EMOJI;
            checkEquals(hex(s), echo.to_hex(s), n + " characters");
            checkEquals(s, echo.from_hex(hex(s)), n + " characters read back");
        }
    }

    static void checkEveryPosition(Text.Strings.Echo echo) {
        echo.set_caption(EMOJI);
        checkEquals(EMOJI, echo.get_caption(), "attribute");
        echo.set_caption(null);
        checkEquals(null, echo.get_caption(), "null attribute");

        List<String> names = Arrays.asList("a", EMOJI, "\ud83d\ude01");
        String namesHex = hex("a", EMOJI, "\ud83d\ude01");
        checkEquals(namesHex, echo.names_hex(names), "sequence parameter");
        List<String> namesCopy = new ArrayList<>(Arrays.asList("old"));
        echo.copy_names(names, namesCopy);
        checkEquals(names, namesCopy, "sequence read back");

        Text.Strings.Note note = new Text.Strings.Note();
        note.set_title(EMOJI);
        note.set_tags(names);
        checkEquals(hex(EMOJI) + "," + namesHex, echo.note_hex(note), "struct members");
        Text.Strings.Note noteCopy = new Text.Strings.Note();
        echo.copy_note(note, noteCopy);
        checkEquals(EMOJI, noteCopy.get_title(), "string member read back");
        checkEquals(names, noteCopy.get_tags(), "sequence member read back");

        final String[] heard = { null };
        echo.call_listener(new Text.Strings.NoteListener() {
            public void on_text(String text) { heard[0] = text; }
        }, EMOJI);
        checkEquals(EMOJI, heard[0], "listener parameter");
    }

    public static void main(String[] args) {
        System.out.println("Java JNI string integration test:");
        Text.Strings.Echo echo = new EchoImpl(nGetEcho());
        checkEveryPosition(echo);
        checkSpecial(echo);
        checkToNative(echo);
        checkFromNative(echo);
        System.out.println("All Java JNI string integration tests passed.");
    }
}
