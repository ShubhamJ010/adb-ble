package in.sj010.adbble.protocol;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.zip.Deflater;

/**
 * Minimal zero-dependency RFC 8949 CBOR encoder/decoder and raw-deflate codec
 * compatible with Apple's Compression (.zlib / raw deflate) framework.
 */
abstract class CborCodecPrimitives {
    static final int MT_UNSIGNED = 0;
    static final int MT_NEGATIVE = 1;
    static final int MT_BYTES = 2;
    static final int MT_TEXT = 3;
    static final int MT_ARRAY = 4;
    static final int MT_MAP = 5;
    static final int MT_SIMPLE = 7;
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
    static void writeHead(ByteArrayOutputStream out, int majorType, long val) {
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
    @SuppressWarnings("unchecked")
    static void writeValue(ByteArrayOutputStream out, Object v) {
        if (writeScalar(out, v)) return;
        if (v instanceof List<?>) {
            List<?> list = (List<?>) v;
            writeHead(out, MT_ARRAY, list.size());
            for (Object item : list) {
                writeValue(out, item);
            }
            return;
        }
        if (v instanceof Map<?, ?>) {
            Map<?, ?> map = (Map<?, ?>) v;
            writeHead(out, MT_MAP, map.size());
            for (Map.Entry<?, ?> entry : map.entrySet()) {
                writeValue(out, String.valueOf(entry.getKey()));
                writeValue(out, entry.getValue());
            }
            return;
        }
        writeText(out, String.valueOf(v));
    }
    private static boolean writeScalar(ByteArrayOutputStream out, Object v) {
        if (v == null) {
            out.write(0xF6);
            return true;
        }
        if (v instanceof Boolean) {
            out.write(((Boolean) v) ? 0xF5 : 0xF4);
            return true;
        }
        if (v instanceof Number) {
            long n = ((Number) v).longValue();
            if (n >= 0) {
                writeHead(out, MT_UNSIGNED, n);
            } else {
                writeHead(out, MT_NEGATIVE, -1L - n);
            }
            return true;
        }
        if (v instanceof byte[]) {
            byte[] b = (byte[]) v;
            writeHead(out, MT_BYTES, b.length);
            out.write(b, 0, b.length);
            return true;
        }
        if (v instanceof String) {
            writeText(out, (String) v);
            return true;
        }
        return false;
    }
    private static void writeText(ByteArrayOutputStream out, String s) {
        byte[] utf8 = s.getBytes(StandardCharsets.UTF_8);
        writeHead(out, MT_TEXT, utf8.length);
        out.write(utf8, 0, utf8.length);
    }
    public static byte[] encode(Object value) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        writeValue(out, value);
        return out.toByteArray();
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
}
