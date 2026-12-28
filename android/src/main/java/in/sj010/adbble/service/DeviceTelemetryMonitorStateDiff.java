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
abstract class DeviceTelemetryMonitorStateDiff extends DeviceTelemetryMonitorSnapshots {
    boolean sameDeviceState() {
        return batteryPct == lastEmittedBattery
                && isCharging == lastEmittedCharging
                && ringerMode == lastEmittedRinger
                && dndFilter == lastEmittedDndFilter
                && notificationCount == lastEmittedNotifCount
                && Objects.equals(deviceName, lastEmittedName)
                && screenOn == lastEmittedScreen
                && deviceLocked == lastEmittedLocked;
    }
    boolean sameTelemetryState() {
        return sameDeviceState() && sameAppState() && sameThemeState();
    }
    void emitIfChanged() {
        final byte[] payload;
        final Listener target;
        synchronized (this) {
            if (sameTelemetryState()) return;
            snapshotLastEmittedLocked();
            target = listener;
            payload = target != null ? toCborBytes() : null;
        }
        if (target != null && payload != null) {
            target.onTelemetryChanged(payload);
        }
    }
    void refreshNotificationCount() {
        refreshNotificationCountValue();
        emitIfChanged();
    }
    final Runnable notifDebounceRunnable = this::refreshNotificationCount;
}
