package in.sj010.adbble.transfer;

import in.sj010.adbble.IdlePool;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothServerSocket;
import android.bluetooth.BluetoothSocket;
import android.content.Context;
import android.os.Build;
import android.util.Log;

import java.util.concurrent.ExecutorService;

/**
 * BLE L2CAP Connection-Oriented Channel (CoC) server (Android 10+) for fetching
 * app icons, sprite bundles, notification images, contact photos, clipboard text/history,
 * and bidirectional clipboard images when Wi-Fi LAN is unavailable.
 *
 * Framing is transport-only; every path is answered by the shared
 * {@link TransferRoutes} table, so the L2CAP fallback can never drift from HTTP.
 */
public class L2capAssetServer {
    private final L2capAssetServerTransport transport;

    public L2capAssetServer(Context context, TransferRoutes routes) {
        this.transport = new L2capAssetServerTransport(context.getApplicationContext(), routes);
    }

    public synchronized int getPsm() {
        return transport.getPsm();
    }

    public synchronized void stop() {
        transport.stop();
    }

    void acceptLoop(BluetoothServerSocket listener, int expectedGen) {
        int consecutiveErrors = 0;
        while (transport.running && transport.generation.get() == expectedGen && transport.serverSocket == listener) {
            try {
                BluetoothSocket client = listener.accept();
                consecutiveErrors = 0;
                ExecutorService executor = transport.pool;
                if (executor != null && transport.generation.get() == expectedGen) {
                    executor.execute(() -> transport.handleSocket(client));
                } else {
                    client.close();
                }
            } catch (Throwable t) {
                if (!transport.running || transport.generation.get() != expectedGen || transport.serverSocket != listener) break;
                String msg = t.getMessage();
                if (t instanceof java.io.IOException && msg != null && msg.toLowerCase(java.util.Locale.US).contains("socket closed")) break;
                if (++consecutiveErrors >= MiniHttpServer.MAX_ACCEPT_ERRORS) {
                    Log.e(L2capAssetServerTransport.TAG, "L2CAP accept failed repeatedly, stopping loop: " + msg);
                    break;
                }
                Log.w(L2capAssetServerTransport.TAG, "L2CAP accept failed: " + msg);
            }
        }
    }
    public synchronized int start() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return 0;
        if (transport.running && transport.serverSocket != null) return transport.psm;
        try {
            BluetoothManager bm = (BluetoothManager) transport.context.getSystemService(Context.BLUETOOTH_SERVICE);
            BluetoothAdapter adapter = bm != null ? bm.getAdapter() : BluetoothAdapter.getDefaultAdapter();
            if (adapter == null || !adapter.isEnabled()) return 0;
            transport.serverSocket = adapter.listenUsingInsecureL2capChannel();
            transport.psm = transport.serverSocket.getPsm();
            transport.running = true;
            final int expectedGen = transport.generation.incrementAndGet();
            final BluetoothServerSocket listener = transport.serverSocket;
            transport.pool = IdlePool.fixed(L2capAssetServerTransport.TRANSFER_THREADS);
            // Accepting must not share the transfer pool: a blocked accept() used
            // to starve every transfer thread and end the listen loop.
            transport.acceptThread = new Thread(() -> acceptLoop(listener, expectedGen), L2capAssetServerTransport.TAG + "-accept");
            transport.acceptThread.setDaemon(true);
            transport.acceptThread.start();
            Log.i(L2capAssetServerTransport.TAG, "L2CAP server listening on PSM=" + transport.psm);
            return transport.psm;
        } catch (Throwable t) {
            Log.w(L2capAssetServerTransport.TAG, "Could not start L2CAP server", t);
            stop();
            return 0;
        }
    }
}
