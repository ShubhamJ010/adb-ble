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
abstract class ClipboardHistoryImageStore extends ClipboardHistoryTextStore {
    public synchronized ClipItem recordImage(File stagedFile, String mimeType, String sha256,
                                             int origin, String displayName, String sourceApp) {
        if (invalidImageInput(stagedFile, sha256)) return null;
        String mime = normalizeImageMime(mimeType);
        File canonical = adoptImage(stagedFile, sha256, mime);
        if (canonical == null) return null;
        //noinspection ResultOfMethodCallIgnored
        FileOps.setLastModified(canonical, System.currentTimeMillis());
        SQLiteDatabase db = helper.getWritableDatabase();
        long now = System.currentTimeMillis();
        String dedupeKey = "i:" + sha256;
        String display = normalizeDisplayName(displayName);
        ExistingImage existing = findExistingImage(db, dedupeKey, now);
        if (existing != null && existing.duplicate) return null;
        deleteExistingImageRow(db, existing);
        String fileName = canonical.getName();
        ContentValues cv = buildImageValues(dedupeKey, origin, now, canonical.length(),
                fileName, display, mime, sourceApp, existing);
        long rowId = db.insertOrThrow("clip_items", null, cv);
        ClipItem item = buildImageItem(rowId, dedupeKey, origin, now, canonical.length(),
                fileName, display, mime, sourceApp, existing);
        pruneLocked(db);
        return item;
    }
    private static boolean invalidImageInput(File stagedFile, String sha256) {
        return stagedFile == null || !stagedFile.exists() || sha256 == null || sha256.isEmpty();
    }
    private static String normalizeImageMime(String mimeType) {
        return mimeType != null && mimeType.startsWith("image/") ? mimeType : "image/png";
    }
    private static String normalizeDisplayName(String displayName) {
        return displayName != null && !displayName.trim().isEmpty() ? displayName.trim() : "Image";
    }
    private static long firstAt(ExistingImage existing, long now) {
        return existing != null ? existing.firstAt : now;
    }
    private static int copyCount(ExistingImage existing) {
        return existing != null ? existing.copyCount : 1;
    }
    private static boolean isPinned(ExistingImage existing) {
        return existing != null && existing.pinned;
    }
    private static void deleteExistingImageRow(SQLiteDatabase db, ExistingImage existing) {
        if (existing != null) {
            db.delete("clip_items", "seq=?", new String[]{String.valueOf(existing.seq)});
        }
    }
    private static ContentValues buildImageValues(String dedupeKey, int origin, long now, long size,
                                                  String fileName, String display, String mime,
                                                  String sourceApp, ExistingImage existing) {
        ContentValues cv = new ContentValues();
        cv.put("dedupe_key", dedupeKey);
        cv.put("kind", ClipItem.KIND_IMAGE);
        cv.put("content_subtype", ClipItem.SUBTYPE_PLAIN);
        cv.put("origin", origin);
        cv.put("first_copied_at_ms", firstAt(existing, now));
        cv.put("last_copied_at_ms", now);
        cv.put("copy_count", copyCount(existing));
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
        cv.put("is_pinned", isPinned(existing) ? 1 : 0);
        return cv;
    }
    private static ClipItem buildImageItem(long rowId, String dedupeKey, int origin, long now,
                                           long size, String fileName, String display, String mime,
                                           String sourceApp, ExistingImage existing) {
        return new ClipItem(rowId, dedupeKey, ClipItem.KIND_IMAGE, ClipItem.SUBTYPE_PLAIN,
                origin, firstAt(existing, now), now, copyCount(existing), null, display, mime, size,
                fileName, display, 0, 0, sourceApp, false, isPinned(existing));
    }
    private File adoptImage(File stagedFile, String sha256, String mime) {
        File canonical = ClipImageServer.contentAddressedFile(context, sha256, mime);
        if (canonical.getAbsolutePath().equals(stagedFile.getAbsolutePath())) return canonical;
        if (canonical.exists()) {
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(stagedFile);
        } else if (!stagedFile.renameTo(canonical)) {
            if (!copyFile(stagedFile, canonical)) return null;
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(stagedFile);
        }
        return canonical;
    }
    private static final class ExistingImage {
        final boolean duplicate;
        final long seq;
        final long firstAt;
        final int copyCount;
        final boolean pinned;
        ExistingImage(boolean duplicate, long seq, long firstAt, int copyCount, boolean pinned) {
            this.duplicate = duplicate;
            this.seq = seq;
            this.firstAt = firstAt;
            this.copyCount = copyCount;
            this.pinned = pinned;
        }
    }
    private ExistingImage findExistingImage(SQLiteDatabase db, String dedupeKey, long now) {
        Cursor existing = db.query("clip_items", new String[]{
                        "seq", "first_copied_at_ms", "last_copied_at_ms", "copy_count", "is_pinned"
                }, "dedupe_key=?", new String[]{dedupeKey}, null, null,
                "last_copied_at_ms DESC, seq DESC", "1");
        try {
            if (!existing.moveToFirst()) return null;
            long lastAt = existing.getLong(2);
            if (now - lastAt <= DUPLICATE_DEBOUNCE_MS) {
                return new ExistingImage(true, 0, 0, 0, false);
            }
            return new ExistingImage(false, existing.getLong(0), existing.getLong(1),
                    existing.getInt(3) + 1, existing.getInt(4) != 0);
        } finally {
            existing.close();
        }
    }
}
