package in.sj010.adbble.usage;

import android.app.usage.UsageEvents;
import android.app.usage.UsageStats;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.util.Log;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

final class UsageTrackerRanking {
    private final UsageTrackerModel model;

    UsageTrackerRanking(UsageTrackerModel model) {
        this.model = model;
    }

    static List<String> commonMessagingPackages() {
        return Arrays.asList(
                "com.whatsapp", "org.telegram.messenger", "com.instagram.android",
                "com.google.android.apps.messaging", "com.Slack", "com.discord",
                "com.twitter.android", "com.google.android.gm", "jp.naver.line.android",
                "com.snapchat.android", "com.facebook.orca"
        );
    }
    List<String> rankPackages(String skipPkg) {
        PackageManager pm = model.context.getPackageManager();
        List<String> eligible = new ArrayList<>();
        int interactedCount = collectEligiblePackages(pm, skipPkg, eligible);
        final int limit = model.maxTopApps;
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
        for (Map.Entry<String, UsageTrackerModel.PkgStat> entry : model.statsMap.entrySet()) {
            String pkg = entry.getKey();
            if (pkg.equals(skipPkg)) continue;
            if (!model.isEligiblePackage(pkg)) continue;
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
            UsageTrackerModel.PkgStat sa = model.statsMap.get(a);
            UsageTrackerModel.PkgStat sb = model.statsMap.get(b);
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
            UsageTrackerModel.PkgStat st = model.statsMap.get(pkg);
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
                if (!UsageTrackerModel.isGameApp(ai)) ranked.add(pkg);
            } catch (PackageManager.NameNotFoundException e) {
                Log.d(UsageTrackerModel.TAG, "seedColdStart package missing", e);
            }
        }
    }
    // Ensure pinned apps are always included (even when limit == 0).
    private void addPinnedPackages(List<String> ranked, int limit, String skipPkg) {
        Set<String> pinned = new HashSet<>(model.prefs.getStringSet(UsageTrackerModel.KEY_PINNED_PKGS, Collections.emptySet()));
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
    List<UsageTracker.AppEntry> rerank(String skipPkg) {
        synchronized (model) {
            List<String> ranked = rankPackages(skipPkg);
            model.persistRanking(ranked);
            model.rebuildEntries(ranked);
            return model.getTopApps();
        }
    }
    /**
     * Recomputes the top-app order from in-memory stats only. Interactions use this
     * so a tap never pays for a full PackageManager + UsageStats + UsageEvents scan.
     */
    List<UsageTracker.AppEntry> rerank() {
        return rerank(null);
    }
    boolean setMaxTopApps(int max) {
        synchronized (model) {
            int clamped = UsageTrackerModel.clampMaxApps(max);
            if (clamped == model.maxTopApps) return false;
            model.maxTopApps = clamped;
            model.prefs.edit().putInt(UsageTrackerModel.KEY_MAX_TOP_APPS, clamped).apply();
            rerank();
            return true;
        }
    }
    static boolean isColdStartExcludedGame(PackageManager pm, String pkg) {
        try {
            return UsageTrackerModel.isGameApp(pm.getApplicationInfo(pkg, 0));
        } catch (PackageManager.NameNotFoundException e) {
            return false;
        }
    }
}
