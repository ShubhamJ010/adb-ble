package in.sj010.adbble.transfer;

import android.util.Log;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.InputStream;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketException;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;

final class MiniHttpServerConnection {
    private final MiniHttpServerTransport transport;

    MiniHttpServerConnection(MiniHttpServerTransport transport) {
        this.transport = transport;
    }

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
                    ? new MiniHttpServerTransport.BoundedInputStream(in, head.contentLength) : in) {
                TransferRoutes.Request request = new TransferRoutes.Request(
                        head.method, head.path, head.headers, body, head.contentLength);
                dispatchRequest(out, head, request);
            }
        } catch (Exception e) {
            Log.w(transport.tag, "request failed: " + e.getMessage());
        }
    }
    private static final class RequestHead {
        String method;
        String path;
        final Map<String, String> headers = new LinkedHashMap<>();
        long contentLength = 0;
    }
    private static RequestHead readRequestHead(BufferedInputStream in) throws Exception {
        String requestLine = MiniHttpServerTransport.readLine(in);
        if (requestLine == null || requestLine.isEmpty()) return null;
        String[] parts = requestLine.split(" ");
        if (parts.length < 2) return null;
        RequestHead head = new RequestHead();
        head.method = parts[0];
        head.path = parts[1];
        String headerLine;
        while ((headerLine = MiniHttpServerTransport.readLine(in)) != null && !headerLine.isEmpty()) {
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
        MiniHttpServerTransport.HttpResponse response = new MiniHttpServerTransport.HttpResponse(out);
        writeContinueIfExpected(out, head.headers);
        String required = transport.authToken;
        if (required != null && !required.isEmpty()
                && !HttpAuth.matches(required, head.headers.get(HttpAuth.HEADER))) {
            Log.w(transport.tag, "rejected unauthenticated " + head.method + " " + head.path);
            response.sendText(401, "Unauthorized", "Unauthorized\n");
            return;
        }
        TransferRoutes.Handler handler = transport.routes.find(head.method, head.path);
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
        while (transport.running && transport.generation.get() == expectedGen && !listener.isClosed()) {
            try {
                Socket client = listener.accept(); // NOPMD - closed by handleClient's try-with-resources
                consecutiveErrors = 0;
                client.setSoTimeout(MiniHttpServerTransport.CLIENT_READ_TIMEOUT_MS);
                ExecutorService executor = transport.pool;
                if (executor != null && transport.generation.get() == expectedGen) {
                    executor.execute(() -> handleClient(client));
                } else {
                    client.close();
                }
            } catch (Exception e) {
                if (!transport.running || transport.generation.get() != expectedGen || listener.isClosed()) break;
                String msg = e.getMessage();
                if (e instanceof SocketException && msg != null && msg.toLowerCase(java.util.Locale.US).contains("socket closed")) break;
                if (++consecutiveErrors >= MiniHttpServerTransport.MAX_ACCEPT_ERRORS) {
                    Log.e(transport.tag, "accept failed repeatedly, stopping loop: " + msg);
                    break;
                }
                Log.w(transport.tag, "accept failed: " + msg);
            }
        }
    }
}
