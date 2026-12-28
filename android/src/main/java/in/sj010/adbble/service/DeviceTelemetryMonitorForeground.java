package in.sj010.adbble.service;

import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;

import android.Manifest;
import android.app.AppOpsManager;
import android.app.WallpaperColors;
import android.app.WallpaperManager;
import android.app.usage.UsageEvents;
import android.app.usage.UsageStats;
import android.app.usage.UsageStatsManager;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.app.NotificationManager;
import android.content.SharedPreferences;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.media.AudioManager;
import android.os.BatteryManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.Settings;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.Objects;
import java.util.concurrent.Executor;
import java.util.TreeMap;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

import rikka.shizuku.Shizuku;

/**
 * Observes local Android telemetry (battery, charging state, ringer mode,
 * active notification count, device name) using native Android APIs without ADB.
 */
abstract class DeviceTelemetryMonitorForeground extends DeviceTelemetryMonitorScreenState {
    /**
     * Throttled, off-thread top-used refresh: the weekly usage query and the
     * launcher-app scan are heavy, so they run on the service worker pool at
     * most once per TTL instead of on every screen-on or BLE callback.
     */
    void scheduleTopUsedRefreshLocked(boolean force) {
        long now = System.currentTimeMillis();
        if (!force && now - lastTopUsedQueryMs < TOP_USED_TTL_MS) return;
        if (topUsedRefreshQueued) return;
        lastTopUsedQueryMs = now;
        Executor exec = heavyExecutor;
        if (exec == null) {
            refreshTopUsedAppsLocked(now);
            return;
        }
        topUsedRefreshQueued = true;
        try {
            exec.execute(() -> {
                synchronized (DeviceTelemetryMonitorForeground.this) {
                    topUsedRefreshQueued = false;
                    if (!active) return;
                }
                // Heavy queries stay outside the monitor lock: BLE callbacks
                // and screen-on receivers must never wait for them.
                List<Map<String, Object>> next = computeTopUsedApps(System.currentTimeMillis());
                synchronized (DeviceTelemetryMonitorForeground.this) {
                    if (!active) return;
                    topUsedApps = next;
                    cachedUsedSignature = buildUsedSignature(next);
                }
                emitIfChanged();
            });
        } catch (Throwable t) {
            topUsedRefreshQueued = false;
            lastTopUsedQueryMs = 0;
        }
    }
    void refreshForegroundAppLocked(boolean forceTopUsed) {
        if (!usageAccessGranted()) {
            foregroundApp = null;
            previousApp = null;
            lastFgQueryMs = 0;
            topUsedApps = new ArrayList<>();
            cachedUsedSignature = "";
            lastTopUsedQueryMs = 0;
            return;
        }
        try {
            UsageStatsManager usm = (UsageStatsManager) context.getSystemService(Context.USAGE_STATS_SERVICE);
            if (usm == null) return;
            long now = System.currentTimeMillis();
            long begin = lastFgQueryMs > 0 ? lastFgQueryMs : now - 24L * 60 * 60 * 1000;
            UsageEvents events = usm.queryEvents(begin, now);
            UsageEvents.Event ev = new UsageEvents.Event();
            while (events != null && events.hasNextEvent()) {
                events.getNextEvent(ev);
                if (ev.getEventType() != UsageEvents.Event.MOVE_TO_FOREGROUND) continue;
                String pkg = ev.getPackageName();
                if (pkg == null || pkg.equals(foregroundApp)) continue;
                previousApp = foregroundApp;
                foregroundApp = pkg;
            }
            lastFgQueryMs = now;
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
    public void refreshForegroundApp() {
        synchronized (this) {
            refreshForegroundAppLocked(false);
        }
        emitIfChanged();
    }
    void loadCachedThemeLocked() {
        try {
            SharedPreferences prefs = context.getSharedPreferences(THEME_PREFS, Context.MODE_PRIVATE);
            String raw = prefs.getString(KEY_THEME, null);
            if (raw == null || raw.isEmpty()) return;
            Map<String, Integer> loaded = new LinkedHashMap<>();
            for (String part : raw.split(";")) {
                int eq = part.indexOf('=');
                if (eq <= 0 || eq + 1 >= part.length()) continue;
                loaded.put(part.substring(0, eq), Integer.parseInt(part.substring(eq + 1)));
            }
            if (!loaded.isEmpty()) {
                themeColors = loaded;
            }
        } catch (Throwable ignored) {}
    }
    void refreshThemeColorsLocked(WallpaperColors fallbackColors) {
        Map<String, Integer> next = new LinkedHashMap<>();
        try {
            fillThemeColors(next, fallbackColors);
        } catch (Throwable ignored) {}
        if (!next.isEmpty() && !next.equals(themeColors)) {
            themeColors = next;
            try {
                context.getSharedPreferences(THEME_PREFS, Context.MODE_PRIVATE)
                        .edit()
                        .putString(KEY_THEME, themeSignature())
                        .apply();
            } catch (Throwable ignored) {}
        }
    }
    private void fillThemeColors(Map<String, Integer> next, WallpaperColors fallbackColors) {
        if (Build.VERSION.SDK_INT >= 34) {
            putSystemColor(next, "p", android.R.color.system_primary_light);
            putSystemColor(next, "pd", android.R.color.system_primary_dark);
            putSystemColor(next, "pc", android.R.color.system_primary_container_light);
            putSystemColor(next, "s", android.R.color.system_secondary_light);
            putSystemColor(next, "t", android.R.color.system_tertiary_light);
            putSystemColor(next, "sf", android.R.color.system_surface_light);
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            putSystemColor(next, "p", android.R.color.system_accent1_600);
            putSystemColor(next, "pd", android.R.color.system_accent1_200);
            putSystemColor(next, "pc", android.R.color.system_accent1_100);
            putSystemColor(next, "s", android.R.color.system_accent2_600);
            putSystemColor(next, "t", android.R.color.system_accent3_600);
            putSystemColor(next, "sf", android.R.color.system_neutral1_50);
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            fillWallpaperColors(next, fallbackColors);
        }
    }
    private void fillWallpaperColors(Map<String, Integer> next, WallpaperColors fallbackColors) {
        WallpaperColors wc = fallbackColors;
        if (wc == null) {
            WallpaperManager wm = WallpaperManager.getInstance(context);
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
    public void notifyNotificationsChanged() {
        if (!active) return;
        handler.removeCallbacks(notifDebounceRunnable);
        handler.postDelayed(notifDebounceRunnable, NOTIF_DEBOUNCE_MS);
    }
}
