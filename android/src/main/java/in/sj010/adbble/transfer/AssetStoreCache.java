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
abstract class AssetStoreCache {
    static final String TAG = "AssetStore";
    static final int MAX_ICONS_PER_BUNDLE = 10;
    static final int ICON_SIZE_PX = 128;
    Context context;
    volatile String cachedAppListVersion;
    volatile byte[] cachedAppListJson;
    /** Clears the cached launcher app list after a package install, update, or removal. */
    public synchronized void invalidateAppList() {
        cachedAppListVersion = null;
        cachedAppListJson = null;
    }
    static String queryParam(String path, String name) {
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
    public static final class Asset {
        public final String mimeType;
        public final byte[] bytes;

        Asset(String mimeType, byte[] bytes) {
            this.mimeType = mimeType;
            this.bytes = bytes;
        }
    }
    Asset singleIcon(String path) {
        String pkg = queryParam(path, "pkg");
        if (pkg == null || pkg.isEmpty()) return null;
        AppIconData icon = extractAppIcon(pkg);
        return icon != null ? new Asset("image/png", icon.png) : null;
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
    /** Rejects path traversal and separators coming off the wire. */
    public static String safeKey(String raw) {
        if (raw == null || raw.isEmpty() || raw.contains("..") || raw.contains("/")) return null;
        return raw;
    }
    Asset resolveLazyAsset(String path, String param, String subDir, String ext,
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
    static void writeInt(ByteArrayOutputStream out, int value) {
        out.write((value >>> 24) & 0xFF);
        out.write((value >>> 16) & 0xFF);
        out.write((value >>> 8) & 0xFF);
        out.write(value & 0xFF);
    }
}
