package in.sj010.adbble.transfer;

import in.sj010.adbble.notify.NotificationForwarder;

import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.os.Build;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

final class AssetStoreIconBundle {
    private final AssetStoreCache cache;

    AssetStoreIconBundle(AssetStoreCache cache) {
        this.cache = cache;
    }

    /**
     * Packs multiple app icons into one sprite bundle:
     * [magic:"ICNB" 4B][count:2B BE] ([pkgLen:1B][pkg UTF-8][ver:4B BE][pngLen:4B BE][png])*
     */
    byte[] buildIconSpriteBundle(String[] pkgs) {
        try {
            ByteArrayOutputStream entries = new ByteArrayOutputStream();
            int count = 0;
            for (String raw : pkgs) {
                String pkg = raw == null ? "" : raw.trim();
                if (pkg.isEmpty()) continue;
                AssetStoreCache.AppIconData icon = cache.extractAppIcon(pkg);
                if (icon == null) continue;
                byte[] pkgBytes = pkg.getBytes(java.nio.charset.StandardCharsets.UTF_8);
                if (pkgBytes.length > 255) continue;
                entries.write(pkgBytes.length & 0xFF);
                entries.write(pkgBytes);
                AssetStoreCache.writeInt(entries, (int) icon.versionCode);
                AssetStoreCache.writeInt(entries, icon.png.length);
                entries.write(icon.png);
                if (++count >= AssetStoreCache.MAX_ICONS_PER_BUNDLE) break;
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
    AssetStoreCache.Asset iconsBundle(String path) {
        String pkgsParam = AssetStoreCache.queryParam(path, "pkgs");
        if (pkgsParam == null || pkgsParam.isEmpty()) return null;
        return new AssetStoreCache.Asset("application/octet-stream",
                buildIconSpriteBundle(pkgsParam.split(",")));
    }
    /** Resolves an `/app/*` request path, or null when unknown/missing. */
    AssetStoreCache.Asset resolve(String path) {
        if (path == null) return null;
        try {
            if (path.startsWith("/app/icons")) return iconsBundle(path);
            if (path.startsWith("/app/icon")) return cache.singleIcon(path);
            if (path.startsWith("/app/notif-image")) {
                return cache.resolveLazyAsset(path, "key", "notif_images", ".jpg", "image/jpeg",
                        key -> {
                            NotificationForwarder nf = NotificationForwarder.getInstance();
                            if (nf != null) nf.materializeNotifImage(key);
                        });
            }
            if (path.startsWith("/app/contact-photo")) {
                return cache.resolveLazyAsset(path, "hash", "contact_photos", ".webp", "image/webp",
                        hash -> {
                            NotificationForwarder nf = NotificationForwarder.getInstance();
                            if (nf != null) nf.materializeContactPhoto(hash);
                        });
            }
            if (path.startsWith("/app/album-art")) {
                return cache.resolveLazyAsset(path, "hash", "album_art", ".jpg", "image/jpeg",
                        hash -> {
                            NotificationForwarder nf = NotificationForwarder.getInstance();
                            if (nf != null) nf.materializeAlbumArt(hash);
                        });
            }
        } catch (Throwable t) {
            Log.w(AssetStoreCache.TAG, "asset resolve failed for " + path, t);
        }
        return null;
    }
    void buildAppListCache() {
        PackageManager pm = cache.context.getPackageManager();
        Intent main = new Intent(Intent.ACTION_MAIN);
        main.addCategory(Intent.CATEGORY_LAUNCHER);
        Map<String, JSONObject> byPkg = new LinkedHashMap<>();
        try {
            List<ResolveInfo> resolved = pm.queryIntentActivities(main, 0);
            for (ResolveInfo ri : resolved) {
                if (ri.activityInfo == null || ri.activityInfo.packageName == null) continue;
                String pkg = ri.activityInfo.packageName;
                if (pkg.isEmpty() || pkg.equals(cache.context.getPackageName()) || byPkg.containsKey(pkg)) continue;
                byPkg.put(pkg, buildAppListItem(pm, pkg));
            }
        } catch (Throwable t) {
            Log.w(AssetStoreCache.TAG, "launcher app list failed", t);
        }

        List<JSONObject> sorted = new ArrayList<>(byPkg.values());
        sorted.sort(Comparator.comparing(o -> o.optString("l", "").toLowerCase(java.util.Locale.ROOT)));
        JSONArray apps = new JSONArray();
        long hash = 1469598103934665603L;
        for (JSONObject item : sorted) {
            apps.put(item);
            hash = hashListItem(item, hash);
        }
        String version = Long.toHexString(hash);
        JSONObject root = new JSONObject();
        try {
            root.put("v", version);
            root.put("apps", apps);
        } catch (Throwable t) {
            Log.w(AssetStoreCache.TAG, "failed serializing app list", t);
        }
        cache.cachedAppListVersion = version;
        cache.cachedAppListJson = root.toString().getBytes(StandardCharsets.UTF_8);
    }
    private JSONObject buildAppListItem(PackageManager pm, String pkg) throws Exception {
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
        return item;
    }
    private static long hashListItem(JSONObject item, long hash) {
        String sig = item.optString("p") + "|" + item.optString("l") + "|" + item.optLong("iv");
        for (int i = 0; i < sig.length(); i++) {
            hash ^= sig.charAt(i);
            hash *= 1099511628211L;
        }
        return hash;
    }
}
