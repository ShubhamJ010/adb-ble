package in.sj010.adbble.transfer;

import in.sj010.adbble.FileOps;

import android.content.Context;

import java.io.File;
import java.io.InputStream;
import java.text.SimpleDateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.List;
import java.util.Locale;

final class ShareStoreState {

    static final String TAG = "ShareStore";

    static final String CACHE_DIR = "shares";

    final Context context;

    final List<ShareStore.Item> items = new ArrayList<>();

    ShareStore.Listener listener;

    volatile ShareStore.ProgressListener progressListener;

    /** Human-readable container name shared with the Mac for multi-item sends. */
    String batchName;

    /** True when the Mac link was up when this batch landed. */
    boolean batchLive;

    long totalBytes;

    volatile long servedBytes;

    volatile boolean transferActive;

    volatile boolean cancelRequested;

    long lastProgressAt;

    ShareStoreState(Context context) {
        this.context = context;
    }

    static final String[] BATCH_ADJECTIVES = {
            "amber", "brisk", "calm", "clever", "coral", "crisp", "dusky", "eager",
            "fleet", "gentle", "golden", "hazel", "ivory", "jolly", "lunar", "mellow",
            "misty", "nimble", "opal", "placid", "quick", "quiet", "rapid", "rosy",
            "sable", "silent", "silver", "sunny", "swift", "tidy", "velvet", "witty"
    };

    static final String[] BATCH_NOUNS = {
            "atlas", "beacon", "cedar", "comet", "cove", "delta", "ember", "falcon",
            "fern", "glade", "harbor", "heron", "island", "juniper", "kite", "lagoon",
            "lantern", "maple", "marble", "meadow", "nebula", "otter", "pebble", "pine",
            "quartz", "raven", "river", "sparrow", "summit", "thunder", "willow", "zephyr"
    };

    synchronized int count() {
        return items.size();
    }

    synchronized boolean isEmpty() {
        return items.isEmpty();
    }

    /** Human-readable slot name: the batch folder, or the single file's name. */
    synchronized String batchName() {
        return items.isEmpty() ? null : batchName;
    }

    synchronized boolean isFolderBatch() {
        return items.size() > 1;
    }

    synchronized long totalBytes() {
        return totalBytes;
    }

    synchronized float fraction() {
        return totalBytes > 0 ? Math.min(1f, (float) servedBytes / (float) totalBytes) : 0f;
    }

    boolean isTransferActive() {
        return transferActive;
    }

    synchronized ShareStore.Item find(String id) {
        for (ShareStore.Item item : items) {
            if (item.id.equals(id)) return item;
        }
        return null;
    }

    static String escape(String value) {
        if (value == null) return "";
        return value.replace("\\", "\\\\")
                .replace("\"", "\\\"")
                .replace("\n", "\\n")
                .replace("\r", "\\r")
                .replace("\t", "\\t");
    }

    /** JSON manifest for the Mac, written by hand: no JSON dependency on the Android. */
    synchronized String manifestJson() {
        StringBuilder json = new StringBuilder(128);
        json.append("{\"batch\":\"").append(escape(batchName))
                .append("\",\"live\":").append(batchLive)
                .append(",\"items\":[");
        for (int i = 0; i < items.size(); i++) {
            ShareStore.Item item = items.get(i);
            if (i > 0) json.append(',');
            json.append("{\"id\":\"").append(escape(item.id))
                    .append("\",\"name\":\"").append(escape(item.name))
                    .append("\",\"size\":").append(item.size)
                    .append(",\"mime\":\"").append(escape(item.mime))
                    .append("\"}");
        }
        return json.append("]}").toString();
    }

    void notifyChanged() {
        ShareStore.Listener current = listener;
        if (current != null) current.onShareChanged();
    }

    static void closeQuietly(ShareStore.Input input) {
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

    static String pickWord(String[] words) {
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

    void clearLocked() {
        for (ShareStore.Item item : items) {
            if (item.transientFile) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(new File(item.path));
            }
        }
        items.clear();
    }

    void clear() {
        boolean changed;
        synchronized (this) {
            changed = !items.isEmpty();
            clearLocked();
        }
        if (changed) notifyChanged();
    }

}
