package in.sj010.adbble.usage;

import android.app.usage.UsageEvents;
import android.app.usage.UsageStats;
import android.app.usage.UsageStatsManager;
import android.content.Context;
import android.util.Log;

import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

final class UsageTrackerUsageSignals {
    private final UsageTrackerModel model;
    private final UsageTrackerRanking ranking;
    private final UsageTrackerPersistence persistence;

    UsageTrackerUsageSignals(UsageTrackerModel model, UsageTrackerRanking ranking,
                             UsageTrackerPersistence persistence) {
        this.model = model;
        this.ranking = ranking;
        this.persistence = persistence;
    }

    void queryUsageSignals(long now) {
        try {
            UsageStatsManager usm = (UsageStatsManager) model.context.getSystemService(Context.USAGE_STATS_SERVICE);
            if (usm == null) return;
            long startWeek = now - UsageTrackerModel.WEEKLY_WINDOW_MS;
            applyForegroundUsage(usm, startWeek, now);
            scanForegroundEvents(usm, startWeek, now);
        } catch (Throwable t) {
            Log.w(UsageTrackerModel.TAG, "UsageSignals query failed", t);
        }
    }
    private void applyForegroundUsage(UsageStatsManager usm, long start, long now) {
        List<UsageStats> stats = usm.queryUsageStats(UsageStatsManager.INTERVAL_WEEKLY, start, now);
        if (stats == null) return;
        Map<String, Long> totals = new HashMap<>();
        for (UsageStats us : stats) {
            String pkg = us.getPackageName();
            if (!model.isEligiblePackage(pkg)) continue;
            long fg = us.getTotalTimeInForeground();
            if (fg > 0) totals.put(pkg, totals.getOrDefault(pkg, 0L) + fg);
        }
        for (Map.Entry<String, Long> e : totals.entrySet()) {
            UsageTrackerModel.PkgStat ps = model.statsMap.get(e.getKey());
            if (ps != null) ps.foregroundMinutes = e.getValue() / 60000L;
        }
    }
    private void scanForegroundEvents(UsageStatsManager usm, long startWeek, long now) {
        long lastScan = model.prefs.getLong(UsageTrackerModel.KEY_LAST_EVENTS_SCAN_MS, 0L);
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
        model.prefs.edit().putLong(UsageTrackerModel.KEY_LAST_EVENTS_SCAN_MS, now).apply();
    }
    private void creditForegroundEvent(UsageEvents.Event ev) {
        String pkg = ev.getPackageName();
        if (!model.isEligiblePackage(pkg)) return;
        // Only credit post-notification app opens (1.5s..45s after a non-silent notif)
        UsageTrackerModel.PkgStat ps = model.statsMap.get(pkg);
        if (ps == null || ps.lastPostMs <= 0) return;
        long delta = ev.getTimeStamp() - ps.lastPostMs;
        if (delta < UsageTrackerModel.POST_OPEN_MIN_MS || delta > UsageTrackerModel.POST_OPEN_MAX_MS) return;
        ps.rawPoints += 2;
        ps.interactions += 1;
        ps.lastPostMs = 0;
        ps.lastUpdatedMs = ev.getTimeStamp();
    }
    List<UsageTracker.AppEntry> refreshNow() {
        synchronized (model) {
            long now = System.currentTimeMillis();
            model.launchableCache = model.queryLaunchablePackages();

            persistence.applyWeeklyDecayIfNeeded(now);

            if (persistence.hasUsagePermission()) {
                queryUsageSignals(now);
            }

            if (model.statsMap.isEmpty()) {
                persistence.seedColdStart(now);
            }

            List<String> ranked = ranking.rankPackages();

            model.persistRanking(ranked);
            model.prefs.edit().putLong(UsageTrackerModel.KEY_LAST_REFRESH_MS, now).apply();
            model.persistStats();

            model.rebuildEntries(ranked);
            Log.i(UsageTrackerModel.TAG, "Top apps refreshed by CTR interaction ("
                    + model.currentApps.size() + " apps, usagePerm=" + persistence.hasUsagePermission() + ")");
            return model.getTopApps();
        }
    }
    void refreshIfStale() {
        synchronized (model) {
            long last = model.prefs.getLong(UsageTrackerModel.KEY_LAST_REFRESH_MS, 0L);
            if (model.currentApps.isEmpty()
                    || model.prefs.getInt(UsageTrackerModel.KEY_STATS_VERSION, 1) < UsageTrackerModel.STATS_VERSION
                    || !model.prefs.contains(UsageTrackerModel.KEY_INTERACTION_STATS)
                    || System.currentTimeMillis() - last > UsageTrackerModel.REFRESH_INTERVAL_MS) {
                refreshNow();
            }
        }
    }
    void schedulePersistStats() {
        model.markStatsDirty();
        model.handler.removeCallbacks(model.flushRunnable);
        model.handler.postDelayed(model.flushRunnable, UsageTrackerModel.STATS_FLUSH_DEBOUNCE_MS);
    }
    void recordNotifPosted(String pkg, boolean isInteractiveType, boolean isNewPost) {
        synchronized (model) {
            if (!model.isEligiblePackage(pkg)) return;
            long now = System.currentTimeMillis();
            UsageTrackerModel.PkgStat stat = persistence.getOrCreateStat(pkg);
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
    }
    boolean recordDismiss(String pkg, int penalty) {
        synchronized (model) {
            if (pkg == null || penalty <= 0) return false;
            UsageTrackerModel.PkgStat stat = model.statsMap.get(pkg);
            if (stat == null) return false;
            stat.rawPoints = Math.max(0, stat.rawPoints - penalty);
            stat.dismisses += 1;
            stat.lastPostMs = 0;
            stat.lastUpdatedMs = System.currentTimeMillis();
            schedulePersistStats();

            for (UsageTracker.AppEntry e : model.currentApps) {
                if (e.pkg.equals(pkg)) {
                    ranking.rerank();
                    return true;
                }
            }
            return false;
        }
    }
    /** Zeroes all tracked stats for an app and reranks so the next app fills its slot. */
    void resetAppStats(int appHash) {
        synchronized (model) {
            String pkg = model.hashToPkg.get(appHash);
            if (pkg == null) return;
            model.statsMap.remove(pkg);
            Set<String> pinned = new HashSet<>(model.prefs.getStringSet(UsageTrackerModel.KEY_PINNED_PKGS, Collections.emptySet()));
            if (pinned.remove(pkg)) {
                model.prefs.edit().putStringSet(UsageTrackerModel.KEY_PINNED_PKGS, pinned).apply();
            }
            model.persistStats();
            ranking.rerank(pkg);
        }
    }
}
