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
    static native void nFailConversion(int at);
    static native int[] nStopFailing();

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

        Text.Strings.Book book = book(note);
        Text.Strings.Book bookCopy = new Text.Strings.Book();
        echo.copy_book(book, bookCopy);
        checkEquals(EMOJI, bookCopy.get_cover().get_title(), "string in a nested struct");
        checkEquals(names, bookCopy.get_pages().get(1).get_tags(), "strings in a sequence of structs");
        List<Text.Strings.Note> notesCopy = new ArrayList<>();
        echo.copy_notes(book.get_pages(), notesCopy);
        checkEquals(EMOJI, notesCopy.get(1).get_title(), "string in a sequence parameter of structs");

        final String[] heard = { null };
        echo.call_listener(new Text.Strings.NoteListener() {
            public void on_text(String text) { heard[0] = text; }
        }, EMOJI);
        checkEquals(EMOJI, heard[0], "listener parameter");
    }

    static Text.Strings.Book book(Text.Strings.Note note) {
        Text.Strings.Book book = new Text.Strings.Book();
        book.set_cover(note);
        book.set_pages(Arrays.asList(note, note));
        book.set_summary(EMOJI);
        return book;
    }

    // Runs out of memory in each of `call`'s string conversions in turn: the
    // error reaches the caller, no JNI call is made while it is pending, and
    // a failure in the first `toNative` conversions, those of the arguments,
    // keeps the call from the provider.
    static void checkFailures(String what, int toNative, int total, Runnable call) {
        for (int at = 1; at <= total + 1; at++) {
            boolean failed = false;
            nFailConversion(at);
            int[] counts;
            try {
                call.run();
            } catch (OutOfMemoryError e) {
                failed = true;
            } finally {
                counts = nStopFailing();
            }
            String where = what + ", conversion " + at;
            checkEquals(at <= total, failed, where + " fails");
            checkEquals(0, counts[0], where + ": JNI calls with an exception pending");
            checkEquals(at <= toNative ? 0 : 1, counts[1], where + ": calls to the provider");
        }
    }

    static void checkOutOfMemory(Text.Strings.Echo echo) {
        List<String> names = Arrays.asList("x", "y");
        Text.Strings.Note note = new Text.Strings.Note();
        note.set_title("t");
        note.set_tags(names);
        Text.Strings.Book book = book(note);

        echo.set_caption("kept");
        checkFailures("attribute setter", 1, 1, () -> echo.set_caption("lost"));
        echo.set_caption("kept");
        nFailConversion(1);
        try {
            echo.set_caption("lost");
        } catch (OutOfMemoryError e) {
        } finally {
            nStopFailing();
        }
        checkEquals("kept", echo.get_caption(), "attribute after a failed set");

        checkFailures("parameter and result", 1, 2, () -> echo.to_hex("a"));
        checkFailures("struct", 3, 4, () -> echo.note_hex(note));
        checkFailures("sequence", 2, 3, () -> echo.names_hex(names));
        checkFailures("struct read back", 3, 6, () -> echo.copy_note(note, new Text.Strings.Note()));
        checkFailures("sequence read back", 3, 5,
                      () -> echo.copy_names(names, new ArrayList<>(Arrays.asList("old"))));
        checkFailures("nested structs", 10, 20, () -> echo.copy_book(book, new Text.Strings.Book()));
        checkFailures("sequence of structs", 9, 15,
                      () -> echo.copy_notes(book.get_pages(), new ArrayList<>(Arrays.asList(note))));
        checkFailures("mixed parameters", 8, 11,
                      () -> echo.mixed_hex("h", note, names, "z", new ArrayList<>(Arrays.asList("old"))));

        // The listener is neither called nor registered.
        final int[] heard = { 0 };
        Text.Strings.NoteListener listener = new Text.Strings.NoteListener() {
            public void on_text(String text) { heard[0]++; }
        };
        nFailConversion(1);
        int[] counts = null;
        try {
            echo.call_listener(listener, "a");
        } catch (OutOfMemoryError e) {
        } finally {
            counts = nStopFailing();
        }
        check(counts[0] == 0 && counts[1] == 0 && heard[0] == 0, "a failed parameter beside a listener");
        echo.call_listener(listener, "a");
        checkEquals(1, heard[0], "the listener after a failed call");
    }

    public static void main(String[] args) {
        System.out.println("Java JNI string integration test:");
        Text.Strings.Echo echo = new EchoImpl(nGetEcho());
        checkEveryPosition(echo);
        checkSpecial(echo);
        checkOutOfMemory(echo);
        checkToNative(echo);
        checkFromNative(echo);
        System.out.println("All Java JNI string integration tests passed.");
    }
}
