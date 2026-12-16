import io.zidl.cdr.Float128;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.Arrays;
import java.util.Collections;
import java.util.Iterator;

public class WideTest {
    private static void check(boolean condition) {
        if (!condition) throw new AssertionError("binary128 wire or value mismatch");
    }

    private static byte[] payload(String hex) {
        byte[] bytes = new byte[hex.length() / 2 - 4];
        for (int i = 0; i < bytes.length; i++) {
            bytes[i] = (byte) Integer.parseInt(hex.substring(8 + i * 2, 10 + i * 2), 16);
        }
        return bytes;
    }

    public static void main(String[] args) throws Exception {
        Iterator<String> vectors = Files.readAllLines(Paths.get(args[0])).iterator();
        Wide.Data.Sample sample = new Wide.Data.Sample();
        sample.set_marker((byte) 0xab);
        Float128 zero = new Float128(0x8000000000000000L, 0);
        Float128 nan = new Float128(0x7fff800001234567L, 0x89abcdef12345678L);
        Float128 subnormal = new Float128(0, 1);
        check(sample.get_value().equals(new Float128(0x3fff000000000000L, 1)));
        check(sample.get_array()[0].equals(Float128.ZERO));
        sample.set_array(new Float128[]{zero, nan});
        sample.set_sequenceValues(Collections.singletonList(subnormal));
        for (int version = 1; version <= 2; version++) {
            for (ByteOrder order : new ByteOrder[]{ByteOrder.BIG_ENDIAN, ByteOrder.LITTLE_ENDIAN}) {
                String hex = vectors.next();
                ByteBuffer scalar = ByteBuffer.allocate(16).order(order);
                io.zidl.cdr.Cdr.writeF128(scalar, nan);
                scalar.flip();
                check(io.zidl.cdr.Cdr.readF128(scalar).equals(nan));
                // Generated Java codecs select little-endian CDR.
                if (order == ByteOrder.BIG_ENDIAN) continue;
                byte[] bytes = payload(hex);
                ByteBuffer encoded = ByteBuffer.allocate(bytes.length).order(order);
                sample.serialize(encoded, 0, version);
                check(encoded.position() == bytes.length && Arrays.equals(bytes, encoded.array()));
                ByteBuffer input = ByteBuffer.wrap(bytes).order(order);
                Wide.Data.Sample decoded = Wide.Data.Sample.deserializeFrom(input, 0, version);
                check(input.position() == bytes.length && decoded.get_marker() == sample.get_marker());
                check(decoded.get_value().equals(sample.get_value()));
                check(Arrays.equals(decoded.get_array(), sample.get_array()));
                check(decoded.get_sequenceValues().equals(sample.get_sequenceValues()));
            }
        }

        byte[] mutableBytes = payload(vectors.next());
        Wide.Data.Mutable mutable = new Wide.Data.Mutable();
        mutable.set_keyValue(nan);
        mutable.set_optionalValue(zero);
        ByteBuffer encoded = ByteBuffer.allocate(mutableBytes.length).order(ByteOrder.LITTLE_ENDIAN);
        mutable.serialize(encoded, 0, 2);
        check(encoded.position() == mutableBytes.length && Arrays.equals(mutableBytes, encoded.array()));
        ByteBuffer input = ByteBuffer.wrap(mutableBytes).order(ByteOrder.LITTLE_ENDIAN);
        Wide.Data.Mutable decoded = Wide.Data.Mutable.deserializeFrom(input, 0, 2);
        check(input.position() == mutableBytes.length);
        check(decoded.get_keyValue().equals(nan));
        check(decoded.get_optionalValue().equals(zero));
        check(Arrays.equals(mutable.computeKeyHash(), nan.toBytes()));
        ByteBuffer keyBuf = ByteBuffer.allocate(64).order(ByteOrder.LITTLE_ENDIAN);
        mutable.serializeKey(keyBuf, 0, 2);
        keyBuf.flip();
        Wide.Data.Mutable keyDecoded = Wide.Data.Mutable.deserializeKey(keyBuf, 0, 2);
        check(keyDecoded.get_keyValue().equals(nan));
        check(new Wide.Data.WideError(nan).get_detail().equals(nan));

        // Verify empty Float128 sequence skips element alignment and round-trips cleanly.
        Wide.Data.Sample emptySeq = new Wide.Data.Sample();
        emptySeq.set_marker((byte) 0x55);
        emptySeq.set_value(subnormal);
        emptySeq.set_array(new Float128[]{zero, nan});
        emptySeq.set_sequenceValues(Collections.emptyList());
        for (int version = 1; version <= 2; version++) {
            ByteBuffer buf = ByteBuffer.allocate(128).order(ByteOrder.LITTLE_ENDIAN);
            emptySeq.serialize(buf, 0, version);
            buf.flip();
            Wide.Data.Sample roundTrip = Wide.Data.Sample.deserializeFrom(buf, 0, version);
            check(!buf.hasRemaining());
            check(roundTrip.get_sequenceValues().isEmpty());
            buf.rewind();
            Wide.Data.Sample.skip(buf, 0, version);
            check(!buf.hasRemaining());
            check(Arrays.equals(roundTrip.get_array(), emptySeq.get_array()));
        }
    }
}
