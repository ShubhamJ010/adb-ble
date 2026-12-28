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
abstract class UsageTrackerUsageSignals extends UsageTrackerPersistence {
    void queryUsageSignals(long now) {
        try {
            UsageStatsManager usm = (UsageStatsManager) context.getSystemService(Context.USAGE_STATS_SERVICE);
            if (usm == null) return;
            long startWeek = now - WEEKLY_WINDOW_MS;
            applyForegroundUsage(usm, startWeek, now);
            scanForegroundEvents(usm, startWeek, now);
        } catch (Throwable t) {
            Log.w(TAG, "UsageSignals query failed", t);
        }
    }
    private void applyForegroundUsage(UsageStatsManager usm, long start, long now) {
        List<UsageStats> stats = usm.queryUsageStats(UsageStatsManager.INTERVAL_WEEKLY, start, now);
        if (stats == null) return;
        Map<String, Long> totals = new HashMap<>();
        for (UsageStats us : stats) {
            String pkg = us.getPackageName();
            if (!isEligiblePackage(pkg)) continue;
            long fg = us.getTotalTimeInForeground();
            if (fg > 0) totals.put(pkg, totals.getOrDefault(pkg, 0L) + fg);
        }
        for (Map.Entry<String, Long> e : totals.entrySet()) {
            PkgStat ps = statsMap.get(e.getKey());
            if (ps != null) ps.foregroundMinutes = e.getValue() / 60000L;
        }
    }
    private void scanForegroundEvents(UsageStatsManager usm, long startWeek, long now) {
        long lastScan = prefs.getLong(KEY_LAST_EVENTS_SCAN_MS, 0L);
        long eventsStart = Math.max(startWeek, lastScan > 0 ? lastScan : now - 6L * 60 * 60 * 1000);
        if (eventsStart >= now) return;
        UsageEvents events = usm.queryEvents(eventsStart, now);
        UsageEvents.Event ev = new UsageEvents.Event();
        while (events != null && events.hasNextEvent()) {
            events.getNextEvent(ev);
            if (ev.getEventType() == UsageEvents.Event.MOVE_TO_FOREGROUND) {
                creditForegroundEvent(ev);
            }
        }
        prefs.edit().putLong(KEY_LAST_EVENTS_SCAN_MS, now).apply();
    }
    private void creditForegroundEvent(UsageEvents.Event ev) {
        String pkg = ev.getPackageName();
        if (!isEligiblePackage(pkg)) return;
        // Only credit post-notification app opens (1.5s..45s after a non-silent notif)
        PkgStat ps = statsMap.get(pkg);
        if (ps == null || ps.lastPostMs <= 0) return;
        long delta = ev.getTimeStamp() - ps.lastPostMs;
        if (delta < POST_OPEN_MIN_MS || delta > POST_OPEN_MAX_MS) return;
        ps.rawPoints += 2;
        ps.interactions += 1;
        ps.lastPostMs = 0;
        ps.lastUpdatedMs = ev.getTimeStamp();
    }
    public synchronized List<AppEntry> refreshNow() {
        long now = System.currentTimeMillis();
        launchableCache = queryLaunchablePackages();

        applyWeeklyDecayIfNeeded(now);

        if (hasUsagePermission()) {
            queryUsageSignals(now);
        }

        if (statsMap.isEmpty()) {
            seedColdStart(now);
        }

        List<String> ranked = rankPackages();

        persistRanking(ranked);
        prefs.edit().putLong(KEY_LAST_REFRESH_MS, now).apply();
        persistStats();

        rebuildEntries(ranked);
        Log.i(TAG, "Top apps refreshed by CTR interaction (" + currentApps.size() + " apps, usagePerm=" + hasUsagePermission() + ")");
        return getTopApps();
    }
    public synchronized void refreshIfStale() {
        long last = prefs.getLong(KEY_LAST_REFRESH_MS, 0L);
        if (currentApps.isEmpty()
                || prefs.getInt(KEY_STATS_VERSION, 1) < STATS_VERSION
                || !prefs.contains(KEY_INTERACTION_STATS)
                || System.currentTimeMillis() - last > REFRESH_INTERVAL_MS) {
            refreshNow();
        }
    }
    void schedulePersistStats() {
        statsDirty = true;
        handler.removeCallbacks(flushRunnable);
        handler.postDelayed(flushRunnable, STATS_FLUSH_DEBOUNCE_MS);
    }
    public synchronized void recordNotifPosted(String pkg, boolean isInteractiveType, boolean isNewPost) {
        if (!isEligiblePackage(pkg)) return;
        long now = System.currentTimeMillis();
        PkgStat stat = getOrCreateStat(pkg);
        if (isNewPost) {
            stat.posts += 1;
        }
        stat.lastPostMs = now;
        stat.lastUpdatedMs = now;
        if (isInteractiveType) {
            stat.interactiveHint = true;
            if (stat.rawPoints < 3) {
                stat.rawPoints += 1;
            }
        }
        schedulePersistStats();
    }
    public synchronized boolean recordDismiss(String pkg, int penalty) {
        if (pkg == null || penalty <= 0) return false;
        PkgStat stat = statsMap.get(pkg);
        if (stat == null) return false;
        stat.rawPoints = Math.max(0, stat.rawPoints - penalty);
        stat.dismisses += 1;
        stat.lastPostMs = 0;
        stat.lastUpdatedMs = System.currentTimeMillis();
        schedulePersistStats();

        for (AppEntry e : currentApps) {
            if (e.pkg.equals(pkg)) {
                rerank();
                return true;
            }
        }
        return false;
    }
    /** Zeroes all tracked stats for an app and reranks so the next app fills its slot. */
    public synchronized void resetAppStats(int appHash) {
        String pkg = hashToPkg.get(appHash);
        if (pkg == null) return;
        statsMap.remove(pkg);
        Set<String> pinned = new HashSet<>(prefs.getStringSet(KEY_PINNED_PKGS, Collections.emptySet()));
        if (pinned.remove(pkg)) {
            prefs.edit().putStringSet(KEY_PINNED_PKGS, pinned).apply();
        }
        persistStats();
        rerank(pkg);
    }
}
