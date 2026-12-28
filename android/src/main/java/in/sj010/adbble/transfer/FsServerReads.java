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
abstract class FsServerReads extends FsServerLifecycle {
    void deletePath(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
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
    static String escape(String value) {
        if (value == null) return "";
        return value.replace("\\", "\\\\").replace("\"", "\\\"");
    }
    /**
     * Capacity and device facts for the Mac's storage card: one call, plain JSON.
     * Everything here is a cheap read (no scans, no shell).
     */
    void serveInfo(TransferRoutes.Response res) throws Exception {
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
    /** Makes a new file show up in Gallery/MediaStore right away. */
    void scan(File file) {
        if (file == null || !file.isFile()) return;
        scanPath(file);
    }
    void movePath(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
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
                FileOps.delete(to);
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
    void makeDirectory(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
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
    /** Start offset of a resume request, or 0 for a normal upload from byte 0. */
    static long resumeOffset(TransferRoutes.Request req) {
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
}
