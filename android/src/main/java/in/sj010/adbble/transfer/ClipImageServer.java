package in.sj010.adbble.transfer;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.util.Log;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/**
 * Clipboard-image transfer over the shared {@link TransferRoutes} table.
 *
 * The `/clip/image` endpoints live here; the `/app/*` asset endpoints are served
 * from {@link AssetStore}, so the LAN HTTP server and the BLE L2CAP fallback
 * expose exactly the same paths.
 */
public final class ClipImageServer {
    public static final int MAX_IMAGE_BYTES = ClipImageServerStorage.MAX_IMAGE_BYTES;
    private final ClipImageServerStorage storage;
    private final MiniHttpServer server;
    /** Wi-Fi address the listener is bound to; null when only loopback is bound. */
    private volatile String bindWifiIp;

    public interface OnImageReceivedListener {
        void onImageReceived(File imageFile, String mimeType, String sha256);
    }

    public static File imageDir(Context context) {
        return ClipImageServerStorage.imageDir(context);
    }

    public static String extensionFor(String mimeType) {
        return ClipImageServerStorage.extensionFor(mimeType);
    }

    public static File newClipImageFile(Context context, String prefix, String mimeType) {
        return ClipImageServerStorage.newClipImageFile(context, prefix, mimeType);
    }

    public static File contentAddressedFile(Context context, String sha256, String mimeType) {
        return ClipImageServerStorage.contentAddressedFile(context, sha256, mimeType);
    }

    public static File adoptContentAddressed(Context context, File staged, String mime, String sha256Hex) {
        return ClipImageServerStorage.adoptContentAddressed(context, staged, mime, sha256Hex);
    }

    public static String bytesToHex(byte[] bytes) {
        return ClipImageServerStorage.bytesToHex(bytes);
    }

    public static String streamBoundedToFileWithSha256(InputStream in, File destFile, int maxBytes) {
        return ClipImageServerStorage.streamBoundedToFileWithSha256(in, destFile, maxBytes);
    }

    /** Decodes a low-def JPEG thumbnail with subsampling + RGB_565 to keep RAM minimal. */
    static byte[] encodeThumbnail(File file) {
        Bitmap decoded = null;
        Bitmap scaled = null;
        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeFile(file.getAbsolutePath(), bounds);
            int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0 || maxDim <= 0) return null;

            int sample = 1;
            while (maxDim / (sample * 2) >= ClipImageServerStorage.THUMB_MAX_PX) sample *= 2;

            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            opts.inPreferredConfig = Bitmap.Config.RGB_565;
            decoded = BitmapFactory.decodeFile(file.getAbsolutePath(), opts);
            if (decoded == null) return null;

            Bitmap target = decoded;
            int w = decoded.getWidth();
            int h = decoded.getHeight();
            int decodedMax = Math.max(w, h);
            if (decodedMax > ClipImageServerStorage.THUMB_MAX_PX) {
                float scale = (float) ClipImageServerStorage.THUMB_MAX_PX / decodedMax;
                int tw = Math.max(1, Math.round(w * scale));
                int th = Math.max(1, Math.round(h * scale));
                scaled = Bitmap.createScaledBitmap(decoded, tw, th, true);
                target = scaled;
            }

            ByteArrayOutputStream out = new ByteArrayOutputStream(8192);
            if (!target.compress(Bitmap.CompressFormat.JPEG, ClipImageServerStorage.THUMB_JPEG_QUALITY, out)) {
                return null;
            }
            return out.toByteArray();
        } catch (Throwable t) {
            Log.w(ClipImageServerStorage.TAG, "Failed encoding thumbnail", t);
            return null;
        } finally {
            if (scaled != null && scaled != decoded) scaled.recycle();
            if (decoded != null) decoded.recycle();
        }
    }
    static File findContentAddressedFile(Context context, String sha) {
        File dir = ClipImageServerStorage.imageDir(context);
        for (String ext : new String[]{".png", ".jpg", ".webp"}) {
            File f = new File(dir, sha + ext);
            if (f.exists()) return f;
        }
        return null;
    }
    void serveImage(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        String sha = req.query("sha");
        if (sha == null || !sha.matches("[0-9a-f]{64}")) {
            res.send(400, "Bad Request", "text/plain",
                    "Missing or invalid sha\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        File file = findContentAddressedFile(storage.context, sha);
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
            Log.i(ClipImageServerStorage.TAG, "Served thumb " + sha.substring(0, 8) + " (" + thumb.length + " bytes)");
            return;
        }
        long len = file.length();
        try (InputStream is = new FileInputStream(file)) {
            res.sendStream(ClipImageServerStorage.mimeForFileName(file.getName()), len, is);
        }
        Log.i(ClipImageServerStorage.TAG, "Streamed image " + sha.substring(0, 8) + " (" + len + " bytes) to client");
    }
    void registerRoutes(TransferRoutes routes) {
        routes.route("GET", "/clip/image", this::serveImage);
        routes.route("POST", "/clip/image", storage::receiveImage);
    }
    public void setOnImageReceivedListener(OnImageReceivedListener listener) {
        storage.onImageReceivedListener = listener;
    }
    /** Binds the Wi-Fi address for LAN transfers (L2CAP CoC handles offline fallback). */
    public int start() {
        String wifiIp = LanAddress.wifiIpv4(storage.context);
        bindWifiIp = wifiIp;
        if (wifiIp == null) {
            return 0;
        }
        return server.start(wifiIp);
    }
    /** False when the phone moved to another Wi-Fi address after the last bind. */
    public boolean isBoundToCurrentWifi() {
        return java.util.Objects.equals(bindWifiIp, LanAddress.wifiIpv4(storage.context));
    }
    public void stop() {
        server.stop();
        Log.i(ClipImageServerStorage.TAG, "ClipImageServer stopped");
    }
    public int getPort() {
        return server.getPort();
    }
    public boolean isRunning() {
        return server.isRunning();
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
    /**
     * @param routes shared table, so icons/images are served once for the LAN
     *               HTTP transport and the BLE L2CAP fallback.
     */
    public ClipImageServer(Context context, TransferRoutes routes) {
        Context app = context.getApplicationContext();
        this.storage = new ClipImageServerStorage(app);
        this.server = new MiniHttpServer(ClipImageServerStorage.TAG, 2, routes);
        server.requireToken(HttpAuth.token(app));
        registerRoutes(routes);
    }
}
