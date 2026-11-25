package in.sj010.adbble.transfer;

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
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/**
 * Optional BLE L2CAP Connection-Oriented Channel (CoC) server (Android 10+)
 * for fetching app icons, sprite bundles, notification images, and contact photos
 * even when Wi-Fi LAN is unavailable.
 */
public class L2capAssetServer {
    private static final String TAG = "L2capAssetServer";

    private final Context context;
    private final AssetStore assets;
    private BluetoothServerSocket serverSocket;
    private ExecutorService pool;
    private volatile boolean running = false;
    private volatile int psm = 0;

    /** Shares the HTTP transport's {@link AssetStore} so cached assets are reused. */
    public L2capAssetServer(Context context, AssetStore assets) {
        this.context = context.getApplicationContext();
        this.assets = assets;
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
                    2, 2, 60L, TimeUnit.SECONDS, new LinkedBlockingQueue<>());
            exec.allowCoreThreadTimeOut(true);
            pool = exec;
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

                AssetStore.Asset asset = assets.resolve(path);
                byte[] body = asset != null ? asset.bytes : null;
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
