package in.sj010.adbble.transfer;

import android.util.Log;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.URLDecoder;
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
 * cached app assets. Routes are registered by method + path prefix, so one socket
 * can serve every feature instead of each feature opening its own listener.
 */
public final class MiniHttpServer {
    private static final String TAG = "MiniHttpServer";
    private static final int MAX_HEADER_LINE_BYTES = 8 * 1024;

    public interface Handler {
        void handle(Request request, Response response) throws Exception;
    }

    public static final class Request {
        public final String method;
        public final String path;
        public final Map<String, String> headers;
        public final InputStream body;
        public final int contentLength;

        Request(String method, String path, Map<String, String> headers,
                InputStream body, int contentLength) {
            this.method = method;
            this.path = path;
            this.headers = headers;
            this.body = body;
            this.contentLength = contentLength;
        }

        /** Decoded value of a query parameter, or null when absent. */
        public String query(String name) {
            int q = path.indexOf('?');
            if (q < 0) return null;
            for (String pair : path.substring(q + 1).split("&")) {
                int eq = pair.indexOf('=');
                if (eq <= 0) continue;
                if (!name.equals(pair.substring(0, eq))) continue;
                String raw = pair.substring(eq + 1);
                try {
                    return URLDecoder.decode(raw, StandardCharsets.UTF_8.name());
                } catch (Exception e) {
                    return raw;
                }
            }
            return null;
        }
    }

    /** Writes responses; every helper closes the connection afterwards. */
    public static final class Response {
        private final OutputStream out;

        Response(OutputStream out) {
            this.out = out;
        }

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

        public void sendJson(String json) throws Exception {
            send(200, "OK", "application/json", json.getBytes(StandardCharsets.UTF_8));
        }

        /** Streams a known-length payload (e.g. an image) without buffering it. */
        public void sendStream(String mime, long length, Map<String, String> extraHeaders,
                               InputStream data) throws Exception {
            Map<String, String> headers = new LinkedHashMap<>();
            headers.put("Content-Type", mime);
            headers.put("Content-Length", String.valueOf(length));
            if (extraHeaders != null) headers.putAll(extraHeaders);
            writeHeaders(out, 200, "OK", headers);
            byte[] buf = new byte[16384];
            int read;
            while ((read = data.read(buf)) != -1) {
                out.write(buf, 0, read);
            }
            out.flush();
        }
    }

    private static final class Route {
        final String method;
        final String pathPrefix;
        final Handler handler;

        Route(String method, String pathPrefix, Handler handler) {
            this.method = method;
            this.pathPrefix = pathPrefix;
            this.handler = handler;
        }
    }

    private final String tag;
    private final int threadCount;
    private final List<Route> routes = new ArrayList<>();

    private final List<ServerSocket> sockets = new ArrayList<>();
    private final List<Thread> acceptThreads = new ArrayList<>();
    private ExecutorService pool;
    private int port = 0;
    private volatile boolean running = false;
    /** When set, every request must carry {@link #authToken} (header or `t` query). */
    private volatile String authToken;

    public MiniHttpServer(String tag, int threadCount) {
        this.tag = tag;
        this.threadCount = Math.max(1, threadCount);
    }

    /** Registers a handler for one method. Longer prefixes win over shorter ones. */
    public synchronized void route(String method, String pathPrefix, Handler handler) {
        routes.add(new Route(method, pathPrefix, handler));
    }

    /** Requires a matching `X-Phone-Token` header (or `t` query) on every request. */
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
        ThreadPoolExecutor exec = new ThreadPoolExecutor(
                threadCount, threadCount, 60L, TimeUnit.SECONDS, new LinkedBlockingQueue<>());
        exec.allowCoreThreadTimeOut(true);
        pool = exec;
        for (String target : targets) {
            try {
                // Reuse the first socket's ephemeral port for the remaining binds.
                ServerSocket socket = new ServerSocket();
                socket.setReuseAddress(true);
                socket.bind(new InetSocketAddress(resolve(target), sockets.isEmpty() ? 0 : port), 50);
                if (sockets.isEmpty()) port = socket.getLocalPort();
                sockets.add(socket);
                Thread thread = new Thread(() -> acceptLoop(socket), tag + "-accept");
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

    private void acceptLoop(ServerSocket listener) {
        while (running && !listener.isClosed()) {
            try {
                Socket client = listener.accept();
                ExecutorService executor = pool;
                if (executor != null) executor.execute(() -> handleClient(client));
            } catch (Exception e) {
                if (!running) break;
                Log.w(tag, "accept failed: " + e.getMessage());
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
            int contentLength = 0;
            String headerLine;
            while ((headerLine = readLine(in)) != null && !headerLine.isEmpty()) {
                int colon = headerLine.indexOf(':');
                if (colon <= 0) continue;
                String name = headerLine.substring(0, colon).trim();
                String value = headerLine.substring(colon + 1).trim();
                headers.put(name, value);
                if ("Content-Length".equalsIgnoreCase(name)) {
                    try {
                        contentLength = Integer.parseInt(value);
                    } catch (NumberFormatException ignored) {
                    }
                }
            }

            Request request = new Request(method, path, headers, in, contentLength);
            Response response = new Response(out);

            String required = authToken;
            if (required != null && !required.isEmpty() && !isAuthorized(required, request)) {
                Log.w(tag, "rejected unauthenticated " + method + " " + path);
                response.sendText(401, "Unauthorized", "Unauthorized\n");
                return;
            }

            Handler handler = findRoute(method, path);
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

    private static boolean isAuthorized(String required, Request request) {
        String provided = request.headers.get(HttpAuth.HEADER);
        if (provided == null) provided = request.query(HttpAuth.QUERY);
        return HttpAuth.matches(required, provided);
    }

    private Handler findRoute(String method, String path) {
        Route best = null;
        for (Route route : routes) {
            if (!route.method.equalsIgnoreCase(method)) continue;
            if (!path.startsWith(route.pathPrefix)) continue;
            if (best == null || route.pathPrefix.length() > best.pathPrefix.length()) {
                best = route;
            }
        }
        return best != null ? best.handler : null;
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
        for (ServerSocket socket : sockets) {
            try {
                socket.close();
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
}
