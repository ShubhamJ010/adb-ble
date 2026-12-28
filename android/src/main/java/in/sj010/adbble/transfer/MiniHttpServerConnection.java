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
abstract class MiniHttpServerConnection extends MiniHttpServerTransport {
    void handleClient(Socket socket) {
        try (socket;
             BufferedInputStream in = new BufferedInputStream(socket.getInputStream());
             BufferedOutputStream out = new BufferedOutputStream(socket.getOutputStream())) {
            RequestHead head = readRequestHead(in);
            if (head == null) return;
            // Handlers read the body until EOF. HTTP keep-alive leaves the
            // socket open after the body, so cap reads at Content-Length or the
            // handler blocks until its read timeout.
            try (InputStream body = head.contentLength > 0
                    ? new BoundedInputStream(in, head.contentLength) : in) {
                TransferRoutes.Request request = new TransferRoutes.Request(
                        head.method, head.path, head.headers, body, head.contentLength);
                dispatchRequest(out, head, request);
            }
        } catch (Exception e) {
            Log.w(tag, "request failed: " + e.getMessage());
        }
    }
    private static final class RequestHead {
        String method;
        String path;
        final Map<String, String> headers = new LinkedHashMap<>();
        long contentLength = 0;
    }
    private static RequestHead readRequestHead(BufferedInputStream in) throws Exception {
        String requestLine = readLine(in);
        if (requestLine == null || requestLine.isEmpty()) return null;
        String[] parts = requestLine.split(" ");
        if (parts.length < 2) return null;
        RequestHead head = new RequestHead();
        head.method = parts[0];
        head.path = parts[1];
        String headerLine;
        while ((headerLine = readLine(in)) != null && !headerLine.isEmpty()) {
            int colon = headerLine.indexOf(':');
            if (colon <= 0) continue;
            String name = headerLine.substring(0, colon).trim();
            String value = headerLine.substring(colon + 1).trim();
            head.headers.put(name, value);
            if ("Content-Length".equalsIgnoreCase(name)) {
                try {
                    head.contentLength = Long.parseLong(value);
                } catch (NumberFormatException ignored) {
                }
            }
        }
        return head;
    }
    private void dispatchRequest(BufferedOutputStream out, RequestHead head,
                                 TransferRoutes.Request request) throws Exception {
        HttpResponse response = new HttpResponse(out);
        writeContinueIfExpected(out, head.headers);
        String required = authToken;
        if (required != null && !required.isEmpty()
                && !HttpAuth.matches(required, head.headers.get(HttpAuth.HEADER))) {
            Log.w(tag, "rejected unauthenticated " + head.method + " " + head.path);
            response.sendText(401, "Unauthorized", "Unauthorized\n");
            return;
        }
        TransferRoutes.Handler handler = routes.find(head.method, head.path);
        if (handler == null) {
            if ("GET".equalsIgnoreCase(head.method) || "POST".equalsIgnoreCase(head.method)) {
                response.sendText(404, "Not Found", "Not Found\n");
            } else {
                response.sendText(405, "Method Not Allowed", "Method Not Allowed\n");
            }
            return;
        }
        handler.handle(request, response);
    }
    // URLSession uploads send Expect: 100-continue and wait for this interim
    // reply before sending the body; without it the body never arrives and the
    // read times out.
    private static void writeContinueIfExpected(BufferedOutputStream out,
                                                Map<String, String> headers) throws Exception {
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
    }
    void acceptLoop(ServerSocket listener, int expectedGen) {
        int consecutiveErrors = 0;
        while (running && generation.get() == expectedGen && !listener.isClosed()) {
            try {
                Socket client = listener.accept(); // NOPMD - closed by handleClient's try-with-resources
                consecutiveErrors = 0;
                client.setSoTimeout(CLIENT_READ_TIMEOUT_MS);
                ExecutorService executor = pool;
                if (executor != null && generation.get() == expectedGen) {
                    executor.execute(() -> handleClient(client));
                } else {
                    client.close();
                }
            } catch (Exception e) {
                if (!running || generation.get() != expectedGen || listener.isClosed()) break;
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
}
