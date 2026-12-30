package in.sj010.adbble.transfer;

import in.sj010.adbble.FileOps;

import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.provider.OpenableColumns;
import android.os.SystemClock;
import android.util.Log;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;

final class ShareStoreStaging {
    private final ShareStoreState state;

    ShareStoreStaging(ShareStoreState state) {
        this.state = state;
    }

    ShareStore.Item stage(ShareStore.Input input) {
        String id = UUID.randomUUID().toString().substring(0, 8);
        String name = ShareStoreState.sanitizeName(input.name);
        if (input.path != null) {
            File file = new File(input.path);
            ShareStoreState.closeQuietly(input);
            if (!file.isFile() || !file.canRead()) {
                Log.w(ShareStoreState.TAG, "share path unreadable: " + input.path);
                return null;
            }
            long size = input.size > 0 ? input.size : file.length();
            return new ShareStore.Item(id, name, input.mime, file.getAbsolutePath(), size, false);
        }
        if (input.stream == null) return null;
        File dir = new File(state.context.getCacheDir(), ShareStoreState.CACHE_DIR);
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
            Log.w(ShareStoreState.TAG, "share copy failed: " + t.getMessage());
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(target);
            return null;
        }
        return new ShareStore.Item(id, name, input.mime, target.getAbsolutePath(), size, true);
    }

    /**
     * Replaces the slot with a new batch. Runs off the BLE thread (the service
     * calls it on its IO executor): copying a large share must never block.
     */
    void replace(List<ShareStore.Input> inputs, boolean macLive) {
        List<ShareStore.Item> staged = new ArrayList<>();
        for (ShareStore.Input input : inputs) {
            ShareStore.Item item = stage(input);
            if (item != null) staged.add(item);
        }
        if (staged.isEmpty()) {
            Log.w(ShareStoreState.TAG, "share batch had no readable file");
            state.notifyChanged();
            return;
        }
        long bytes = 0;
        for (ShareStore.Item item : staged) bytes += item.size;
        String name = staged.size() > 1 ? ShareStoreState.defaultBatchName() : staged.get(0).name;
        synchronized (state) {
            state.clearLocked();
            state.items.addAll(staged);
            state.batchName = name;
            state.batchLive = macLive;
            state.totalBytes = bytes;
            state.servedBytes = 0;
            state.transferActive = false;
            state.cancelRequested = false;
            state.lastProgressAt = 0;
        }
        Log.i(ShareStoreState.TAG, "staged share batch (" + staged.size() + " file(s), live=" + macLive + ")");
        state.notifyChanged();
    }

    void remove(String id) {
        boolean changed;
        synchronized (state) {
            ShareStore.Item item = null;
            for (int i = 0; i < state.items.size(); i++) {
                if (state.items.get(i).id.equals(id)) {
                    item = state.items.remove(i);
                    break;
                }
            }
            changed = item != null;
            if (item != null && item.transientFile) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(new File(item.path));
            }
        }
        if (changed) state.notifyChanged();
    }

    // Transfer progress (server thread -> notification)

    /** Called before a file body starts streaming to the Mac. */
    void beginServe() {
        state.transferActive = true;
    }

    /** Bytes that made it onto the wire; throttled so a 10 MB/s link stays quiet. */
    void addServed(long bytes) {
        if (bytes <= 0) return;
        ShareStore.ProgressListener notify = null;
        synchronized (state) {
            state.servedBytes += bytes;
            long now = SystemClock.uptimeMillis();
            if (now - state.lastProgressAt >= 250) {
                state.lastProgressAt = now;
                notify = state.progressListener;
            }
        }
        if (notify != null) notify.onProgress();
    }

    void endServe() {
        state.transferActive = false;
    }

    boolean isCancelRequested() {
        return state.cancelRequested;
    }

    /** Notification Cancel: abort the live stream and free the slot immediately. */
    void cancel() {
        state.cancelRequested = true;
        state.clear();
    }

    // Share Sheet reading (called from the activity, before it finishes)

    /** Display name + size for a Share Sheet URI; never throws. */
    static String[] describe(Context context, Uri uri) {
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
