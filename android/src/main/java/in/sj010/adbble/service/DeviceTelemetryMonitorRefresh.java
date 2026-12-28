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
abstract class DeviceTelemetryMonitorRefresh extends DeviceTelemetryMonitorForeground {
    void refreshRingerMode(boolean emit) {
        int mapped = -1;
        if (audioManager != null) {
            switch (audioManager.getRingerMode()) {
                case AudioManager.RINGER_MODE_SILENT: mapped = 0; break;
                case AudioManager.RINGER_MODE_VIBRATE: mapped = 1; break;
                case AudioManager.RINGER_MODE_NORMAL: mapped = 2; break;
                default: mapped = -1; break;
            }
        }
        synchronized (this) {
            ringerMode = mapped;
        }
        if (emit) {
            emitIfChanged();
        }
    }
    synchronized void refreshDeviceName() {
        String name = null;
        try {
            name = Settings.Global.getString(context.getContentResolver(), "device_name");
        } catch (Throwable ignored) {}
        if (name == null || name.trim().isEmpty() || "null".equals(name.trim())) {
            name = Build.MODEL;
        }
        if (name != null && !name.trim().isEmpty()) {
            deviceName = name.trim();
        }
    }
    void applyBatteryIntent(Intent intent, boolean emit) {
        int level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1);
        int scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, 100);
        int status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1);
        int plugged = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0);
        if (level < 0 || scale <= 0) return;

        int pct = Math.min(100, Math.max(0, (level * 100) / scale));
        boolean charging = status == BatteryManager.BATTERY_STATUS_CHARGING || (plugged != 0 && pct < 100);
        synchronized (this) {
            batteryPct = pct;
            isCharging = charging;
        }
        if (emit) {
            emitIfChanged();
        }
    }
    public synchronized void start() {
        if (active) return;
        active = true;
        refreshAppInfo();
        refreshDeviceName();
        refreshRingerMode(false);
        refreshDndFilter(false);
        refreshNotificationCountValue();
        loadCachedThemeLocked();
        refreshThemeColorsLocked(null);
        android.os.PowerManager pm =
                (android.os.PowerManager) context.getSystemService(Context.POWER_SERVICE);
        screenOn = pm == null || pm.isInteractive();
        refreshLockedState();
        refreshForegroundApp();

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            try {
                WallpaperManager wm = WallpaperManager.getInstance(context);
                if (wm != null) {
                    colorsChangedListener = (colors, which) -> {
                        if ((which & WallpaperManager.FLAG_SYSTEM) != 0) {
                            synchronized (DeviceTelemetryMonitorRefresh.this) {
                                refreshThemeColorsLocked(colors);
                            }
                            emitIfChanged();
                        }
                    };
                    wm.addOnColorsChangedListener(colorsChangedListener, handler);
                }
            } catch (Throwable ignored) {}
        }

        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_BATTERY_CHANGED);
        filter.addAction(AudioManager.RINGER_MODE_CHANGED_ACTION);
        filter.addAction(NotificationManager.ACTION_INTERRUPTION_FILTER_CHANGED);
        filter.addAction(Intent.ACTION_SCREEN_ON);
        filter.addAction(Intent.ACTION_SCREEN_OFF);
        filter.addAction(Intent.ACTION_USER_PRESENT);

        receiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context ctx, Intent intent) {
                if (intent == null) return;
                String action = intent.getAction();
                if (Intent.ACTION_BATTERY_CHANGED.equals(action)) {
                    applyBatteryIntent(intent, true);
                } else if (AudioManager.RINGER_MODE_CHANGED_ACTION.equals(action)) {
                    refreshRingerMode(true);
                } else if (NotificationManager.ACTION_INTERRUPTION_FILTER_CHANGED.equals(action)) {
                    refreshDndFilter(true);
                } else if (Intent.ACTION_SCREEN_ON.equals(action)) {
                    // Unlock resumes the top activity first, so this catches
                    // the new frontmost app in the same emit as scr=true.
                    refreshLockedState();
                    refreshForegroundApp();
                    applyScreenState(true);
                } else if (Intent.ACTION_SCREEN_OFF.equals(action)) {
                    refreshLockedState();
                    applyScreenState(false);
                } else if (Intent.ACTION_USER_PRESENT.equals(action)) {
                    deviceLocked = false;
                    refreshForegroundApp();
                    emitIfChanged();
                }
            }
        };

        Intent sticky;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            sticky = context.registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED);
        } else {
            sticky = context.registerReceiver(receiver, filter);
        }
        if (sticky != null) {
            applyBatteryIntent(sticky, false);
        }
        emitIfChanged();
    }
    public synchronized void stop() {
        active = false;
        // Next session re-reads usage ranking instead of reusing it until TTL.
        lastTopUsedQueryMs = 0;
        handler.removeCallbacks(notifDebounceRunnable);
        if (receiver != null) {
            try {
                context.unregisterReceiver(receiver);
            } catch (IllegalArgumentException e) {
                android.util.Log.w("DeviceTelemetryMonitor", "unregisterReceiver failed", e);
            }
            receiver = null;
        }
        if (colorsChangedListener != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            try {
                WallpaperManager wm = WallpaperManager.getInstance(context);
                if (wm != null) {
                    wm.removeOnColorsChangedListener(colorsChangedListener);
                }
            } catch (Throwable ignored) {}
            colorsChangedListener = null;
        }
    }
}
