package in.sj010.adbble.transfer;

import in.sj010.adbble.IdlePool;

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
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * BLE L2CAP Connection-Oriented Channel (CoC) server (Android 10+) for fetching
 * app icons, sprite bundles, notification images, contact photos, clipboard text/history,
 * and bidirectional clipboard images when Wi-Fi LAN is unavailable.
 *
 * Framing is transport-only; every path is answered by the shared
 * {@link TransferRoutes} table, so the L2CAP fallback can never drift from HTTP.
 */
public class L2capAssetServer extends L2capAssetServerTransport {
    void acceptLoop(BluetoothServerSocket listener, int expectedGen) {
        int consecutiveErrors = 0;
        while (running && generation.get() == expectedGen && serverSocket == listener) {
            try {
                BluetoothSocket client = listener.accept();
                consecutiveErrors = 0;
                ExecutorService executor = pool;
                if (executor != null && generation.get() == expectedGen) {
                    executor.execute(() -> handleSocket(client));
                } else {
                    client.close();
                }
            } catch (Throwable t) {
                if (!running || generation.get() != expectedGen || serverSocket != listener) break;
                String msg = t.getMessage();
                if (t instanceof java.io.IOException && msg != null && msg.toLowerCase(java.util.Locale.US).contains("socket closed")) break;
                if (++consecutiveErrors >= MiniHttpServer.MAX_ACCEPT_ERRORS) {
                    Log.e(TAG, "L2CAP accept failed repeatedly, stopping loop: " + msg);
                    break;
                }
                Log.w(TAG, "L2CAP accept failed: " + msg);
            }
        }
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
            final int expectedGen = generation.incrementAndGet();
            final BluetoothServerSocket listener = serverSocket;
            pool = IdlePool.fixed(TRANSFER_THREADS);
            // Accepting must not share the transfer pool: a blocked accept() used
            // to starve every transfer thread and end the listen loop.
            acceptThread = new Thread(() -> acceptLoop(listener, expectedGen), TAG + "-accept");
            acceptThread.setDaemon(true);
            acceptThread.start();
            Log.i(TAG, "L2CAP server listening on PSM=" + psm);
            return psm;
        } catch (Throwable t) {
            Log.w(TAG, "Could not start L2CAP server", t);
            stop();
            return 0;
        }
    }
    public L2capAssetServer(Context context, TransferRoutes routes) {
        this.context = context.getApplicationContext();
        this.routes = routes;
    }
}
