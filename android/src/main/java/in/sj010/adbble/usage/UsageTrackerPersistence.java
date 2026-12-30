package in.sj010.adbble.usage;

import in.sj010.adbble.notify.NotificationForwarder;

import android.app.AppOpsManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.os.Build;
import android.os.Process;
import android.provider.Settings;
import android.text.TextUtils;
import android.util.Log;

import org.json.JSONObject;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Iterator;
import java.util.List;
import java.util.Map;

final class UsageTrackerPersistence {
    private final UsageTrackerModel model;

    UsageTrackerPersistence(UsageTrackerModel model) {
        this.model = model;
    }

    boolean hasUsagePermission() {
        try {
            AppOpsManager appOps = (AppOpsManager) model.context.getSystemService(Context.APP_OPS_SERVICE);
            if (appOps == null) return false;
            int mode;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                mode = appOps.unsafeCheckOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS,
                        Process.myUid(), model.context.getPackageName());
            } else {
                mode = appOps.checkOpNoThrow(AppOpsManager.OPSTR_GET_USAGE_STATS,
                        Process.myUid(), model.context.getPackageName());
            }
            return mode == AppOpsManager.MODE_ALLOWED;
        } catch (Throwable t) {
            return false;
        }
    }
    boolean isNotificationAccessEnabled() {
        try {
            String flat = Settings.Secure.getString(model.context.getContentResolver(), "enabled_notification_listeners");
            if (TextUtils.isEmpty(flat)) return false;
            ComponentName cn = new ComponentName(model.context, NotificationForwarder.class);
            String target = cn.flattenToString();
            String shortTarget = cn.flattenToShortString();
            for (String s : flat.split(":")) {
                if (target.equals(s) || shortTarget.equals(s)) return true;
            }
        } catch (Throwable ignored) {}
        return false;
    }
    void loadCached() {
        synchronized (model) {
            model.statsMap.clear();
            int ver = model.prefs.getInt(UsageTrackerModel.KEY_STATS_VERSION, 1);
            if (ver < UsageTrackerModel.STATS_VERSION) {
                // Reset v1 launch-count polluted stats once while keeping pin/disable overrides
                model.prefs.edit()
                        .remove(UsageTrackerModel.KEY_INTERACTION_STATS)
                        .remove(UsageTrackerModel.KEY_TOP_PKGS_ORDERED)
                        .remove(UsageTrackerModel.KEY_TOP_PKGS)
                        .remove(UsageTrackerModel.KEY_LAST_REFRESH_MS)
                        .putInt(UsageTrackerModel.KEY_STATS_VERSION, UsageTrackerModel.STATS_VERSION)
                        .apply();
                model.rebuildEntries(Collections.emptyList());
                return;
            }

            String jsonStr = model.prefs.getString(UsageTrackerModel.KEY_INTERACTION_STATS, null);
            if (!TextUtils.isEmpty(jsonStr)) {
                try {
                    JSONObject root = new JSONObject(jsonStr);
                    Iterator<String> keys = root.keys();
                    while (keys.hasNext()) {
                        String pkg = keys.next();
                        model.statsMap.put(pkg, UsageTrackerModel.PkgStat.fromJson(root.optJSONObject(pkg)));
                    }
                } catch (Throwable t) {
                    Log.w(UsageTrackerModel.TAG, "Failed loading interaction stats", t);
                }
            }

            List<String> pkgs = new ArrayList<>();
            String ordered = model.prefs.getString(UsageTrackerModel.KEY_TOP_PKGS_ORDERED, null);
            if (!TextUtils.isEmpty(ordered)) {
                for (String p : ordered.split(",")) {
                    if (!p.isEmpty()) pkgs.add(p);
                }
            }
            model.rebuildEntries(pkgs);
        }
    }
    void pruneLowestStat() {
        String worstPkg = null;
        int worstScore = Integer.MAX_VALUE;
        for (Map.Entry<String, UsageTrackerModel.PkgStat> e : model.statsMap.entrySet()) {
            int eff = e.getValue().effectiveScore();
            if (eff < worstScore) {
                worstScore = eff;
                worstPkg = e.getKey();
            }
        }
        if (worstPkg != null) {
            model.statsMap.remove(worstPkg);
        }
    }
    UsageTrackerModel.PkgStat getOrCreateStat(String pkg) {
        UsageTrackerModel.PkgStat stat = model.statsMap.get(pkg);
        if (stat == null) {
            if (model.statsMap.size() >= UsageTrackerModel.MAX_TRACKED_PKGS) {
                pruneLowestStat();
            }
            stat = new UsageTrackerModel.PkgStat();
            model.statsMap.put(pkg, stat);
        }
        return stat;
    }
    void seedColdStart(long now) {
        PackageManager pm = model.context.getPackageManager();
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            for (String pkg : nf.getActivePackageHints()) {
                if (!model.isEligiblePackage(pkg) || UsageTrackerRanking.isColdStartExcludedGame(pm, pkg)) continue;
                UsageTrackerModel.PkgStat ps = getOrCreateStat(pkg);
                ps.rawPoints += 3;
                ps.interactiveHint = true;
                ps.lastUpdatedMs = now;
            }
        }
        if (model.statsMap.size() < model.maxTopApps) {
            for (String pkg : UsageTrackerRanking.commonMessagingPackages()) {
                if (model.statsMap.containsKey(pkg)) continue;
                try {
                    ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
                    if (UsageTrackerModel.isGameApp(ai)) continue;
                    UsageTrackerModel.PkgStat ps = getOrCreateStat(pkg);
                    ps.rawPoints = 2;
                    ps.interactiveHint = true;
                    ps.lastUpdatedMs = now;
                } catch (PackageManager.NameNotFoundException e) {
                    Log.d(UsageTrackerModel.TAG, "seedColdStart package missing: " + pkg, e);
                }
            }
        }
    }
    void applyWeeklyDecayIfNeeded(long now) {
        long lastDecay = model.prefs.getLong(UsageTrackerModel.KEY_LAST_DECAY_MS, 0L);
        if (lastDecay == 0L) {
            model.prefs.edit().putLong(UsageTrackerModel.KEY_LAST_DECAY_MS, now).apply();
            return;
        }
        if (now - lastDecay < UsageTrackerModel.WEEKLY_WINDOW_MS) return;

        Iterator<Map.Entry<String, UsageTrackerModel.PkgStat>> it = model.statsMap.entrySet().iterator();
        while (it.hasNext()) {
            UsageTrackerModel.PkgStat s = it.next().getValue();
            s.rawPoints = s.rawPoints / 2;
            s.posts = s.posts / 2;
            s.interactions = s.interactions / 2;
            s.dismisses = s.dismisses / 2;
            if (s.rawPoints <= 0 && s.interactions <= 0 && (now - s.lastUpdatedMs) > UsageTrackerModel.WEEKLY_WINDOW_MS * 2) {
                it.remove();
            }
        }
        model.prefs.edit().putLong(UsageTrackerModel.KEY_LAST_DECAY_MS, now).apply();
    }
}
