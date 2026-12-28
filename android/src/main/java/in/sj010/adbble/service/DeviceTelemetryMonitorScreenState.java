package in.sj010.adbble.service;

import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;

import android.Manifest;
import android.app.AppOpsManager;
import android.app.WallpaperColors;
import android.app.WallpaperManager;
import android.app.usage.UsageEvents;
import android.app.usage.UsageStats;
import android.app.usage.UsageStatsManager;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.app.NotificationManager;
import android.content.SharedPreferences;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.media.AudioManager;
import android.os.BatteryManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.Settings;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.Objects;
import java.util.concurrent.Executor;
import java.util.TreeMap;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

import rikka.shizuku.Shizuku;

/**
 * Observes local Android telemetry (battery, charging state, ringer mode,
 * active notification count, device name) using native Android APIs without ADB.
 */
abstract class DeviceTelemetryMonitorScreenState extends DeviceTelemetryMonitorStateDiff {
    void applyScreenState(boolean on) {
        if (screenOn == on) return;
        screenOn = on;
        emitIfChanged();
    }
    void refreshLockedState() {
        android.app.KeyguardManager km =
                (android.app.KeyguardManager) context.getSystemService(Context.KEYGUARD_SERVICE);
        deviceLocked = km != null && km.isKeyguardLocked();
    }
    static String buildUsedSignature(List<Map<String, Object>> apps) {
        StringBuilder sb = new StringBuilder();
        for (Map<String, Object> m : apps) {
            sb.append(m.get("pkg")).append('=').append(m.get("min")).append(';');
        }
        return sb.toString();
    }
    static boolean isLauncherOrSystemUi(String pkg) {
        return "com.android.systemui".equals(pkg)
                || pkg.contains("launcher")
                || "android".equals(pkg)
                || "com.android.settings".equals(pkg);
    }
    Set<String> queryLaunchablePackages(PackageManager pm) {
        Set<String> out = new HashSet<>();
        try {
            Intent main = new Intent(Intent.ACTION_MAIN);
            main.addCategory(Intent.CATEGORY_LAUNCHER);
            List<ResolveInfo> list = pm.queryIntentActivities(main, 0);
            for (ResolveInfo ri : list) {
                if (ri.activityInfo != null && ri.activityInfo.packageName != null) {
                    out.add(ri.activityInfo.packageName);
                }
            }
        } catch (Throwable ignored) {
        }
        return out;
    }
    List<Map<String, Object>> computeTopUsedApps(long now) {
        List<Map<String, Object>> next = new ArrayList<>();
        try {
            UsageStatsManager usm = (UsageStatsManager) context.getSystemService(Context.USAGE_STATS_SERVICE);
            if (usm == null) return next;
            Map<String, Long> totals = queryForegroundTotals(usm, now);
            if (totals.isEmpty()) return next;
            PackageManager pm = context.getPackageManager();
            Set<String> launchable = launchablePackagesFor(pm, now);
            List<Map.Entry<String, Long>> entries = new ArrayList<>(totals.entrySet());
            entries.sort((a, b) -> Long.compare(b.getValue(), a.getValue()));
            for (Map.Entry<String, Long> e : entries) {
                if (next.size() >= 10) break;
                Map<String, Object> m = topAppEntry(pm, e, launchable);
                if (m != null) next.add(m);
            }
        } catch (Throwable ignored) {
        }
        return next;
    }
    private static Map<String, Long> queryForegroundTotals(UsageStatsManager usm, long now) {
        long startWeek = now - 7L * 24 * 60 * 60 * 1000;
        List<UsageStats> stats = usm.queryUsageStats(UsageStatsManager.INTERVAL_WEEKLY, startWeek, now);
        Map<String, Long> totals = new HashMap<>();
        if (stats == null) return totals;
        for (UsageStats us : stats) {
            String pkg = us.getPackageName();
            if (pkg == null || pkg.isEmpty()) continue;
            long fg = us.getTotalTimeInForeground();
            if (fg > 0) totals.put(pkg, totals.getOrDefault(pkg, 0L) + fg);
        }
        return totals;
    }
    private Set<String> launchablePackagesFor(PackageManager pm, long now) {
        if (cachedLaunchablePackages != null && now - launchableQueryMs < LAUNCHABLE_TTL_MS) {
            return cachedLaunchablePackages;
        }
        Set<String> launchable = queryLaunchablePackages(pm);
        cachedLaunchablePackages = launchable;
        launchableQueryMs = now;
        return launchable;
    }
    private Map<String, Object> topAppEntry(PackageManager pm, Map.Entry<String, Long> e,
                                            Set<String> launchable) {
        String pkg = e.getKey();
        if (pkg.equals(context.getPackageName()) || isLauncherOrSystemUi(pkg)) return null;
        if (!launchable.isEmpty() && !launchable.contains(pkg)) return null;
        String label = pkg;
        try {
            ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
            CharSequence cs = pm.getApplicationLabel(ai);
            if (cs != null && cs.length() > 0) label = cs.toString();
        } catch (PackageManager.NameNotFoundException ignored) {
            return null;
        }
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("pkg", pkg);
        m.put("label", label);
        m.put("min", e.getValue() / 60000L);
        return m;
    }
    /**
     * Ranks the 10 most-used launchable apps by foreground time over the last
     * 7 days. Runs on the service worker pool (or under the caller's lock when
     * no executor is set); never polled on a timer.
     */
    void refreshTopUsedAppsLocked(long now) {
        List<Map<String, Object>> next = computeTopUsedApps(now);
        topUsedApps = next;
        cachedUsedSignature = buildUsedSignature(next);
    }
    void putSystemColor(Map<String, Integer> out, String key, int resId) {
        try {
            out.put(key, context.getResources().getColor(resId, null) & 0xFFFFFF);
        } catch (Throwable ignored) {}
    }
    void refreshDndFilter(boolean emit) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        int filter = nf != null ? nf.getCurrentDndFilter()
                : NotificationManager.INTERRUPTION_FILTER_ALL;
        synchronized (this) {
            dndFilter = filter;
        }
        if (emit) {
            emitIfChanged();
        }
    }
}
