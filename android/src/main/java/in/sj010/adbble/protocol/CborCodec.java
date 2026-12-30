package in.sj010.adbble.protocol;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Minimal zero-dependency RFC 8949 CBOR encoder/decoder and raw-deflate codec
 * compatible with Apple's Compression (.zlib / raw deflate) framework.
 */
public final class CborCodec {
    public static int appHash16(String pkg) { return CborCodecPrimitives.appHash16(pkg); }
    public static byte[] encode(Object value) { return CborCodecPrimitives.encode(value); }
    public static byte[] deflateRaw(byte[] input) { return CborCodecPrimitives.deflateRaw(input); }

    /** Wraps CBOR payload into [msgType][flags: 0x01=deflated][bytes...]. */
    public static byte[] encodeFrame(byte msgType, Object value) {
        byte[] raw = CborCodecPrimitives.encode(value);
        byte[] comp = CborCodecPrimitives.deflateRaw(raw);
        boolean useComp = comp != null && comp.length < raw.length;
        byte[] body = useComp ? comp : raw;
        byte[] frame = new byte[2 + body.length];
        frame[0] = msgType;
        frame[1] = (byte) (useComp ? 0x01 : 0x00);
        System.arraycopy(body, 0, frame, 2, body.length);
        return frame;
    }
    static final class Cursor {
        final byte[] data;
        int pos = 0;

        Cursor(byte[] data) {
            this.data = data;
        }

        int readByte() {
            if (pos >= data.length) throw new IllegalStateException("Unexpected EOF");
            return data[pos++] & 0xFF;
        }

        long readUint(int len) {
            long v = 0;
            for (int i = 0; i < len; i++) {
                v = (v << 8) | readByte();
            }
            return v;
        }

        byte[] readBytes(int len) {
            if (len < 0 || pos + len > data.length) throw new IllegalStateException("Length OOB");
            byte[] out = new byte[len];
            System.arraycopy(data, pos, out, 0, len);
            pos += len;
            return out;
        }
    }
    static long readArg(Cursor c, int ai) {
        if (ai < 24) return ai;
        if (ai == 24) return c.readUint(1);
        if (ai == 25) return c.readUint(2);
        if (ai == 26) return c.readUint(4);
        if (ai == 27) return c.readUint(8);
        throw new IllegalStateException("Unsupported CBOR additional info: " + ai);
    }
    static Object readValue(Cursor c) {
        int ib = c.readByte();
        int mt = (ib >>> 5) & 0x07;
        int ai = ib & 0x1F;
        switch (mt) {
            case CborCodecPrimitives.MT_UNSIGNED:
                return readArg(c, ai);
            case CborCodecPrimitives.MT_NEGATIVE:
                return -1L - readArg(c, ai);
            case CborCodecPrimitives.MT_BYTES:
                return c.readBytes((int) readArg(c, ai));
            case CborCodecPrimitives.MT_TEXT:
                return new String(c.readBytes((int) readArg(c, ai)), StandardCharsets.UTF_8);
            case CborCodecPrimitives.MT_ARRAY:
                return readArray(c, ai);
            case CborCodecPrimitives.MT_MAP:
                return readMap(c, ai);
            case CborCodecPrimitives.MT_SIMPLE:
                return readSimple(ai);
            default:
                throw new IllegalStateException("Unsupported major type: " + mt);
        }
    }
    private static List<Object> readArray(Cursor c, int ai) {
        int count = (int) readArg(c, ai);
        List<Object> list = new ArrayList<>(Math.min(count, 64));
        for (int i = 0; i < count; i++) {
            list.add(readValue(c));
        }
        return list;
    }
    private static Map<String, Object> readMap(Cursor c, int ai) {
        int count = (int) readArg(c, ai);
        Map<String, Object> map = new LinkedHashMap<>();
        for (int i = 0; i < count; i++) {
            String key = String.valueOf(readValue(c));
            Object val = readValue(c);
            map.put(key, val);
        }
        return map;
    }
    private static Object readSimple(int ai) {
        if (ai == 20) return Boolean.FALSE;
        if (ai == 21) return Boolean.TRUE;
        if (ai == 22 || ai == 23) return null;
        throw new IllegalStateException("Unsupported simple value: " + ai);
    }
    public static Object decode(byte[] data) {
        if (data == null || data.length == 0) return null;
        Cursor c = new Cursor(data);
        return readValue(c);
    }
    @SuppressWarnings("unchecked")
    public static Map<String, Object> decodeMap(byte[] data) {
        Object o = decode(data);
        if (o instanceof Map<?, ?>) {
            return (Map<String, Object>) o;
        }
        return null;
    }
    CborCodec() {}
}
