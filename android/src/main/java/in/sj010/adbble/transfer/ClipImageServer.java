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
 * Clipboard-image transfer over the shared {@link MiniHttpServer}.
 *
 * The image payload endpoints (`/clip/image`, `/clip/meta`) live here; the
 * `/app/*` asset endpoints are served from {@link AssetStore}, so both share one
 * socket and one route table.
 */
public class ClipImageServer {
    private static final String TAG = "ClipImageServer";
    public static final int MAX_IMAGE_BYTES = 12 * 1024 * 1024;

    public interface OnImageReceivedListener {
        void onImageReceived(File imageFile, String mimeType, String sha256);
    }

    private static final char[] HEX = "0123456789abcdef".toCharArray();

    private final Context context;
    private final MiniHttpServer server = new MiniHttpServer(TAG, 2);
    private final AssetStore assets;
    private final Object imageLock = new Object();

    /** Wi-Fi address the listener is bound to; null when only loopback is bound. */
    private volatile String bindWifiIp;
    private File latestImageFile;
    private String latestImageMime = "image/png";
    private String latestImageSha256 = "";
    private OnImageReceivedListener onImageReceivedListener;

    /**
     * @param assets store shared with the L2CAP transport, so icons/images are
     *               rendered and cached once for both channels.
     */
    public ClipImageServer(Context context, AssetStore assets) {
        this.context = context.getApplicationContext();
        this.assets = assets;
        server.requireToken(HttpAuth.token(this.context));
        registerRoutes();
    }

    private void registerRoutes() {
        server.route("GET", "/clip/image", (req, res) -> serveImage(res));
        server.route("GET", "/clip/meta", (req, res) -> {
            String json;
            synchronized (imageLock) {
                json = "{\"sha256\":\"" + latestImageSha256 + "\",\"mime\":\"" + latestImageMime + "\"}";
            }
            res.sendJson(json);
        });
        server.route("POST", "/clip/image", this::receiveImage);
        server.route("GET", "/app/", (req, res) -> assets.serve(req.path, req, res));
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

    private void serveImage(MiniHttpServer.Response res) throws Exception {
        final File file;
        final String mime;
        final String sha;
        synchronized (imageLock) {
            file = latestImageFile;
            mime = latestImageMime;
            sha = latestImageSha256;
        }
        if (file == null || !file.exists()) {
            res.sendText(404, "Not Found", "No image available\n");
            return;
        }
        long len = file.length();
        try (InputStream is = new FileInputStream(file)) {
            res.sendStream(mime, len, java.util.Collections.singletonMap("X-SHA256", sha), is);
        }
        Log.i(TAG, "Streamed image (" + len + " bytes) to client");
    }

    private void receiveImage(MiniHttpServer.Request req, MiniHttpServer.Response res)
            throws Exception {
        int length = req.contentLength;
        String mime = req.headers.getOrDefault("Content-Type", "image/png");
        if (length <= 0) {
            res.sendText(400, "Bad Request", "Empty payload\n");
            return;
        }
        if (length > MAX_IMAGE_BYTES) {
            res.sendText(413, "Payload Too Large", "Image exceeds 12 MB limit\n");
            return;
        }

        File outFile = newClipImageFile(context, "mac_clip_", mime);
        String sha256Hex = streamBoundedToFileWithSha256(req.body, outFile, length, MAX_IMAGE_BYTES);
        if (sha256Hex == null || outFile.length() == 0) {
            //noinspection ResultOfMethodCallIgnored
            outFile.delete();
            res.sendText(400, "Bad Request", "Failed receiving image\n");
            return;
        }

        long receivedLen = outFile.length();
        acceptUploadedImage(outFile, mime, sha256Hex);

        res.sendStream("text/plain", 0, java.util.Collections.singletonMap("X-SHA256", sha256Hex),
                new java.io.ByteArrayInputStream(new byte[0]));

        Log.i(TAG, "Received image from Mac (" + receivedLen + " bytes, sha="
                + sha256Hex.substring(0, Math.min(8, sha256Hex.length())) + ")");
    }

    /** Records an uploaded image from HTTP or L2CAP and notifies the clipboard listener. */
    public void acceptUploadedImage(File outFile, String mime, String sha256Hex) {
        synchronized (imageLock) {
            this.latestImageFile = outFile;
            this.latestImageMime = mime;
            this.latestImageSha256 = sha256Hex;
        }
        pruneCacheDir(outFile.getParentFile(), outFile);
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
    public static String streamBoundedToFileWithSha256(InputStream in, File destFile,
                                                       int expectedLength, int maxBytes) {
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
                    int read = in.read(buf, 0, toRead);
                    if (read == -1) break;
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

    public void setLatestImageFile(File file, String mimeType, String sha256) {
        if (file == null || !file.exists()) return;
        synchronized (imageLock) {
            this.latestImageFile = file;
            this.latestImageMime = mimeType;
            this.latestImageSha256 = sha256;
        }
        pruneCacheDir(file.getParentFile(), file);
        Log.i(TAG, "Latest phone image updated: " + file.getName() + " (" + file.length()
                + " bytes, sha=" + (sha256.length() > 8 ? sha256.substring(0, 8) : sha256) + ")");
    }

    public File getLatestImageFile() {
        synchronized (imageLock) {
            return latestImageFile;
        }
    }

    public String getLatestImageSha256() {
        synchronized (imageLock) {
            return latestImageSha256;
        }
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

    public static byte[] computeSha256(byte[] data) {
        try {
            return MessageDigest.getInstance("SHA-256").digest(data);
        } catch (Exception e) {
            return new byte[32];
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
