package in.sj010.adbble.transfer;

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
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/**
 * Small dependency-free HTTP/1.1 server for LAN transfer of clipboard images and
 * cached app assets. Routes live in the shared {@link TransferRoutes} table, so
 * the LAN transport and the BLE L2CAP fallback answer the same paths.
 */
public final class MiniHttpServer {
    private static final int MAX_HEADER_LINE_BYTES = 8 * 1024;
    /** Cap consecutive accept errors so a broken socket never spins CPU/logcat. */
    static final int MAX_ACCEPT_ERRORS = 5;
    /** Idle/slow client guard: without it two stalled sockets pin every worker. */
    private static final int CLIENT_READ_TIMEOUT_MS = 10_000;

    private final TransferRoutes routes;
    private final String tag;
    private final int threadCount;

    private final List<ServerSocket> sockets = new ArrayList<>();
    private final List<Thread> acceptThreads = new ArrayList<>();
    private ExecutorService pool;
    private int port = 0;
    private volatile boolean running = false;
    /** Bumped on every start/stop so a stale accept thread never outlives its restart. */
    private volatile int generation = 0;
    /** When set, every request must carry {@link #authToken} in its header. */
    private volatile String authToken;

    public MiniHttpServer(String tag, int threadCount, TransferRoutes routes) {
        this.tag = tag;
        this.threadCount = Math.max(1, threadCount);
        this.routes = routes;
    }

    /** Requires a matching `X-Phone-Token` header on every request. */
    public synchronized void requireToken(String token) {
        this.authToken = token;
    }

    /**
     * Binds one socket per address (a null entry means all interfaces) so a LAN
     * address and loopback can share the port. Later binds fail soft.
     */
    public synchronized int start(String... bindAddresses) {
        if (running && !sockets.isEmpty()) return port;
        String[] targets = bindAddresses.length > 0 ? bindAddresses : new String[]{null};
        running = true;
        final int expectedGen = ++generation;
        ThreadPoolExecutor exec = new ThreadPoolExecutor(
                threadCount, threadCount, 60L, TimeUnit.SECONDS, new LinkedBlockingQueue<>());
        exec.allowCoreThreadTimeOut(true);
        pool = exec;
        for (String target : targets) {
            try {
                // Reuse the first socket's ephemeral port for the remaining binds.
                ServerSocket socket = new ServerSocket(); // NOPMD - long-lived listener, closed in stop()
                socket.setReuseAddress(true);
                socket.bind(new InetSocketAddress(resolve(target), sockets.isEmpty() ? 0 : port), 50);
                if (sockets.isEmpty()) port = socket.getLocalPort();
                sockets.add(socket);
                Thread thread = new Thread(() -> acceptLoop(socket, expectedGen), tag + "-accept");
                thread.setDaemon(true);
                thread.start();
                acceptThreads.add(thread);
                Log.i(tag, "listening on " + socket.getInetAddress().getHostAddress()
                        + ":" + port);
            } catch (Throwable t) {
                Log.w(tag, "bind " + target + " failed: " + t.getMessage());
            }
        }
        if (sockets.isEmpty()) {
            Log.e(tag, "failed starting HTTP server: no bindable address");
            stop();
            return 0;
        }
        return port;
    }

    private static InetAddress resolve(String address) throws Exception {
        return address == null ? null : InetAddress.getByName(address);
    }

    private void acceptLoop(ServerSocket listener, int expectedGen) {
        int consecutiveErrors = 0;
        while (running && generation == expectedGen && !listener.isClosed()) {
            try {
                Socket client = listener.accept(); // NOPMD - closed by handleClient's try-with-resources
                consecutiveErrors = 0;
                client.setSoTimeout(CLIENT_READ_TIMEOUT_MS);
                ExecutorService executor = pool;
                if (executor != null && generation == expectedGen) {
                    executor.execute(() -> handleClient(client));
                } else {
                    client.close();
                }
            } catch (Exception e) {
                if (!running || generation != expectedGen || listener.isClosed()) break;
                String msg = e.getMessage();
                if (e instanceof SocketException && msg != null && msg.toLowerCase(java.util.Locale.US).contains("socket closed")) break;
                if (++consecutiveErrors >= MAX_ACCEPT_ERRORS) {
                    Log.e(tag, "accept failed repeatedly, stopping loop: " + msg);
                    break;
                }
                Log.w(tag, "accept failed: " + msg);
            }
        }
    }

    private void handleClient(Socket socket) {
        try (socket;
             BufferedInputStream in = new BufferedInputStream(socket.getInputStream());
             BufferedOutputStream out = new BufferedOutputStream(socket.getOutputStream())) {

            String requestLine = readLine(in);
            if (requestLine == null || requestLine.isEmpty()) return;

            String[] parts = requestLine.split(" ");
            if (parts.length < 2) return;
            String method = parts[0];
            String path = parts[1];

            Map<String, String> headers = new LinkedHashMap<>();
            long contentLength = 0;
            String headerLine;
            while ((headerLine = readLine(in)) != null && !headerLine.isEmpty()) {
                int colon = headerLine.indexOf(':');
                if (colon <= 0) continue;
                String name = headerLine.substring(0, colon).trim();
                String value = headerLine.substring(colon + 1).trim();
                headers.put(name, value);
                if ("Content-Length".equalsIgnoreCase(name)) {
                    try {
                        contentLength = Long.parseLong(value);
                    } catch (NumberFormatException ignored) {
                    }
                }
            }

            // Handlers read the body until EOF. HTTP keep-alive leaves the
            // socket open after the body, so cap reads at Content-Length or the
            // handler blocks until its read timeout.
            InputStream body = contentLength > 0 ? new BoundedInputStream(in, contentLength) : in;
            TransferRoutes.Request request =
                    new TransferRoutes.Request(method, path, headers, body, contentLength);
            HttpResponse response = new HttpResponse(out);
            // URLSession uploads send Expect: 100-continue and wait for this
            // interim reply before sending the body; without it the body never
            // arrives and the read times out.
            String expect = null;
            for (Map.Entry<String, String> h : headers.entrySet()) {
                if ("Expect".equalsIgnoreCase(h.getKey())) {
                    expect = h.getValue();
                    break;
                }
            }
            if (expect != null && expect.equalsIgnoreCase("100-continue")) {
                out.write("HTTP/1.1 100 Continue\r\n\r\n".getBytes(StandardCharsets.US_ASCII));
                out.flush();
            }

            String required = authToken;
            if (required != null && !required.isEmpty()
                    && !HttpAuth.matches(required, headers.get(HttpAuth.HEADER))) {
                Log.w(tag, "rejected unauthenticated " + method + " " + path);
                response.sendText(401, "Unauthorized", "Unauthorized\n");
                return;
            }

            TransferRoutes.Handler handler = routes.find(method, path);
            if (handler == null) {
                if ("GET".equalsIgnoreCase(method) || "POST".equalsIgnoreCase(method)) {
                    response.sendText(404, "Not Found", "Not Found\n");
                } else {
                    response.sendText(405, "Method Not Allowed", "Method Not Allowed\n");
                }
                return;
            }
            handler.handle(request, response);
        } catch (Exception e) {
            Log.w(tag, "request failed: " + e.getMessage());
        }
    }

    private static void writeHeaders(OutputStream out, int status, String reason,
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

    /** Streams at most the announced body length, then reports EOF. */
    private static final class BoundedInputStream extends FilterInputStream {
        private long remaining;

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

    private static String readLine(BufferedInputStream in) throws Exception {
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

    public synchronized void stop() {
        running = false;
        generation++;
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

    public synchronized int getPort() {
        return port;
    }

    public synchronized boolean isRunning() {
        return running && !sockets.isEmpty() && !sockets.get(0).isClosed();
    }

    private final class HttpResponse implements TransferRoutes.Response {
        private final OutputStream out;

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

        private String reason(int status) {
            switch (status) {
                case 200: return "OK";
                case 206: return "Partial Content";
                default: return "OK";
            }
        }
    }
}
