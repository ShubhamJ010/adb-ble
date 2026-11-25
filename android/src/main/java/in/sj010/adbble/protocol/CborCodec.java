package in.sj010.adbble.protocol;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.zip.Deflater;
import java.util.zip.Inflater;

/**
 * Minimal zero-dependency RFC 8949 CBOR encoder/decoder and raw-deflate codec
 * compatible with Apple's Compression (.zlib / raw deflate) framework.
 */
public final class CborCodec {
    private static final int MT_UNSIGNED = 0;
    private static final int MT_NEGATIVE = 1;
    private static final int MT_BYTES = 2;
    private static final int MT_TEXT = 3;
    private static final int MT_ARRAY = 4;
    private static final int MT_MAP = 5;
    private static final int MT_SIMPLE = 7;

    private CborCodec() {}

    /** Deterministic non-zero 16-bit hash for an Android package name. */
    public static int appHash16(String pkg) {
        if (pkg == null || pkg.isEmpty()) return 1;
        int h = 0x811c9dc5;
        byte[] bytes = pkg.getBytes(StandardCharsets.UTF_8);
        for (byte b : bytes) {
            h ^= (b & 0xFF);
            h *= 0x01000193;
        }
        int folded = ((h >>> 16) ^ h) & 0xFFFF;
        return folded == 0 ? 1 : folded;
    }

    /** Wraps CBOR payload into [msgType][flags: 0x01=deflated][bytes...]. */
    public static byte[] encodeFrame(byte msgType, Object value) {
        byte[] raw = encode(value);
        byte[] comp = deflateRaw(raw);
        boolean useComp = comp != null && comp.length < raw.length;
        byte[] body = useComp ? comp : raw;
        byte[] frame = new byte[2 + body.length];
        frame[0] = msgType;
        frame[1] = (byte) (useComp ? 0x01 : 0x00);
        System.arraycopy(body, 0, frame, 2, body.length);
        return frame;
    }

    public static byte[] deflateRaw(byte[] input) {
        if (input == null || input.length == 0) return input;
        Deflater deflater = new Deflater(Deflater.DEFAULT_COMPRESSION, true);
        try {
            deflater.setInput(input);
            deflater.finish();
            ByteArrayOutputStream out = new ByteArrayOutputStream(input.length);
            byte[] buf = new byte[1024];
            while (!deflater.finished()) {
                int n = deflater.deflate(buf);
                if (n <= 0) break;
                out.write(buf, 0, n);
            }
            return out.toByteArray();
        } catch (Throwable t) {
            return null;
        } finally {
            deflater.end();
        }
    }

    public static byte[] inflateRaw(byte[] input, int offset, int len) {
        if (input == null || len <= 0) return new byte[0];
        Inflater inflater = new Inflater(true);
        try {
            inflater.setInput(input, offset, len);
            ByteArrayOutputStream out = new ByteArrayOutputStream(len * 2);
            byte[] buf = new byte[1024];
            while (!inflater.finished()) {
                int n = inflater.inflate(buf);
                if (n == 0) {
                    if (inflater.needsInput() || inflater.needsDictionary()) break;
                } else {
                    out.write(buf, 0, n);
                }
            }
            return out.toByteArray();
        } catch (Throwable t) {
            return null;
        } finally {
            inflater.end();
        }
    }

    public static byte[] encode(Object value) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        writeValue(out, value);
        return out.toByteArray();
    }

    @SuppressWarnings("unchecked")
    private static void writeValue(ByteArrayOutputStream out, Object v) {
        if (v == null) {
            out.write(0xF6);
        } else if (v instanceof Boolean) {
            out.write(((Boolean) v) ? 0xF5 : 0xF4);
        } else if (v instanceof Number) {
            long n = ((Number) v).longValue();
            if (n >= 0) {
                writeHead(out, MT_UNSIGNED, n);
            } else {
                writeHead(out, MT_NEGATIVE, -1L - n);
            }
        } else if (v instanceof byte[]) {
            byte[] b = (byte[]) v;
            writeHead(out, MT_BYTES, b.length);
            out.write(b, 0, b.length);
        } else if (v instanceof String) {
            byte[] utf8 = ((String) v).getBytes(StandardCharsets.UTF_8);
            writeHead(out, MT_TEXT, utf8.length);
            out.write(utf8, 0, utf8.length);
        } else if (v instanceof List<?>) {
            List<?> list = (List<?>) v;
            writeHead(out, MT_ARRAY, list.size());
            for (Object item : list) {
                writeValue(out, item);
            }
        } else if (v instanceof Map<?, ?>) {
            Map<?, ?> map = (Map<?, ?>) v;
            writeHead(out, MT_MAP, map.size());
            for (Map.Entry<?, ?> entry : map.entrySet()) {
                writeValue(out, String.valueOf(entry.getKey()));
                writeValue(out, entry.getValue());
            }
        } else {
            byte[] utf8 = String.valueOf(v).getBytes(StandardCharsets.UTF_8);
            writeHead(out, MT_TEXT, utf8.length);
            out.write(utf8, 0, utf8.length);
        }
    }

    private static void writeHead(ByteArrayOutputStream out, int majorType, long val) {
        int mt = majorType << 5;
        if (val < 24) {
            out.write(mt | (int) val);
        } else if (val <= 0xFFL) {
            out.write(mt | 24);
            out.write((int) val & 0xFF);
        } else if (val <= 0xFFFFL) {
            out.write(mt | 25);
            out.write((int) (val >>> 8) & 0xFF);
            out.write((int) val & 0xFF);
        } else if (val <= 0xFFFFFFFFL) {
            out.write(mt | 26);
            out.write((int) (val >>> 24) & 0xFF);
            out.write((int) (val >>> 16) & 0xFF);
            out.write((int) (val >>> 8) & 0xFF);
            out.write((int) val & 0xFF);
        } else {
            out.write(mt | 27);
            for (int shift = 56; shift >= 0; shift -= 8) {
                out.write((int) (val >>> shift) & 0xFF);
            }
        }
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

    private static final class Cursor {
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

    private static long readArg(Cursor c, int ai) {
        if (ai < 24) return ai;
        if (ai == 24) return c.readUint(1);
        if (ai == 25) return c.readUint(2);
        if (ai == 26) return c.readUint(4);
        if (ai == 27) return c.readUint(8);
        throw new IllegalStateException("Unsupported CBOR additional info: " + ai);
    }

    private static Object readValue(Cursor c) {
        int ib = c.readByte();
        int mt = (ib >>> 5) & 0x07;
        int ai = ib & 0x1F;
        switch (mt) {
            case MT_UNSIGNED:
                return readArg(c, ai);
            case MT_NEGATIVE:
                return -1L - readArg(c, ai);
            case MT_BYTES:
                return c.readBytes((int) readArg(c, ai));
            case MT_TEXT:
                return new String(c.readBytes((int) readArg(c, ai)), StandardCharsets.UTF_8);
            case MT_ARRAY: {
                int count = (int) readArg(c, ai);
                List<Object> list = new ArrayList<>(Math.min(count, 64));
                for (int i = 0; i < count; i++) {
                    list.add(readValue(c));
                }
                return list;
            }
            case MT_MAP: {
                int count = (int) readArg(c, ai);
                Map<String, Object> map = new LinkedHashMap<>();
                for (int i = 0; i < count; i++) {
                    String key = String.valueOf(readValue(c));
                    Object val = readValue(c);
                    map.put(key, val);
                }
                return map;
            }
            case MT_SIMPLE:
                if (ai == 20) return Boolean.FALSE;
                if (ai == 21) return Boolean.TRUE;
                if (ai == 22 || ai == 23) return null;
                throw new IllegalStateException("Unsupported simple value: " + ai);
            default:
                throw new IllegalStateException("Unsupported major type: " + mt);
        }
    }
}
