package in.sj010.adbble.transfer;

import in.sj010.adbble.IdlePool;

import android.util.Log;

import java.net.InetSocketAddress;
import java.net.ServerSocket;

/**
 * Small dependency-free HTTP/1.1 server for LAN transfer of clipboard images and
 * cached app assets. Routes live in the shared {@link TransferRoutes} table, so
 * the LAN transport and the BLE L2CAP fallback answer the same paths.
 */
public final class MiniHttpServer {
    static final int MAX_ACCEPT_ERRORS = MiniHttpServerTransport.MAX_ACCEPT_ERRORS;
    private final MiniHttpServerTransport transport;
    private final MiniHttpServerConnection connection;

    public MiniHttpServer(String tag, int threadCount, TransferRoutes routes) {
        this.transport = new MiniHttpServerTransport(tag, threadCount, routes);
        this.connection = new MiniHttpServerConnection(this.transport);
    }

    public synchronized void requireToken(String token) {
        transport.requireToken(token);
    }

    public synchronized void stop() {
        transport.stop();
    }

    public synchronized int getPort() {
        return transport.getPort();
    }

    public synchronized boolean isRunning() {
        return transport.isRunning();
    }

    /**
     * Binds one socket per address (a null entry means all interfaces) so a LAN
     * address and loopback can share the port. Later binds fail soft.
     */
    public synchronized int start(String... bindAddresses) {
        if (transport.running && !transport.sockets.isEmpty()) return transport.port;
        String[] targets = bindAddresses.length > 0 ? bindAddresses : new String[]{null};
        transport.running = true;
        final int expectedGen = transport.generation.incrementAndGet();
        transport.pool = IdlePool.fixed(transport.threadCount);
        for (String target : targets) {
            try {
                // Reuse the first socket's ephemeral port for the remaining binds.
                ServerSocket socket = new ServerSocket(); // NOPMD - long-lived listener, closed in stop()
                socket.setReuseAddress(true);
                socket.bind(new InetSocketAddress(MiniHttpServerTransport.resolve(target),
                        transport.sockets.isEmpty() ? 0 : transport.port), 50);
                if (transport.sockets.isEmpty()) transport.port = socket.getLocalPort();
                transport.sockets.add(socket);
                Thread thread = new Thread(() -> connection.acceptLoop(socket, expectedGen),
                        transport.tag + "-accept");
                thread.setDaemon(true);
                thread.start();
                transport.acceptThreads.add(thread);
                Log.i(transport.tag, "listening on " + socket.getInetAddress().getHostAddress()
                        + ":" + transport.port);
            } catch (Throwable t) {
                Log.w(transport.tag, "bind " + target + " failed: " + t.getMessage());
            }
        }
        if (transport.sockets.isEmpty()) {
            Log.e(transport.tag, "failed starting HTTP server: no bindable address");
            stop();
            return 0;
        }
        return transport.port;
    }
}
