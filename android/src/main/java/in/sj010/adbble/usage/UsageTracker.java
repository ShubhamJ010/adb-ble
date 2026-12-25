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
public class UsageTracker {
    private static final String TAG = "UsageTracker";
    private static final String PREFS_NAME = "adbble_notif_prefs";
    private static final String KEY_STATS_VERSION = "stats_version";
    private static final int STATS_VERSION = 3;
    private static final String KEY_TOP_PKGS = "top_pkgs";
    private static final String KEY_TOP_PKGS_ORDERED = "top_pkgs_ordered";
    private static final String KEY_INTERACTION_STATS = "interaction_stats_json";
    private static final String KEY_PINNED_PKGS = "pinned_pkgs";
    private static final String KEY_LAST_REFRESH_MS = "last_refresh_ms";
    private static final String KEY_LAST_DECAY_MS = "last_decay_ms";
    private static final String KEY_LAST_EVENTS_SCAN_MS = "last_events_scan_ms";
    private static final String KEY_MAX_TOP_APPS = "max_top_apps";

    private static final long REFRESH_INTERVAL_MS = 6L * 60 * 60 * 1000;
    private static final long WEEKLY_WINDOW_MS = 7L * 24 * 60 * 60 * 1000;
    private static final long POST_OPEN_MIN_MS = 1_500L;
    private static final long POST_OPEN_MAX_MS = 45_000L;
    private static final int MAX_TRACKED_PKGS = 120;
    public static final int DEFAULT_MAX_TOP_APPS = 5;
    private static final int MIN_TOP_APPS = 0;
    private static final int MAX_TOP_APPS_CAP = 12;

    private static final class PkgStat {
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

    private final Context context;
    private final SharedPreferences prefs;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable flushRunnable = this::flushStatsIfDirty;
    private static final long STATS_FLUSH_DEBOUNCE_MS = 5_000L;
    private boolean statsDirty = false;
    private final List<AppEntry> currentApps = new ArrayList<>();
    private final Map<Integer, String> hashToPkg = new HashMap<>();
    private final Map<String, PkgStat> statsMap = new HashMap<>();
    private Set<String> launchableCache = new HashSet<>();
    private volatile int maxTopApps;

    public UsageTracker(Context context) {
        this.context = context.getApplicationContext();
        this.prefs = this.context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        this.maxTopApps = clampMaxApps(this.prefs.getInt(KEY_MAX_TOP_APPS, DEFAULT_MAX_TOP_APPS));
        loadCached();
    }

    private static int clampMaxApps(int n) {
        return Math.max(MIN_TOP_APPS, Math.min(MAX_TOP_APPS_CAP, n));
    }

    public int getMaxTopApps() {
        return maxTopApps;
    }

    public synchronized boolean setMaxTopApps(int max) {
        int clamped = clampMaxApps(max);
        if (clamped == this.maxTopApps) return false;
        this.maxTopApps = clamped;
        prefs.edit().putInt(KEY_MAX_TOP_APPS, clamped).apply();
        rerank();
        return true;
    }

    public boolean hasUsagePermission() {
        try {
            AppOpsManager appOps = (AppOpsManager) context.getSystemService(Context.APP_OPS_SERVICE);
            if (appOps == null) return false;
            int mode;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                mode = appOps.unsafeCheckOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS,
                        Process.myUid(), context.getPackageName());
            } else {
                mode = appOps.checkOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS,
                        Process.myUid(), context.getPackageName());
            }
            return mode == AppOpsManager.MODE_ALLOWED;
        } catch (Throwable t) {
            return false;
        }
    }

    public boolean isNotificationAccessEnabled() {
        try {
            String flat = Settings.Secure.getString(context.getContentResolver(), "enabled_notification_listeners");
            if (TextUtils.isEmpty(flat)) return false;
            ComponentName cn = new ComponentName(context, NotificationForwarder.class);
            String target = cn.flattenToString();
            String shortTarget = cn.flattenToShortString();
            for (String s : flat.split(":")) {
                if (target.equals(s) || shortTarget.equals(s)) return true;
            }
        } catch (Throwable ignored) {}
        return false;
    }

    private synchronized void loadCached() {
        statsMap.clear();
        int ver = prefs.getInt(KEY_STATS_VERSION, 1);
        if (ver < STATS_VERSION) {
            // Reset v1 launch-count polluted stats once while keeping pin/disable overrides
            prefs.edit()
                    .remove(KEY_INTERACTION_STATS)
                    .remove(KEY_TOP_PKGS_ORDERED)
                    .remove(KEY_TOP_PKGS)
                    .remove(KEY_LAST_REFRESH_MS)
                    .putInt(KEY_STATS_VERSION, STATS_VERSION)
                    .apply();
            rebuildEntries(Collections.emptyList());
            return;
        }

        String jsonStr = prefs.getString(KEY_INTERACTION_STATS, null);
        if (!TextUtils.isEmpty(jsonStr)) {
            try {
                JSONObject root = new JSONObject(jsonStr);
                Iterator<String> keys = root.keys();
                while (keys.hasNext()) {
                    String pkg = keys.next();
                    statsMap.put(pkg, PkgStat.fromJson(root.optJSONObject(pkg)));
                }
            } catch (Throwable t) {
                Log.w(TAG, "Failed loading interaction stats", t);
            }
        }

        List<String> pkgs = new ArrayList<>();
        String ordered = prefs.getString(KEY_TOP_PKGS_ORDERED, null);
        if (!TextUtils.isEmpty(ordered)) {
            for (String p : ordered.split(",")) {
                if (!p.isEmpty()) pkgs.add(p);
            }
        }
        rebuildEntries(pkgs);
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

    /**
     * Records a positive interaction (phone click, Mac reply, mark read) and returns true
     * if Top-5 membership, order, or displayed interaction stats updated.
     */
    public synchronized boolean recordInteraction(String pkg, int weight) {
        if (!isEligiblePackage(pkg) || weight <= 0) return false;
        long now = System.currentTimeMillis();
        PkgStat stat = getOrCreateStat(pkg);
        stat.rawPoints += weight;
        stat.interactions += 1;
        stat.lastUpdatedMs = now;
        stat.lastPostMs = 0;
        schedulePersistStats();

        int newEff = stat.effectiveScore();
        boolean inTop = false;
        int minUnpinnedScore = Integer.MAX_VALUE;
        for (AppEntry e : currentApps) {
            if (e.pkg.equals(pkg)) inTop = true;
            if (!e.pinned && e.score < minUnpinnedScore) minUnpinnedScore = e.score;
        }

        if (inTop || currentApps.size() < maxTopApps || newEff >= minUnpinnedScore) {
            rerank();
            return true;
        }
        return false;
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

    /**
     * Recomputes the top-app order from in-memory stats only. Interactions use this
     * so a tap never pays for a full PackageManager + UsageStats + UsageEvents scan.
     */
    private synchronized List<AppEntry> rerank() {
        return rerank(null);
    }

    private synchronized List<AppEntry> rerank(String skipPkg) {
        List<String> ranked = rankPackages(skipPkg);
        persistRanking(ranked);
        rebuildEntries(ranked);
        return getTopApps();
    }

    /** Orders eligible packages by CTR-weighted score, then fills any empty slots. */
    private List<String> rankPackages() {
        return rankPackages(null);
    }

    private List<String> rankPackages(String skipPkg) {
        List<String> eligible = new ArrayList<>();
        int interactedCount = 0;
        PackageManager pm = context.getPackageManager();
        for (Map.Entry<String, PkgStat> entry : statsMap.entrySet()) {
            String pkg = entry.getKey();
            if (pkg.equals(skipPkg)) continue;
            if (!isEligiblePackage(pkg)) continue;
            try {
                pm.getPackageInfo(pkg, 0);
                eligible.add(pkg);
                if (entry.getValue().interactions >= 2) {
                    interactedCount++;
                }
            } catch (PackageManager.NameNotFoundException ignored) {}
        }

        final int limit = maxTopApps;
        final boolean requireMultiClick = interactedCount >= limit;
        eligible.sort((a, b) -> {
            PkgStat sa = statsMap.get(a);
            PkgStat sb = statsMap.get(b);
            if (requireMultiClick) {
                boolean qa = sa.interactions >= 2;
                boolean qb = sb.interactions >= 2;
                if (qa != qb) return qb ? 1 : -1;
            }
            int cmp = Integer.compare(sb.effectiveScore(), sa.effectiveScore());
            if (cmp != 0) return cmp;
            cmp = Double.compare(sb.ctr(), sa.ctr());
            if (cmp != 0) return cmp;
            return Integer.compare(sb.interactions, sa.interactions);
        });

        List<String> ranked = new ArrayList<>();
        if (limit > 0) {
            for (String pkg : eligible) {
                PkgStat st = statsMap.get(pkg);
                if (st.effectiveScore() <= 0 && !st.interactiveHint) continue;
                ranked.add(pkg);
                if (ranked.size() >= limit) break;
            }

            // Fill remaining slots from the already-ranked eligible pool before
            // falling back to known installed messaging apps.
            if (ranked.size() < limit) {
                for (String pkg : eligible) {
                    if (ranked.size() >= limit) break;
                    if (ranked.contains(pkg)) continue;
                    ranked.add(pkg);
                }
            }

            if (ranked.size() < limit) {
                for (String pkg : commonMessagingPackages()) {
                    if (ranked.size() >= limit) break;
                    if (pkg.equals(skipPkg) || ranked.contains(pkg)) continue;
                    try {
                        ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
                        if (!isGameApp(ai)) {
                            ranked.add(pkg);
                        }
                    } catch (PackageManager.NameNotFoundException ignored) {}
                }
            }
        }

        // Ensure pinned apps are always included (even when limit == 0).
        Set<String> pinned = new HashSet<>(prefs.getStringSet(KEY_PINNED_PKGS, Collections.emptySet()));
        for (String p : pinned) {
            if (p.equals(skipPkg)) continue;
            if (!ranked.contains(p)) {
                if (limit > 0 && ranked.size() >= limit) {
                    for (int i = ranked.size() - 1; i >= 0; i--) {
                        if (!pinned.contains(ranked.get(i))) {
                            ranked.remove(i);
                            break;
                        }
                    }
                }
                ranked.add(0, p);
            }
        }

        return ranked;
    }

    private void persistRanking(List<String> ranked) {
        prefs.edit()
                .putInt(KEY_STATS_VERSION, STATS_VERSION)
                .putString(KEY_TOP_PKGS_ORDERED, TextUtils.join(",", ranked))
                .putStringSet(KEY_TOP_PKGS, new HashSet<>(ranked))
                .apply();
    }

    private void applyWeeklyDecayIfNeeded(long now) {
        long lastDecay = prefs.getLong(KEY_LAST_DECAY_MS, 0L);
        if (lastDecay == 0L) {
            prefs.edit().putLong(KEY_LAST_DECAY_MS, now).apply();
            return;
        }
        if (now - lastDecay < WEEKLY_WINDOW_MS) return;

        Iterator<Map.Entry<String, PkgStat>> it = statsMap.entrySet().iterator();
        while (it.hasNext()) {
            PkgStat s = it.next().getValue();
            s.rawPoints = s.rawPoints / 2;
            s.posts = s.posts / 2;
            s.interactions = s.interactions / 2;
            s.dismisses = s.dismisses / 2;
            if (s.rawPoints <= 0 && s.interactions <= 0 && (now - s.lastUpdatedMs) > WEEKLY_WINDOW_MS * 2) {
                it.remove();
            }
        }
        prefs.edit().putLong(KEY_LAST_DECAY_MS, now).apply();
    }

    private void queryUsageSignals(long now) {
        try {
            UsageStatsManager usm = (UsageStatsManager) context.getSystemService(Context.USAGE_STATS_SERVICE);
            if (usm == null) return;

            long startWeek = now - WEEKLY_WINDOW_MS;
            List<UsageStats> stats = usm.queryUsageStats(UsageStatsManager.INTERVAL_WEEKLY, startWeek, now);
            if (stats != null) {
                Map<String, Long> totals = new HashMap<>();
                for (UsageStats us : stats) {
                    String pkg = us.getPackageName();
                    if (!isEligiblePackage(pkg)) continue;
                    long fg = us.getTotalTimeInForeground();
                    if (fg > 0) {
                        totals.put(pkg, totals.getOrDefault(pkg, 0L) + fg);
                    }
                }
                for (Map.Entry<String, Long> e : totals.entrySet()) {
                    PkgStat ps = statsMap.get(e.getKey());
                    if (ps != null) {
                        ps.foregroundMinutes = e.getValue() / 60000L;
                    }
                }
            }

            long lastScan = prefs.getLong(KEY_LAST_EVENTS_SCAN_MS, 0L);
            long eventsStart = Math.max(startWeek, lastScan > 0 ? lastScan : now - 6L * 60 * 60 * 1000);
            if (eventsStart < now) {
                UsageEvents events = usm.queryEvents(eventsStart, now);
                UsageEvents.Event ev = new UsageEvents.Event();
                while (events != null && events.hasNextEvent()) {
                    events.getNextEvent(ev);
                    if (ev.getEventType() != UsageEvents.Event.MOVE_TO_FOREGROUND) continue;
                    String pkg = ev.getPackageName();
                    if (!isEligiblePackage(pkg)) continue;

                    // Only credit post-notification app opens (1.5s..45s after a non-silent notif)
                    PkgStat ps = statsMap.get(pkg);
                    if (ps != null && ps.lastPostMs > 0) {
                        long delta = ev.getTimeStamp() - ps.lastPostMs;
                        if (delta >= POST_OPEN_MIN_MS && delta <= POST_OPEN_MAX_MS) {
                            ps.rawPoints += 2;
                            ps.interactions += 1;
                            ps.lastPostMs = 0;
                            ps.lastUpdatedMs = ev.getTimeStamp();
                        }
                    }
                }
                prefs.edit().putLong(KEY_LAST_EVENTS_SCAN_MS, now).apply();
            }
        } catch (Throwable t) {
            Log.w(TAG, "UsageSignals query failed", t);
        }
    }

    private void seedColdStart(long now) {
        PackageManager pm = context.getPackageManager();
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            for (String pkg : nf.getActivePackageHints()) {
                if (!isEligiblePackage(pkg) || isColdStartExcludedGame(pm, pkg)) continue;
                PkgStat ps = getOrCreateStat(pkg);
                ps.rawPoints += 3;
                ps.interactiveHint = true;
                ps.lastUpdatedMs = now;
            }
        }
        if (statsMap.size() < maxTopApps) {
            for (String pkg : commonMessagingPackages()) {
                if (statsMap.containsKey(pkg)) continue;
                try {
                    ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
                    if (isGameApp(ai)) continue;
                    PkgStat ps = getOrCreateStat(pkg);
                    ps.rawPoints = 2;
                    ps.interactiveHint = true;
                    ps.lastUpdatedMs = now;
                } catch (PackageManager.NameNotFoundException ignored) {}
            }
        }
    }

    private static boolean isColdStartExcludedGame(PackageManager pm, String pkg) {
        try {
            return isGameApp(pm.getApplicationInfo(pkg, 0));
        } catch (PackageManager.NameNotFoundException e) {
            return false;
        }
    }

    private static boolean isGameApp(ApplicationInfo ai) {
        return ai != null && ai.category == ApplicationInfo.CATEGORY_GAME;
    }

    private PkgStat getOrCreateStat(String pkg) {
        PkgStat stat = statsMap.get(pkg);
        if (stat == null) {
            if (statsMap.size() >= MAX_TRACKED_PKGS) {
                pruneLowestStat();
            }
            stat = new PkgStat();
            statsMap.put(pkg, stat);
        }
        return stat;
    }

    private void pruneLowestStat() {
        String worstPkg = null;
        int worstScore = Integer.MAX_VALUE;
        for (Map.Entry<String, PkgStat> e : statsMap.entrySet()) {
            int eff = e.getValue().effectiveScore();
            if (eff < worstScore) {
                worstScore = eff;
                worstPkg = e.getKey();
            }
        }
        if (worstPkg != null) {
            statsMap.remove(worstPkg);
        }
    }

    private void schedulePersistStats() {
        statsDirty = true;
        handler.removeCallbacks(flushRunnable);
        handler.postDelayed(flushRunnable, STATS_FLUSH_DEBOUNCE_MS);
    }

    public synchronized void flushStatsIfDirty() {
        handler.removeCallbacks(flushRunnable);
        if (!statsDirty) return;
        statsDirty = false;
        persistStats();
    }

    private void persistStats() {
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

    private boolean isEligiblePackage(String pkg) {
        if (pkg == null || pkg.isEmpty() || pkg.equals(context.getPackageName())) return false;
        if (isLauncherOrSystemUi(pkg)) return false;
        if (launchableCache.isEmpty()) {
            launchableCache = queryLaunchablePackages();
        }
        return launchableCache.isEmpty() || launchableCache.contains(pkg);
    }

    private void rebuildEntries(List<String> pkgs) {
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

    public synchronized boolean isAppAllowed(String pkg) {
        if (pkg == null || pkg.equals(context.getPackageName())) return false;
        Set<String> pinned = prefs.getStringSet(KEY_PINNED_PKGS, Collections.emptySet());
        if (pinned.contains(pkg)) return true;
        if (maxTopApps <= 0) return false;
        if (currentApps.isEmpty()) return !isLauncherOrSystemUi(pkg);
        for (AppEntry e : currentApps) {
            if (e.pkg.equals(pkg)) return e.enabled;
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

    public synchronized void setAppPinned(int appHash, boolean pin) {
        String pkg = hashToPkg.get(appHash);
        if (pkg == null) return;
        setPackagePinned(pkg, pin);
    }

    /** Pins or unpins a package by name even if it is not currently in the top-N list. */
    public synchronized void setPackagePinned(String pkg, boolean pin) {
        if (pkg == null || pkg.isEmpty() || pkg.equals(context.getPackageName())) return;
        Set<String> pinned = new HashSet<>(prefs.getStringSet(KEY_PINNED_PKGS, Collections.emptySet()));
        if (pin) pinned.add(pkg); else pinned.remove(pkg);
        prefs.edit().putStringSet(KEY_PINNED_PKGS, pinned).apply();
        rerank();
    }

    public synchronized List<AppEntry> getTopApps() {
        return new ArrayList<>(currentApps);
    }

    public synchronized String getPackageForHash(int appHash) {
        return hashToPkg.get(appHash);
    }

    public synchronized AppEntry resolveEntry(String pkg) {
        for (AppEntry e : currentApps) {
            if (e.pkg.equals(pkg)) return e;
        }
        PackageManager pm = context.getPackageManager();
        String label = pkg;
        long ver = 1;
        try {
            PackageInfo pi = pm.getPackageInfo(pkg, 0);
            ver = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P ? pi.getLongVersionCode() : pi.versionCode;
            if (pi.applicationInfo != null) {
                CharSequence cs = pm.getApplicationLabel(pi.applicationInfo);
                if (cs != null) label = cs.toString();
            }
        } catch (Exception ignored) {}
        PkgStat st = statsMap.get(pkg);
        return new AppEntry(
                CborCodec.appHash16(pkg), pkg, label, ver,
                st != null ? st.foregroundMinutes : 0L,
                st != null ? st.interactions : 0,
                st != null ? st.effectiveScore() : 0,
                true, false
        );
    }

    private Set<String> queryLaunchablePackages() {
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

    private static List<String> commonMessagingPackages() {
        return Arrays.asList(
                "com.whatsapp", "org.telegram.messenger", "com.instagram.android",
                "com.google.android.apps.messaging", "com.Slack", "com.discord",
                "com.twitter.android", "com.google.android.gm", "jp.naver.line.android",
                "com.snapchat.android", "com.facebook.orca"
        );
    }

    private static boolean isLauncherOrSystemUi(String pkg) {
        return "com.android.systemui".equals(pkg)
                || pkg.contains("launcher")
                || "android".equals(pkg)
                || "com.android.settings".equals(pkg);
    }
}
