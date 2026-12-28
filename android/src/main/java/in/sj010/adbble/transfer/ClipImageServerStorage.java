package in.sj010.adbble.transfer;

import in.sj010.adbble.FileOps;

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
abstract class ClipImageServerStorage {
    static final String TAG = "ClipImageServer";
    public static final int MAX_IMAGE_BYTES = 12 * 1024 * 1024;
    static final int THUMB_MAX_PX = 160;
    static final int THUMB_JPEG_QUALITY = 70;
    static final char[] HEX = "0123456789abcdef".toCharArray();
    Context context;
    MiniHttpServer server;
    /** Wi-Fi address the listener is bound to; null when only loopback is bound. */
    volatile String bindWifiIp;
    OnImageReceivedListener onImageReceivedListener;
    /** Content-addressed image directory: {@code cache/clip_images}. */
    public static File imageDir(Context context) {
        File dir = new File(context.getCacheDir(), "clip_images");
        if (!dir.exists()) FileOps.mkdirs(dir);
        return dir;
    }
    /** File extension for an image MIME type; the Mac's `fileExtension(for:)` twin. */
    public static String extensionFor(String mimeType) {
        String mime = mimeType != null ? mimeType.toLowerCase() : "";
        if (mime.contains("jpeg") || mime.contains("jpg")) return ".jpg";
        if (mime.contains("webp")) return ".webp";
        return ".png";
    }
    public static File newClipImageFile(Context context, String prefix, String mimeType) {
        return new File(imageDir(context), prefix + System.currentTimeMillis() + extensionFor(mimeType));
    }
    /** Canonical content-addressed image path: {@code <sha256>.<ext>}. */
    public static File contentAddressedFile(Context context, String sha256, String mimeType) {
        return new File(imageDir(context), sha256 + extensionFor(mimeType));
    }
    /** Adopts a staged file into the content-addressed cache, deleting duplicates. */
    public static File adoptContentAddressed(Context context, File staged, String mime, String sha256Hex) {
        if (staged == null || !staged.exists() || sha256Hex == null || sha256Hex.isEmpty()) return null;
        String resolvedMime = (mime != null && mime.startsWith("image/")) ? mime : "image/png";
        File canonical = contentAddressedFile(context, sha256Hex, resolvedMime);
        if (!canonical.getAbsolutePath().equals(staged.getAbsolutePath())) {
            if (canonical.exists()) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(staged);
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
                    FileOps.delete(canonical);
                }
                if (!copied) return null;
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(staged);
            }
        }
        //noinspection ResultOfMethodCallIgnored
        FileOps.setLastModified(canonical, System.currentTimeMillis());
        return canonical;
    }
    /** Records an uploaded image from HTTP or L2CAP and notifies the clipboard listener. */
    void acceptUploadedImage(File canonical, String mime, String sha256Hex) {
        if (onImageReceivedListener != null) {
            onImageReceivedListener.onImageReceived(canonical, mime, sha256Hex);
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
                        FileOps.delete(destFile);
                        return null;
                    }
                    md.update(buf, 0, read);
                    fos.write(buf, 0, read);
                }
            }
            if (total == 0) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(destFile);
                return null;
            }
            return bytesToHex(md.digest());
        } catch (Throwable t) {
            Log.w(TAG, "Error streaming image to file", t);
            //noinspection ResultOfMethodCallIgnored
            FileOps.delete(destFile);
            return null;
        }
    }
    void receiveImage(TransferRoutes.Request req, TransferRoutes.Response res)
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
            FileOps.delete(outFile);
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
    static String mimeForFileName(String name) {
        String lower = name.toLowerCase(Locale.US);
        if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
        if (lower.endsWith(".webp")) return "image/webp";
        return "image/png";
    }
    public interface OnImageReceivedListener {
        void onImageReceived(File imageFile, String mimeType, String sha256);
    }
}
