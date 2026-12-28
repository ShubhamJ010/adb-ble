package in.sj010.adbble.transfer;

import in.sj010.adbble.FileOps;

import android.app.ActivityManager;
import android.content.Context;
import android.media.MediaScannerConnection;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.os.Looper;
import android.os.StatFs;
import android.os.SystemClock;
import android.util.Log;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.LinkedHashMap;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Android storage over the shared HTTP routes (ADR-007).
 *
 * Plain file verbs only: the Mac runs the WebDAV server and translates Finder
 * into these calls, so the Android carries no WebDAV XML and no extra thread when
 * nothing is mounted. Root is the whole of `/sdcard`; a MAC must hold the HTTP
 * token, which it learns over CB04.
 */
public final class FsServer extends FsServerUploads {
    void serveFile(TransferRoutes.Request req, TransferRoutes.Response res) throws Exception {
        if (!beginTransfer(res)) return;
        try {
            File file = resolve(req.query("path"));
            if (file == null) {
                deny(res);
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
            headers.put("Content-Type", mimeOf(file.getName()));
            headers.put("Accept-Ranges", "bytes");
            if (status == 206) {
                headers.put("Content-Range", "bytes " + start + "-" + end + "/" + total);
            }
            try (RandomAccessFile raf = new RandomAccessFile(file, "r")) {
                // FileChannel.transferTo lets the kernel move pages without a user copy.
                raf.seek(start);
                try (InputStream body = new ChannelStream(raf, length)) {
                    res.sendStream(status, headers, length, body);
                }
            }
        } finally {
            endTransfer();
        }
    }
    void registerRoutes(TransferRoutes routes) {
        routes.route("GET", "/fs/list", this::serveList);
        routes.route("GET", "/fs/stat", this::serveStat);
        routes.route("GET", "/fs/raw", this::serveFile);
        routes.route("PUT", "/fs/raw", this::receiveFile);
        routes.route("DELETE", "/fs/raw", this::deletePath);
        routes.route("POST", "/fs/mkdir", this::makeDirectory);
        routes.route("POST", "/fs/move", this::movePath);
        routes.route("GET", "/dev/info", (req, res) -> serveInfo(res));
    }
    /** Share routes live in another file but share this idle window. */
    void beginShareTransfer() {
        activeTransfers.incrementAndGet();
        scheduleIdleStop();
    }
    void endShareTransfer() {
        endTransfer();
    }
    public FsServer(Context context, TransferRoutes routes) {
        this(context, routes, null);
    }
    public FsServer(Context context, TransferRoutes routes, ShareStore shareStore) {
        this.context = context.getApplicationContext();
        this.server = new MiniHttpServer(TAG, 4, routes);
        this.server.requireToken(HttpAuth.token(this.context));
        registerRoutes(routes);
        if (shareStore != null) {
            // Same listener and token as `/fs/*`: app-to-app shares skip WebDAV
            // entirely but need no second port (ADR-008).
            new ShareRoutes(shareStore, this::beginShareTransfer, this::endShareTransfer).register(routes);
        }
    }
}
