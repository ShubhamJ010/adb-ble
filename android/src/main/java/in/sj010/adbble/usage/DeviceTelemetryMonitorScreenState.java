package in.sj010.adbble.usage;

import in.sj010.adbble.notify.NotificationForwarder;

import android.app.usage.UsageStats;
import android.app.usage.UsageStatsManager;
import android.content.Context;
import android.content.Intent;
import android.app.NotificationManager;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

final class DeviceTelemetryMonitorScreenState {
    private final DeviceTelemetryMonitorState state;
    private final DeviceTelemetryMonitorStateDiff diff;

    DeviceTelemetryMonitorScreenState(DeviceTelemetryMonitorState state,
                                      DeviceTelemetryMonitorStateDiff diff) {
        this.state = state;
        this.diff = diff;
    }

    void applyScreenState(boolean on) {
        if (state.screenOn == on) return;
        state.screenOn = on;
        diff.emitIfChanged();
    }
    void refreshLockedState() {
        android.app.KeyguardManager km =
                (android.app.KeyguardManager) state.context.getSystemService(Context.KEYGUARD_SERVICE);
        state.deviceLocked = km != null && km.isKeyguardLocked();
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
            UsageStatsManager usm = (UsageStatsManager) state.context.getSystemService(Context.USAGE_STATS_SERVICE);
            if (usm == null) return next;
            Map<String, Long> totals = queryForegroundTotals(usm, now);
            if (totals.isEmpty()) return next;
            PackageManager pm = state.context.getPackageManager();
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
        if (state.cachedLaunchablePackages != null && now - state.launchableQueryMs < DeviceTelemetryMonitorState.LAUNCHABLE_TTL_MS) {
            return state.cachedLaunchablePackages;
        }
        Set<String> launchable = queryLaunchablePackages(pm);
        state.cachedLaunchablePackages = launchable;
        state.launchableQueryMs = now;
        return launchable;
    }
    private Map<String, Object> topAppEntry(PackageManager pm, Map.Entry<String, Long> e,
                                            Set<String> launchable) {
        String pkg = e.getKey();
        if (pkg.equals(state.context.getPackageName()) || isLauncherOrSystemUi(pkg)) return null;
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
        state.topUsedApps = next;
        state.cachedUsedSignature = buildUsedSignature(next);
    }
    void putSystemColor(Map<String, Integer> out, String key, int resId) {
        try {
            out.put(key, state.context.getResources().getColor(resId, null) & 0xFFFFFF);
        } catch (Throwable ignored) {}
    }
    void refreshDndFilter(boolean emit) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        int filter = nf != null ? nf.getCurrentDndFilter()
                : NotificationManager.INTERRUPTION_FILTER_ALL;
        synchronized (state) {
            state.dndFilter = filter;
        }
        if (emit) {
            diff.emitIfChanged();
        }
    }
}
