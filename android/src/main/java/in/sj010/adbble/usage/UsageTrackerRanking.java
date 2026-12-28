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
abstract class UsageTrackerRanking extends UsageTrackerModel {
    static List<String> commonMessagingPackages() {
        return Arrays.asList(
                "com.whatsapp", "org.telegram.messenger", "com.instagram.android",
                "com.google.android.apps.messaging", "com.Slack", "com.discord",
                "com.twitter.android", "com.google.android.gm", "jp.naver.line.android",
                "com.snapchat.android", "com.facebook.orca"
        );
    }
    List<String> rankPackages(String skipPkg) {
        PackageManager pm = context.getPackageManager();
        List<String> eligible = new ArrayList<>();
        int interactedCount = collectEligiblePackages(pm, skipPkg, eligible);
        final int limit = maxTopApps;
        eligible.sort(new PackageRanker(interactedCount >= limit));
        List<String> ranked = new ArrayList<>();
        if (limit > 0) {
            fillRankedByScore(eligible, ranked, limit);
            // Fill remaining slots from the already-ranked eligible pool before
            // falling back to known installed messaging apps.
            fillRankedFromEligible(eligible, ranked, limit);
            fillRankedFromMessaging(ranked, limit, skipPkg, pm);
        }
        addPinnedPackages(ranked, limit, skipPkg);
        return ranked;
    }
    private int collectEligiblePackages(PackageManager pm, String skipPkg, List<String> eligible) {
        int interactedCount = 0;
        for (Map.Entry<String, PkgStat> entry : statsMap.entrySet()) {
            String pkg = entry.getKey();
            if (pkg.equals(skipPkg)) continue;
            if (!isEligiblePackage(pkg)) continue;
            try {
                pm.getPackageInfo(pkg, 0);
                eligible.add(pkg);
                if (entry.getValue().interactions >= 2) interactedCount++;
            } catch (PackageManager.NameNotFoundException ignored) {}
        }
        return interactedCount;
    }
    private final class PackageRanker implements java.util.Comparator<String> {
        private final boolean requireMultiClick;
        PackageRanker(boolean requireMultiClick) {
            this.requireMultiClick = requireMultiClick;
        }
        @Override
        public int compare(String a, String b) {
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
        }
    }
    private void fillRankedByScore(List<String> eligible, List<String> ranked, int limit) {
        for (String pkg : eligible) {
            PkgStat st = statsMap.get(pkg);
            if (st.effectiveScore() <= 0 && !st.interactiveHint) continue;
            ranked.add(pkg);
            if (ranked.size() >= limit) break;
        }
    }
    private static void fillRankedFromEligible(List<String> eligible, List<String> ranked, int limit) {
        if (ranked.size() >= limit) return;
        for (String pkg : eligible) {
            if (ranked.size() >= limit) break;
            if (ranked.contains(pkg)) continue;
            ranked.add(pkg);
        }
    }
    private void fillRankedFromMessaging(List<String> ranked, int limit, String skipPkg,
                                         PackageManager pm) {
        if (ranked.size() >= limit) return;
        for (String pkg : commonMessagingPackages()) {
            if (ranked.size() >= limit) break;
            if (pkg.equals(skipPkg) || ranked.contains(pkg)) continue;
            try {
                ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
                if (!isGameApp(ai)) ranked.add(pkg);
            } catch (PackageManager.NameNotFoundException e) {
                Log.d(TAG, "seedColdStart package missing", e);
            }
        }
    }
    // Ensure pinned apps are always included (even when limit == 0).
    private void addPinnedPackages(List<String> ranked, int limit, String skipPkg) {
        Set<String> pinned = new HashSet<>(prefs.getStringSet(KEY_PINNED_PKGS, Collections.emptySet()));
        for (String p : pinned) {
            if (p.equals(skipPkg)) continue;
            if (ranked.contains(p)) continue;
            if (limit > 0 && ranked.size() >= limit) removeFirstNonPinned(ranked, pinned);
            ranked.add(0, p);
        }
    }
    private static void removeFirstNonPinned(List<String> ranked, Set<String> pinned) {
        for (int i = ranked.size() - 1; i >= 0; i--) {
            if (!pinned.contains(ranked.get(i))) {
                ranked.remove(i);
                break;
            }
        }
    }
    /** Orders eligible packages by CTR-weighted score, then fills any empty slots. */
    List<String> rankPackages() {
        return rankPackages(null);
    }
    synchronized List<AppEntry> rerank(String skipPkg) {
        List<String> ranked = rankPackages(skipPkg);
        persistRanking(ranked);
        rebuildEntries(ranked);
        return getTopApps();
    }
    /**
     * Recomputes the top-app order from in-memory stats only. Interactions use this
     * so a tap never pays for a full PackageManager + UsageStats + UsageEvents scan.
     */
    synchronized List<AppEntry> rerank() {
        return rerank(null);
    }
    public synchronized boolean setMaxTopApps(int max) {
        int clamped = clampMaxApps(max);
        if (clamped == this.maxTopApps) return false;
        this.maxTopApps = clamped;
        prefs.edit().putInt(KEY_MAX_TOP_APPS, clamped).apply();
        rerank();
        return true;
    }
    static boolean isColdStartExcludedGame(PackageManager pm, String pkg) {
        try {
            return isGameApp(pm.getApplicationInfo(pkg, 0));
        } catch (PackageManager.NameNotFoundException e) {
            return false;
        }
    }
}
