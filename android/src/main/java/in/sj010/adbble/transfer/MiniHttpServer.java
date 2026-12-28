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
public final class MiniHttpServer extends MiniHttpServerConnection {
    /**
     * Binds one socket per address (a null entry means all interfaces) so a LAN
     * address and loopback can share the port. Later binds fail soft.
     */
    public synchronized int start(String... bindAddresses) {
        if (running && !sockets.isEmpty()) return port;
        String[] targets = bindAddresses.length > 0 ? bindAddresses : new String[]{null};
        running = true;
        final int expectedGen = generation.incrementAndGet();
        pool = IdlePool.fixed(threadCount);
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
    public MiniHttpServer(String tag, int threadCount, TransferRoutes routes) {
        this.tag = tag;
        this.threadCount = Math.max(1, threadCount);
        this.routes = routes;
    }
}
