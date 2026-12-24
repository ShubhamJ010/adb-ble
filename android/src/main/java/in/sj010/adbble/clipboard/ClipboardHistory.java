package in.sj010.adbble.clipboard;

import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.ClipImageServer;

import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.database.sqlite.SQLiteDatabase;
import android.database.sqlite.SQLiteOpenHelper;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Comparator;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * SQLite-backed unified clipboard metadata store (text, links, image metadata).
 * Text bodies are capped at 16 KiB; images live content-addressed under
 * {@code cache/clip_images/<sha256>.<ext>} and rows only keep metadata.
 */
public class ClipboardHistory {
    public static final int DEFAULT_RETENTION_HOURS = 72;
    public static final int MIN_RETENTION_HOURS = 24;
    public static final int MAX_RETENTION_HOURS = 168;
    public static final int MAX_ROWS = 200;
    public static final int MAX_ITEM_BYTES = 16384;
    public static final long MAX_IMAGE_CACHE_BYTES = 150L * 1024L * 1024L;
    private static final long DUPLICATE_DEBOUNCE_MS = 1200L;
    private static final long STAGING_GRACE_MS = 5L * 60L * 1000L;
    private static final long PRUNE_INTERVAL_MS = 5L * 60L * 1000L;
    private static final int DEFAULT_PAGE_LIMIT = 100;
    private static final int MAX_PAGE_LIMIT = 200;

    private final Context context;
    private final DbHelper helper;
    private volatile int retentionHours = DEFAULT_RETENTION_HOURS;
    private volatile long lastPruneMs = 0L;

    private static final class DbHelper extends SQLiteOpenHelper {
        private static final String NAME = "adbble_clips.db";
        private static final int VERSION = 1;

        DbHelper(Context context) {
            super(context.getApplicationContext(), NAME, null, VERSION);
        }

        @Override
        public void onConfigure(SQLiteDatabase db) {
            super.onConfigure(db);
            db.enableWriteAheadLogging();
            db.execSQL("PRAGMA synchronous=NORMAL");
        }

        @Override
        public void onCreate(SQLiteDatabase db) {
            db.execSQL("CREATE TABLE clip_items ("
                    + "seq INTEGER PRIMARY KEY AUTOINCREMENT,"
                    + "dedupe_key TEXT NOT NULL,"
                    + "kind INTEGER NOT NULL,"
                    + "content_subtype INTEGER NOT NULL DEFAULT 0,"
                    + "origin INTEGER NOT NULL DEFAULT 0,"
                    + "first_copied_at_ms INTEGER NOT NULL,"
                    + "last_copied_at_ms INTEGER NOT NULL,"
                    + "copy_count INTEGER NOT NULL DEFAULT 1,"
                    + "text_body TEXT,"
                    + "preview_text TEXT,"
                    + "mime_type TEXT,"
                    + "byte_size INTEGER NOT NULL DEFAULT 0,"
                    + "file_name TEXT,"
                    + "display_name TEXT,"
                    + "width INTEGER NOT NULL DEFAULT 0,"
                    + "height INTEGER NOT NULL DEFAULT 0,"
                    + "source_app TEXT,"
                    + "is_sensitive INTEGER NOT NULL DEFAULT 0,"
                    + "is_pinned INTEGER NOT NULL DEFAULT 0"
                    + ")");
            db.execSQL("CREATE INDEX idx_clips_dedupe ON clip_items(dedupe_key)");
            db.execSQL("CREATE INDEX idx_clips_last ON clip_items(last_copied_at_ms)");
        }

        @Override
        public void onUpgrade(SQLiteDatabase db, int oldVersion, int newVersion) {
            db.execSQL("DROP TABLE IF EXISTS clip_items");
            onCreate(db);
        }
    }

    public ClipboardHistory(Context context) {
        this.context = context.getApplicationContext();
        this.helper = new DbHelper(this.context);
        prune();
    }

    public void setRetentionHours(int value) {
        int clamped = Math.max(MIN_RETENTION_HOURS, Math.min(MAX_RETENTION_HOURS, value));
        synchronized (this) {
            retentionHours = clamped;
        }
        prune();
    }

    public synchronized int getRetentionHours() {
        return retentionHours;
    }

    public static String clampUtf8(String text, int maxBytes) {
        if (text == null) return "";
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        if (bytes.length <= maxBytes) return text;
        int targetBytes = maxBytes - 3;
        if (targetBytes <= 0) return "…";
        StringBuilder sb = new StringBuilder();
        int currentBytes = 0;
        int i = 0;
        int len = text.length();
        while (i < len) {
            int cp = text.codePointAt(i);
            int charCount = Character.charCount(cp);
            int cpBytes = cp <= 0x7F ? 1 : cp <= 0x7FF ? 2 : cp <= 0xFFFF ? 3 : 4;
            if (currentBytes + cpBytes > targetBytes) break;
            sb.appendCodePoint(cp);
            currentBytes += cpBytes;
            i += charCount;
        }
        sb.append("…");
        return sb.toString();
    }

    /** Copies text into history. Returns the new row, or null when empty/rapid duplicate. */
    public ClipItem push(String text) {
        return pushText(text, ClipItem.ORIGIN_PHONE_COPY, null);
    }

    /**
     * Records one text/link copy. Re-copying existing content preserves
     * first_copied_at_ms / pin, bumps copy_count, and allocates a fresh seq.
     */
    public synchronized ClipItem pushText(String text, int origin, String sourceApp) {
        if (text == null) return null;
        String clean = text.trim();
        if (clean.isEmpty()) return null;
        clean = clampUtf8(clean, MAX_ITEM_BYTES);

        SQLiteDatabase db = helper.getWritableDatabase();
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
                if (now - lastAt <= DUPLICATE_DEBOUNCE_MS) {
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
        pruneLocked(db);
        return item;
    }

    /**
     * Adopts a staged image into the content-addressed cache and records its
     * metadata row. Re-copying the same SHA bumps timestamps/copy_count.
     */
    public synchronized ClipItem recordImage(File stagedFile, String mimeType, String sha256,
                                             int origin, String displayName, String sourceApp) {
        if (stagedFile == null || !stagedFile.exists() || sha256 == null || sha256.isEmpty()) return null;
        String mime = (mimeType != null && mimeType.startsWith("image/")) ? mimeType : "image/png";
        File canonical = ClipImageServer.contentAddressedFile(context, sha256, mime);
        if (!canonical.getAbsolutePath().equals(stagedFile.getAbsolutePath())) {
            if (canonical.exists()) {
                //noinspection ResultOfMethodCallIgnored
                stagedFile.delete();
            } else if (!stagedFile.renameTo(canonical)) {
                if (!copyFile(stagedFile, canonical)) return null;
                //noinspection ResultOfMethodCallIgnored
                stagedFile.delete();
            }
        }
        //noinspection ResultOfMethodCallIgnored
        canonical.setLastModified(System.currentTimeMillis());

        SQLiteDatabase db = helper.getWritableDatabase();
        long now = System.currentTimeMillis();
        String dedupeKey = "i:" + sha256;
        long size = canonical.length();
        String fileName = canonical.getName();
        String display = (displayName != null && !displayName.trim().isEmpty())
                ? displayName.trim() : "Image";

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
                if (now - lastAt <= DUPLICATE_DEBOUNCE_MS) {
                    return null;
                }
                firstAt = existing.getLong(1);
                copyCount = existing.getInt(3) + 1;
                pinned = existing.getInt(4) != 0;
                db.delete("clip_items", "seq=?", new String[]{String.valueOf(existing.getLong(0))});
            }
        } finally {
            existing.close();
        }

        ContentValues cv = new ContentValues();
        cv.put("dedupe_key", dedupeKey);
        cv.put("kind", ClipItem.KIND_IMAGE);
        cv.put("content_subtype", ClipItem.SUBTYPE_PLAIN);
        cv.put("origin", origin);
        cv.put("first_copied_at_ms", firstAt);
        cv.put("last_copied_at_ms", now);
        cv.put("copy_count", copyCount);
        cv.putNull("text_body");
        cv.put("preview_text", display);
        cv.put("mime_type", mime);
        cv.put("byte_size", size);
        cv.put("file_name", fileName);
        cv.put("display_name", display);
        cv.put("width", 0);
        cv.put("height", 0);
        if (sourceApp != null) cv.put("source_app", sourceApp);
        else cv.putNull("source_app");
        cv.put("is_sensitive", 0);
        cv.put("is_pinned", pinned ? 1 : 0);
        long rowId = db.insertOrThrow("clip_items", null, cv);

        ClipItem item = new ClipItem(rowId, dedupeKey, ClipItem.KIND_IMAGE, ClipItem.SUBTYPE_PLAIN,
                origin, firstAt, now, copyCount, null, display, mime, size, fileName, display,
                0, 0, sourceApp, false, pinned);
        pruneLocked(db);
        return item;
    }

    public synchronized ClipItem getLatest() {
        pruneIfDue();
        SQLiteDatabase db = helper.getReadableDatabase();
        Cursor c = db.query("clip_items", null, null, null, null, null,
                "last_copied_at_ms DESC, seq DESC", "1");
        try {
            return c.moveToFirst() ? readItem(c) : null;
        } finally {
            c.close();
        }
    }

    /** Newest text/link body for legacy callers, or empty string. */
    public synchronized String getTop() {
        ClipItem item = getLatest();
        return item != null && item.textBody != null ? item.textBody : "";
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

    public static byte[] encodeEnvelope(long seq, long lastCopiedAtMs, String text) {
        return encodeEnvelope(seq, lastCopiedAtMs,
                text != null ? text.getBytes(StandardCharsets.UTF_8) : new byte[0]);
    }

    public List<ClipItem> getPage(
            long sinceSeq, long sinceTs, int limit, long beforeTs, long beforeSeq) {
        pruneIfDue();
        int clamped = limit > 0 ? Math.min(MAX_PAGE_LIMIT, limit) : DEFAULT_PAGE_LIMIT;
        SQLiteDatabase db = helper.getReadableDatabase();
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
            while (c.moveToNext()) out.add(readItem(c));
        } finally {
            c.close();
        }
        return out;
    }

    public Map<String, Object> getPageMap(
            long sinceSeq, long sinceTs, int limit, long beforeTs, long beforeSeq) {
        int clamped = limit > 0 ? Math.min(MAX_PAGE_LIMIT, limit) : DEFAULT_PAGE_LIMIT;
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

    public synchronized long getLatestSeq() {
        SQLiteDatabase db = helper.getReadableDatabase();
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

    public synchronized void setPinned(long seq, boolean pinned) {
        SQLiteDatabase db = helper.getWritableDatabase();
        ContentValues cv = new ContentValues();
        cv.put("is_pinned", pinned ? 1 : 0);
        db.update("clip_items", cv, "seq=?", new String[]{String.valueOf(seq)});
        pruneLocked(db);
    }

    /** Deletes all history rows and cached clip images. */
    public void clearAll() {
        synchronized (this) {
            try {
                SQLiteDatabase db = helper.getWritableDatabase();
                db.delete("clip_items", null, null);
                lastPruneMs = System.currentTimeMillis();
            } catch (Throwable ignored) {
            }
        }
        File dir = ClipImageServer.imageDir(context);
        File[] files = dir.listFiles();
        if (files == null) return;
        for (File f : files) {
            if (f.isFile()) {
                //noinspection ResultOfMethodCallIgnored
                f.delete();
            }
        }
    }

    /** Lazy prune: TTL (pinned exempt), row cap, and content-addressed image LRU. */
    public synchronized void prune() {
        try {
            SQLiteDatabase db = helper.getWritableDatabase();
            pruneLocked(db);
        } catch (Throwable ignored) {
        }
    }

    private void pruneIfDue() {
        if (System.currentTimeMillis() - lastPruneMs < PRUNE_INTERVAL_MS) return;
        prune();
    }

    private void pruneLocked(SQLiteDatabase db) {
        lastPruneMs = System.currentTimeMillis();
        long cutoff = lastPruneMs - retentionHours * 3600_000L;
        db.delete("clip_items", "is_pinned=0 AND last_copied_at_ms < ?",
                new String[]{String.valueOf(cutoff)});

        // Hard row cap: keep pinned rows and the newest MAX_ROWS unpinned rows.
        List<Long> staleSeqs = new ArrayList<>();
        Cursor c = db.rawQuery(
                "SELECT seq FROM clip_items WHERE is_pinned=0 "
                        + "ORDER BY last_copied_at_ms DESC, seq DESC LIMIT -1 OFFSET " + MAX_ROWS,
                null);
        try {
            while (c.moveToNext()) staleSeqs.add(c.getLong(0));
        } finally {
            c.close();
        }
        for (Long seq : staleSeqs) {
            db.delete("clip_items", "seq=?", new String[]{String.valueOf(seq)});
        }
        pruneImageCacheLocked(db);
    }

    private void pruneImageCacheLocked(SQLiteDatabase db) {
        try {
            Set<String> referenced = new HashSet<>();
            Cursor c = db.rawQuery(
                    "SELECT file_name FROM clip_items WHERE kind=2 AND file_name IS NOT NULL", null);
            try {
                while (c.moveToNext()) {
                    String fn = c.getString(0);
                    if (fn != null && !fn.isEmpty()) referenced.add(fn);
                }
            } finally {
                c.close();
            }
            File dir = ClipImageServer.imageDir(context);
            File[] files = dir.listFiles();
            if (files == null || files.length == 0) return;
            long now = System.currentTimeMillis();
            long total = 0L;
            List<File> kept = new ArrayList<>(files.length);
            for (File f : files) {
                if (!f.isFile()) continue;
                long len = f.length();
                String name = f.getName();
                boolean contentAddressed = isContentAddressedName(name);
                boolean unreferenced = !referenced.contains(name);
                if (unreferenced && (contentAddressed || now - f.lastModified() > STAGING_GRACE_MS)) {
                    if (f.delete()) continue;
                }
                kept.add(f);
                total += len;
            }
            if (total <= MAX_IMAGE_CACHE_BYTES) return;
            kept.sort(Comparator.comparingLong(File::lastModified));
            for (File f : kept) {
                if (total <= MAX_IMAGE_CACHE_BYTES) break;
                long len = f.length();
                if (f.delete()) total -= len;
            }
        } catch (Throwable ignored) {
        }
    }

    private static boolean isContentAddressedName(String name) {
        if (name == null || name.length() < 66) return false;
        for (int i = 0; i < 64; i++) {
            char ch = name.charAt(i);
            if (!((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f'))) return false;
        }
        return name.charAt(64) == '.';
    }

    private static ClipItem readItem(Cursor c) {
        return new ClipItem(
                c.getLong(c.getColumnIndexOrThrow("seq")),
                c.getString(c.getColumnIndexOrThrow("dedupe_key")),
                c.getInt(c.getColumnIndexOrThrow("kind")),
                c.getInt(c.getColumnIndexOrThrow("content_subtype")),
                c.getInt(c.getColumnIndexOrThrow("origin")),
                c.getLong(c.getColumnIndexOrThrow("first_copied_at_ms")),
                c.getLong(c.getColumnIndexOrThrow("last_copied_at_ms")),
                c.getInt(c.getColumnIndexOrThrow("copy_count")),
                c.getString(c.getColumnIndexOrThrow("text_body")),
                c.getString(c.getColumnIndexOrThrow("preview_text")),
                c.getString(c.getColumnIndexOrThrow("mime_type")),
                c.getLong(c.getColumnIndexOrThrow("byte_size")),
                c.getString(c.getColumnIndexOrThrow("file_name")),
                c.getString(c.getColumnIndexOrThrow("display_name")),
                c.getInt(c.getColumnIndexOrThrow("width")),
                c.getInt(c.getColumnIndexOrThrow("height")),
                c.getString(c.getColumnIndexOrThrow("source_app")),
                c.getInt(c.getColumnIndexOrThrow("is_sensitive")) != 0,
                c.getInt(c.getColumnIndexOrThrow("is_pinned")) != 0
        );
    }

    private static boolean copyFile(File src, File dst) {
        File parent = dst.getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        try (InputStream in = new FileInputStream(src);
             FileOutputStream out = new FileOutputStream(dst)) {
            byte[] buf = new byte[16384];
            int n;
            while ((n = in.read(buf)) != -1) out.write(buf, 0, n);
            return true;
        } catch (Throwable t) {
            //noinspection ResultOfMethodCallIgnored
            dst.delete();
            return false;
        }
    }

    private static String sha256Hex(String text) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            return ClipImageServer.bytesToHex(md.digest(text.getBytes(StandardCharsets.UTF_8)));
        } catch (Throwable t) {
            return Integer.toHexString(text.hashCode());
        }
    }
}
