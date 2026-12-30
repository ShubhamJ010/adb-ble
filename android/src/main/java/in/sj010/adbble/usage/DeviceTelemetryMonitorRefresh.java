package in.sj010.adbble.usage;

import android.app.WallpaperManager;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.app.NotificationManager;
import android.media.AudioManager;
import android.os.BatteryManager;
import android.os.Build;
import android.os.PowerManager;
import android.provider.Settings;

final class DeviceTelemetryMonitorRefresh {
    private final DeviceTelemetryMonitorState state;
    private final DeviceTelemetryMonitorAccess access;
    private final DeviceTelemetryMonitorSnapshots snapshots;
    private final DeviceTelemetryMonitorStateDiff diff;
    private final DeviceTelemetryMonitorScreenState screenState;
    private final DeviceTelemetryMonitorForeground foreground;

    DeviceTelemetryMonitorRefresh(DeviceTelemetryMonitorState state,
                                  DeviceTelemetryMonitorAccess access,
                                  DeviceTelemetryMonitorSnapshots snapshots,
                                  DeviceTelemetryMonitorStateDiff diff,
                                  DeviceTelemetryMonitorScreenState screenState,
                                  DeviceTelemetryMonitorForeground foreground) {
        this.state = state;
        this.access = access;
        this.snapshots = snapshots;
        this.diff = diff;
        this.screenState = screenState;
        this.foreground = foreground;
    }

    void refreshRingerMode(boolean emit) {
        int mapped = -1;
        if (state.audioManager != null) {
            switch (state.audioManager.getRingerMode()) {
                case AudioManager.RINGER_MODE_SILENT: mapped = 0; break;
                case AudioManager.RINGER_MODE_VIBRATE: mapped = 1; break;
                case AudioManager.RINGER_MODE_NORMAL: mapped = 2; break;
                default: mapped = -1; break;
            }
        }
        synchronized (state) {
            state.ringerMode = mapped;
        }
        if (emit) {
            diff.emitIfChanged();
        }
    }
    void refreshDeviceName() {
        synchronized (state) {
            String name = null;
            try {
                name = Settings.Global.getString(state.context.getContentResolver(), "device_name");
            } catch (Throwable ignored) {}
            if (name == null || name.trim().isEmpty() || "null".equals(name.trim())) {
                name = Build.MODEL;
            }
            if (name != null && !name.trim().isEmpty()) {
                state.deviceName = name.trim();
            }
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
        synchronized (state) {
            state.batteryPct = pct;
            state.isCharging = charging;
        }
        if (emit) {
            diff.emitIfChanged();
        }
    }
    void start() {
        synchronized (state) {
            if (state.active) return;
            state.active = true;
            snapshots.refreshAppInfo();
            refreshDeviceName();
            refreshRingerMode(false);
            screenState.refreshDndFilter(false);
            access.refreshNotificationCountValue();
            foreground.loadCachedThemeLocked();
            foreground.refreshThemeColorsLocked(null);
            android.os.PowerManager pm =
                    (android.os.PowerManager) state.context.getSystemService(Context.POWER_SERVICE);
            state.screenOn = pm == null || pm.isInteractive();
            screenState.refreshLockedState();
            foreground.refreshForegroundApp();

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                try {
                    WallpaperManager wm = WallpaperManager.getInstance(state.context);
                    if (wm != null) {
                        state.colorsChangedListener = (colors, which) -> {
                            if ((which & WallpaperManager.FLAG_SYSTEM) != 0) {
                                synchronized (state) {
                                    foreground.refreshThemeColorsLocked(colors);
                                }
                                diff.emitIfChanged();
                            }
                        };
                        wm.addOnColorsChangedListener(state.colorsChangedListener, state.handler);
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

            state.receiver = new BroadcastReceiver() {
                @Override
                public void onReceive(Context ctx, Intent intent) {
                    if (intent == null) return;
                    String action = intent.getAction();
                    if (Intent.ACTION_BATTERY_CHANGED.equals(action)) {
                        applyBatteryIntent(intent, true);
                    } else if (AudioManager.RINGER_MODE_CHANGED_ACTION.equals(action)) {
                        refreshRingerMode(true);
                    } else if (NotificationManager.ACTION_INTERRUPTION_FILTER_CHANGED.equals(action)) {
                        screenState.refreshDndFilter(true);
                    } else if (Intent.ACTION_SCREEN_ON.equals(action)) {
                        // Unlock resumes the top activity first, so this catches
                        // the new frontmost app in the same emit as scr=true.
                        screenState.refreshLockedState();
                        foreground.refreshForegroundApp();
                        screenState.applyScreenState(true);
                    } else if (Intent.ACTION_SCREEN_OFF.equals(action)) {
                        screenState.refreshLockedState();
                        screenState.applyScreenState(false);
                    } else if (Intent.ACTION_USER_PRESENT.equals(action)) {
                        state.deviceLocked = false;
                        foreground.refreshForegroundApp();
                        diff.emitIfChanged();
                    }
                }
            };

            Intent sticky;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                sticky = state.context.registerReceiver(state.receiver, filter, Context.RECEIVER_EXPORTED);
            } else {
                sticky = state.context.registerReceiver(state.receiver, filter);
            }
            if (sticky != null) {
                applyBatteryIntent(sticky, false);
            }
            diff.emitIfChanged();
        }
    }
    void stop() {
        synchronized (state) {
            state.active = false;
            // Next session re-reads usage ranking instead of reusing it until TTL.
            state.lastTopUsedQueryMs = 0;
            state.handler.removeCallbacks(diff.notifDebounceRunnable);
            if (state.receiver != null) {
                try {
                    state.context.unregisterReceiver(state.receiver);
                } catch (IllegalArgumentException e) {
                    android.util.Log.w("DeviceTelemetryMonitor", "unregisterReceiver failed", e);
                }
                state.receiver = null;
            }
            if (state.colorsChangedListener != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                try {
                    WallpaperManager wm = WallpaperManager.getInstance(state.context);
                    if (wm != null) {
                        wm.removeOnColorsChangedListener(state.colorsChangedListener);
                    }
                } catch (Throwable ignored) {}
                state.colorsChangedListener = null;
            }
        }
    }
}
