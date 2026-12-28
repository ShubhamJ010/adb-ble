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
abstract class FsServerUploads extends FsServerReads {
    void receiveFile(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!beginTransfer(res)) return;
        TransferListener progress = null;
        boolean stored = false;
        try {
            File target = resolve(req.query("path"));
            if (target == null) {
                deny(res);
                return;
            }
            UploadPlan plan = planUpload(req, target, res);
            if (plan == null) return;
            // Tiny PUTs (Finder's empty files, WebDAV probes) are not a transfer
            // worth a progress bar; shares still report their result.
            progress = (plan.appShare || plan.total >= MIN_PROGRESS_BYTES) ? transferListener : null;
            if (progress != null) {
                progress.onUploadStart(target.getName(), plan.total, plan.appShare);
            }
            if (plan.resumeAt > 0) {
                Log.i(TAG, "resuming " + plan.targetPath + " at " + plan.resumeAt + " bytes");
            }
            PutResult result = putBody(req, plan, progress);
            if (!finalizeUpload(plan, target, result, res)) return;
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
    private static final class UploadPlan {
        File temp;
        String targetPath;
        long expected;
        long resumeAt;
        long total;
        boolean resume;
        boolean appShare;
    }
    private static final class PutResult {
        long written;
        boolean complete;
        boolean cancelled;
    }
    private UploadPlan planUpload(TransferRoutes.Request req, File target, TransferRoutes.Response res)
            throws Exception {
        // A zero-length PUT is how Finder creates an empty file; it must succeed.
        long expected = Math.max(0L, req.contentLength);
        File parent = target.getParentFile();
        if (parent == null || !parent.isDirectory()) {
            res.send(409, "Conflict", "text/plain", "Missing parent\n".getBytes(StandardCharsets.UTF_8));
            return null;
        }
        UploadPlan plan = new UploadPlan();
        plan.expected = expected;
        // Write beside the target and rename, so a dropped Wi-Fi link never
        // leaves a half file under the real name.
        plan.temp = new File(parent, "." + target.getName() + ".part");
        plan.targetPath = req.query("path");
        if (incomingCancelled && !java.util.Objects.equals(plan.targetPath, cancelledPath)) {
            // Another file: a fresh transfer, not the retried cancelled one.
            clearIncomingCancel();
        }
        // A `Range: bytes=N-` PUT continues the staged `.part` file when the
        // byte count still matches; anything else starts from zero.
        long resumeAt = resumeOffset(req);
        long staged = plan.temp.isFile() ? plan.temp.length() : 0;
        plan.resume = resumeAt > 0 && resumeAt == staged;
        if (!plan.resume) resumeAt = 0;
        plan.resumeAt = resumeAt;
        plan.total = resumeAt + expected;
        // The Mac marks app-to-app sends, so a Finder mount copy does not
        // raise a received banner for every file.
        plan.appShare = "1".equals(req.headers.get("X-AdbBle-Share"));
        return plan;
    }
    private PutResult putBody(TransferRoutes.Request req, UploadPlan plan,
                              TransferListener progress) throws Exception {
        PutResult result = new PutResult();
        result.written = plan.resumeAt;
        long lastPost = 0;
        try (OutputStream out = new FileOutputStream(plan.temp, plan.resume)) {
            byte[] buf = new byte[64 * 1024];
            long remaining = plan.expected;
            while (remaining > 0 && !incomingCancelled) {
                int read = req.body.read(buf, 0, (int) Math.min(buf.length, remaining));
                if (read == -1) break;
                out.write(buf, 0, read);
                remaining -= read;
                result.written += read;
                lastPost = reportUploadProgress(progress, plan.total, result.written, lastPost);
            }
            result.complete = remaining == 0 && !incomingCancelled;
        }
        result.cancelled = incomingCancelled;
        return result;
    }
    private static long reportUploadProgress(TransferListener progress, long total,
                                             long written, long lastPost) {
        if (progress == null || total < MIN_PROGRESS_BYTES) return lastPost;
        long now = SystemClock.uptimeMillis();
        if (now - lastPost < 250) return lastPost;
        progress.onUploadProgress(written, total);
        return now;
    }
    private boolean finalizeUpload(UploadPlan plan, File target, PutResult result,
                                   TransferRoutes.Response res) throws Exception {
        if (result.cancelled) {
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(plan.temp);
            cancelledPath = plan.targetPath;
            Log.i(TAG, "cancelled " + plan.targetPath + " at " + result.written + "/" + plan.total + " bytes");
            res.send(409, "Conflict", "text/plain", "Cancelled\n".getBytes(StandardCharsets.UTF_8));
            return false;
        }
        if (!result.complete) {
            // Keep the staged `.part` bytes: the Mac's retry asks for
            // `/fs/stat`, sees `partSize`, and continues from there.
            Log.i(TAG, "short body " + plan.targetPath + " at " + result.written + "/" + plan.total + " bytes · kept for resume");
            res.send(400, "Bad Request", "text/plain", "Short body\n".getBytes(StandardCharsets.UTF_8));
            return false;
        }
        if (target.isDirectory()) {
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(plan.temp);
            res.send(409, "Conflict", "text/plain", "Is a directory\n".getBytes(StandardCharsets.UTF_8));
            return false;
        }
        // Same-directory rename(2) replaces atomically without deleting
        // the existing file first, so a failed rename keeps the old copy.
        if (!plan.temp.renameTo(target)) {
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(plan.temp);
            res.send(500, "Server Error", "text/plain", "Cannot store\n".getBytes(StandardCharsets.UTF_8));
            return false;
        }
        return true;
    }
    static String mimeOf(String name) {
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
    static final class ChannelStream extends InputStream {
        final RandomAccessFile file;
        long remaining;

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

        @Override
        public void close() throws IOException {
            file.close();
        }
    }
    public String getIp() {
        String ip = bindIp;
        return ip != null ? ip : "0.0.0.0";
    }
    public int getPort() {
        return server.getPort();
    }
}
