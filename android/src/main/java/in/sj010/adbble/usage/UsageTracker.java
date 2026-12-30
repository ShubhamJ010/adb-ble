package in.sj010.adbble.usage;

import in.sj010.adbble.protocol.CborCodec;

import android.content.Context;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.os.Build;

import java.util.Collections;
import java.util.HashSet;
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
    public static final int DEFAULT_MAX_TOP_APPS = UsageTrackerModel.DEFAULT_MAX_TOP_APPS;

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

    private final UsageTrackerModel model;
    private final UsageTrackerRanking ranking;
    private final UsageTrackerPersistence persistence;
    private final UsageTrackerUsageSignals signals;

    public UsageTracker(Context context) {
        this.model = new UsageTrackerModel(context.getApplicationContext());
        this.ranking = new UsageTrackerRanking(this.model);
        this.persistence = new UsageTrackerPersistence(this.model);
        this.signals = new UsageTrackerUsageSignals(this.model, this.ranking, this.persistence);
        this.persistence.loadCached();
    }

    public int getMaxTopApps() { return model.getMaxTopApps(); }
    public List<AppEntry> getTopApps() { return model.getTopApps(); }
    public void flushStatsIfDirty() { model.flushStatsIfDirty(); }
    public boolean setMaxTopApps(int max) { return ranking.setMaxTopApps(max); }
    public boolean hasUsagePermission() { return persistence.hasUsagePermission(); }
    public boolean isNotificationAccessEnabled() { return persistence.isNotificationAccessEnabled(); }
    public List<AppEntry> refreshNow() { return signals.refreshNow(); }
    public void refreshIfStale() { signals.refreshIfStale(); }
    public void recordNotifPosted(String pkg, boolean isInteractiveType, boolean isNewPost) {
        signals.recordNotifPosted(pkg, isInteractiveType, isNewPost);
    }
    public boolean recordDismiss(String pkg, int penalty) { return signals.recordDismiss(pkg, penalty); }
    public void resetAppStats(int appHash) { signals.resetAppStats(appHash); }

    /**
     * Records a positive interaction (phone click, Mac reply, mark read) and returns true
     * if Top-5 membership, order, or displayed interaction stats updated.
     */
    public boolean recordInteraction(String pkg, int weight) {
        synchronized (model) {
            if (!model.isEligiblePackage(pkg) || weight <= 0) return false;
            long now = System.currentTimeMillis();
            UsageTrackerModel.PkgStat stat = persistence.getOrCreateStat(pkg);
            stat.rawPoints += weight;
            stat.interactions += 1;
            stat.lastUpdatedMs = now;
            stat.lastPostMs = 0;
            signals.schedulePersistStats();

            int newEff = stat.effectiveScore();
            boolean inTop = false;
            int minUnpinnedScore = Integer.MAX_VALUE;
            for (AppEntry e : model.currentApps) {
                if (e.pkg.equals(pkg)) inTop = true;
                if (!e.pinned && e.score < minUnpinnedScore) minUnpinnedScore = e.score;
            }

            if (inTop || model.currentApps.size() < model.maxTopApps || newEff >= minUnpinnedScore) {
                ranking.rerank();
                return true;
            }
            return false;
        }
    }
    public boolean isAppAllowed(String pkg) {
        synchronized (model) {
            if (pkg == null || pkg.equals(model.context.getPackageName())) return false;
            Set<String> pinned = model.prefs.getStringSet(UsageTrackerModel.KEY_PINNED_PKGS, Collections.emptySet());
            if (pinned.contains(pkg)) return true;
            if (model.maxTopApps <= 0) return false;
            if (model.currentApps.isEmpty()) return !UsageTrackerModel.isLauncherOrSystemUi(pkg);
            for (AppEntry e : model.currentApps) {
                if (e.pkg.equals(pkg)) return e.enabled;
            }
            return false;
        }
    }
    /** Pins or unpins a package by name even if it is not currently in the top-N list. */
    public void setPackagePinned(String pkg, boolean pin) {
        synchronized (model) {
            if (pkg == null || pkg.isEmpty() || pkg.equals(model.context.getPackageName())) return;
            Set<String> pinned = new HashSet<>(model.prefs.getStringSet(UsageTrackerModel.KEY_PINNED_PKGS, Collections.emptySet()));
            if (pin) pinned.add(pkg); else pinned.remove(pkg);
            model.prefs.edit().putStringSet(UsageTrackerModel.KEY_PINNED_PKGS, pinned).apply();
            ranking.rerank();
        }
    }
    public void setAppPinned(int appHash, boolean pin) {
        synchronized (model) {
            String pkg = model.hashToPkg.get(appHash);
            if (pkg == null) return;
            setPackagePinned(pkg, pin);
        }
    }
    public AppEntry resolveEntry(String pkg) {
        synchronized (model) {
            for (AppEntry e : model.currentApps) {
                if (e.pkg.equals(pkg)) return e;
            }
            PackageManager pm = model.context.getPackageManager();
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
            UsageTrackerModel.PkgStat st = model.statsMap.get(pkg);
            return new AppEntry(
                    CborCodec.appHash16(pkg), pkg, label, ver,
                    st != null ? st.foregroundMinutes : 0L,
                    st != null ? st.interactions : 0,
                    st != null ? st.effectiveScore() : 0,
                    true, false
            );
        }
    }
}
