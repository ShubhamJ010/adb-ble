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
public class UsageTracker extends UsageTrackerUsageSignals {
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
    /** Pins or unpins a package by name even if it is not currently in the top-N list. */
    public synchronized void setPackagePinned(String pkg, boolean pin) {
        if (pkg == null || pkg.isEmpty() || pkg.equals(context.getPackageName())) return;
        Set<String> pinned = new HashSet<>(prefs.getStringSet(KEY_PINNED_PKGS, Collections.emptySet()));
        if (pin) pinned.add(pkg); else pinned.remove(pkg);
        prefs.edit().putStringSet(KEY_PINNED_PKGS, pinned).apply();
        rerank();
    }
    public synchronized void setAppPinned(int appHash, boolean pin) {
        String pkg = hashToPkg.get(appHash);
        if (pkg == null) return;
        setPackagePinned(pkg, pin);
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
    public UsageTracker(Context context) {
        this.context = context.getApplicationContext();
        this.prefs = this.context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE);
        this.maxTopApps = clampMaxApps(this.prefs.getInt(KEY_MAX_TOP_APPS, DEFAULT_MAX_TOP_APPS));
        loadCached();
    }
}
