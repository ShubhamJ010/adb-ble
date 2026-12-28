package in.sj010.adbble.usage;

import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;

import android.app.AppOpsManager;
import android.app.usage.UsageEvents;
import android.app.usage.UsageStats;
import android.app.usage.UsageStatsManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.provider.Settings;
import android.text.TextUtils;
import android.util.Log;

import org.json.JSONObject;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Ranks top-5 launchable Android apps by CTR-weighted notification interaction score
 * (phone clicks, Mac inline replies/mark-reads, post-notification app opens,
 * penalized by manual dismissals/clear-alls and spam volume) with 7-day decay,
 * interactive cold-start seeding (no launch-count bias), and pin/mute overrides.
 */
abstract class UsageTrackerModel {
    static final String TAG = "UsageTracker";
    static final String PREFS_NAME = "adbble_notif_prefs";
    static final String KEY_STATS_VERSION = "stats_version";
    static final int STATS_VERSION = 3;
    static final String KEY_TOP_PKGS = "top_pkgs";
    static final String KEY_TOP_PKGS_ORDERED = "top_pkgs_ordered";
    static final String KEY_INTERACTION_STATS = "interaction_stats_json";
    static final String KEY_PINNED_PKGS = "pinned_pkgs";
    static final String KEY_LAST_REFRESH_MS = "last_refresh_ms";
    static final String KEY_LAST_DECAY_MS = "last_decay_ms";
    static final String KEY_LAST_EVENTS_SCAN_MS = "last_events_scan_ms";
    static final String KEY_MAX_TOP_APPS = "max_top_apps";
    static final long REFRESH_INTERVAL_MS = 6L * 60 * 60 * 1000;
    static final long WEEKLY_WINDOW_MS = 7L * 24 * 60 * 60 * 1000;
    static final long POST_OPEN_MIN_MS = 1_500L;
    static final long POST_OPEN_MAX_MS = 45_000L;
    static final int MAX_TRACKED_PKGS = 120;
    public static final int DEFAULT_MAX_TOP_APPS = 5;
    static final int MIN_TOP_APPS = 0;
    static final int MAX_TOP_APPS_CAP = 12;
    Context context;
    SharedPreferences prefs;
    final Handler handler = new Handler(Looper.getMainLooper());
    final Runnable flushRunnable = this::flushStatsIfDirty;
    static final long STATS_FLUSH_DEBOUNCE_MS = 5_000L;
    boolean statsDirty = false;
    final List<AppEntry> currentApps = new ArrayList<>();
    final Map<Integer, String> hashToPkg = new HashMap<>();
    final Map<String, PkgStat> statsMap = new HashMap<>();
    Set<String> launchableCache = new HashSet<>();
    volatile int maxTopApps;
    static int clampMaxApps(int n) {
        return Math.max(MIN_TOP_APPS, Math.min(MAX_TOP_APPS_CAP, n));
    }
    public synchronized int getMaxTopApps() {
        return maxTopApps;
    }
    public static final class AppEntry {
        public final int hash;
        public final String pkg;
        public final String label;
        public final long versionCode;
        public final long foregroundMinutes;
        public final int interactions;
        public final int score;
        public final boolean enabled;
        public final boolean pinned;

        public AppEntry(int hash, String pkg, String label, long versionCode,
                        long foregroundMinutes, int interactions, int score,
                        boolean enabled, boolean pinned) {
            this.hash = hash;
            this.pkg = pkg;
            this.label = label;
            this.versionCode = versionCode;
            this.foregroundMinutes = foregroundMinutes;
            this.interactions = interactions;
            this.score = score;
            this.enabled = enabled;
            this.pinned = pinned;
        }

        public Map<String, Object> toCborMap() {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("h", hash);
            m.put("pkg", pkg);
            m.put("label", label);
            m.put("iv", versionCode);
            m.put("min", foregroundMinutes);
            m.put("ix", interactions);
            m.put("sc", score);
            m.put("on", enabled);
            m.put("pin", pinned);
            return m;
        }
    }
    public synchronized List<AppEntry> getTopApps() {
        return new ArrayList<>(currentApps);
    }
    static final class PkgStat {
        int rawPoints;
        int posts;
        int interactions;
        int dismisses;
        boolean interactiveHint;
        long foregroundMinutes;
        long lastPostMs;
        long lastUpdatedMs;

        int effectiveScore() {
            int base = Math.max(0, rawPoints);
            if (interactions <= 0) {
                // Zero-click apps stay capped so they cannot beat real interacted apps
                return Math.min(3, base);
            }
            double ctr = Math.min(1.0, (double) interactions / Math.max(1, posts > 0 ? posts : interactions));
            double multiplier = 0.25 + 0.75 * ctr;
            int weighted = (int) Math.round(base * multiplier);
            if (interactiveHint) weighted += 2;
            return Math.max(1, weighted);
        }

        double ctr() {
            if (interactions <= 0) return 0.0;
            return Math.min(1.0, (double) interactions / Math.max(1, posts > 0 ? posts : interactions));
        }

        JSONObject toJson() throws Exception {
            JSONObject o = new JSONObject();
            o.put("rp", rawPoints);
            o.put("ps", posts);
            o.put("ix", interactions);
            o.put("dm", dismisses);
            o.put("ih", interactiveHint);
            o.put("min", foregroundMinutes);
            o.put("lp", lastPostMs);
            o.put("lu", lastUpdatedMs);
            return o;
        }

        static PkgStat fromJson(JSONObject o) {
            PkgStat s = new PkgStat();
            if (o != null) {
                s.rawPoints = o.optInt("rp", o.optInt("sc", 0));
                s.posts = o.optInt("ps", 0);
                s.interactions = o.optInt("ix", 0);
                s.dismisses = o.optInt("dm", 0);
                s.interactiveHint = o.optBoolean("ih", false);
                s.foregroundMinutes = o.optLong("min", 0L);
                s.lastPostMs = o.optLong("lp", 0L);
                s.lastUpdatedMs = o.optLong("lu", 0L);
            }
            return s;
        }
    }
    void rebuildEntries(List<String> pkgs) {
        currentApps.clear();
        hashToPkg.clear();
        Set<String> pinned = prefs.getStringSet(KEY_PINNED_PKGS, Collections.emptySet());
        PackageManager pm = context.getPackageManager();

        for (String pkg : pkgs) {
            if (pkg == null || pkg.isEmpty()) continue;
            String label = pkg;
            long ver = 1;
            try {
                PackageInfo pi = pm.getPackageInfo(pkg, 0);
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                    ver = pi.getLongVersionCode();
                } else {
                    ver = pi.versionCode;
                }
                ApplicationInfo ai = pi.applicationInfo;
                if (ai != null) {
                    CharSequence cs = pm.getApplicationLabel(ai);
                    if (cs != null && cs.length() > 0) label = cs.toString();
                }
            } catch (PackageManager.NameNotFoundException ignored) {}

            int hash = CborCodec.appHash16(pkg);
            PkgStat st = statsMap.get(pkg);
            long mins = st != null ? st.foregroundMinutes : 0L;
            int ix = st != null ? st.interactions : 0;
            int sc = st != null ? st.effectiveScore() : 0;
            boolean isPinned = pinned.contains(pkg);
            currentApps.add(new AppEntry(hash, pkg, label, ver, mins, ix, sc, true, isPinned));
            hashToPkg.put(hash, pkg);
        }
    }
    void persistRanking(List<String> ranked) {
        prefs.edit()
                .putInt(KEY_STATS_VERSION, STATS_VERSION)
                .putString(KEY_TOP_PKGS_ORDERED, TextUtils.join(",", ranked))
                .putStringSet(KEY_TOP_PKGS, new HashSet<>(ranked))
                .apply();
    }
    static boolean isGameApp(ApplicationInfo ai) {
        return ai != null && ai.category == ApplicationInfo.CATEGORY_GAME;
    }
    static boolean isLauncherOrSystemUi(String pkg) {
        return "com.android.systemui".equals(pkg)
                || pkg.contains("launcher")
                || "android".equals(pkg)
                || "com.android.settings".equals(pkg);
    }
    Set<String> queryLaunchablePackages() {
        Set<String> out = new HashSet<>();
        try {
            Intent main = new Intent(Intent.ACTION_MAIN);
            main.addCategory(Intent.CATEGORY_LAUNCHER);
            List<ResolveInfo> list = context.getPackageManager().queryIntentActivities(main, 0);
            for (ResolveInfo ri : list) {
                if (ri.activityInfo != null && ri.activityInfo.packageName != null) {
                    out.add(ri.activityInfo.packageName);
                }
            }
        } catch (Throwable ignored) {}
        return out;
    }
    boolean isEligiblePackage(String pkg) {
        if (pkg == null || pkg.isEmpty() || pkg.equals(context.getPackageName())) return false;
        if (isLauncherOrSystemUi(pkg)) return false;
        if (launchableCache.isEmpty()) {
            launchableCache = queryLaunchablePackages();
        }
        return launchableCache.isEmpty() || launchableCache.contains(pkg);
    }
    void persistStats() {
        statsDirty = false;
        handler.removeCallbacks(flushRunnable);
        try {
            JSONObject root = new JSONObject();
            for (Map.Entry<String, PkgStat> e : statsMap.entrySet()) {
                root.put(e.getKey(), e.getValue().toJson());
            }
            prefs.edit()
                    .putInt(KEY_STATS_VERSION, STATS_VERSION)
                    .putString(KEY_INTERACTION_STATS, root.toString())
                    .apply();
        } catch (Throwable t) {
            Log.w(TAG, "Failed persisting interaction stats", t);
        }
    }
    public synchronized void flushStatsIfDirty() {
        handler.removeCallbacks(flushRunnable);
        if (!statsDirty) return;
        statsDirty = false;
        persistStats();
    }
}
