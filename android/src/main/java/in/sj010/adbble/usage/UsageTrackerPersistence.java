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
abstract class UsageTrackerPersistence extends UsageTrackerRanking {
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
    synchronized void loadCached() {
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
    void pruneLowestStat() {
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
    PkgStat getOrCreateStat(String pkg) {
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
    void seedColdStart(long now) {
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
                } catch (PackageManager.NameNotFoundException e) {
                    Log.d(TAG, "seedColdStart package missing: " + pkg, e);
                }
            }
        }
    }
    void applyWeeklyDecayIfNeeded(long now) {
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
}
