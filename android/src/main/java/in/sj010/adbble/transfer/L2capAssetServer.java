package in.sj010.adbble.transfer;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothServerSocket;
import android.bluetooth.BluetoothSocket;
import android.content.Context;
import android.os.Build;
import android.util.Log;

import in.sj010.adbble.clipboard.ClipboardHistory;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/**
 * BLE L2CAP Connection-Oriented Channel (CoC) server (Android 10+) for fetching
 * app icons, sprite bundles, notification images, contact photos, clipboard text/history,
 * and bidirectional clipboard images when Wi-Fi LAN is unavailable.
 */
public class L2capAssetServer {
    private static final String TAG = "L2capAssetServer";
    private static final int MAX_HEADER_BYTES = 4096;

    private final Context context;
    private final AssetStore assets;
    private final ClipImageServer clipImages;
    private final ClipboardHistory clipboardHistory;
    private BluetoothServerSocket serverSocket;
    private ExecutorService pool;
    private volatile boolean running = false;
    private volatile int psm = 0;

    /** Shares {@link AssetStore}, {@link ClipImageServer}, and {@link ClipboardHistory} state with BLE/HTTP. */
    public L2capAssetServer(Context context, AssetStore assets, ClipImageServer clipImages,
                            ClipboardHistory clipboardHistory) {
        this.context = context.getApplicationContext();
        this.assets = assets;
        this.clipImages = clipImages;
        this.clipboardHistory = clipboardHistory;
    }

    public synchronized int start() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return 0;
        if (running && serverSocket != null) return psm;
        try {
            BluetoothManager bm = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
            BluetoothAdapter adapter = bm != null ? bm.getAdapter() : BluetoothAdapter.getDefaultAdapter();
            if (adapter == null || !adapter.isEnabled()) return 0;
            serverSocket = adapter.listenUsingInsecureL2capChannel();
            psm = serverSocket.getPsm();
            running = true;
            ThreadPoolExecutor exec = new ThreadPoolExecutor(
                    4, 4, 60L, TimeUnit.SECONDS, new LinkedBlockingQueue<>());
            exec.allowCoreThreadTimeOut(true);
            pool = exec;
            pool.execute(this::acceptLoop);
            Log.i(TAG, "L2CAP server listening on PSM=" + psm);
            return psm;
        } catch (Throwable t) {
            Log.w(TAG, "Could not start L2CAP server", t);
            stop();
            return 0;
        }
    }

    public synchronized int getPsm() {
        return running ? psm : 0;
    }

    private void acceptLoop() {
        while (running && serverSocket != null) {
            try {
                BluetoothSocket client = serverSocket.accept();
                if (pool != null) {
                    pool.execute(() -> handleSocket(client));
                }
            } catch (Throwable t) {
                if (running) Log.w(TAG, "L2CAP accept ended: " + t.getMessage());
                break;
            }
        }
    }

    private void handleSocket(BluetoothSocket socket) {
        try (socket;
             DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
             DataOutputStream out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream()))) {
            while (running) {
                int len;
                try {
                    len = in.readInt();
                } catch (Exception eof) {
                    break;
                }
                if (len <= 0 || len > MAX_HEADER_BYTES) break;
                byte[] headerBytes = new byte[len];
                in.readFully(headerBytes);
                String header = new String(headerBytes, StandardCharsets.UTF_8);

                String[] lines = header.split("\n", -1);
                if (lines.length < 2) {
                    out.writeShort(400);
                    out.writeInt(0);
                    out.flush();
                    break;
                }
                String firstLine = lines[0];
                final String method;
                final String path;
                if (firstLine.startsWith("POST ")) {
                    method = "POST";
                    path = firstLine.substring(5);
                } else if (firstLine.startsWith("GET ")) {
                    method = "GET";
                    path = firstLine.substring(4);
                } else {
                    out.writeShort(400);
                    out.writeInt(0);
                    out.flush();
                    break;
                }

                if (!HttpAuth.matches(HttpAuth.token(context), lines[1])) {
                    Log.w(TAG, "Unauthorized L2CAP request rejected: " + method + " " + path);
                    out.writeShort(401);
                    out.writeInt(0);
                    out.flush();
                    break;
                }

                if ("POST".equals(method) && "/clip/image".equals(path)) {
                    String mime = lines.length > 2 && !lines[2].isEmpty() ? lines[2] : "image/png";
                    if (!handleClipImageUpload(in, out, mime)) {
                        out.flush();
                        break;
                    }
                } else if ("GET".equals(method) && "/clip/image".equals(path)) {
                    handleClipImageDownload(out);
                } else if ("GET".equals(method) && "/clip/history".equals(path)) {
                    byte[] body = clipboardHistory != null
                            ? clipboardHistory.getFormattedHistory().getBytes(StandardCharsets.UTF_8)
                            : null;
                    writeBytesResponse(out, body);
                } else if ("GET".equals(method) && "/clip/latest".equals(path)) {
                    byte[] body = clipboardHistory != null
                            ? clipboardHistory.getTop().getBytes(StandardCharsets.UTF_8)
                            : null;
                    writeBytesResponse(out, body);
                } else {
                    AssetStore.Asset asset = assets.resolve(path);
                    writeBytesResponse(out, asset != null ? asset.bytes : null);
                }
                out.flush();
            }
        } catch (Throwable t) {
            Log.d(TAG, "L2CAP client closed: " + t.getMessage());
        }
    }

    private static void writeBytesResponse(DataOutputStream out, byte[] body) throws Exception {
        if (body != null) {
            out.writeShort(200);
            out.writeInt(body.length);
            out.write(body);
        } else {
            out.writeShort(404);
            out.writeInt(0);
        }
    }

    private void handleClipImageDownload(DataOutputStream out) throws Exception {
        File file = clipImages != null ? clipImages.getLatestImageFile() : null;
        if (file == null || !file.exists()) {
            out.writeShort(404);
            out.writeInt(0);
            return;
        }
        long len = file.length();
        if (len <= 0 || len > ClipImageServer.MAX_IMAGE_BYTES) {
            out.writeShort(404);
            out.writeInt(0);
            return;
        }
        out.writeShort(200);
        out.writeInt((int) len);
        try (FileInputStream fis = new FileInputStream(file)) {
            byte[] buf = new byte[16384];
            long remaining = len;
            while (remaining > 0) {
                int r = fis.read(buf, 0, (int) Math.min(buf.length, remaining));
                if (r == -1) break;
                out.write(buf, 0, r);
                remaining -= r;
            }
        }
        Log.i(TAG, "L2CAP streamed clip image (" + len + " bytes)");
    }

    private boolean handleClipImageUpload(DataInputStream in, DataOutputStream out, String mime) throws Exception {
        int bodyLen = in.readInt();
        if (bodyLen <= 0 || bodyLen > ClipImageServer.MAX_IMAGE_BYTES) {
            out.writeShort(413);
            out.writeInt(0);
            return false;
        }
        File outFile = ClipImageServer.newClipImageFile(context, "mac_clip_", mime);
        String sha256Hex = ClipImageServer.streamBoundedToFileWithSha256(
                in, outFile, bodyLen, ClipImageServer.MAX_IMAGE_BYTES);
        if (sha256Hex == null || outFile.length() == 0) {
            //noinspection ResultOfMethodCallIgnored
            outFile.delete();
            out.writeShort(400);
            out.writeInt(0);
            return false;
        }
        if (clipImages != null) {
            clipImages.acceptUploadedImage(outFile, mime, sha256Hex);
        }
        byte[] shaBytes = sha256Hex.getBytes(StandardCharsets.UTF_8);
        out.writeShort(200);
        out.writeInt(shaBytes.length);
        out.write(shaBytes);
        Log.i(TAG, "L2CAP received clip image from Mac (" + outFile.length() + " bytes, sha="
                + sha256Hex.substring(0, Math.min(8, sha256Hex.length())) + ")");
        return true;
    }

    public synchronized void stop() {
        running = false;
        psm = 0;
        if (serverSocket != null) {
            try { serverSocket.close(); } catch (Exception ignored) {}
            serverSocket = null;
        }
        if (pool != null) {
            pool.shutdownNow();
            pool = null;
        }
    }
}
