package in.sj010.adbble.transfer;

import java.io.InputStream;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * One route table and payload contract shared by the LAN HTTP and BLE L2CAP
 * transports, so a path is registered (and answered) once instead of twice.
 */
public final class TransferRoutes {

    public interface Response {
        void send(int status, String reason, String mime, byte[] body) throws Exception;

        /** Streams a known-length payload (e.g. an image) without buffering it. */
        void sendStream(String mime, long length, InputStream data) throws Exception;

        /**
         * Range-capable variant used by the file server. Transports that cannot
         * carry status or extra headers (BLE L2CAP) fall back to a plain stream.
         */
        default void sendStream(int status, Map<String, String> headers, long length, InputStream data)
                throws Exception {
            sendStream(headers.get("Content-Type"), length, data);
        }
    }

    public interface Handler {
        void handle(Request request, Response response) throws Exception;
    }

    public static final class Request {
        public final String method;
        public final String path;
        public final Map<String, String> headers;
        public final InputStream body;
        public final long contentLength;

        public Request(String method, String path, Map<String, String> headers,
                       InputStream body, long contentLength) {
            this.method = method;
            this.path = path;
            this.headers = headers != null ? headers : new LinkedHashMap<>();
            this.body = body;
            this.contentLength = contentLength;
        }

        /** Decoded value of a query parameter, or null when absent. */
        public String query(String name) {
            int q = path != null ? path.indexOf('?') : -1;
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

    private final List<Route> routes = new ArrayList<>();

    /** Registers a handler for one method. Longer prefixes win over shorter ones. */
    public synchronized void route(String method, String pathPrefix, Handler handler) {
        routes.add(new Route(method, pathPrefix, handler));
    }

    public synchronized Handler find(String method, String path) {
        Route best = null;
        for (Route route : routes) {
            if (!route.method.equalsIgnoreCase(method)) continue;
            if (path == null || !path.startsWith(route.pathPrefix)) continue;
            if (best == null || route.pathPrefix.length() > best.pathPrefix.length()) {
                best = route;
            }
        }
        return best != null ? best.handler : null;
    }
}
