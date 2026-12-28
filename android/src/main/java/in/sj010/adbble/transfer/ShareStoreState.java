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


abstract class ShareStoreState {

    protected static final String TAG = "ShareStore";

    protected static final String CACHE_DIR = "shares";

    protected Context context;

    protected List<Item> items = new ArrayList<>();

    protected Listener listener;

    protected volatile ProgressListener progressListener;

    /** Human-readable container name shared with the Mac for multi-item sends. */
    protected String batchName;

    /** True when the Mac link was up when this batch landed. */
    protected boolean batchLive;

    protected long totalBytes;

    protected volatile long servedBytes;

    protected volatile boolean transferActive;

    protected volatile boolean cancelRequested;

    protected long lastProgressAt;

    protected static final String[] BATCH_ADJECTIVES = {
            "amber", "brisk", "calm", "clever", "coral", "crisp", "dusky", "eager",
            "fleet", "gentle", "golden", "hazel", "ivory", "jolly", "lunar", "mellow",
            "misty", "nimble", "opal", "placid", "quick", "quiet", "rapid", "rosy",
            "sable", "silent", "silver", "sunny", "swift", "tidy", "velvet", "witty"
    }

;

    protected static final String[] BATCH_NOUNS = {
            "atlas", "beacon", "cedar", "comet", "cove", "delta", "ember", "falcon",
            "fern", "glade", "harbor", "heron", "island", "juniper", "kite", "lagoon",
            "lantern", "maple", "marble", "meadow", "nebula", "otter", "pebble", "pine",
            "quartz", "raven", "river", "sparrow", "summit", "thunder", "willow", "zephyr"
    }

;

    public interface Listener {
        void onShareChanged();
    }

    public void setListener(Listener listener) {
        this.listener = listener;
    }

    /** Throttled progress tick used to refresh the ongoing notification. */
    public interface ProgressListener {
        void onProgress();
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

    public static final class Item {
        public final String id;
        public final String name;
        public final String mime;
        public final String path;
        public final long size;
        protected final boolean transientFile;

        Item(String id, String name, String mime, String path, long size, boolean transientFile) {
            this.id = id;
            this.name = name;
            this.mime = mime;
            this.path = path;
            this.size = size;
            this.transientFile = transientFile;
        }
    }

    public synchronized Item find(String id) {
        for (Item item : items) {
            if (item.id.equals(id)) return item;
        }
        return null;
    }

    protected static String escape(String value) {
        if (value == null) return "";
        return value.replace("\\", "\\\\")
                .replace("\"", "\\\"")
                .replace("\n", "\\n")
                .replace("\r", "\\r")
                .replace("\t", "\\t");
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

    protected void notifyChanged() {
        Listener current = listener;
        if (current != null) current.onShareChanged();
    }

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

    protected static void closeQuietly(Input input) {
        if (input.stream == null) return;
        try {
            input.stream.close();
        } catch (Throwable ignored) {
        }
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

    protected static String pickWord(String[] words) {
        return words[(int) (Math.random() * words.length)];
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

    protected void clearLocked() {
        for (Item item : items) {
            if (item.transientFile) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(new File(item.path));
            }
        }
        items.clear();
    }

    public void clear() {
        boolean changed;
        synchronized (this) {
            changed = !items.isEmpty();
            clearLocked();
        }
        if (changed) notifyChanged();
    }

}
