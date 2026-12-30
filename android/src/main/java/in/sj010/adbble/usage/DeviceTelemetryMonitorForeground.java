package in.sj010.adbble.usage;

import android.app.WallpaperColors;
import android.app.WallpaperManager;
import android.app.usage.UsageEvents;
import android.app.usage.UsageStatsManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.os.Build;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.Executor;

final class DeviceTelemetryMonitorForeground {
    private final DeviceTelemetryMonitorState state;
    private final DeviceTelemetryMonitorAccess access;
    private final DeviceTelemetryMonitorSnapshots snapshots;
    private final DeviceTelemetryMonitorStateDiff diff;
    private final DeviceTelemetryMonitorScreenState screenState;

    DeviceTelemetryMonitorForeground(DeviceTelemetryMonitorState state,
                                     DeviceTelemetryMonitorAccess access,
                                     DeviceTelemetryMonitorSnapshots snapshots,
                                     DeviceTelemetryMonitorStateDiff diff,
                                     DeviceTelemetryMonitorScreenState screenState) {
        this.state = state;
        this.access = access;
        this.snapshots = snapshots;
        this.diff = diff;
        this.screenState = screenState;
    }

    /**
     * Throttled, off-thread top-used refresh: the weekly usage query and the
     * launcher-app scan are heavy, so they run on the service worker pool at
     * most once per TTL instead of on every screen-on or BLE callback.
     */
    void scheduleTopUsedRefreshLocked(boolean force) {
        long now = System.currentTimeMillis();
        if (!force && now - state.lastTopUsedQueryMs < DeviceTelemetryMonitorState.TOP_USED_TTL_MS) return;
        if (state.topUsedRefreshQueued) return;
        state.lastTopUsedQueryMs = now;
        Executor exec = state.heavyExecutor;
        if (exec == null) {
            screenState.refreshTopUsedAppsLocked(now);
            return;
        }
        state.topUsedRefreshQueued = true;
        try {
            exec.execute(() -> {
                synchronized (state) {
                    state.topUsedRefreshQueued = false;
                    if (!state.active) return;
                }
                // Heavy queries stay outside the monitor lock: BLE callbacks
                // and screen-on receivers must never wait for them.
                List<Map<String, Object>> next = screenState.computeTopUsedApps(System.currentTimeMillis());
                synchronized (state) {
                    if (!state.active) return;
                    state.topUsedApps = next;
                    state.cachedUsedSignature = DeviceTelemetryMonitorScreenState.buildUsedSignature(next);
                }
                diff.emitIfChanged();
            });
        } catch (Throwable t) {
            state.topUsedRefreshQueued = false;
            state.lastTopUsedQueryMs = 0;
        }
    }
    void refreshForegroundAppLocked(boolean forceTopUsed) {
        if (!access.usageAccessGranted()) {
            state.foregroundApp = null;
            state.previousApp = null;
            state.lastFgQueryMs = 0;
            state.topUsedApps = new ArrayList<>();
            state.cachedUsedSignature = "";
            state.lastTopUsedQueryMs = 0;
            return;
        }
        try {
            UsageStatsManager usm = (UsageStatsManager) state.context.getSystemService(Context.USAGE_STATS_SERVICE);
            if (usm == null) return;
            long now = System.currentTimeMillis();
            long begin = state.lastFgQueryMs > 0 ? state.lastFgQueryMs : now - 24L * 60 * 60 * 1000;
            UsageEvents events = usm.queryEvents(begin, now);
            UsageEvents.Event ev = new UsageEvents.Event();
            while (events != null && events.hasNextEvent()) {
                events.getNextEvent(ev);
                if (ev.getEventType() != UsageEvents.Event.MOVE_TO_FOREGROUND) continue;
                String pkg = ev.getPackageName();
                if (pkg == null || pkg.equals(state.foregroundApp)) continue;
                state.previousApp = state.foregroundApp;
                state.foregroundApp = pkg;
            }
            state.lastFgQueryMs = now;
            scheduleTopUsedRefreshLocked(forceTopUsed);
        } catch (Throwable ignored) {
        }
    }
    /**
     * Re-reads the last two distinct MOVE_TO_FOREGROUND packages from
     * UsageEvents and emits if changed. Incremental: only events since the
     * last query are scanned (first call looks back 24h). Runs on the
     * caller's thread — start/SCREEN_ON (main, small window) or
     * refreshAccess (service ioExecutor); never on a GATT callback.
     */
    void refreshForegroundApp() {
        synchronized (state) {
            refreshForegroundAppLocked(false);
        }
        diff.emitIfChanged();
    }
    void loadCachedThemeLocked() {
        try {
            SharedPreferences prefs = state.context.getSharedPreferences(
                    DeviceTelemetryMonitorState.THEME_PREFS, Context.MODE_PRIVATE);
            String raw = prefs.getString(DeviceTelemetryMonitorState.KEY_THEME, null);
            if (raw == null || raw.isEmpty()) return;
            Map<String, Integer> loaded = new LinkedHashMap<>();
            for (String part : raw.split(";")) {
                int eq = part.indexOf('=');
                if (eq <= 0 || eq + 1 >= part.length()) continue;
                loaded.put(part.substring(0, eq), Integer.parseInt(part.substring(eq + 1)));
            }
            if (!loaded.isEmpty()) {
                state.themeColors = loaded;
            }
        } catch (Throwable ignored) {}
    }
    void refreshThemeColorsLocked(WallpaperColors fallbackColors) {
        Map<String, Integer> next = new LinkedHashMap<>();
        try {
            fillThemeColors(next, fallbackColors);
        } catch (Throwable ignored) {}
        if (!next.isEmpty() && !next.equals(state.themeColors)) {
            state.themeColors = next;
            try {
                state.context.getSharedPreferences(DeviceTelemetryMonitorState.THEME_PREFS, Context.MODE_PRIVATE)
                        .edit()
                        .putString(DeviceTelemetryMonitorState.KEY_THEME, snapshots.themeSignature())
                        .apply();
            } catch (Throwable ignored) {}
        }
    }
    private void fillThemeColors(Map<String, Integer> next, WallpaperColors fallbackColors) {
        if (Build.VERSION.SDK_INT >= 34) {
            screenState.putSystemColor(next, "p", android.R.color.system_primary_light);
            screenState.putSystemColor(next, "pd", android.R.color.system_primary_dark);
            screenState.putSystemColor(next, "pc", android.R.color.system_primary_container_light);
            screenState.putSystemColor(next, "s", android.R.color.system_secondary_light);
            screenState.putSystemColor(next, "t", android.R.color.system_tertiary_light);
            screenState.putSystemColor(next, "sf", android.R.color.system_surface_light);
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            screenState.putSystemColor(next, "p", android.R.color.system_accent1_600);
            screenState.putSystemColor(next, "pd", android.R.color.system_accent1_200);
            screenState.putSystemColor(next, "pc", android.R.color.system_accent1_100);
            screenState.putSystemColor(next, "s", android.R.color.system_accent2_600);
            screenState.putSystemColor(next, "t", android.R.color.system_accent3_600);
            screenState.putSystemColor(next, "sf", android.R.color.system_neutral1_50);
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            fillWallpaperColors(next, fallbackColors);
        }
    }
    private void fillWallpaperColors(Map<String, Integer> next, WallpaperColors fallbackColors) {
        WallpaperColors wc = fallbackColors;
        if (wc == null) {
            WallpaperManager wm = WallpaperManager.getInstance(state.context);
            if (wm != null) wc = wm.getWallpaperColors(WallpaperManager.FLAG_SYSTEM);
        }
        if (wc == null) return;
        next.put("p", wc.getPrimaryColor().toArgb() & 0xFFFFFF);
        if (wc.getSecondaryColor() != null) {
            next.put("s", wc.getSecondaryColor().toArgb() & 0xFFFFFF);
        }
        if (wc.getTertiaryColor() != null) {
            next.put("t", wc.getTertiaryColor().toArgb() & 0xFFFFFF);
        }
    }
    void notifyNotificationsChanged() {
        if (!state.active) return;
        state.handler.removeCallbacks(diff.notifDebounceRunnable);
        state.handler.postDelayed(diff.notifDebounceRunnable, DeviceTelemetryMonitorState.NOTIF_DEBOUNCE_MS);
    }
}
