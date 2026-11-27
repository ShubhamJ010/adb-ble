package in.sj010.adbble.service;

import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.media.AudioManager;
import android.os.BatteryManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/**
 * Observes local Android telemetry (battery, charging state, ringer mode,
 * active notification count, device name) using native Android APIs without ADB.
 */
public final class DeviceTelemetryMonitor {
    public interface Listener {
        void onTelemetryChanged(byte[] cborPayload);
    }

    private static final long NOTIF_DEBOUNCE_MS = 350L;

    private final Context context;
    private final AudioManager audioManager;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable notifDebounceRunnable = this::refreshNotificationCount;

    private Listener listener;
    private BroadcastReceiver receiver;
    private volatile boolean active = false;

    private int batteryPct = -1;
    private boolean isCharging = false;
    private int ringerMode = -1;
    private int notificationCount = 0;
    private String deviceName = Build.MODEL != null ? Build.MODEL : "Android";
    /** Screen awake state; the Mac uses it for the clipboard screen gate. */
    private volatile boolean screenOn = true;

    private int lastEmittedBattery = -2;
    private boolean lastEmittedCharging = false;
    private int lastEmittedRinger = -2;
    private int lastEmittedNotifCount = -1;
    private String lastEmittedName = null;
    private boolean lastEmittedScreen = true;

    public DeviceTelemetryMonitor(Context context) {
        this.context = context.getApplicationContext();
        this.audioManager = (AudioManager) this.context.getSystemService(Context.AUDIO_SERVICE);
    }

    public void setListener(Listener listener) {
        this.listener = listener;
    }

    public synchronized void start() {
        if (active) return;
        active = true;
        refreshDeviceName();
        refreshRingerMode(false);
        refreshNotificationCountValue();
        android.os.PowerManager pm =
                (android.os.PowerManager) context.getSystemService(Context.POWER_SERVICE);
        screenOn = pm == null || pm.isInteractive();

        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_BATTERY_CHANGED);
        filter.addAction(AudioManager.RINGER_MODE_CHANGED_ACTION);
        filter.addAction(Intent.ACTION_SCREEN_ON);
        filter.addAction(Intent.ACTION_SCREEN_OFF);

        receiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context ctx, Intent intent) {
                if (intent == null) return;
                String action = intent.getAction();
                if (Intent.ACTION_BATTERY_CHANGED.equals(action)) {
                    applyBatteryIntent(intent, true);
                } else if (AudioManager.RINGER_MODE_CHANGED_ACTION.equals(action)) {
                    refreshRingerMode(true);
                } else if (Intent.ACTION_SCREEN_ON.equals(action)) {
                    applyScreenState(true);
                } else if (Intent.ACTION_SCREEN_OFF.equals(action)) {
                    applyScreenState(false);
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
        handler.removeCallbacks(notifDebounceRunnable);
        if (receiver != null) {
            try {
                context.unregisterReceiver(receiver);
            } catch (Exception ignored) {}
            receiver = null;
        }
    }

    public void notifyNotificationsChanged() {
        if (!active) return;
        handler.removeCallbacks(notifDebounceRunnable);
        handler.postDelayed(notifDebounceRunnable, NOTIF_DEBOUNCE_MS);
    }

    public synchronized byte[] toCborBytes() {
        Map<String, Object> m = new LinkedHashMap<>();
        if (batteryPct >= 0) {
            m.put("bat", batteryPct);
        }
        m.put("chg", isCharging);
        m.put("rng", ringerMode);
        m.put("nc", notificationCount);
        m.put("name", deviceName);
        m.put("scr", screenOn);
        return CborCodec.encode(m);
    }

    private void applyScreenState(boolean on) {
        if (screenOn == on) return;
        screenOn = on;
        emitIfChanged();
    }

    private void refreshNotificationCount() {
        refreshNotificationCountValue();
        emitIfChanged();
    }

    private synchronized void refreshNotificationCountValue() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        notificationCount = nf != null ? nf.countVisibleNotifications() : 0;
    }

    private synchronized void refreshDeviceName() {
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

    private void refreshRingerMode(boolean emit) {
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

    private void applyBatteryIntent(Intent intent, boolean emit) {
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

    private void emitIfChanged() {
        final byte[] payload;
        final Listener target;
        synchronized (this) {
            if (batteryPct == lastEmittedBattery
                    && isCharging == lastEmittedCharging
                    && ringerMode == lastEmittedRinger
                    && notificationCount == lastEmittedNotifCount
                    && Objects.equals(deviceName, lastEmittedName)
                    && screenOn == lastEmittedScreen) {
                return;
            }
            lastEmittedBattery = batteryPct;
            lastEmittedCharging = isCharging;
            lastEmittedRinger = ringerMode;
            lastEmittedNotifCount = notificationCount;
            lastEmittedName = deviceName;
            lastEmittedScreen = screenOn;
            target = listener;
            payload = target != null ? toCborBytes() : null;
        }
        if (target != null && payload != null) {
            target.onTelemetryChanged(payload);
        }
    }
}
