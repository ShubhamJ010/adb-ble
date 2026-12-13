package in.sj010.adbble.transfer;

import android.content.Context;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.Comparator;

/**
 * Clipboard-image transfer over the shared {@link TransferRoutes} table.
 *
 * The `/clip/image` endpoints live here; the `/app/*` asset endpoints are served
 * from {@link AssetStore}, so the LAN HTTP server and the BLE L2CAP fallback
 * expose exactly the same paths.
 */
public class ClipImageServer {
    private static final String TAG = "ClipImageServer";
    public static final int MAX_IMAGE_BYTES = 12 * 1024 * 1024;

    public interface OnImageReceivedListener {
        void onImageReceived(File imageFile, String mimeType, String sha256);
    }

    private static final char[] HEX = "0123456789abcdef".toCharArray();

    private final Context context;
    private final MiniHttpServer server;
    private final Object imageLock = new Object();

    /** Wi-Fi address the listener is bound to; null when only loopback is bound. */
    private volatile String bindWifiIp;
    private File latestImageFile;
    private String latestImageMime = "image/png";
    private OnImageReceivedListener onImageReceivedListener;

    /**
     * @param routes shared table, so icons/images are served once for the LAN
     *               HTTP transport and the BLE L2CAP fallback.
     */
    public ClipImageServer(Context context, TransferRoutes routes) {
        this.context = context.getApplicationContext();
        this.server = new MiniHttpServer(TAG, 2, routes);
        server.requireToken(HttpAuth.token(this.context));
        registerRoutes(routes);
    }

    private void registerRoutes(TransferRoutes routes) {
        routes.route("GET", "/clip/image", (req, res) -> serveImage(res));
        routes.route("POST", "/clip/image", this::receiveImage);
    }

    public void setOnImageReceivedListener(OnImageReceivedListener listener) {
        this.onImageReceivedListener = listener;
    }

    /** Binds the Wi-Fi address for LAN transfers (L2CAP CoC handles offline fallback). */
    public int start() {
        String wifiIp = LanAddress.wifiIpv4(context);
        bindWifiIp = wifiIp;
        if (wifiIp == null) {
            return 0;
        }
        return server.start(wifiIp);
    }

    /** False when the phone moved to another Wi-Fi address after the last bind. */
    public boolean isBoundToCurrentWifi() {
        return java.util.Objects.equals(bindWifiIp, LanAddress.wifiIpv4(context));
    }

    public void stop() {
        server.stop();
        Log.i(TAG, "ClipImageServer stopped");
    }

    public int getPort() {
        return server.getPort();
    }

    public boolean isRunning() {
        return server.isRunning();
    }

    private void serveImage(TransferRoutes.Response res) throws Exception {
        final File file;
        final String mime;
        synchronized (imageLock) {
            file = latestImageFile;
            mime = latestImageMime;
        }
        if (file == null || !file.exists()) {
            res.send(404, "Not Found", "text/plain",
                    "No image available\n".getBytes(java.nio.charset.StandardCharsets.UTF_8));
            return;
        }
        long len = file.length();
        try (InputStream is = new FileInputStream(file)) {
            res.sendStream(mime, len, is);
        }
        Log.i(TAG, "Streamed image (" + len + " bytes) to client");
    }

    private void receiveImage(TransferRoutes.Request req, TransferRoutes.Response res)
            throws Exception {
        String mime = req.headers.getOrDefault("Content-Type", "image/png");
        if (req.contentLength <= 0) {
            res.send(400, "Bad Request", "text/plain",
                    "Empty payload\n".getBytes(java.nio.charset.StandardCharsets.UTF_8));
            return;
        }
        if (req.contentLength > MAX_IMAGE_BYTES) {
            res.send(413, "Payload Too Large", "text/plain",
                    "Image exceeds 12 MB limit\n".getBytes(java.nio.charset.StandardCharsets.UTF_8));
            return;
        }

        File outFile = newClipImageFile(context, "mac_clip_", mime);
        String sha256Hex = streamBoundedToFileWithSha256(req.body, outFile, MAX_IMAGE_BYTES);
        if (sha256Hex == null) {
            //noinspection ResultOfMethodCallIgnored
            outFile.delete();
            res.send(400, "Bad Request", "text/plain",
                    "Failed receiving image\n".getBytes(java.nio.charset.StandardCharsets.UTF_8));
            return;
        }

        acceptUploadedImage(outFile, mime, sha256Hex);

        // Both transports answer with the SHA-256 hex in the body, so callers
        // need one response parser.
        res.send(200, "OK", "text/plain",
                sha256Hex.getBytes(java.nio.charset.StandardCharsets.UTF_8));

        Log.i(TAG, "Received image from Mac (" + outFile.length() + " bytes, sha="
                + sha256Hex.substring(0, Math.min(8, sha256Hex.length())) + ")");
    }

    /** Records an uploaded image from HTTP or L2CAP and notifies the clipboard listener. */
    private void acceptUploadedImage(File outFile, String mime, String sha256Hex) {
        synchronized (imageLock) {
            this.latestImageFile = outFile;
            this.latestImageMime = mime;
        }
        pruneCacheDir(outFile.getParentFile(), outFile);
        if (onImageReceivedListener != null) {
            onImageReceivedListener.onImageReceived(outFile, mime, sha256Hex);
        }
    }

    public static File newClipImageFile(Context context, String prefix, String mimeType) {
        File dir = new File(context.getCacheDir(), "clip_images");
        if (!dir.exists()) dir.mkdirs();
        return new File(dir, prefix + System.currentTimeMillis() + extensionFor(mimeType));
    }

    /** File extension for an image MIME type; the Mac's `fileExtension(for:)` twin. */
    public static String extensionFor(String mimeType) {
        String mime = mimeType != null ? mimeType.toLowerCase() : "";
        if (mime.contains("jpeg") || mime.contains("jpg")) return ".jpg";
        if (mime.contains("webp")) return ".webp";
        return ".png";
    }

    /**
     * Streams up to maxBytes from input directly to destFile while hashing SHA-256.
     * Returns null (and deletes the file) on an empty, oversized or failed read.
     */
    public static String streamBoundedToFileWithSha256(InputStream in, File destFile, int maxBytes) {
        if (in == null || destFile == null) return null;
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] buf = new byte[16384];
            int total = 0;
            try (FileOutputStream fos = new FileOutputStream(destFile)) {
                int read;
                while ((read = in.read(buf)) != -1) {
                    total += read;
                    if (total > maxBytes) {
                        Log.w(TAG, "Image stream exceeded " + maxBytes + " bytes limit, aborting");
                        //noinspection ResultOfMethodCallIgnored
                        destFile.delete();
                        return null;
                    }
                    md.update(buf, 0, read);
                    fos.write(buf, 0, read);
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

    public void setLatestImageFile(File file, String mimeType) {
        if (file == null || !file.exists()) return;
        synchronized (imageLock) {
            this.latestImageFile = file;
            this.latestImageMime = mimeType;
        }
        pruneCacheDir(file.getParentFile(), file);
        Log.i(TAG, "Latest phone image updated: " + file.getName() + " (" + file.length() + " bytes)");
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
        } catch (Throwable ignored) {
        }
    }

    public static String bytesToHex(byte[] bytes) {
        char[] out = new char[bytes.length * 2];
        for (int i = 0; i < bytes.length; i++) {
            int v = bytes[i] & 0xFF;
            out[i * 2] = HEX[v >>> 4];
            out[i * 2 + 1] = HEX[v & 0x0F];
        }
        return new String(out);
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
