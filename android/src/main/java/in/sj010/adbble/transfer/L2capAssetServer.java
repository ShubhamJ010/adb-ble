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
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/**
 * BLE L2CAP Connection-Oriented Channel (CoC) server (Android 10+) for fetching
 * app icons, sprite bundles, notification images, contact photos, clipboard text/history,
 * and bidirectional clipboard images when Wi-Fi LAN is unavailable.
 *
 * Framing is transport-only; every path is answered by the shared
 * {@link TransferRoutes} table, so the L2CAP fallback can never drift from HTTP.
 */
public class L2capAssetServer {
    private static final String TAG = "L2capAssetServer";
    private static final int MAX_HEADER_BYTES = 4096;
    private static final int TRANSFER_THREADS = 3;

    private final Context context;
    private final TransferRoutes routes;
    private BluetoothServerSocket serverSocket;
    private Thread acceptThread;
    private ExecutorService pool;
    private volatile boolean running = false;
    private volatile int generation = 0;
    private volatile int psm = 0;

    public L2capAssetServer(Context context, TransferRoutes routes) {
        this.context = context.getApplicationContext();
        this.routes = routes;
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
            final int expectedGen = ++generation;
            final BluetoothServerSocket listener = serverSocket;
            ThreadPoolExecutor exec = new ThreadPoolExecutor(
                    TRANSFER_THREADS, TRANSFER_THREADS, 60L, TimeUnit.SECONDS, new LinkedBlockingQueue<>());
            exec.allowCoreThreadTimeOut(true);
            pool = exec;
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

    public synchronized int getPsm() {
        return running ? psm : 0;
    }

    private void acceptLoop(BluetoothServerSocket listener, int expectedGen) {
        int consecutiveErrors = 0;
        while (running && generation == expectedGen && serverSocket == listener) {
            try {
                BluetoothSocket client = listener.accept();
                consecutiveErrors = 0;
                ExecutorService executor = pool;
                if (executor != null && generation == expectedGen) {
                    executor.execute(() -> handleSocket(client));
                } else {
                    client.close();
                }
            } catch (Throwable t) {
                if (!running || generation != expectedGen || serverSocket != listener) break;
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
                    writeEmpty(out, 400);
                    break;
                }
                final String method;
                final String path;
                if (lines[0].startsWith("POST ")) {
                    method = "POST";
                    path = lines[0].substring(5);
                } else if (lines[0].startsWith("GET ")) {
                    method = "GET";
                    path = lines[0].substring(4);
                } else {
                    writeEmpty(out, 400);
                    break;
                }

                if (!HttpAuth.matches(HttpAuth.token(context), lines[1])) {
                    Log.w(TAG, "Unauthorized L2CAP request rejected: " + method + " " + path);
                    writeEmpty(out, 401);
                    break;
                }

                Map<String, String> headers = new LinkedHashMap<>();
                if (lines.length > 2 && !lines[2].isEmpty()) {
                    headers.put("Content-Type", lines[2]);
                }

                int contentLength = 0;
                if ("POST".equals(method)) {
                    contentLength = in.readInt();
                    if (contentLength <= 0 || contentLength > ClipImageServer.MAX_IMAGE_BYTES) {
                        writeEmpty(out, contentLength <= 0 ? 400 : 413);
                        break;
                    }
                }

                BoundedStream body = new BoundedStream(in, contentLength); // NOPMD - view over the socket stream, not owned
                TransferRoutes.Request request =
                        new TransferRoutes.Request(method, path, headers, body, contentLength);
                TransferRoutes.Response response = new L2capResponse(out);
                TransferRoutes.Handler handler = routes.find(method, path);
                if (handler == null) {
                    response.send(404, "Not Found", "text/plain",
                            "Not Found\n".getBytes(StandardCharsets.UTF_8));
                } else {
                    handler.handle(request, response);
                }
                body.drain();
                out.flush();
            }
        } catch (Throwable t) {
            Log.d(TAG, "L2CAP client closed: " + t.getMessage());
        }
    }

    private static void writeEmpty(DataOutputStream out, int status) throws Exception {
        out.writeShort(status);
        out.writeInt(0);
        out.flush();
    }

    public synchronized void stop() {
        running = false;
        generation++;
        psm = 0;
        if (serverSocket != null) {
            try { serverSocket.close(); } catch (Exception ignored) {}
            serverSocket = null;
        }
        acceptThread = null;
        if (pool != null) {
            pool.shutdownNow();
            pool = null;
        }
    }

    /** Bounds a POST body to its declared length and lets the caller skip leftovers. */
    private static final class BoundedStream extends InputStream {
        private final DataInputStream in;
        private int remaining;

        BoundedStream(DataInputStream in, int length) {
            this.in = in;
            this.remaining = length;
        }

        @Override
        public int read() throws java.io.IOException {
            if (remaining <= 0) return -1;
            int b = in.read();
            if (b >= 0) remaining--;
            return b;
        }

        @Override
        public int read(byte[] b, int off, int len) throws java.io.IOException {
            if (remaining <= 0) return -1;
            int n = in.read(b, off, Math.min(len, remaining));
            if (n > 0) remaining -= n;
            return n;
        }

        /** Consumes whatever the handler did not read so the next frame stays aligned. */
        void drain() throws java.io.IOException {
            while (remaining > 0) {
                int skipped = in.skipBytes(remaining);
                if (skipped <= 0) throw new java.io.EOFException("short L2CAP body");
                remaining -= skipped;
            }
        }
    }

    private static final class L2capResponse implements TransferRoutes.Response {
        private final DataOutputStream out;

        L2capResponse(DataOutputStream out) {
            this.out = out;
        }

        @Override
        public void send(int status, String reason, String mime, byte[] body) throws Exception {
            out.writeShort(status);
            int len = body != null ? body.length : 0;
            out.writeInt(len);
            if (len > 0) out.write(body);
        }

        @Override
        public void sendStream(String mime, long length, InputStream data) throws Exception {
            out.writeShort(200);
            out.writeInt((int) length);
            byte[] buf = new byte[16384];
            int read;
            while ((read = data.read(buf)) != -1) {
                out.write(buf, 0, read);
            }
        }
    }
}
