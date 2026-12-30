package in.sj010.adbble.transfer;

import android.content.Context;

import java.nio.charset.StandardCharsets;

/**
 * Single source of truth for the `/app/*` asset routes (app icons, sprite bundles,
 * notification images, contact photos, album art). Both the LAN HTTP server and
 * the BLE L2CAP fallback resolve the same paths here, so the wire contract is
 * defined once.
 */
public final class AssetStore {
    private final AssetStoreCache cache;
    private final AssetStoreIconBundle iconBundle;

    public AssetStore(Context context) {
        this.cache = new AssetStoreCache(context.getApplicationContext());
        this.iconBundle = new AssetStoreIconBundle(this.cache);
    }

    public void invalidateAppList() {
        cache.invalidateAppList();
    }

    public byte[] buildIconSpriteBundle(String[] pkgs) {
        return iconBundle.buildIconSpriteBundle(pkgs);
    }

    public AssetStoreCache.Asset resolve(String path) {
        return iconBundle.resolve(path);
    }

    public static String safeKey(String raw) {
        return AssetStoreCache.safeKey(raw);
    }

    public static byte[] readFileBytes(java.io.File f) throws Exception {
        return AssetStoreCache.readFileBytes(f);
    }

    void serveAppList(String path, TransferRoutes.Response response) throws Exception {
        String version;
        byte[] json;
        synchronized (cache) {
            if (cache.cachedAppListJson == null || cache.cachedAppListVersion == null) {
                iconBundle.buildAppListCache();
            }
            version = cache.cachedAppListVersion;
            json = cache.cachedAppListJson;
        }
        String clientVersion = AssetStoreCache.queryParam(path, "v");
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
        AssetStoreCache.Asset asset = iconBundle.resolve(path);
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
}
