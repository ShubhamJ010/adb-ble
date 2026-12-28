package in.sj010.adbble.transfer;

import in.sj010.adbble.FileOps;

import android.app.ActivityManager;
import android.content.Context;
import android.media.MediaScannerConnection;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.os.StatFs;
import android.os.SystemClock;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.LinkedHashMap;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Android storage over the shared HTTP routes (ADR-007).
 *
 * Plain file verbs only: the Mac runs the WebDAV server and translates Finder
 * into these calls, so the Android carries no WebDAV XML and no extra thread when
 * nothing is mounted. Root is the whole of `/sdcard`; a MAC must hold the HTTP
 * token, which it learns over CB04.
 */
abstract class FsServerLifecycle {
    static final String TAG = "FsServer";
    /** Invisible idle sleep: Android closes its port, the Mac mount stays up. */
    static final long IDLE_STOP_MS = 5 * 60_000L;
    static final int MAX_LIST_ENTRIES = 5000;
    static final String PERMISSION_DENIED = "All files access not granted\n";
    /** Below this a PUT is metadata, not a transfer worth a progress line. */
    static final long MIN_PROGRESS_BYTES = 256 * 1024;
    Context context;
    MiniHttpServer server;
    final Handler handler = new Handler(Looper.getMainLooper());
    final AtomicInteger activeTransfers = new AtomicInteger();
    volatile String bindIp;
    Listener listener;
    volatile TransferListener transferListener;
    /** Set by the phone's Cancel action; aborts the PUT body the Mac is streaming. */
    volatile boolean incomingCancelled;
    /** The aborted path: a retry of the same file stays cancelled, a new file does not. */
    volatile String cancelledPath;
    final Runnable idleStop = new Runnable() {
        @Override
        public void run() {
            if (activeTransfers.get() > 0) {
                handler.postDelayed(this, IDLE_STOP_MS);
                return;
            }
            Log.i(TAG, "idle 5 min, closing file server");
            server.stop();
            if (listener != null) {
                listener.onIdle();
            }
        }
    }
;
    public interface Listener {
        /** Fired after the idle timeout stopped the listener. */
        void onIdle();
    }
    public void setListener(Listener listener) {
        this.listener = listener;
    }
    /**
     * PUT body progress for the ongoing notification, so a Mac -> phone send
     * shows the same live percentage as a pull. Calls arrive on the server
     * thread, already throttled to one per 250 ms.
     */
    public interface TransferListener {
        void onUploadStart(String label, long total, boolean appShare);

        void onUploadProgress(long received, long total);

        void onUploadEnd(boolean stored, String path);
    }
    public void setTransferListener(TransferListener listener) {
        this.transferListener = listener;
    }
    /** Phone-side Cancel: the Mac's next read sees the flag and the PUT fails there. */
    public void cancelIncoming() {
        incomingCancelled = true;
    }
    /** A new send starts with `mkdir`, so a manual Retry is never blocked by a cancel. */
    void clearIncomingCancel() {
        incomingCancelled = false;
        cancelledPath = null;
    }
    /** Bytes already staged beside this file for a resume; 0 when nothing waits. */
    static long partSize(File file) {
        File parent = file.getParentFile();
        if (parent == null) return 0;
        File part = new File(parent, "." + file.getName() + ".part");
        return part.isFile() ? part.length() : 0;
    }
    /**
     * `f|size|mtime|name|part` where `part` is how many bytes already sit in the
     * resumable `.<name>.part` file (0 when none), so the Mac can continue an
     * interrupted upload from byte N instead of byte 0.
     */
    static String describe(File file) {
        String name = URLEncoder.encode(file.getName(), StandardCharsets.UTF_8);
        if (file.isDirectory()) {
            return "d|" + file.lastModified() + "|" + name + "\n";
        }
        return "f|" + file.length() + "|" + file.lastModified() + "|" + name
                + "|" + partSize(file) + "\n";
    }
    /**
     * Maps a client path onto `/sdcard`, rejecting anything that escapes it
     * (`..`, symlinks, absolute paths).
     */
    File resolve(String rawPath) {
        String path = rawPath == null || rawPath.isEmpty() ? "/" : rawPath;
        if (!path.startsWith("/")) path = "/" + path;
        try {
            File root = Environment.getExternalStorageDirectory();
            String rootPath = root.getCanonicalPath();
            File candidate = new File(root, path);
            String canonical = candidate.getCanonicalPath();
            if (!canonical.equals(rootPath) && !canonical.startsWith(rootPath + File.separator)) {
                Log.w(TAG, "rejected path outside storage: " + rawPath);
                return null;
            }
            return candidate;
        } catch (IOException e) {
            return null;
        }
    }
    public boolean isRunning() {
        return server.isRunning();
    }
    // MARK: - Lifecycle

    /** One delayed task, rescheduled per request: no polling loop, no wake lock. */
    void scheduleIdleStop() {
        handler.removeCallbacks(idleStop);
        if (server.isRunning()) {
            handler.postDelayed(idleStop, IDLE_STOP_MS);
        }
    }
    void endTransfer() {
        activeTransfers.updateAndGet(v -> Math.max(0, v - 1));
        scheduleIdleStop();
    }
    // MARK: - Helpers

    /** False (and a 403) when the user has not granted All files access. */
    boolean beginTransfer(TransferRoutes.Response res) throws Exception {
        if (!Environment.isExternalStorageManager()) {
            res.send(403, "Forbidden", "text/plain", PERMISSION_DENIED.getBytes(StandardCharsets.UTF_8));
            return false;
        }
        activeTransfers.incrementAndGet();
        scheduleIdleStop();
        return true;
    }
    void deny(TransferRoutes.Response res) throws Exception {
        res.send(403, "Forbidden", "text/plain", "Path outside storage\n".getBytes(StandardCharsets.UTF_8));
    }
    void serveStat(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!beginTransfer(res)) return;
        try {
            File file = resolve(req.query("path"));
            if (file == null) {
                deny(res);
                return;
            }
            if (!file.exists() && partSize(file) == 0) {
                res.send(404, "Not Found", "text/plain", "Not Found\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            res.send(200, "OK", "text/plain", describe(file).getBytes(StandardCharsets.UTF_8));
        } finally {
            endTransfer();
        }
    }
    // MARK: - Routes

    void serveList(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!beginTransfer(res)) return;
        try {
            File dir = resolve(req.query("path"));
            if (dir == null) {
                deny(res);
                return;
            }
            if (!dir.isDirectory()) {
                res.send(404, "Not Found", "text/plain", "Not a directory\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            File[] children = dir.listFiles();
            List<File> entries = new ArrayList<>();
            if (children != null) {
                Collections.addAll(entries, children);
            }
            Collections.sort(entries, (a, b) -> a.getName().compareToIgnoreCase(b.getName()));

            StringBuilder body = new StringBuilder(256 * Math.min(entries.size(), 64));
            int count = 0;
            for (File child : entries) {
                if (count++ >= MAX_LIST_ENTRIES) break;
                // Format: d|mtime|name or f|size|mtime|name, name URL-encoded.
                String name = URLEncoder.encode(child.getName(), StandardCharsets.UTF_8.name());
                if (child.isDirectory()) {
                    body.append('d').append('|').append(child.lastModified()).append('|').append(name);
                } else {
                    body.append('f').append('|').append(child.length()).append('|')
                            .append(child.lastModified()).append('|').append(name);
                }
                body.append('\n');
            }
            res.send(200, "OK", "text/plain", body.toString().getBytes(StandardCharsets.UTF_8));
        } finally {
            endTransfer();
        }
    }
    /** Notifies MediaStore of an add, move, or delete at {@code file}. */
    void scanPath(File file) {
        if (file == null) return;
        try {
            MediaScannerConnection.scanFile(context, new String[]{file.getAbsolutePath()}, null, null);
        } catch (Throwable t) {
            Log.w(TAG, "media scan failed: " + t.getMessage());
        }
    }
    public void stop() {
        handler.removeCallbacks(idleStop);
        server.stop();
    }
}
