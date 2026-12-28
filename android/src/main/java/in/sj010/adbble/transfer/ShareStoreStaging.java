package in.sj010.adbble.transfer;

import in.sj010.adbble.FileOps;

import android.content.ContentResolver;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.os.Environment;
import android.provider.OpenableColumns;
import android.os.SystemClock;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;
import java.util.UUID;

/**
 * One Share Sheet batch held for the Mac (ADR-008).
 *
 * Metadata lives in RAM; bytes never do. A URI that already points inside
 * `/sdcard` is kept as a path (zero copy); anything else is streamed once into
 * app cache. A new share replaces the old one and deletes its staged copies,
 * which is the whole queue: one slot, no growth.
 */


abstract class ShareStoreStaging extends ShareStoreState {

    protected Item stage(Input input) {
        String id = UUID.randomUUID().toString().substring(0, 8);
        String name = sanitizeName(input.name);
        if (input.path != null) {
            File file = new File(input.path);
            closeQuietly(input);
            if (!file.isFile() || !file.canRead()) {
                Log.w(TAG, "share path unreadable: " + input.path);
                return null;
            }
            long size = input.size > 0 ? input.size : file.length();
            return new Item(id, name, input.mime, file.getAbsolutePath(), size, false);
        }
        if (input.stream == null) return null;
        File dir = new File(context.getCacheDir(), CACHE_DIR);
        //noinspection ResultOfMethodCallIgnored
        FileOps.mkdirs(dir);
        File target = new File(dir, id + "-" + name);
        long size = 0;
        try (InputStream in = input.stream; FileOutputStream out = new FileOutputStream(target)) {
            byte[] buffer = new byte[64 * 1024];
            int read;
            while ((read = in.read(buffer)) != -1) {
                out.write(buffer, 0, read);
                size += read;
            }
        } catch (Throwable t) {
            Log.w(TAG, "share copy failed: " + t.getMessage());
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(target);
            return null;
        }
        return new Item(id, name, input.mime, target.getAbsolutePath(), size, true);
    }

    /**
     * Replaces the slot with a new batch. Runs off the BLE thread (the service
     * calls it on its IO executor): copying a large share must never block.
     */
    public void replace(List<Input> inputs, boolean macLive) {
        List<Item> staged = new ArrayList<>();
        for (Input input : inputs) {
            Item item = stage(input);
            if (item != null) staged.add(item);
        }
        if (staged.isEmpty()) {
            Log.w(TAG, "share batch had no readable file");
            notifyChanged();
            return;
        }
        long bytes = 0;
        for (Item item : staged) bytes += item.size;
        String name = staged.size() > 1 ? defaultBatchName() : staged.get(0).name;
        synchronized (this) {
            clearLocked();
            items.addAll(staged);
            batchName = name;
            batchLive = macLive;
            totalBytes = bytes;
            servedBytes = 0;
            transferActive = false;
            cancelRequested = false;
            lastProgressAt = 0;
        }
        Log.i(TAG, "staged share batch (" + staged.size() + " file(s), live=" + macLive + ")");
        notifyChanged();
    }

    public void remove(String id) {
        boolean changed;
        synchronized (this) {
            Item item = null;
            for (int i = 0; i < items.size(); i++) {
                if (items.get(i).id.equals(id)) {
                    item = items.remove(i);
                    break;
                }
            }
            changed = item != null;
            if (item != null && item.transientFile) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(new File(item.path));
            }
        }
        if (changed) notifyChanged();
    }

    // Transfer progress (server thread -> notification)

    /** Called before a file body starts streaming to the Mac. */
    public void beginServe() {
        transferActive = true;
    }

    /** Bytes that made it onto the wire; throttled so a 10 MB/s link stays quiet. */
    public void addServed(long bytes) {
        if (bytes <= 0) return;
        ProgressListener notify = null;
        synchronized (this) {
            servedBytes += bytes;
            long now = SystemClock.uptimeMillis();
            if (now - lastProgressAt >= 250) {
                lastProgressAt = now;
                notify = progressListener;
            }
        }
        if (notify != null) notify.onProgress();
    }

    public void endServe() {
        transferActive = false;
    }

    public boolean isCancelRequested() {
        return cancelRequested;
    }

    /** Notification Cancel: abort the live stream and free the slot immediately. */
    public void cancel() {
        cancelRequested = true;
        clear();
    }

    // Share Sheet reading (called from the activity, before it finishes)

    /** Display name + size for a Share Sheet URI; never throws. */
    public static String[] describe(Context context, Uri uri) {
        String name = null;
        long size = -1;
        try (Cursor cursor = context.getContentResolver().query(
                uri, new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE}, null, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                int nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                int sizeIndex = cursor.getColumnIndex(OpenableColumns.SIZE);
                if (nameIndex >= 0 && !cursor.isNull(nameIndex)) name = cursor.getString(nameIndex);
                if (sizeIndex >= 0 && !cursor.isNull(sizeIndex)) size = cursor.getLong(sizeIndex);
            }
        } catch (Throwable ignored) {
        }
        if (name == null) {
            String last = uri.getLastPathSegment();
            name = last != null ? last : "shared_file";
        }
        return new String[]{name, String.valueOf(size)};
    }

}
