package in.sj010.adbble.clipboard;

import in.sj010.adbble.FileOps;

import in.sj010.adbble.transfer.ClipImageServer;

import android.content.ContentValues;
import android.database.Cursor;
import android.database.sqlite.SQLiteDatabase;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.List;

final class ClipboardHistoryTextStore {
    private final ClipboardHistoryImageCache cache;

    ClipboardHistoryTextStore(ClipboardHistoryImageCache cache) {
        this.cache = cache;
    }

    static String sha256Hex(String text) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            return ClipImageServer.bytesToHex(md.digest(text.getBytes(StandardCharsets.UTF_8)));
        } catch (Throwable t) {
            return Integer.toHexString(text.hashCode());
        }
    }
    /**
     * Records one text/link copy. Re-copying existing content preserves
     * first_copied_at_ms / pin, bumps copy_count, and allocates a fresh seq.
     */
    ClipItem pushText(String text, int origin, String sourceApp) {
        synchronized (cache) {
            if (text == null) return null;
            String clean = text.trim();
            if (clean.isEmpty()) return null;
            clean = ClipboardHistoryImageCache.clampUtf8(clean, ClipboardHistoryImageCache.MAX_ITEM_BYTES);

            SQLiteDatabase db = cache.helper.getWritableDatabase();
            long now = System.currentTimeMillis();
            String dedupeKey = "t:" + sha256Hex(clean);
            int subtype = ClipItem.classifySubtype(clean);
            int kind = subtype == ClipItem.SUBTYPE_URL ? ClipItem.KIND_LINK : ClipItem.KIND_TEXT;
            String preview = ClipItem.preview(clean);
            boolean sensitive = ClipItem.detectSensitive(clean, subtype);

            long firstAt = now;
            int copyCount = 1;
            boolean pinned = false;

            Cursor existing = db.query("clip_items", new String[]{
                            "seq", "first_copied_at_ms", "last_copied_at_ms", "copy_count", "is_pinned"
                    }, "dedupe_key=?", new String[]{dedupeKey}, null, null,
                    "last_copied_at_ms DESC, seq DESC", "1");
            try {
                if (existing.moveToFirst()) {
                    long lastAt = existing.getLong(2);
                    if (now - lastAt <= ClipboardHistoryImageCache.DUPLICATE_DEBOUNCE_MS) {
                        return null;
                    }
                    firstAt = existing.getLong(1);
                    copyCount = existing.getInt(3) + 1;
                    pinned = existing.getInt(4) != 0;
                    long oldSeq = existing.getLong(0);
                    db.delete("clip_items", "seq=?", new String[]{String.valueOf(oldSeq)});
                }
            } finally {
                existing.close();
            }

            ContentValues cv = new ContentValues();
            cv.put("dedupe_key", dedupeKey);
            cv.put("kind", kind);
            cv.put("content_subtype", subtype);
            cv.put("origin", origin);
            cv.put("first_copied_at_ms", firstAt);
            cv.put("last_copied_at_ms", now);
            cv.put("copy_count", copyCount);
            cv.put("text_body", clean);
            cv.put("preview_text", preview);
            cv.putNull("mime_type");
            cv.put("byte_size", clean.getBytes(StandardCharsets.UTF_8).length);
            cv.putNull("file_name");
            cv.putNull("display_name");
            cv.put("width", 0);
            cv.put("height", 0);
            if (sourceApp != null) cv.put("source_app", sourceApp);
            else cv.putNull("source_app");
            cv.put("is_sensitive", sensitive ? 1 : 0);
            cv.put("is_pinned", pinned ? 1 : 0);
            long rowId = db.insertOrThrow("clip_items", null, cv);

            ClipItem item = new ClipItem(rowId, dedupeKey, kind, subtype, origin, firstAt, now,
                    copyCount, clean, preview, null, cv.getAsLong("byte_size"), null, null,
                    0, 0, sourceApp, sensitive, pinned);
            cache.pruneLocked(db);
            return item;
        }
    }
    /** Copies text into history. Returns the new row, or null when empty/rapid duplicate. */
    ClipItem push(String text) {
        return pushText(text, ClipItem.ORIGIN_PHONE_COPY, null);
    }
    static boolean copyFile(File src, File dst) {
        File parent = dst.getParentFile();
        if (parent != null && !parent.exists()) FileOps.mkdirs(parent);
        try (InputStream in = new FileInputStream(src);
             FileOutputStream out = new FileOutputStream(dst)) {
            byte[] buf = new byte[16384];
            int n;
            while ((n = in.read(buf)) != -1) out.write(buf, 0, n);
            return true;
        } catch (Throwable t) {
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(dst);
            return false;
        }
    }
    void pruneIfDue() {
        if (System.currentTimeMillis() - cache.lastPruneMs < ClipboardHistoryImageCache.PRUNE_INTERVAL_MS) return;
        cache.prune();
    }
    ClipItem getLatest() {
        synchronized (cache) {
            pruneIfDue();
            SQLiteDatabase db = cache.helper.getReadableDatabase();
            Cursor c = db.query("clip_items", null, null, null, null, null,
                    "last_copied_at_ms DESC, seq DESC", "1");
            try {
                return c.moveToFirst() ? ClipboardHistoryImageCache.readItem(c) : null;
            } finally {
                c.close();
            }
        }
    }
    List<ClipItem> getPage(
            long sinceSeq, long sinceTs, int limit, long beforeTs, long beforeSeq) {
        pruneIfDue();
        int clamped = limit > 0 ? Math.min(ClipboardHistoryImageCache.MAX_PAGE_LIMIT, limit)
                : ClipboardHistoryImageCache.DEFAULT_PAGE_LIMIT;
        SQLiteDatabase db = cache.helper.getReadableDatabase();
        List<ClipItem> out = new ArrayList<>();
        Cursor c = db.query("clip_items", null,
                "(seq > ? OR last_copied_at_ms > ?) "
                        + "AND (last_copied_at_ms < ? OR (last_copied_at_ms = ? AND seq < ?))",
                new String[]{
                        String.valueOf(sinceSeq),
                        String.valueOf(sinceTs),
                        String.valueOf(beforeTs),
                        String.valueOf(beforeTs),
                        String.valueOf(beforeSeq)
                },
                null, null, "last_copied_at_ms DESC, seq DESC", String.valueOf(clamped));
        try {
            while (c.moveToNext()) out.add(ClipboardHistoryImageCache.readItem(c));
        } finally {
            c.close();
        }
        return out;
    }
}
