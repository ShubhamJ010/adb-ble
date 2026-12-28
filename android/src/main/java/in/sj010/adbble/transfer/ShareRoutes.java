package in.sj010.adbble.transfer;

import in.sj010.adbble.FileOps;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/**
 * `GET /share` (manifest) and `GET /share/<id>` (bytes) on the existing
 * {@link FsServer} listener (ADR-008). Same port, same Bearer token, no second
 * server; a downloaded item is removed so a single slot never accumulates.
 */
final class ShareRoutes {
    private final ShareStore store;
    private final Runnable beginTransfer;
    private final Runnable endTransfer;

    ShareRoutes(ShareStore store, Runnable beginTransfer, Runnable endTransfer) {
        this.store = store;
        this.beginTransfer = beginTransfer;
        this.endTransfer = endTransfer;
    }

    void register(TransferRoutes routes) {
        routes.route("GET", "/share/", this::serveFile);
        routes.route("GET", "/share", (req, res) -> serveManifest(res));
        routes.route("DELETE", "/share/", this::deleteFile);
    }

    private void serveManifest(TransferRoutes.Response res) throws Exception {
        res.send(200, "OK", "application/json",
                store.manifestJson().getBytes(StandardCharsets.UTF_8));
    }

    private void serveFile(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        String id = idOf(req.path);
        ShareStore.Item item = id != null ? store.find(id) : null;
        File file = item != null ? new File(item.path) : null;
        if (file == null || !file.isFile()) {
            res.send(404, "Not Found", "text/plain", "Not Found\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        // Keeps the listener from idling out mid-transfer on a slow link.
        beginTransfer.run();
        store.beginServe();
        try {
            long length = file.length();
            try (InputStream in = new FileInputStream(file)) {
                res.sendStream(
                        item.mime != null ? item.mime : "application/octet-stream",
                        length,
                        new ProgressStream(in, store)
                );
            }
            // Reached only when the whole body made it out: a dropped Wi-Fi link
            // throws before this and keeps the share for another try.
            store.remove(item.id);
        } finally {
            store.endServe();
            endTransfer.run();
        }
    }

    private void deleteFile(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        String id = idOf(req.path);
        if (id != null) store.remove(id);
        res.send(204, "No Content", "text/plain", new byte[0]);
    }

    /** `/share/ab12cd34` -> `ab12cd34`, ignoring any query string. */
    private static String idOf(String path) {
        if (path == null) return null;
        int start = path.indexOf("/share/");
        if (start < 0) return null;
        start += "/share/".length();
        int end = path.indexOf('?', start);
        String id = end >= 0 ? path.substring(start, end) : path.substring(start);
        return id.isEmpty() ? null : id;
    }

    /**
     * Counts bytes for the ongoing notification and aborts the body when the
     * user taps Cancel, without buffering anything extra.
     */
    private static final class ProgressStream extends InputStream {
        private final InputStream in;
        private final ShareStore store;

        ProgressStream(InputStream in, ShareStore store) {
            this.in = in;
            this.store = store;
        }

        @Override
        public int read() throws IOException {
            if (store.isCancelRequested()) throw new IOException("share cancelled");
            int value = in.read();
            if (value >= 0) store.addServed(1);
            return value;
        }

        @Override
        public int read(byte[] buffer, int offset, int length) throws IOException {
            if (store.isCancelRequested()) throw new IOException("share cancelled");
            int read = in.read(buffer, offset, length);
            if (read > 0) store.addServed(read);
            return read;
        }

        @Override
        public void close() throws IOException {
            in.close();
        }
    }
}
