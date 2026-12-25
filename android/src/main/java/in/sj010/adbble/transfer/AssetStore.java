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
public final class AssetStore {
    private static final String TAG = "AssetStore";
    private static final int MAX_ICONS_PER_BUNDLE = 10;
    private static final int ICON_SIZE_PX = 128;

    public static final class Asset {
        public final String mimeType;
        public final byte[] bytes;

        Asset(String mimeType, byte[] bytes) {
            this.mimeType = mimeType;
            this.bytes = bytes;
        }
    }

    public static final class AppIconData {
        public final byte[] png;
        public final String label;
        public final long versionCode;

        AppIconData(byte[] png, String label, long versionCode) {
            this.png = png;
            this.label = label;
            this.versionCode = versionCode;
        }
    }

    private final Context context;
    private volatile String cachedAppListVersion;
    private volatile byte[] cachedAppListJson;

    public AssetStore(Context context) {
        this.context = context.getApplicationContext();
    }

    /** Clears the cached launcher app list after a package install, update, or removal. */
    public synchronized void invalidateAppList() {
        cachedAppListVersion = null;
        cachedAppListJson = null;
    }

    /** Resolves an `/app/*` request path, or null when unknown/missing. */
    public Asset resolve(String path) {
        if (path == null) return null;
        try {
            if (path.startsWith("/app/icons")) return iconsBundle(path);
            if (path.startsWith("/app/icon")) return singleIcon(path);
            if (path.startsWith("/app/notif-image")) {
                return resolveLazyAsset(path, "key", "notif_images", ".jpg", "image/jpeg",
                        key -> {
                            NotificationForwarder nf = NotificationForwarder.getInstance();
                            if (nf != null) nf.materializeNotifImage(key);
                        });
            }
            if (path.startsWith("/app/contact-photo")) {
                return resolveLazyAsset(path, "hash", "contact_photos", ".webp", "image/webp",
                        hash -> {
                            NotificationForwarder nf = NotificationForwarder.getInstance();
                            if (nf != null) nf.materializeContactPhoto(hash);
                        });
            }
            if (path.startsWith("/app/album-art")) {
                return resolveLazyAsset(path, "hash", "album_art", ".jpg", "image/jpeg",
                        hash -> {
                            NotificationForwarder nf = NotificationForwarder.getInstance();
                            if (nf != null) nf.materializeAlbumArt(hash);
                        });
            }
        } catch (Throwable t) {
            Log.w(TAG, "asset resolve failed for " + path, t);
        }
        return null;
    }

    /** Registers the `/app/*` routes on the shared transport table. */
    public void registerRoutes(TransferRoutes routes) {
        routes.route("GET", "/app/", (req, res) -> serve(req.path, res));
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

    private void serveAppList(String path, TransferRoutes.Response response) throws Exception {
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

    private void buildAppListCache() {
        PackageManager pm = context.getPackageManager();
        Intent main = new Intent(Intent.ACTION_MAIN);
        main.addCategory(Intent.CATEGORY_LAUNCHER);
        Map<String, JSONObject> byPkg = new LinkedHashMap<>();
        try {
            List<ResolveInfo> resolved = pm.queryIntentActivities(main, 0);
            for (ResolveInfo ri : resolved) {
                if (ri.activityInfo == null || ri.activityInfo.packageName == null) continue;
                String pkg = ri.activityInfo.packageName;
                if (pkg.isEmpty() || pkg.equals(context.getPackageName()) || byPkg.containsKey(pkg)) continue;
                String label = pkg;
                long ver = 0;
                try {
                    PackageInfo pi = pm.getPackageInfo(pkg, 0);
                    ver = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
                            ? pi.getLongVersionCode() : pi.versionCode;
                    ApplicationInfo ai = pi.applicationInfo;
                    if (ai != null) {
                        CharSequence cs = pm.getApplicationLabel(ai);
                        if (cs != null && cs.length() > 0) label = cs.toString();
                    }
                } catch (Throwable ignored) {
                }
                JSONObject item = new JSONObject();
                item.put("p", pkg);
                item.put("l", label);
                item.put("iv", ver);
                byPkg.put(pkg, item);
            }
        } catch (Throwable t) {
            Log.w(TAG, "launcher app list failed", t);
        }

        List<JSONObject> sorted = new ArrayList<>(byPkg.values());
        sorted.sort(Comparator.comparing(o -> o.optString("l", "").toLowerCase(java.util.Locale.ROOT)));
        JSONArray apps = new JSONArray();
        long hash = 1469598103934665603L;
        for (JSONObject item : sorted) {
            apps.put(item);
            String sig = item.optString("p") + "|" + item.optString("l") + "|" + item.optLong("iv");
            for (int i = 0; i < sig.length(); i++) {
                hash ^= sig.charAt(i);
                hash *= 1099511628211L;
            }
        }
        String version = Long.toHexString(hash);
        JSONObject root = new JSONObject();
        try {
            root.put("v", version);
            root.put("apps", apps);
        } catch (Throwable t) {
            Log.w(TAG, "failed serializing app list", t);
        }
        cachedAppListVersion = version;
        cachedAppListJson = root.toString().getBytes(StandardCharsets.UTF_8);
    }

    private Asset iconsBundle(String path) {
        String pkgsParam = queryParam(path, "pkgs");
        if (pkgsParam == null || pkgsParam.isEmpty()) return null;
        return new Asset("application/octet-stream",
                buildIconSpriteBundle(pkgsParam.split(",")));
    }

    private Asset singleIcon(String path) {
        String pkg = queryParam(path, "pkg");
        if (pkg == null || pkg.isEmpty()) return null;
        AppIconData icon = extractAppIcon(pkg);
        return icon != null ? new Asset("image/png", icon.png) : null;
    }

    private Asset resolveLazyAsset(String path, String param, String subDir, String ext,
                                   String mime, Consumer<String> materializer) {
        String key = safeKey(queryParam(path, param));
        if (key == null) return null;
        File file = new File(new File(context.getCacheDir(), subDir), key + ext);
        if (!file.exists() && materializer != null) {
            materializer.accept(key);
        }
        if (!file.exists()) return null;
        try {
            return new Asset(mime, readFileBytes(file));
        } catch (Exception e) {
            return null;
        }
    }

    /** Rejects path traversal and separators coming off the wire. */
    public static String safeKey(String raw) {
        if (raw == null || raw.isEmpty() || raw.contains("..") || raw.contains("/")) return null;
        return raw;
    }

    private static String queryParam(String path, String name) {
        int q = path.indexOf('?');
        if (q < 0) return null;
        for (String pair : path.substring(q + 1).split("&")) {
            int eq = pair.indexOf('=');
            if (eq <= 0) continue;
            if (!name.equals(pair.substring(0, eq))) continue;
            String raw = pair.substring(eq + 1);
            try {
                return java.net.URLDecoder.decode(raw,
                        java.nio.charset.StandardCharsets.UTF_8.name());
            } catch (Exception e) {
                return raw;
            }
        }
        return null;
    }

    /** Renders an Android app icon (adaptive or legacy) into a 128x128 PNG on demand. */
    public AppIconData extractAppIcon(String pkg) {
        if (pkg == null || pkg.isEmpty()) return null;
        try {
            PackageManager pm = context.getPackageManager();
            PackageInfo pi = pm.getPackageInfo(pkg, 0);
            long ver = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
                    ? pi.getLongVersionCode() : pi.versionCode;
            String label = pkg;
            ApplicationInfo ai = pi.applicationInfo;
            if (ai != null) {
                CharSequence cs = pm.getApplicationLabel(ai);
                if (cs != null && cs.length() > 0) label = cs.toString();
            }
            Drawable d = pm.getApplicationIcon(pkg);
            Bitmap bmp = Bitmap.createBitmap(ICON_SIZE_PX, ICON_SIZE_PX, Bitmap.Config.ARGB_8888);
            try {
                Canvas canvas = new Canvas(bmp);
                d.setBounds(0, 0, ICON_SIZE_PX, ICON_SIZE_PX);
                d.draw(canvas);
                ByteArrayOutputStream baos = new ByteArrayOutputStream();
                bmp.compress(Bitmap.CompressFormat.PNG, 90, baos);
                return new AppIconData(baos.toByteArray(), label, ver);
            } finally {
                bmp.recycle();
            }
        } catch (Throwable t) {
            return null;
        }
    }

    /**
     * Packs multiple app icons into one sprite bundle:
     * [magic:"ICNB" 4B][count:2B BE] ([pkgLen:1B][pkg UTF-8][ver:4B BE][pngLen:4B BE][png])*
     */
    public byte[] buildIconSpriteBundle(String[] pkgs) {
        try {
            ByteArrayOutputStream entries = new ByteArrayOutputStream();
            int count = 0;
            for (String raw : pkgs) {
                String pkg = raw == null ? "" : raw.trim();
                if (pkg.isEmpty()) continue;
                AppIconData icon = extractAppIcon(pkg);
                if (icon == null) continue;
                byte[] pkgBytes = pkg.getBytes(java.nio.charset.StandardCharsets.UTF_8);
                if (pkgBytes.length > 255) continue;
                entries.write(pkgBytes.length & 0xFF);
                entries.write(pkgBytes);
                writeInt(entries, (int) icon.versionCode);
                writeInt(entries, icon.png.length);
                entries.write(icon.png);
                if (++count >= MAX_ICONS_PER_BUNDLE) break;
            }
            ByteArrayOutputStream out = new ByteArrayOutputStream(6 + entries.size());
            out.write('I');
            out.write('C');
            out.write('N');
            out.write('B');
            out.write((count >>> 8) & 0xFF);
            out.write(count & 0xFF);
            entries.writeTo(out);
            return out.toByteArray();
        } catch (Throwable t) {
            return new byte[]{'I', 'C', 'N', 'B', 0, 0};
        }
    }

    private static void writeInt(ByteArrayOutputStream out, int value) {
        out.write((value >>> 24) & 0xFF);
        out.write((value >>> 16) & 0xFF);
        out.write((value >>> 8) & 0xFF);
        out.write(value & 0xFF);
    }

    public static byte[] readFileBytes(File f) throws Exception {
        byte[] buf = new byte[(int) f.length()];
        try (FileInputStream fis = new FileInputStream(f)) {
            int off = 0;
            while (off < buf.length) {
                int read = fis.read(buf, off, buf.length - off);
                if (read <= 0) break;
                off += read;
            }
        }
        return buf;
    }
}
