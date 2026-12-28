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
abstract class L2capAssetServerTransport {
    static final String TAG = "L2capAssetServer";
    static final int MAX_HEADER_BYTES = 4096;
    static final int TRANSFER_THREADS = 3;
    Context context;
    TransferRoutes routes;
    volatile BluetoothServerSocket serverSocket;
    Thread acceptThread;
    volatile ExecutorService pool;
    volatile boolean running = false;
    final AtomicInteger generation = new AtomicInteger();
    volatile int psm = 0;
    public synchronized int getPsm() {
        return running ? psm : 0;
    }
    public synchronized void stop() {
        running = false;
        generation.incrementAndGet();
        psm = 0;
        if (serverSocket != null) {
            try { serverSocket.close(); } catch (java.io.IOException e) { Log.w(TAG, "L2CAP close failed", e); }
            serverSocket = null;
        }
        acceptThread = null;
        if (pool != null) {
            pool.shutdownNow();
            pool = null;
        }
    }
    /** Bounds a POST body to its declared length and lets the caller skip leftovers. */
    static final class BoundedStream extends InputStream {
        final DataInputStream in;
        int remaining;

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
    static final class L2capResponse implements TransferRoutes.Response {
        final DataOutputStream out;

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
    static void writeEmpty(DataOutputStream out, int status) throws Exception {
        out.writeShort(status);
        out.writeInt(0);
        out.flush();
    }
    void handleSocket(BluetoothSocket socket) {
        try (socket;
             DataInputStream in = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
             DataOutputStream out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream()))) {
            while (running) {
                if (!serveOne(in, out)) break;
            }
        } catch (Throwable t) {
            Log.d(TAG, "L2CAP client closed: " + t.getMessage());
        }
    }
    private boolean serveOne(DataInputStream in, DataOutputStream out) throws Exception {
        int len;
        try {
            len = in.readInt();
        } catch (Exception eof) {
            return false;
        }
        if (len <= 0 || len > MAX_HEADER_BYTES) return false;
        byte[] headerBytes = new byte[len];
        in.readFully(headerBytes);
        String header = new String(headerBytes, StandardCharsets.UTF_8);
        String[] lines = header.split("\n", -1);
        if (lines.length < 2) {
            writeEmpty(out, 400);
            return false;
        }
        String[] requestLine = parseRequestLine(lines[0]);
        if (requestLine == null) {
            writeEmpty(out, 400);
            return false;
        }
        String method = requestLine[0];
        String path = requestLine[1];
        if (!HttpAuth.matches(HttpAuth.token(context), lines[1])) {
            Log.w(TAG, "Unauthorized L2CAP request rejected: " + method + " " + path);
            writeEmpty(out, 401);
            return false;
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
                return false;
            }
        }
        dispatchL2capRequest(in, out, method, path, headers, contentLength);
        return true;
    }
    private static String[] parseRequestLine(String line) {
        if (line.startsWith("POST ")) return new String[]{"POST", line.substring(5)};
        if (line.startsWith("GET ")) return new String[]{"GET", line.substring(4)};
        return null;
    }
    private void dispatchL2capRequest(DataInputStream in, DataOutputStream out, String method,
                                      String path, Map<String, String> headers,
                                      int contentLength) throws Exception {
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
}
