package in.sj010.adbble;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothServerSocket;
import android.bluetooth.BluetoothSocket;
import android.content.Context;
import android.os.Build;
import android.util.Log;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Optional BLE L2CAP Connection-Oriented Channel (CoC) server (Android 10+)
 * for fetching app icons, sprite bundles, notification images, and contact photos
 * even when Wi-Fi LAN is unavailable.
 */
public class L2capAssetServer {
    private static final String TAG = "L2capAssetServer";

    private final Context context;
    private BluetoothServerSocket serverSocket;
    private ExecutorService pool;
    private volatile boolean running = false;
    private volatile int psm = 0;

    public L2capAssetServer(Context context) {
        this.context = context.getApplicationContext();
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
            pool = Executors.newFixedThreadPool(2);
            pool.execute(this::acceptLoop);
            Log.i(TAG, "L2CAP asset server listening on PSM=" + psm);
            return psm;
        } catch (Throwable t) {
            Log.w(TAG, "Could not start L2CAP asset server", t);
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
                if (len <= 0 || len > 4096) break;
                byte[] pathBytes = new byte[len];
                in.readFully(pathBytes);
                String path = new String(pathBytes, StandardCharsets.UTF_8);

                byte[] body = resolveAsset(path);
                if (body != null) {
                    out.writeShort(200);
                    out.writeInt(body.length);
                    out.write(body);
                } else {
                    out.writeShort(404);
                    out.writeInt(0);
                }
                out.flush();
            }
        } catch (Throwable t) {
            Log.d(TAG, "L2CAP client closed: " + t.getMessage());
        }
    }

    private byte[] resolveAsset(String path) {
        try {
            if (path.startsWith("/app/icons?pkgs=")) {
                String pkgs = java.net.URLDecoder.decode(path.substring("/app/icons?pkgs=".length()), StandardCharsets.UTF_8.name());
                return ClipImageServer.buildIconSpriteBundle(context, pkgs.split(","));
            } else if (path.startsWith("/app/icon?pkg=")) {
                String pkg = java.net.URLDecoder.decode(path.substring("/app/icon?pkg=".length()), StandardCharsets.UTF_8.name());
                ClipImageServer.AppIconData icon = ClipImageServer.extractAppIcon(context, pkg);
                return icon != null ? icon.png : null;
            } else if (path.startsWith("/app/notif-image?key=")) {
                String key = sanitizeKey(path.substring("/app/notif-image?key=".length()));
                return key == null ? null : readCachedFile("notif_images", key + ".png");
            } else if (path.startsWith("/app/contact-photo?hash=")) {
                String hash = sanitizeKey(path.substring("/app/contact-photo?hash=".length()));
                return hash == null ? null : readCachedFile("contact_photos", hash + ".png");
            } else if (path.startsWith("/app/album-art?hash=")) {
                String hash = sanitizeKey(path.substring("/app/album-art?hash=".length()));
                return hash == null ? null : readCachedFile("album_art", hash + ".jpg");
            }
        } catch (Throwable ignored) {}
        return null;
    }

    private byte[] readCachedFile(String dirName, String fileName) {
        try {
            File f = new File(new File(context.getCacheDir(), dirName), fileName);
            if (!f.exists()) return null;
            return ClipImageServer.readFileBytes(f);
        } catch (Throwable t) {
            return null;
        }
    }

    private static String sanitizeKey(String raw) {
        if (raw == null || raw.isEmpty() || raw.contains("..") || raw.contains("/")) return null;
        return raw;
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
