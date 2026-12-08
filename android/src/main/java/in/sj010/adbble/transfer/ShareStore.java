package in.sj010.adbble.transfer;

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
public final class ShareStore {
    private static final String TAG = "ShareStore";
    private static final String CACHE_DIR = "shares";

    /** A file the Share Sheet handed us, before it is staged. */
    public static final class Input {
        public final String name;
        public final long size;
        public final String mime;
        /** Set when the source already lives under `/sdcard`; no copy is made. */
        public final String path;
        /** Read when {@link #path} is null. Closed by the store either way. */
        public final InputStream stream;

        public Input(String name, long size, String mime, String path, InputStream stream) {
            this.name = name;
            this.size = size;
            this.mime = mime;
            this.path = path;
            this.stream = stream;
        }
    }

    public static final class Item {
        public final String id;
        public final String name;
        public final String mime;
        public final String path;
        public final long size;
        private final boolean transientFile;

        Item(String id, String name, String mime, String path, long size, boolean transientFile) {
            this.id = id;
            this.name = name;
            this.mime = mime;
            this.path = path;
            this.size = size;
            this.transientFile = transientFile;
        }
    }

    public interface Listener {
        void onShareChanged();
    }

    /** Throttled progress tick used to refresh the ongoing notification. */
    public interface ProgressListener {
        void onProgress();
    }

    private final Context context;
    private final List<Item> items = new ArrayList<>();
    private Listener listener;
    private ProgressListener progressListener;

    /** Human-readable container name shared with the Mac for multi-item sends. */
    private String batchName;
    /** True when the Mac link was up when this batch landed. */
    private boolean batchLive;
    private long totalBytes;
    private volatile long servedBytes;
    private volatile boolean transferActive;
    private volatile boolean cancelRequested;
    private long lastProgressAt;

    public ShareStore(Context context) {
        this.context = context.getApplicationContext();
    }

    public void setListener(Listener listener) {
        this.listener = listener;
    }

    public void setProgressListener(ProgressListener listener) {
        this.progressListener = listener;
    }

    public synchronized int count() {
        return items.size();
    }

    public synchronized boolean isEmpty() {
        return items.isEmpty();
    }

    /** Human-readable slot name: the batch folder, or the single file's name. */
    public synchronized String batchName() {
        return items.isEmpty() ? null : batchName;
    }

    public synchronized boolean isFolderBatch() {
        return items.size() > 1;
    }

    public synchronized long totalBytes() {
        return totalBytes;
    }

    public synchronized float fraction() {
        return totalBytes > 0 ? Math.min(1f, (float) servedBytes / (float) totalBytes) : 0f;
    }

    public boolean isTransferActive() {
        return transferActive;
    }

    public synchronized Item find(String id) {
        for (Item item : items) {
            if (item.id.equals(id)) return item;
        }
        return null;
    }

    /** JSON manifest for the Mac, written by hand: no JSON dependency on the Android. */
    public synchronized String manifestJson() {
        StringBuilder json = new StringBuilder(128);
        json.append("{\"batch\":\"").append(escape(batchName))
                .append("\",\"live\":").append(batchLive)
                .append(",\"items\":[");
        for (int i = 0; i < items.size(); i++) {
            Item item = items.get(i);
            if (i > 0) json.append(',');
            json.append("{\"id\":\"").append(escape(item.id))
                    .append("\",\"name\":\"").append(escape(item.name))
                    .append("\",\"size\":").append(item.size)
                    .append(",\"mime\":\"").append(escape(item.mime))
                    .append("\"}");
        }
        return json.append("]}").toString();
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
                new File(item.path).delete();
            }
        }
        if (changed) notifyChanged();
    }

    public void clear() {
        boolean changed;
        synchronized (this) {
            changed = !items.isEmpty();
            clearLocked();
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

    private void clearLocked() {
        for (Item item : items) {
            if (item.transientFile) {
                //noinspection ResultOfMethodCallIgnored
                new File(item.path).delete();
            }
        }
        items.clear();
    }

    private Item stage(Input input) {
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
        dir.mkdirs();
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
            target.delete();
            return null;
        }
        return new Item(id, name, input.mime, target.getAbsolutePath(), size, true);
    }

    private void notifyChanged() {
        Listener current = listener;
        if (current != null) current.onShareChanged();
    }

    private static void closeQuietly(Input input) {
        if (input.stream == null) return;
        try {
            input.stream.close();
        } catch (Throwable ignored) {
        }
    }

    /**
     * Container name, shared with the Mac so both show one folder:
     * `<adjective>_<noun>_<timestamp>` instead of a generic "Shared …" prefix.
     */
    static String defaultBatchName() {
        SimpleDateFormat format = new SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US);
        return pickWord(BATCH_ADJECTIVES) + "_" + pickWord(BATCH_NOUNS)
                + "_" + format.format(new Date());
    }

    private static final String[] BATCH_ADJECTIVES = {
            "amber", "brisk", "calm", "clever", "coral", "crisp", "dusky", "eager",
            "fleet", "gentle", "golden", "hazel", "ivory", "jolly", "lunar", "mellow",
            "misty", "nimble", "opal", "placid", "quick", "quiet", "rapid", "rosy",
            "sable", "silent", "silver", "sunny", "swift", "tidy", "velvet", "witty"
    };

    private static final String[] BATCH_NOUNS = {
            "atlas", "beacon", "cedar", "comet", "cove", "delta", "ember", "falcon",
            "fern", "glade", "harbor", "heron", "island", "juniper", "kite", "lagoon",
            "lantern", "maple", "marble", "meadow", "nebula", "otter", "pebble", "pine",
            "quartz", "raven", "river", "sparrow", "summit", "thunder", "willow", "zephyr"
    };

    private static String pickWord(String[] words) {
        return words[(int) (Math.random() * words.length)];
    }

    /** Keeps the Mac-side name a single safe path component. */
    static String sanitizeName(String raw) {
        String name = raw != null ? raw.trim() : "";
        int slash = Math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
        if (slash >= 0) name = name.substring(slash + 1);
        name = name.replace(':', '_').replace('\u0000', ' ');
        if (name.isEmpty() || ".".equals(name) || "..".equals(name)) name = "shared_file";
        return name.length() > 120 ? name.substring(0, 120) : name;
    }

    private static String escape(String value) {
        if (value == null) return "";
        return value.replace("\\", "\\\\")
                .replace("\"", "\\\"")
                .replace("\n", "\\n")
                .replace("\r", "\\r")
                .replace("\t", "\\t");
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

    /**
     * Absolute `/sdcard` path for a URI, or null when it must be copied.
     * MediaStore rows keep their `_data` column for an app with all-files
     * access, which is exactly what this app asks for.
     */
    public static String sdcardPath(Context context, Uri uri) {
        String path = null;
        if ("file".equals(uri.getScheme())) {
            path = uri.getPath();
        } else if (ContentResolver.SCHEME_CONTENT.equals(uri.getScheme())) {
            try (Cursor cursor = context.getContentResolver().query(
                    uri, new String[]{"_data"}, null, null, null)) {
                if (cursor != null && cursor.moveToFirst() && !cursor.isNull(0)) {
                    path = cursor.getString(0);
                }
            } catch (Throwable ignored) {
            }
        }
        if (path == null || path.isEmpty()) return null;
        try {
            File root = Environment.getExternalStorageDirectory();
            String rootPath = root.getCanonicalPath();
            File file = new File(path);
            String canonical = file.getCanonicalPath();
            if (canonical.startsWith(rootPath + File.separator) && file.isFile()) {
                return canonical;
            }
        } catch (Throwable ignored) {
        }
        return null;
    }
}
