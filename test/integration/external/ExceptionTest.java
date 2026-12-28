// An exception is generated as its final struct, extending RuntimeException:
// it encodes as its inline twin does and keeps its members' annotations.
// The Python test covers both byte orders.
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.Arrays;

public class ExceptionTest {
    static Fixture.X.Fault fault() {
        return new Fixture.X.Fault(5, "bad", new Fixture.X.Leaf(8, "why"), new Fixture.X.Leaf(7, "here"), new ArrayList<>(Arrays.asList(1, 2, 3)), 7);
    }

    static Fixture.X.FaultInline inline() {
        return new Fixture.X.FaultInline(5, "bad", new Fixture.X.Leaf(8, "why"), new Fixture.X.Leaf(7, "here"), new ArrayList<>(Arrays.asList(1, 2, 3)), 7);
    }

    // Generated Java codecs encode little-endian only.
    static byte[] encode(Fixture.X.Fault v, int version) {
        ByteBuffer buf = ByteBuffer.allocate(512).order(ByteOrder.LITTLE_ENDIAN);
        v.serialize(buf, 0, version);
        return Arrays.copyOf(buf.array(), buf.position());
    }

    static byte[] encode(Fixture.X.FaultInline v, int version) {
        ByteBuffer buf = ByteBuffer.allocate(512).order(ByteOrder.LITTLE_ENDIAN);
        v.serialize(buf, 0, version);
        return Arrays.copyOf(buf.array(), buf.position());
    }

    public static void main(String[] args) {
        for (int version : new int[] {1, 2}) {
            Fixture.X.Fault[] faults = {fault(), new Fixture.X.Fault()};
            Fixture.X.FaultInline[] inlines = {inline(), new Fixture.X.FaultInline()};
            for (int i = 0; i < faults.length; i++) {
                byte[] got = encode(faults[i], version);
                if (!Arrays.equals(got, encode(inlines[i], version))) throw new AssertionError("Fault " + i + " XCDR" + version);
                Fixture.X.Fault back = Fixture.X.Fault.deserializeFrom(ByteBuffer.wrap(got).order(ByteOrder.LITTLE_ENDIAN), 0, version);
                if (!Arrays.equals(encode(back, version), got)) throw new AssertionError("Fault " + i + " round trip XCDR" + version);
            }
        }
        // @default and @optional, as a struct's members take them.
        Fixture.X.Fault empty = new Fixture.X.Fault();
        if (empty.get_seven() != 7 || empty.get_detail() != null) throw new AssertionError("Fault defaults");
        try {
            throw fault();
        } catch (Fixture.X.Fault e) {
            if (e.get_code() != 5) throw new AssertionError("thrown Fault");
        }
        System.out.println("external Java: all checks passed");
    }
}
