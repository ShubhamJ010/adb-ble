package in.sj010.adbble.transfer;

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
public final class FsServer {
    private static final String TAG = "FsServer";
    /** Invisible idle sleep: Android closes its port, the Mac mount stays up. */
    private static final long IDLE_STOP_MS = 5 * 60_000L;
    private static final int MAX_LIST_ENTRIES = 5000;
    private static final String PERMISSION_DENIED = "All files access not granted\n";
    /** Below this a PUT is metadata, not a transfer worth a progress line. */
    private static final long MIN_PROGRESS_BYTES = 256 * 1024;

    public interface Listener {
        /** Fired after the idle timeout stopped the listener. */
        void onIdle();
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

    private final Context context;
    private final MiniHttpServer server;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final AtomicInteger activeTransfers = new AtomicInteger();
    private volatile String bindIp;
    private Listener listener;
    private volatile TransferListener transferListener;
    /** Set by the phone's Cancel action; aborts the PUT body the Mac is streaming. */
    private volatile boolean incomingCancelled;
    /** The aborted path: a retry of the same file stays cancelled, a new file does not. */
    private volatile String cancelledPath;

    public FsServer(Context context, TransferRoutes routes) {
        this(context, routes, null);
    }

    public FsServer(Context context, TransferRoutes routes, ShareStore shareStore) {
        this.context = context.getApplicationContext();
        this.server = new MiniHttpServer(TAG, 4, routes);
        this.server.requireToken(HttpAuth.token(this.context));
        registerRoutes(routes);
        if (shareStore != null) {
            // Same listener and token as `/fs/*`: app-to-app shares skip WebDAV
            // entirely but need no second port (ADR-008).
            new ShareRoutes(shareStore, this::beginShareTransfer, this::endShareTransfer).register(routes);
        }
    }

    public void setListener(Listener listener) {
        this.listener = listener;
    }

    public void setTransferListener(TransferListener listener) {
        this.transferListener = listener;
    }

    /** Phone-side Cancel: the Mac's next read sees the flag and the PUT fails there. */
    public void cancelIncoming() {
        incomingCancelled = true;
    }

    /** A new send starts with `mkdir`, so a manual Retry is never blocked by a cancel. */
    private void clearIncomingCancel() {
        incomingCancelled = false;
        cancelledPath = null;
    }

    private void registerRoutes(TransferRoutes routes) {
        routes.route("GET", "/fs/list", this::serveList);
        routes.route("GET", "/fs/stat", this::serveStat);
        routes.route("GET", "/fs/raw", this::serveFile);
        routes.route("PUT", "/fs/raw", this::receiveFile);
        routes.route("DELETE", "/fs/raw", this::deletePath);
        routes.route("POST", "/fs/mkdir", this::makeDirectory);
        routes.route("POST", "/fs/move", this::movePath);
        routes.route("GET", "/dev/info", this::serveInfo);
    }

    /** Bound to the Wi-Fi address only; 0 when the Android is not on Wi-Fi. */
    public int start() {
        String wifiIp = LanAddress.wifiIpv4(context);
        bindIp = wifiIp;
        if (wifiIp == null) {
            return 0;
        }
        int port = server.start(wifiIp);
        scheduleIdleStop();
        Log.i(TAG, "file server on " + wifiIp + ":" + port);
        return port;
    }

    public String getIp() {
        String ip = bindIp;
        return ip != null ? ip : "0.0.0.0";
    }

    public void stop() {
        handler.removeCallbacks(idleStop);
        server.stop();
    }

    public boolean isRunning() {
        return server.isRunning();
    }

    public int getPort() {
        return server.getPort();
    }

    // MARK: - Lifecycle

    /** One delayed task, rescheduled per request: no polling loop, no wake lock. */
    private void scheduleIdleStop() {
        handler.removeCallbacks(idleStop);
        if (server.isRunning()) {
            handler.postDelayed(idleStop, IDLE_STOP_MS);
        }
    }

    private final Runnable idleStop = new Runnable() {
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
    };

    // MARK: - Routes

    private void serveList(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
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

    private void serveStat(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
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

    /**
     * Capacity and device facts for the Mac's storage card: one call, plain JSON.
     * Everything here is a cheap read (no scans, no shell).
     */
    private void serveInfo(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!beginTransfer(res)) return;
        try {
            StatFs stat = new StatFs(Environment.getExternalStorageDirectory().getAbsolutePath());
            ActivityManager.MemoryInfo mem = new ActivityManager.MemoryInfo();
            ActivityManager am = (ActivityManager) context.getSystemService(Context.ACTIVITY_SERVICE);
            if (am != null) {
                am.getMemoryInfo(mem);
            }
            String json = "{"
                    + "\"model\":\"" + escape(Build.MODEL) + "\","
                    + "\"brand\":\"" + escape(Build.MANUFACTURER) + "\","
                    + "\"os\":\"" + escape(Build.VERSION.RELEASE) + "\","
                    + "\"sdk\":" + Build.VERSION.SDK_INT + ","
                    + "\"abi\":\"" + escape(Build.SUPPORTED_ABIS.length > 0 ? Build.SUPPORTED_ABIS[0] : "") + "\","
                    + "\"cores\":" + Runtime.getRuntime().availableProcessors() + ","
                    + "\"ram\":" + mem.totalMem + ","
                    + "\"ramFree\":" + mem.availMem + ","
                    + "\"total\":" + stat.getTotalBytes() + ","
                    + "\"free\":" + stat.getAvailableBytes()
                    + "}";
            res.send(200, "OK", "application/json", json.getBytes(StandardCharsets.UTF_8));
        } finally {
            endTransfer();
        }
    }

    private static String escape(String value) {
        if (value == null) return "";
        return value.replace("\\", "\\\\").replace("\"", "\\\"");
    }

    /**
     * `f|size|mtime|name|part` where `part` is how many bytes already sit in the
     * resumable `.<name>.part` file (0 when none), so the Mac can continue an
     * interrupted upload from byte N instead of byte 0.
     */
    private static String describe(File file) {
        String name = URLEncoder.encode(file.getName(), StandardCharsets.UTF_8);
        if (file.isDirectory()) {
            return "d|" + file.lastModified() + "|" + name + "\n";
        }
        return "f|" + file.length() + "|" + file.lastModified() + "|" + name
                + "|" + partSize(file) + "\n";
    }

    /** Bytes already staged beside this file for a resume; 0 when nothing waits. */
    static long partSize(File file) {
        File parent = file.getParentFile();
        if (parent == null) return 0;
        File part = new File(parent, "." + file.getName() + ".part");
        return part.isFile() ? part.length() : 0;
    }

    /** Start offset of a resume request, or 0 for a normal upload from byte 0. */
    private static long resumeOffset(TransferRoutes.Request req) {
        String range = req.headers.get("Range");
        if (range == null || !range.startsWith("bytes=")) return 0;
        String spec = range.substring("bytes=".length()).split(",")[0].trim();
        int dash = spec.indexOf('-');
        if (dash < 0) return 0;
        String from = spec.substring(0, dash).trim();
        if (from.isEmpty()) return 0;
        try {
            return Math.max(0, Long.parseLong(from));
        } catch (NumberFormatException ignored) {
            return 0;
        }
    }

    private void serveFile(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!beginTransfer(res)) return;
        try {
            File file = resolve(req.query("path"));
            if (file == null) {
                deny(res);
                return;
            }
            if (!file.isFile()) {
                res.send(404, "Not Found", "text/plain", "Not Found\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            long total = file.length();
            long start = 0;
            long end = total - 1;
            int status = 200;
            String range = req.headers.get("Range");
            if (range != null && range.startsWith("bytes=")) {
                String spec = range.substring("bytes=".length()).split(",")[0].trim();
                int dash = spec.indexOf('-');
                if (dash >= 0) {
                    String from = spec.substring(0, dash).trim();
                    String to = spec.substring(dash + 1).trim();
                    try {
                        start = from.isEmpty() ? Math.max(0, total - Long.parseLong(to)) : Long.parseLong(from);
                        end = to.isEmpty() || from.isEmpty() ? total - 1 : Math.min(Long.parseLong(to), total - 1);
                    } catch (NumberFormatException ignored) {
                        start = 0;
                        end = total - 1;
                    }
                    if (start > end || start >= total) {
                        res.send(416, "Range Not Satisfiable", "text/plain",
                                "Range Not Satisfiable\n".getBytes(StandardCharsets.UTF_8));
                        return;
                    }
                    status = 206;
                }
            }
            long length = end - start + 1;

            Map<String, String> headers = new LinkedHashMap<>();
            headers.put("Content-Type", mimeOf(file.getName()));
            headers.put("Accept-Ranges", "bytes");
            if (status == 206) {
                headers.put("Content-Range", "bytes " + start + "-" + end + "/" + total);
            }
            try (RandomAccessFile raf = new RandomAccessFile(file, "r")) {
                // FileChannel.transferTo lets the kernel move pages without a user copy.
                raf.seek(start);
                InputStream body = new ChannelStream(raf, length);
                res.sendStream(status, headers, length, body);
            }
        } finally {
            endTransfer();
        }
    }

    private void receiveFile(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!beginTransfer(res)) return;
        TransferListener progress = null;
        boolean stored = false;
        try {
            File target = resolve(req.query("path"));
            if (target == null) {
                deny(res);
                return;
            }
            // A zero-length PUT is how Finder creates an empty file; it must succeed.
            long expected = Math.max(0L, req.contentLength);
            File parent = target.getParentFile();
            if (parent == null || !parent.isDirectory()) {
                res.send(409, "Conflict", "text/plain", "Missing parent\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            // Write beside the target and rename, so a dropped Wi-Fi link never
            // leaves a half file under the real name.
            File temp = new File(parent, "." + target.getName() + ".part");
            String targetPath = req.query("path");
            if (incomingCancelled && !java.util.Objects.equals(targetPath, cancelledPath)) {
                // Another file: a fresh transfer, not the retried cancelled one.
                clearIncomingCancel();
            }
            // A `Range: bytes=N-` PUT continues the staged `.part` file when the
            // byte count still matches; anything else starts from zero.
            long resumeAt = resumeOffset(req);
            long staged = temp.isFile() ? temp.length() : 0;
            boolean resume = resumeAt > 0 && resumeAt == staged;
            if (!resume) resumeAt = 0;
            long total = resumeAt + expected;
            // The Mac marks app-to-app sends, so a Finder mount copy does not
            // raise a received banner for every file.
            boolean appShare = "1".equals(req.headers.get("X-AdbBle-Share"));
            // Tiny PUTs (Finder's empty files, WebDAV probes) are not a transfer
            // worth a progress bar; shares still report their result.
            progress = (appShare || total >= MIN_PROGRESS_BYTES) ? transferListener : null;
            if (progress != null) {
                progress.onUploadStart(target.getName(), total, appShare);
            }
            if (resumeAt > 0) {
                Log.i(TAG, "resuming " + targetPath + " at " + resumeAt + " bytes");
            }
            boolean complete = false;
            long written = resumeAt;
            long lastPost = 0;
            try (OutputStream out = new FileOutputStream(temp, resume)) {
                byte[] buf = new byte[64 * 1024];
                long remaining = expected;
                while (remaining > 0 && !incomingCancelled) {
                    int read = req.body.read(buf, 0, (int) Math.min(buf.length, remaining));
                    if (read == -1) break;
                    out.write(buf, 0, read);
                    remaining -= read;
                    written += read;
                    if (progress != null && total >= MIN_PROGRESS_BYTES) {
                        long now = SystemClock.uptimeMillis();
                        if (now - lastPost >= 250) {
                            lastPost = now;
                            progress.onUploadProgress(written, total);
                        }
                    }
                }
                complete = remaining == 0 && !incomingCancelled;
            }
            if (incomingCancelled) {
                //noinspection ResultOfMethodCallIgnored
                temp.delete();
                cancelledPath = targetPath;
                Log.i(TAG, "cancelled " + targetPath + " at " + written + "/" + total + " bytes");
                res.send(409, "Conflict", "text/plain", "Cancelled\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            if (!complete) {
                // Keep the staged `.part` bytes: the Mac's retry asks for
                // `/fs/stat`, sees `partSize`, and continues from there.
                Log.i(TAG, "short body " + targetPath + " at " + written + "/" + total + " bytes · kept for resume");
                res.send(400, "Bad Request", "text/plain", "Short body\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            if (target.isDirectory()) {
                //noinspection ResultOfMethodCallIgnored
                temp.delete();
                res.send(409, "Conflict", "text/plain", "Is a directory\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            // Same-directory rename(2) replaces atomically without deleting
            // the existing file first, so a failed rename keeps the old copy.
            if (!temp.renameTo(target)) {
                //noinspection ResultOfMethodCallIgnored
                temp.delete();
                res.send(500, "Server Error", "text/plain", "Cannot store\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            stored = true;
            scan(target);
            res.send(201, "Created", "text/plain", new byte[0]);
            Log.i(TAG, "stored " + req.query("path") + " (" + req.contentLength + " bytes)");
        } finally {
            if (progress != null) {
                progress.onUploadEnd(stored, req.query("path"));
            }
            endTransfer();
        }
    }

    private void deletePath(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!beginTransfer(res)) return;
        try {
            File file = resolve(req.query("path"));
            if (file == null) {
                deny(res);
                return;
            }
            if (!file.exists()) {
                res.send(404, "Not Found", "text/plain", "Not Found\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            if (file.isDirectory()) {
                String[] children = file.list();
                if (children != null && children.length > 0) {
                    res.send(409, "Conflict", "text/plain", "Directory not empty\n".getBytes(StandardCharsets.UTF_8));
                    return;
                }
            }
            boolean wasFile = file.isFile();
            if (!file.delete()) {
                res.send(403, "Forbidden", "text/plain", "Cannot delete\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            if (wasFile) scanPath(file);
            res.send(204, "No Content", "text/plain", new byte[0]);
        } finally {
            endTransfer();
        }
    }

    private void makeDirectory(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!beginTransfer(res)) return;
        // Every send and every Retry starts with mkdir; a cancelled file is free again.
        clearIncomingCancel();
        try {
            File dir = resolve(req.query("path"));
            if (dir == null) {
                deny(res);
                return;
            }
            if (dir.isDirectory()) {
                res.send(405, "Method Not Allowed", "text/plain", "Exists\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            File parent = dir.getParentFile();
            if (parent == null || !parent.isDirectory() || !dir.mkdir()) {
                res.send(409, "Conflict", "text/plain", "Cannot create\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            res.send(201, "Created", "text/plain", new byte[0]);
        } finally {
            endTransfer();
        }
    }

    private void movePath(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!beginTransfer(res)) return;
        try {
            File from = resolve(req.query("from"));
            File to = resolve(req.query("to"));
            if (from == null || to == null) {
                deny(res);
                return;
            }
            if (!from.exists()) {
                res.send(404, "Not Found", "text/plain", "Not Found\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            if (to.exists() && to.isDirectory()) {
                res.send(409, "Conflict", "text/plain", "Target is a directory\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            if (to.exists()) {
                //noinspection ResultOfMethodCallIgnored
                to.delete();
            }
            if (!from.renameTo(to)) {
                res.send(409, "Conflict", "text/plain", "Cannot move\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            scan(to);
            res.send(201, "Created", "text/plain", new byte[0]);
        } finally {
            endTransfer();
        }
    }

    // MARK: - Helpers

    /** False (and a 403) when the user has not granted All files access. */
    private boolean beginTransfer(TransferRoutes.Response res) throws Exception {
        if (!Environment.isExternalStorageManager()) {
            res.send(403, "Forbidden", "text/plain", PERMISSION_DENIED.getBytes(StandardCharsets.UTF_8));
            return false;
        }
        activeTransfers.incrementAndGet();
        scheduleIdleStop();
        return true;
    }

    private void endTransfer() {
        activeTransfers.updateAndGet(v -> Math.max(0, v - 1));
        scheduleIdleStop();
    }

    /** Share routes live in another file but share this idle window. */
    void beginShareTransfer() {
        activeTransfers.incrementAndGet();
        scheduleIdleStop();
    }

    void endShareTransfer() {
        endTransfer();
    }

    private void deny(TransferRoutes.Response res) throws Exception {
        res.send(403, "Forbidden", "text/plain", "Path outside storage\n".getBytes(StandardCharsets.UTF_8));
    }

    /**
     * Maps a client path onto `/sdcard`, rejecting anything that escapes it
     * (`..`, symlinks, absolute paths).
     */
    private File resolve(String rawPath) {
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

    /** Makes a new file show up in Gallery/MediaStore right away. */
    private void scan(File file) {
        if (file == null || !file.isFile()) return;
        scanPath(file);
    }

    /** Notifies MediaStore of an add, move, or delete at {@code file}. */
    private void scanPath(File file) {
        if (file == null) return;
        try {
            MediaScannerConnection.scanFile(context, new String[]{file.getAbsolutePath()}, null, null);
        } catch (Throwable t) {
            Log.w(TAG, "media scan failed: " + t.getMessage());
        }
    }

    private static String mimeOf(String name) {
        String lower = name.toLowerCase();
        if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
        if (lower.endsWith(".png")) return "image/png";
        if (lower.endsWith(".webp")) return "image/webp";
        if (lower.endsWith(".mp4")) return "video/mp4";
        if (lower.endsWith(".mp3")) return "audio/mpeg";
        if (lower.endsWith(".txt")) return "text/plain";
        return "application/octet-stream";
    }

    /** Reads a byte window straight from the file channel with a fixed buffer. */
    private static final class ChannelStream extends InputStream {
        private final RandomAccessFile file;
        private long remaining;

        ChannelStream(RandomAccessFile file, long length) {
            this.file = file;
            this.remaining = length;
        }

        @Override
        public int read() throws IOException {
            if (remaining <= 0) return -1;
            int b = file.read();
            if (b >= 0) remaining--;
            return b;
        }

        @Override
        public int read(byte[] buffer, int offset, int length) throws IOException {
            if (remaining <= 0) return -1;
            int read = file.read(buffer, offset, (int) Math.min(length, remaining));
            if (read > 0) remaining -= read;
            return read;
        }
    }
}
