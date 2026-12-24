package in.sj010.adbble.transfer;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.util.Log;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Locale;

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
    private static final int THUMB_MAX_PX = 160;
    private static final int THUMB_JPEG_QUALITY = 70;

    public interface OnImageReceivedListener {
        void onImageReceived(File imageFile, String mimeType, String sha256);
    }

    private static final char[] HEX = "0123456789abcdef".toCharArray();

    private final Context context;
    private final MiniHttpServer server;

    /** Wi-Fi address the listener is bound to; null when only loopback is bound. */
    private volatile String bindWifiIp;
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
        routes.route("GET", "/clip/image", this::serveImage);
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

    private void serveImage(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        String sha = req.query("sha");
        if (sha == null || !sha.matches("[0-9a-f]{64}")) {
            res.send(400, "Bad Request", "text/plain",
                    "Missing or invalid sha\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        File file = findContentAddressedFile(context, sha);
        if (file == null || !file.exists()) {
            res.send(404, "Not Found", "text/plain",
                    "No image available\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        if ("1".equals(req.query("thumb"))) {
            byte[] thumb = encodeThumbnail(file);
            if (thumb == null || thumb.length == 0) {
                res.send(404, "Not Found", "text/plain",
                        "Thumbnail unavailable\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            res.send(200, "OK", "image/jpeg", thumb);
            Log.i(TAG, "Served thumb " + sha.substring(0, 8) + " (" + thumb.length + " bytes)");
            return;
        }
        long len = file.length();
        try (InputStream is = new FileInputStream(file)) {
            res.sendStream(mimeForFileName(file.getName()), len, is);
        }
        Log.i(TAG, "Streamed image " + sha.substring(0, 8) + " (" + len + " bytes) to client");
    }

    /** Decodes a low-def JPEG thumbnail with subsampling + RGB_565 to keep RAM minimal. */
    private static byte[] encodeThumbnail(File file) {
        Bitmap decoded = null;
        Bitmap scaled = null;
        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeFile(file.getAbsolutePath(), bounds);
            int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0 || maxDim <= 0) return null;

            int sample = 1;
            while (maxDim / (sample * 2) >= THUMB_MAX_PX) sample *= 2;

            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            opts.inPreferredConfig = Bitmap.Config.RGB_565;
            decoded = BitmapFactory.decodeFile(file.getAbsolutePath(), opts);
            if (decoded == null) return null;

            Bitmap target = decoded;
            int w = decoded.getWidth();
            int h = decoded.getHeight();
            int decodedMax = Math.max(w, h);
            if (decodedMax > THUMB_MAX_PX) {
                float scale = (float) THUMB_MAX_PX / decodedMax;
                int tw = Math.max(1, Math.round(w * scale));
                int th = Math.max(1, Math.round(h * scale));
                scaled = Bitmap.createScaledBitmap(decoded, tw, th, true);
                target = scaled;
            }

            ByteArrayOutputStream out = new ByteArrayOutputStream(8192);
            if (!target.compress(Bitmap.CompressFormat.JPEG, THUMB_JPEG_QUALITY, out)) {
                return null;
            }
            return out.toByteArray();
        } catch (Throwable t) {
            Log.w(TAG, "Failed encoding thumbnail", t);
            return null;
        } finally {
            if (scaled != null && scaled != decoded) scaled.recycle();
            if (decoded != null) decoded.recycle();
        }
    }

    private static String mimeForFileName(String name) {
        String lower = name.toLowerCase(Locale.US);
        if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
        if (lower.endsWith(".webp")) return "image/webp";
        return "image/png";
    }

    private static File findContentAddressedFile(Context context, String sha) {
        File dir = imageDir(context);
        for (String ext : new String[]{".png", ".jpg", ".webp"}) {
            File f = new File(dir, sha + ext);
            if (f.exists()) return f;
        }
        return null;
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
                    "Failed receiving image\n".getBytes(StandardCharsets.UTF_8));
            return;
        }

        File canonical = adoptContentAddressed(context, outFile, mime, sha256Hex);
        if (canonical == null) {
            res.send(500, "Internal Server Error", "text/plain",
                    "Failed storing image\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        acceptUploadedImage(canonical, mime, sha256Hex);

        // Both transports answer with the SHA-256 hex in the body, so callers
        // need one response parser.
        res.send(200, "OK", "text/plain",
                sha256Hex.getBytes(StandardCharsets.UTF_8));

        Log.i(TAG, "Received image from Mac (" + canonical.length() + " bytes, sha="
                + sha256Hex.substring(0, Math.min(8, sha256Hex.length())) + ")");
    }

    /** Adopts a staged file into the content-addressed cache, deleting duplicates. */
    public static File adoptContentAddressed(Context context, File staged, String mime, String sha256Hex) {
        if (staged == null || !staged.exists() || sha256Hex == null || sha256Hex.isEmpty()) return null;
        String resolvedMime = (mime != null && mime.startsWith("image/")) ? mime : "image/png";
        File canonical = contentAddressedFile(context, sha256Hex, resolvedMime);
        if (!canonical.getAbsolutePath().equals(staged.getAbsolutePath())) {
            if (canonical.exists()) {
                //noinspection ResultOfMethodCallIgnored
                staged.delete();
            } else if (!staged.renameTo(canonical)) {
                boolean copied = false;
                try (InputStream in = new FileInputStream(staged);
                     FileOutputStream out = new FileOutputStream(canonical)) {
                    byte[] buf = new byte[16384];
                    int n;
                    while ((n = in.read(buf)) != -1) out.write(buf, 0, n);
                    copied = true;
                } catch (Throwable t) {
                    //noinspection ResultOfMethodCallIgnored
                    canonical.delete();
                }
                if (!copied) return null;
                //noinspection ResultOfMethodCallIgnored
                staged.delete();
            }
        }
        //noinspection ResultOfMethodCallIgnored
        canonical.setLastModified(System.currentTimeMillis());
        return canonical;
    }

    /** Records an uploaded image from HTTP or L2CAP and notifies the clipboard listener. */
    private void acceptUploadedImage(File canonical, String mime, String sha256Hex) {
        if (onImageReceivedListener != null) {
            onImageReceivedListener.onImageReceived(canonical, mime, sha256Hex);
        }
    }

    /** Content-addressed image directory: {@code cache/clip_images}. */
    public static File imageDir(Context context) {
        File dir = new File(context.getCacheDir(), "clip_images");
        if (!dir.exists()) dir.mkdirs();
        return dir;
    }

    /** Canonical content-addressed image path: {@code <sha256>.<ext>}. */
    public static File contentAddressedFile(Context context, String sha256, String mimeType) {
        return new File(imageDir(context), sha256 + extensionFor(mimeType));
    }

    public static File newClipImageFile(Context context, String prefix, String mimeType) {
        return new File(imageDir(context), prefix + System.currentTimeMillis() + extensionFor(mimeType));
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
