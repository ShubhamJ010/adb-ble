package in.sj010.adbble.transfer;

import android.content.Context;

import java.io.File;
import java.io.InputStream;
import java.io.RandomAccessFile;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.LinkedHashMap;

/**
 * Android storage over the shared HTTP routes (ADR-007).
 *
 * Plain file verbs only: the Mac runs the WebDAV server and translates Finder
 * into these calls, so the Android carries no WebDAV XML and no extra thread when
 * nothing is mounted. Root is the whole of `/sdcard`; a MAC must hold the HTTP
 * token, which it learns over CB04.
 */
public final class FsServer {
    public interface Listener {
        /** Fired after the idle timeout stopped the listener. */
        void onIdle();
    }

    public interface TransferListener {
        void onUploadStart(String label, long total, boolean appShare);

        void onUploadProgress(long received, long total);

        void onUploadEnd(boolean stored, String path);
    }

    private final FsServerLifecycle lifecycle;
    private final FsServerReads reads;
    private final FsServerUploads uploads;

    public void setListener(Listener listener) { lifecycle.setListener(listener); }
    public void setTransferListener(TransferListener listener) { lifecycle.setTransferListener(listener); }
    public void cancelIncoming() { lifecycle.cancelIncoming(); }
    public boolean isRunning() { return lifecycle.isRunning(); }
    public void stop() { lifecycle.stop(); }
    public int start() { return reads.start(); }
    public String getIp() { return uploads.getIp(); }
    public int getPort() { return uploads.getPort(); }

    void serveFile(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!lifecycle.beginTransfer(res)) return;
        try {
            File file = lifecycle.resolve(req.query("path"));
            if (file == null) {
                lifecycle.deny(res);
                return;
            }
            if (!file.isFile()) {
                res.send(404, "Not Found", "text/plain", "Not Found\n".getBytes(StandardCharsets.UTF_8));
                return;
            }
            long total = file.length();
            long start = 0;
            long end = total - 1;
            int status = 200;
            String range = req.headers.get("Range");
            if (range != null && range.startsWith("bytes=")) {
                String spec = range.substring("bytes=".length()).split(",")[0].trim();
                int dash = spec.indexOf('-');
                if (dash >= 0) {
                    String from = spec.substring(0, dash).trim();
                    String to = spec.substring(dash + 1).trim();
                    try {
                        start = from.isEmpty() ? Math.max(0, total - Long.parseLong(to)) : Long.parseLong(from);
                        end = to.isEmpty() || from.isEmpty() ? total - 1 : Math.min(Long.parseLong(to), total - 1);
                    } catch (NumberFormatException ignored) {
                        start = 0;
                        end = total - 1;
                    }
                    if (start > end || start >= total) {
                        res.send(416, "Range Not Satisfiable", "text/plain",
                                "Range Not Satisfiable\n".getBytes(StandardCharsets.UTF_8));
                        return;
                    }
                    status = 206;
                }
            }
            long length = end - start + 1;

            Map<String, String> headers = new LinkedHashMap<>();
            headers.put("Content-Type", FsServerUploads.mimeOf(file.getName()));
            headers.put("Accept-Ranges", "bytes");
            if (status == 206) {
                headers.put("Content-Range", "bytes " + start + "-" + end + "/" + total);
            }
            try (RandomAccessFile raf = new RandomAccessFile(file, "r")) {
                // FileChannel.transferTo lets the kernel move pages without a user copy.
                raf.seek(start);
                try (InputStream body = new FsServerUploads.ChannelStream(raf, length)) {
                    res.sendStream(status, headers, length, body);
                }
            }
        } finally {
            lifecycle.endTransfer();
        }
    }
    void registerRoutes(TransferRoutes routes) {
        routes.route("GET", "/fs/list", lifecycle::serveList);
        routes.route("GET", "/fs/stat", lifecycle::serveStat);
        routes.route("GET", "/fs/raw", this::serveFile);
        routes.route("PUT", "/fs/raw", uploads::receiveFile);
        routes.route("DELETE", "/fs/raw", reads::deletePath);
        routes.route("POST", "/fs/mkdir", reads::makeDirectory);
        routes.route("POST", "/fs/move", reads::movePath);
        routes.route("GET", "/dev/info", (req, res) -> reads.serveInfo(res));
    }
    /** Share routes live in another file but share this idle window. */
    void beginShareTransfer() {
        lifecycle.activeTransfers.incrementAndGet();
        lifecycle.scheduleIdleStop();
    }
    void endShareTransfer() {
        lifecycle.endTransfer();
    }
    public FsServer(Context context, TransferRoutes routes) {
        this(context, routes, null);
    }
    public FsServer(Context context, TransferRoutes routes, ShareStore shareStore) {
        Context app = context.getApplicationContext();
        MiniHttpServer server = new MiniHttpServer(FsServerLifecycle.TAG, 4, routes);
        server.requireToken(HttpAuth.token(app));
        this.lifecycle = new FsServerLifecycle(app, server);
        this.reads = new FsServerReads(this.lifecycle);
        this.uploads = new FsServerUploads(this.lifecycle, this.reads);
        registerRoutes(routes);
        if (shareStore != null) {
            // Same listener and token as `/fs/*`: app-to-app shares skip WebDAV
            // entirely but need no second port (ADR-008).
            new ShareRoutes(shareStore, this::beginShareTransfer, this::endShareTransfer).register(routes);
        }
    }
}
