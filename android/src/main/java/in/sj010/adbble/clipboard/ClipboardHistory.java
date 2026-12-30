package in.sj010.adbble.clipboard;

import in.sj010.adbble.FileOps;

import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.ClipImageServer;

import android.content.Context;
import android.database.Cursor;
import android.database.sqlite.SQLiteDatabase;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * SQLite-backed unified clipboard metadata store (text, links, image metadata).
 * Text bodies are capped at 16 KiB; images live content-addressed under
 * {@code cache/clip_images/<sha256>.<ext>} and rows only keep metadata.
 */
public class ClipboardHistory {
    public static final int DEFAULT_RETENTION_HOURS = ClipboardHistoryImageCache.DEFAULT_RETENTION_HOURS;
    public static final int MAX_ITEM_BYTES = ClipboardHistoryImageCache.MAX_ITEM_BYTES;

    private final ClipboardHistoryImageCache cache;
    private final ClipboardHistoryTextStore textStore;
    private final ClipboardHistoryImageStore imageStore;

    public ClipboardHistory(Context context) {
        this.cache = new ClipboardHistoryImageCache(context.getApplicationContext());
        this.textStore = new ClipboardHistoryTextStore(this.cache);
        this.imageStore = new ClipboardHistoryImageStore(this.cache);
        this.cache.prune();
    }

    public static String clampUtf8(String text, int maxBytes) {
        return ClipboardHistoryImageCache.clampUtf8(text, maxBytes);
    }

    public void setRetentionHours(int value) { cache.setRetentionHours(value); }
    public int getRetentionHours() { return cache.getRetentionHours(); }
    public void prune() { cache.prune(); }
    public ClipItem pushText(String text, int origin, String sourceApp) {
        return textStore.pushText(text, origin, sourceApp);
    }
    public ClipItem push(String text) { return textStore.push(text); }
    public ClipItem getLatest() { return textStore.getLatest(); }
    public List<ClipItem> getPage(long sinceSeq, long sinceTs, int limit, long beforeTs, long beforeSeq) {
        return textStore.getPage(sinceSeq, sinceTs, limit, beforeTs, beforeSeq);
    }
    public ClipItem recordImage(File stagedFile, String mimeType, String sha256,
                                int origin, String displayName, String sourceApp) {
        return imageStore.recordImage(stagedFile, mimeType, sha256, origin, displayName, sourceApp);
    }

    public static byte[] encodeEnvelope(long seq, long lastCopiedAtMs, String text) {
        return encodeEnvelope(seq, lastCopiedAtMs,
                text != null ? text.getBytes(StandardCharsets.UTF_8) : new byte[0]);
    }
    public static byte[] encodeEnvelope(long seq, long lastCopiedAtMs, byte[] text) {
        byte[] body = text != null ? text : new byte[0];
        byte[] out = new byte[16 + body.length];
        for (int i = 0; i < 8; i++) {
            out[i] = (byte) ((seq >>> (56 - i * 8)) & 0xFF);
            out[8 + i] = (byte) ((lastCopiedAtMs >>> (56 - i * 8)) & 0xFF);
        }
        System.arraycopy(body, 0, out, 16, body.length);
        return out;
    }
    /** 16-byte envelope: seq (8B BE) + last_copied_at_ms (8B BE) + UTF-8 text. */
    public byte[] getLatestEnvelope() {
        ClipItem item = getLatest();
        long seq = item != null ? item.seq : 0L;
        long ts = item != null ? item.lastCopiedAtMs : 0L;
        byte[] text = (item != null && item.hasText())
                ? item.textBody.getBytes(StandardCharsets.UTF_8) : new byte[0];
        return encodeEnvelope(seq, ts, text);
    }
    public long getLatestSeq() {
        synchronized (cache) {
            SQLiteDatabase db = cache.helper.getReadableDatabase();
            long max = 0L;
            Cursor c = db.rawQuery("SELECT MAX(seq) FROM clip_items", null);
            try {
                if (c.moveToFirst() && !c.isNull(0)) max = c.getLong(0);
            } finally {
                c.close();
            }
            try (Cursor s = db.rawQuery(
                    "SELECT seq FROM sqlite_sequence WHERE name='clip_items'", null)) {
                if (s.moveToFirst() && !s.isNull(0)) max = Math.max(max, s.getLong(0));
            } catch (Throwable ignored) {
            }
            return max;
        }
    }
    public Map<String, Object> getPageMap(
            long sinceSeq, long sinceTs, int limit, long beforeTs, long beforeSeq) {
        int clamped = limit > 0 ? Math.min(ClipboardHistoryImageCache.MAX_PAGE_LIMIT, limit)
                : ClipboardHistoryImageCache.DEFAULT_PAGE_LIMIT;
        List<ClipItem> page = getPage(sinceSeq, sinceTs, clamped, beforeTs, beforeSeq);
        List<Object> items = new ArrayList<>(page.size());
        for (ClipItem item : page) items.add(item.toCborMap());
        Map<String, Object> map = new LinkedHashMap<>();
        map.put("items", items);
        map.put("latestSeq", getLatestSeq());
        map.put("retentionHours", getRetentionHours());
        return map;
    }
    public byte[] getPageCbor(
            long sinceSeq, long sinceTs, int limit, long beforeTs, long beforeSeq) {
        return CborCodec.encode(getPageMap(sinceSeq, sinceTs, limit, beforeTs, beforeSeq));
    }
    /** Deletes all history rows and cached clip images. */
    public void clearAll() {
        synchronized (cache) {
            try {
                SQLiteDatabase db = cache.helper.getWritableDatabase();
                db.delete("clip_items", null, null);
                cache.lastPruneMs = System.currentTimeMillis();
            } catch (Throwable ignored) {
            }
        }
        File dir = ClipImageServer.imageDir(cache.context);
        File[] files = dir.listFiles();
        if (files == null) return;
        for (File f : files) {
            if (f.isFile()) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(f);
            }
        }
    }
}
