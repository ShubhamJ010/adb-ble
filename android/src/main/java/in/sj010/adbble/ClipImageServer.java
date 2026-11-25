package in.sj010.adbble;

import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import android.os.Build;
import android.util.Log;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.Comparator;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Lightweight local HTTP server using pure java.net.ServerSocket.
 * 100% self-contained with zero Android framework/JDK dependency issues.
 * Streams multi-megabyte images over raw TCP in milliseconds.
 */
public class ClipImageServer {
    private static final String TAG = "ClipImageServer";
    public static final int MAX_IMAGE_BYTES = 12 * 1024 * 1024;

    public interface OnImageReceivedListener {
        void onImageReceived(File imageFile, String mimeType, String sha256);
    }

    private final Context context;
    private ServerSocket serverSocket;
    private int port = 0;
    private volatile boolean isRunning = false;
    private ExecutorService threadPool;

    private File latestImageFile;
    private String latestImageMime = "image/png";
    private String latestImageSha256 = "";
    private OnImageReceivedListener onImageReceivedListener;

    public ClipImageServer(Context context) {
        this.context = context;
    }

    public void setOnImageReceivedListener(OnImageReceivedListener listener) {
        this.onImageReceivedListener = listener;
    }

    public synchronized int start() {
        if (isRunning && serverSocket != null) return port;
        try {
            // Bind to ephemeral port on 0.0.0.0
            serverSocket = new ServerSocket(0);
            port = serverSocket.getLocalPort();
            isRunning = true;
            threadPool = Executors.newFixedThreadPool(3);

            threadPool.execute(this::acceptLoop);

            Log.i(TAG, "ClipImageServer listening on port " + port);
            return port;
        } catch (Throwable t) {
            Log.e(TAG, "Failed starting ClipImageServer", t);
            return 0;
        }
    }

    private void acceptLoop() {
        while (isRunning && serverSocket != null && !serverSocket.isClosed()) {
            try {
                Socket client = serverSocket.accept();
                threadPool.execute(() -> handleClient(client));
            } catch (Exception e) {
                if (!isRunning) break;
                Log.w(TAG, "Error accepting client: " + e.getMessage());
            }
        }
    }

    private void handleClient(Socket socket) {
        try (socket;
             BufferedInputStream in = new BufferedInputStream(socket.getInputStream());
             BufferedOutputStream out = new BufferedOutputStream(socket.getOutputStream())) {

            // Read HTTP request header line by line
            String requestLine = readLine(in);
            if (requestLine == null || requestLine.isEmpty()) return;

            String[] parts = requestLine.split(" ");
            if (parts.length < 2) return;
            String method = parts[0];
            String path = parts[1];

            int contentLength = 0;
            String contentType = "image/png";

            String headerLine;
            while ((headerLine = readLine(in)) != null && !headerLine.isEmpty()) {
                int colon = headerLine.indexOf(':');
                if (colon > 0) {
                    String name = headerLine.substring(0, colon).trim();
                    String val = headerLine.substring(colon + 1).trim();
                    if ("Content-Length".equalsIgnoreCase(name)) {
                        try { contentLength = Integer.parseInt(val); } catch (Exception ignored) {}
                    } else if ("Content-Type".equalsIgnoreCase(name)) {
                        contentType = val;
                    }
                }
            }

            if ("GET".equalsIgnoreCase(method)) {
                if (path.startsWith("/clip/image")) {
                    handleGetImage(out);
                } else if (path.startsWith("/clip/meta")) {
                    handleGetMeta(out);
                } else if (path.startsWith("/app/icons")) {
                    handleGetIconsBatch(out, path);
                } else if (path.startsWith("/app/icon")) {
                    handleGetAppIcon(out, path);
                } else if (path.startsWith("/app/notif-image")) {
                    handleGetCachedAsset(out, path, "notif_images", "key", ".png", "image/png");
                } else if (path.startsWith("/app/contact-photo")) {
                    handleGetCachedAsset(out, path, "contact_photos", "hash", ".png", "image/png");
                } else if (path.startsWith("/app/album-art")) {
                    handleGetCachedAsset(out, path, "album_art", "hash", ".jpg", "image/jpeg");
                } else {
                    sendHttp(out, 404, "Not Found", "text/plain", "Not Found\n".getBytes(StandardCharsets.UTF_8));
                }
            } else if ("POST".equalsIgnoreCase(method)) {
                if (path.startsWith("/clip/image")) {
                    handlePostImage(in, out, contentLength, contentType);
                } else {
                    sendHttp(out, 404, "Not Found", "text/plain", "Not Found\n".getBytes(StandardCharsets.UTF_8));
                }
            } else {
                sendHttp(out, 405, "Method Not Allowed", "text/plain", "Method Not Allowed\n".getBytes(StandardCharsets.UTF_8));
            }

        } catch (Exception e) {
            Log.w(TAG, "Error handling HTTP request: " + e.getMessage());
        }
    }

    private void handleGetImage(BufferedOutputStream out) throws Exception {
        final File file;
        final String mime;
        final String sha;
        synchronized (this) {
            file = latestImageFile;
            mime = latestImageMime;
            sha = latestImageSha256;
        }
        if (file == null || !file.exists()) {
            sendHttp(out, 404, "Not Found", "text/plain", "No image available\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        long len = file.length();
        String headers = "HTTP/1.1 200 OK\r\n" +
                "Content-Type: " + mime + "\r\n" +
                "Content-Length: " + len + "\r\n" +
                "X-SHA256: " + sha + "\r\n" +
                "Connection: close\r\n\r\n";
        out.write(headers.getBytes(StandardCharsets.UTF_8));

        try (InputStream is = new FileInputStream(file)) {
            byte[] buf = new byte[16384];
            int r;
            while ((r = is.read(buf)) != -1) {
                out.write(buf, 0, r);
            }
        }
        out.flush();
        Log.i(TAG, "Streamed image (" + len + " bytes) to client");
    }

    private synchronized void handleGetMeta(BufferedOutputStream out) throws Exception {
        String json = "{\"sha256\":\"" + latestImageSha256 + "\",\"mime\":\"" + latestImageMime + "\"}";
        byte[] bytes = json.getBytes(StandardCharsets.UTF_8);
        sendHttp(out, 200, "OK", "application/json", bytes);
    }

    private void handleGetAppIcon(BufferedOutputStream out, String path) throws Exception {
        String pkg = parseQueryParam(path, "pkg");
        if (pkg == null || pkg.isEmpty()) {
            sendHttp(out, 400, "Bad Request", "text/plain", "Missing pkg\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        AppIconData icon = extractAppIcon(context, pkg);
        if (icon == null) {
            sendHttp(out, 404, "Not Found", "text/plain", "App not found\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        String headers = "HTTP/1.1 200 OK\r\n" +
                "Content-Type: image/png\r\n" +
                "Content-Length: " + icon.png.length + "\r\n" +
                "X-App-Label: " + icon.label.replace("\r", "").replace("\n", "") + "\r\n" +
                "X-Icon-Version: " + icon.versionCode + "\r\n" +
                "Connection: close\r\n\r\n";
        out.write(headers.getBytes(StandardCharsets.UTF_8));
        out.write(icon.png);
        out.flush();
    }

    private void handleGetIconsBatch(BufferedOutputStream out, String path) throws Exception {
        String pkgsParam = parseQueryParam(path, "pkgs");
        if (pkgsParam == null || pkgsParam.isEmpty()) {
            sendHttp(out, 400, "Bad Request", "text/plain", "Missing pkgs\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        String[] pkgs = pkgsParam.split(",");
        byte[] bundle = buildIconSpriteBundle(context, pkgs);
        sendHttp(out, 200, "OK", "application/octet-stream", bundle);
    }

    private void handleGetCachedAsset(BufferedOutputStream out, String path, String subDir, String param, String ext, String mimeType) throws Exception {
        String key = parseQueryParam(path, param);
        if (key == null || key.isEmpty() || key.contains("..") || key.contains("/")) {
            sendHttp(out, 400, "Bad Request", "text/plain", "Invalid key\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        File file = new File(new File(context.getCacheDir(), subDir), key + ext);
        if (!file.exists()) {
            sendHttp(out, 404, "Not Found", "text/plain", "Not found\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        byte[] data = readFileBytes(file);
        sendHttp(out, 200, "OK", mimeType, data);
    }

    public static final class AppIconData {
        public final byte[] png;
        public final String label;
        public final long versionCode;

        AppIconData(byte[] png, String label, long versionCode) {
            this.png = png;
            this.label = label;
            this.versionCode = versionCode;
        }
    }

    /** Renders an Android app icon (adaptive or legacy) into a 128x128 PNG. */
    public static AppIconData extractAppIcon(Context context, String pkg) {
        try {
            PackageManager pm = context.getPackageManager();
            PackageInfo pi = pm.getPackageInfo(pkg, 0);
            long ver = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P ? pi.getLongVersionCode() : pi.versionCode;
            String label = pkg;
            ApplicationInfo ai = pi.applicationInfo;
            if (ai != null) {
                CharSequence cs = pm.getApplicationLabel(ai);
                if (cs != null && cs.length() > 0) label = cs.toString();
            }
            Drawable d = pm.getApplicationIcon(pkg);
            Bitmap bmp = Bitmap.createBitmap(128, 128, Bitmap.Config.ARGB_8888);
            Canvas canvas = new Canvas(bmp);
            d.setBounds(0, 0, 128, 128);
            d.draw(canvas);
            ByteArrayOutputStream baos = new ByteArrayOutputStream();
            bmp.compress(Bitmap.CompressFormat.PNG, 90, baos);
            return new AppIconData(baos.toByteArray(), label, ver);
        } catch (Throwable t) {
            return null;
        }
    }

    /**
     * Packs multiple app icons into one sprite bundle:
     * [magic:"ICNB" 4B][count:2B BE] ([pkgLen:1B][pkg UTF-8][ver:4B BE][pngLen:4B BE][png])*
     */
    public static byte[] buildIconSpriteBundle(Context context, String[] pkgs) {
        try {
            ByteArrayOutputStream entries = new ByteArrayOutputStream();
            int count = 0;
            for (String raw : pkgs) {
                String pkg = raw == null ? "" : raw.trim();
                if (pkg.isEmpty()) continue;
                AppIconData icon = extractAppIcon(context, pkg);
                if (icon == null) continue;
                byte[] pkgBytes = pkg.getBytes(StandardCharsets.UTF_8);
                if (pkgBytes.length > 255) continue;
                entries.write(pkgBytes.length & 0xFF);
                entries.write(pkgBytes);
                int v = (int) icon.versionCode;
                entries.write((v >>> 24) & 0xFF);
                entries.write((v >>> 16) & 0xFF);
                entries.write((v >>> 8) & 0xFF);
                entries.write(v & 0xFF);
                int len = icon.png.length;
                entries.write((len >>> 24) & 0xFF);
                entries.write((len >>> 16) & 0xFF);
                entries.write((len >>> 8) & 0xFF);
                entries.write(len & 0xFF);
                entries.write(icon.png);
                count++;
                if (count >= 10) break;
            }
            ByteArrayOutputStream out = new ByteArrayOutputStream(6 + entries.size());
            out.write('I'); out.write('C'); out.write('N'); out.write('B');
            out.write((count >>> 8) & 0xFF);
            out.write(count & 0xFF);
            entries.writeTo(out);
            return out.toByteArray();
        } catch (Throwable t) {
            return new byte[]{'I', 'C', 'N', 'B', 0, 0};
        }
    }

    public static byte[] readFileBytes(File f) throws Exception {
        byte[] buf = new byte[(int) f.length()];
        try (FileInputStream fis = new FileInputStream(f)) {
            int off = 0;
            while (off < buf.length) {
                int r = fis.read(buf, off, buf.length - off);
                if (r <= 0) break;
                off += r;
            }
        }
        return buf;
    }

    private static String parseQueryParam(String path, String name) {
        int q = path.indexOf('?');
        if (q < 0) return null;
        String query = path.substring(q + 1);
        for (String pair : query.split("&")) {
            int eq = pair.indexOf('=');
            if (eq <= 0) continue;
            String k = pair.substring(0, eq);
            if (name.equals(k)) {
                try {
                    return URLDecoder.decode(pair.substring(eq + 1), StandardCharsets.UTF_8.name());
                } catch (Exception e) {
                    return pair.substring(eq + 1);
                }
            }
        }
        return null;
    }

    private void handlePostImage(BufferedInputStream in, BufferedOutputStream out, int length, String mime) throws Exception {
        if (length <= 0) {
            sendHttp(out, 400, "Bad Request", "text/plain", "Empty payload\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        if (length > MAX_IMAGE_BYTES) {
            sendHttp(out, 413, "Payload Too Large", "text/plain", "Image exceeds 12 MB limit\n".getBytes(StandardCharsets.UTF_8));
            return;
        }

        File outFile = newClipImageFile(context, "mac_clip_", mime);
        String sha256Hex = streamBoundedToFileWithSha256(in, outFile, length, MAX_IMAGE_BYTES);
        if (sha256Hex == null || outFile.length() == 0) {
            //noinspection ResultOfMethodCallIgnored
            outFile.delete();
            sendHttp(out, 400, "Bad Request", "text/plain", "Failed receiving image\n".getBytes(StandardCharsets.UTF_8));
            return;
        }

        long receivedLen = outFile.length();
        synchronized (this) {
            this.latestImageFile = outFile;
            this.latestImageMime = mime;
            this.latestImageSha256 = sha256Hex;
        }
        pruneCacheDir(outFile.getParentFile(), outFile);

        String headers = "HTTP/1.1 200 OK\r\n" +
                "Content-Length: 0\r\n" +
                "X-SHA256: " + sha256Hex + "\r\n" +
                "Connection: close\r\n\r\n";
        out.write(headers.getBytes(StandardCharsets.UTF_8));
        out.flush();

        Log.i(TAG, "Received image from Mac (" + receivedLen + " bytes, sha=" +
                sha256Hex.substring(0, Math.min(8, sha256Hex.length())) + ")");
        if (onImageReceivedListener != null) {
            onImageReceivedListener.onImageReceived(outFile, mime, sha256Hex);
        }
    }

    public static File newClipImageFile(Context context, String prefix, String mimeType) {
        File dir = new File(context.getCacheDir(), "clip_images");
        if (!dir.exists()) dir.mkdirs();
        String safeMime = mimeType != null ? mimeType.toLowerCase() : "image/png";
        String ext = (safeMime.contains("jpeg") || safeMime.contains("jpg")) ? ".jpg"
                : (safeMime.contains("webp") ? ".webp" : ".png");
        return new File(dir, prefix + System.currentTimeMillis() + ext);
    }

    /**
     * Streams up to maxBytes from input directly to destFile while hashing SHA-256.
     * Expected length <= 0 reads until EOF (up to maxBytes).
     */
    public static String streamBoundedToFileWithSha256(InputStream in, File destFile, int expectedLength, int maxBytes) {
        if (in == null || destFile == null) return null;
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] buf = new byte[16384];
            int total = 0;
            try (FileOutputStream fos = new FileOutputStream(destFile)) {
                while (true) {
                    int toRead = buf.length;
                    if (expectedLength > 0) {
                        int remaining = expectedLength - total;
                        if (remaining <= 0) break;
                        toRead = Math.min(toRead, remaining);
                    }
                    int r = in.read(buf, 0, toRead);
                    if (r == -1) break;
                    total += r;
                    if (total > maxBytes) {
                        Log.w(TAG, "Image stream exceeded " + maxBytes + " bytes limit, aborting");
                        //noinspection ResultOfMethodCallIgnored
                        destFile.delete();
                        return null;
                    }
                    md.update(buf, 0, r);
                    fos.write(buf, 0, r);
                }
            }
            if (total == 0) {
                //noinspection ResultOfMethodCallIgnored
                destFile.delete();
                return null;
            }
            return bytesToHex(md.digest());
        } catch (Throwable t) {
            Log.w(TAG, "Error streaming image to file", t);
            //noinspection ResultOfMethodCallIgnored
            destFile.delete();
            return null;
        }
    }

    private static void sendHttp(BufferedOutputStream out, int status, String msg, String mime, byte[] body) throws Exception {
        String headers = "HTTP/1.1 " + status + " " + msg + "\r\n" +
                "Content-Type: " + mime + "\r\n" +
                "Content-Length: " + (body != null ? body.length : 0) + "\r\n" +
                "Connection: close\r\n\r\n";
        out.write(headers.getBytes(StandardCharsets.UTF_8));
        if (body != null && body.length > 0) {
            out.write(body);
        }
        out.flush();
    }

    private static String readLine(BufferedInputStream in) throws Exception {
        ByteArrayOutputStream lineBuf = new ByteArrayOutputStream();
        int c;
        while ((c = in.read()) != -1) {
            if (c == '\r') continue;
            if (c == '\n') break;
            lineBuf.write(c);
        }
        if (lineBuf.size() == 0 && c == -1) return null;
        return lineBuf.toString(StandardCharsets.UTF_8.name());
    }

    public synchronized void stop() {
        isRunning = false;
        if (serverSocket != null) {
            try {
                serverSocket.close();
            } catch (Exception ignored) {}
            serverSocket = null;
        }
        if (threadPool != null) {
            threadPool.shutdownNow();
            threadPool = null;
        }
        port = 0;
        Log.i(TAG, "ClipImageServer stopped");
    }

    public synchronized int getPort() {
        return port;
    }

    public synchronized boolean isRunning() {
        return isRunning && serverSocket != null && !serverSocket.isClosed();
    }

    public synchronized void setLatestImageFile(File file, String mimeType, String sha256) {
        if (file == null || !file.exists()) return;
        this.latestImageFile = file;
        this.latestImageMime = mimeType;
        this.latestImageSha256 = sha256;
        pruneCacheDir(file.getParentFile(), file);
        Log.i(TAG, "Latest phone image updated: " + file.getName() + " (" + file.length() + " bytes, sha=" +
                (sha256.length() > 8 ? sha256.substring(0, 8) : sha256) + ")");
    }

    private static void pruneCacheDir(File dir, File keep) {
        try {
            File[] files = dir.listFiles();
            if (files == null || files.length <= 6) return;
            Arrays.sort(files, Comparator.comparingLong(File::lastModified).reversed());
            for (int i = 6; i < files.length; i++) {
                File f = files[i];
                if (keep == null || !f.getAbsolutePath().equals(keep.getAbsolutePath())) {
                    //noinspection ResultOfMethodCallIgnored
                    f.delete();
                }
            }
        } catch (Throwable ignored) {}
    }

    public synchronized File getLatestImageFile() {
        return latestImageFile;
    }

    public synchronized String getLatestImageSha256() {
        return latestImageSha256;
    }

    public static byte[] computeSha256(byte[] data) {
        try {
            return MessageDigest.getInstance("SHA-256").digest(data);
        } catch (Exception e) {
            return new byte[32];
        }
    }

    public static String bytesToHex(byte[] bytes) {
        StringBuilder sb = new StringBuilder();
        for (byte b : bytes) {
            sb.append(String.format("%02x", b));
        }
        return sb.toString();
    }

    public static byte[] hexToBytes(String hex) {
        if (hex == null || hex.length() < 2) return new byte[0];
        int len = hex.length();
        byte[] data = new byte[len / 2];
        for (int i = 0; i < len; i += 2) {
            data[i / 2] = (byte) ((Character.digit(hex.charAt(i), 16) << 4)
                    + Character.digit(hex.charAt(i + 1), 16));
        }
        return data;
    }
}
