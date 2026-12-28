package in.sj010.adbble.transfer;

import in.sj010.adbble.IdlePool;

import android.util.Log;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.FilterInputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Small dependency-free HTTP/1.1 server for LAN transfer of clipboard images and
 * cached app assets. Routes live in the shared {@link TransferRoutes} table, so
 * the LAN transport and the BLE L2CAP fallback answer the same paths.
 */
abstract class MiniHttpServerTransport {
    static final int MAX_HEADER_LINE_BYTES = 8 * 1024;
    /** Cap consecutive accept errors so a broken socket never spins CPU/logcat. */
    static final int MAX_ACCEPT_ERRORS = 5;
    /** Idle/slow client guard: without it two stalled sockets pin every worker. */
    static final int CLIENT_READ_TIMEOUT_MS = 10_000;
    TransferRoutes routes;
    String tag;
    int threadCount;
    final List<ServerSocket> sockets = new ArrayList<>();
    final List<Thread> acceptThreads = new ArrayList<>();
    volatile ExecutorService pool;
    int port = 0;
    volatile boolean running = false;
    /** Bumped on every start/stop so a stale accept thread never outlives its restart. */
    final AtomicInteger generation = new AtomicInteger();
    /** When set, every request must carry {@link #authToken} in its header. */
    volatile String authToken;
    /** Requires a matching `X-Phone-Token` header on every request. */
    public synchronized void requireToken(String token) {
        this.authToken = token;
    }
    public synchronized void stop() {
        running = false;
        generation.incrementAndGet();
        for (ServerSocket socket : sockets) { // NOPMD - this loop is the close path
            try {
                socket.close(); // NOPMD - this loop is the close path
            } catch (Exception ignored) {
            }
        }
        sockets.clear();
        for (Thread thread : acceptThreads) thread.interrupt();
        acceptThreads.clear();
        if (pool != null) {
            pool.shutdownNow();
            pool = null;
        }
        port = 0;
        Log.i(tag, "stopped");
    }
    static void writeHeaders(OutputStream out, int status, String reason,
                                     Map<String, String> headers) throws Exception {
        StringBuilder sb = new StringBuilder(160);
        sb.append("HTTP/1.1 ").append(status).append(' ').append(reason).append("\r\n");
        for (Map.Entry<String, String> h : headers.entrySet()) {
            // Guard against header injection from asset names / labels.
            String value = h.getValue() == null ? "" : h.getValue()
                    .replace("\r", " ").replace("\n", " ");
            sb.append(h.getKey()).append(": ").append(value).append("\r\n");
        }
        sb.append("Connection: close\r\n\r\n");
        out.write(sb.toString().getBytes(StandardCharsets.UTF_8));
    }
    static final class HttpResponse implements TransferRoutes.Response {
        final OutputStream out;

        HttpResponse(OutputStream out) {
            this.out = out;
        }

        @Override
        public void send(int status, String reason, String mime, byte[] body) throws Exception {
            Map<String, String> headers = new LinkedHashMap<>();
            headers.put("Content-Type", mime);
            headers.put("Content-Length", String.valueOf(body != null ? body.length : 0));
            writeHeaders(out, status, reason, headers);
            if (body != null && body.length > 0) out.write(body);
            out.flush();
        }

        public void sendText(int status, String reason, String text) throws Exception {
            send(status, reason, "text/plain", text.getBytes(StandardCharsets.UTF_8));
        }

        @Override
        public void sendStream(String mime, long length, InputStream data) throws Exception {
            Map<String, String> headers = new LinkedHashMap<>();
            headers.put("Content-Type", mime);
            sendStream(200, headers, length, data);
        }

        /** Status + arbitrary headers (Range replies) with a fixed 64 KB copy buffer. */
        @Override
        public void sendStream(int status, Map<String, String> headers, long length, InputStream data)
                throws Exception {
            Map<String, String> outHeaders = new LinkedHashMap<>(headers);
            outHeaders.put("Content-Length", String.valueOf(length));
            writeHeaders(out, status, reason(status), outHeaders);
            byte[] buf = new byte[65536];
            long remaining = length;
            while (remaining > 0) {
                int read = data.read(buf, 0, (int) Math.min(buf.length, remaining));
                if (read == -1) break;
                out.write(buf, 0, read);
                remaining -= read;
            }
            out.flush();
        }

        String reason(int status) {
            switch (status) {
                case 200: return "OK";
                case 206: return "Partial Content";
                default: return "OK";
            }
        }
    }
    /** Streams at most the announced body length, then reports EOF. */
    static final class BoundedInputStream extends FilterInputStream {
        long remaining;

        BoundedInputStream(InputStream in, long limit) {
            super(in);
            this.remaining = limit;
        }

        @Override
        public int read() throws java.io.IOException {
            if (remaining <= 0) return -1;
            int b = super.read();
            if (b >= 0) remaining--;
            return b;
        }

        @Override
        public int read(byte[] buf, int off, int len) throws java.io.IOException {
            if (remaining <= 0) return -1;
            int n = super.read(buf, off, (int) Math.min(len, remaining));
            if (n > 0) remaining -= n;
            return n;
        }
    }
    static String readLine(BufferedInputStream in) throws Exception {
        ByteArrayOutputStream lineBuf = new ByteArrayOutputStream(96);
        int c;
        while ((c = in.read()) != -1) {
            if (c == '\r') continue;
            if (c == '\n') break;
            if (lineBuf.size() >= MAX_HEADER_LINE_BYTES) break;
            lineBuf.write(c);
        }
        if (lineBuf.size() == 0 && c == -1) return null;
        return lineBuf.toString(StandardCharsets.UTF_8.name());
    }
    static InetAddress resolve(String address) throws Exception {
        return address == null ? null : InetAddress.getByName(address);
    }
    public synchronized int getPort() {
        return port;
    }
    public synchronized boolean isRunning() {
        return running && !sockets.isEmpty() && !sockets.get(0).isClosed();
    }
}
