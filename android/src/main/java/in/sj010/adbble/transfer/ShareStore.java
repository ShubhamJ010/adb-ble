package in.sj010.adbble.transfer;

import android.content.ContentResolver;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.os.Environment;

import java.io.File;
import java.io.InputStream;
import java.util.List;

/**
 * One Share Sheet batch held for the Mac (ADR-008).
 *
 * Metadata lives in RAM; bytes never do. A URI that already points inside
 * `/sdcard` is kept as a path (zero copy); anything else is streamed once into
 * app cache. A new share replaces the old one and deletes its staged copies,
 * which is the whole queue: one slot, no growth.
 */
public final class ShareStore {
    public interface Listener {
        void onShareChanged();
    }

    /** Throttled progress tick used to refresh the ongoing notification. */
    public interface ProgressListener {
        void onProgress();
    }

    public static final class Item {
        public final String id;
        public final String name;
        public final String mime;
        public final String path;
        public final long size;
        final boolean transientFile;

        Item(String id, String name, String mime, String path, long size, boolean transientFile) {
            this.id = id;
            this.name = name;
            this.mime = mime;
            this.path = path;
            this.size = size;
            this.transientFile = transientFile;
        }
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

    private final ShareStoreState state;
    private final ShareStoreStaging staging;

    public ShareStore(Context context) {
        this.state = new ShareStoreState(context.getApplicationContext());
        this.staging = new ShareStoreStaging(this.state);
    }

    public void setListener(Listener listener) { state.listener = listener; }
    public void setProgressListener(ProgressListener listener) { state.progressListener = listener; }
    public int count() { return state.count(); }
    public boolean isEmpty() { return state.isEmpty(); }
    public String batchName() { return state.batchName(); }
    public boolean isFolderBatch() { return state.isFolderBatch(); }
    public long totalBytes() { return state.totalBytes(); }
    public float fraction() { return state.fraction(); }
    public boolean isTransferActive() { return state.isTransferActive(); }
    public Item find(String id) { return state.find(id); }
    public String manifestJson() { return state.manifestJson(); }
    public void clear() { state.clear(); }
    public void replace(List<Input> inputs, boolean macLive) { staging.replace(inputs, macLive); }
    public void remove(String id) { staging.remove(id); }
    public void beginServe() { staging.beginServe(); }
    public void addServed(long bytes) { staging.addServed(bytes); }
    public void endServe() { staging.endServe(); }
    public boolean isCancelRequested() { return staging.isCancelRequested(); }
    public void cancel() { staging.cancel(); }

    public static String[] describe(Context context, Uri uri) {
        return ShareStoreStaging.describe(context, uri);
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
