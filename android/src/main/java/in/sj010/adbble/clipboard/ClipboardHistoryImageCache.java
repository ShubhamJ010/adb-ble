package in.sj010.adbble.clipboard;

import in.sj010.adbble.FileOps;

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
abstract class ClipboardHistoryImageCache {
    public static final int DEFAULT_RETENTION_HOURS = 72;
    public static final int MIN_RETENTION_HOURS = 24;
    public static final int MAX_RETENTION_HOURS = 168;
    public static final int MAX_ROWS = 200;
    public static final int MAX_ITEM_BYTES = 16384;
    public static final long MAX_IMAGE_CACHE_BYTES = 150L * 1024L * 1024L;
    static final long DUPLICATE_DEBOUNCE_MS = 1200L;
    static final long STAGING_GRACE_MS = 5L * 60L * 1000L;
    static final long PRUNE_INTERVAL_MS = 5L * 60L * 1000L;
    static final int DEFAULT_PAGE_LIMIT = 100;
    static final int MAX_PAGE_LIMIT = 200;
    Context context;
    DbHelper helper;
    volatile int retentionHours = DEFAULT_RETENTION_HOURS;
    volatile long lastPruneMs = 0L;
    static boolean isContentAddressedName(String name) {
        if (name == null || name.length() < 66) return false;
        for (int i = 0; i < 64; i++) {
            char ch = name.charAt(i);
            if (!((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f'))) return false;
        }
        return name.charAt(64) == '.';
    }
    void pruneImageCacheLocked(SQLiteDatabase db) {
        try {
            trimImageCache(referencedImageNames(db));
        } catch (Throwable ignored) {
        }
    }
    private static Set<String> referencedImageNames(SQLiteDatabase db) {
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
        return referenced;
    }
    private void trimImageCache(Set<String> referenced) {
        File dir = ClipImageServer.imageDir(context);
        File[] files = dir.listFiles();
        if (files == null || files.length == 0) return;
        long now = System.currentTimeMillis();
        long total = 0L;
        List<File> kept = new ArrayList<>(files.length);
        for (File f : files) {
            if (!f.isFile()) continue;
            long len = f.length();
            if (isDeletedUnreferencedImage(f, referenced, now)) continue;
            kept.add(f);
            total += len;
        }
        if (total <= MAX_IMAGE_CACHE_BYTES) return;
        kept.sort(Comparator.comparingLong(File::lastModified));
        for (File f : kept) {
            if (total <= MAX_IMAGE_CACHE_BYTES) break;
            long len = f.length();
            if (FileOps.delete(f)) total -= len;
        }
    }
    private static boolean isDeletedUnreferencedImage(File f, Set<String> referenced, long now) {
        String name = f.getName();
        boolean contentAddressed = isContentAddressedName(name);
        boolean unreferenced = !referenced.contains(name);
        if (unreferenced && (contentAddressed || now - f.lastModified() > STAGING_GRACE_MS)) {
            return FileOps.delete(f);
        }
        return false;
    }
    void pruneLocked(SQLiteDatabase db) {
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
    /** Lazy prune: TTL (pinned exempt), row cap, and content-addressed image LRU. */
    public synchronized void prune() {
        try {
            SQLiteDatabase db = helper.getWritableDatabase();
            pruneLocked(db);
        } catch (Throwable ignored) {
        }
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
    static ClipItem readItem(Cursor c) {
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
    static final class DbHelper extends SQLiteOpenHelper {
        static final String NAME = "adbble_clips.db";
        static final int VERSION = 1;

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
}
