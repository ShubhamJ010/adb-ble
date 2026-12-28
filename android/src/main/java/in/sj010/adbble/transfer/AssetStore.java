package in.sj010.adbble.transfer;

import in.sj010.adbble.notify.NotificationForwarder;

import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import android.os.Build;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Consumer;

/**
 * Single source of truth for the `/app/*` asset routes (app icons, sprite bundles,
 * notification images, contact photos, album art). Both the LAN HTTP server and
 * the BLE L2CAP fallback resolve the same paths here, so the wire contract is
 * defined once.
 */
public final class AssetStore extends AssetStoreIconBundle {
    void serveAppList(String path, TransferRoutes.Response response) throws Exception {
        String version;
        byte[] json;
        synchronized (this) {
            if (cachedAppListJson == null || cachedAppListVersion == null) {
                buildAppListCache();
            }
            version = cachedAppListVersion;
            json = cachedAppListJson;
        }
        String clientVersion = queryParam(path, "v");
        if (clientVersion != null && !clientVersion.isEmpty() && clientVersion.equals(version)) {
            response.send(304, "Not Modified", "text/plain", new byte[0]);
            return;
        }
        response.send(200, "OK", "application/json", json);
    }
    /** Transport adapter: writes the resolved asset, 304 for unchanged app list, or a 404. */
    public void serve(String path, TransferRoutes.Response response)
            throws Exception {
        if (path != null && path.startsWith("/app/list")) {
            serveAppList(path, response);
            return;
        }
        Asset asset = resolve(path);
        if (asset == null) {
            response.send(404, "Not Found", "text/plain",
                    "Not found\n".getBytes(StandardCharsets.UTF_8));
            return;
        }
        response.send(200, "OK", asset.mimeType, asset.bytes);
    }
    /** Registers the `/app/*` routes on the shared transport table. */
    public void registerRoutes(TransferRoutes routes) {
        routes.route("GET", "/app/", (req, res) -> serve(req.path, res));
    }
    public AssetStore(Context context) {
        this.context = context.getApplicationContext();
    }
}
