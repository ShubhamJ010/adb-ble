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
abstract class DeviceTelemetryMonitorAccess extends DeviceTelemetryMonitorState {
    public synchronized void setListener(Listener listener) {
        this.listener = listener;
    }
    public void setHeavyExecutor(Executor executor) {
        this.heavyExecutor = executor;
    }
    boolean hasPermission(String permission) {
        return context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED;
    }
    boolean batteryUnrestricted() {
        try {
            PowerManager pm = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
            return pm != null && pm.isIgnoringBatteryOptimizations(context.getPackageName());
        } catch (Throwable t) {
            return false;
        }
    }
    boolean usageAccessGranted() {
        try {
            AppOpsManager ops = (AppOpsManager) context.getSystemService(Context.APP_OPS_SERVICE);
            if (ops == null) return false;
            int mode = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                    ? ops.unsafeCheckOpNoThrow(
                            AppOpsManager.OPSTR_GET_USAGE_STATS,
                            android.os.Process.myUid(),
                            context.getPackageName())
                    : ops.checkOpNoThrow(
                            AppOpsManager.OPSTR_GET_USAGE_STATS,
                            android.os.Process.myUid(),
                            context.getPackageName());
            return mode == AppOpsManager.MODE_ALLOWED;
        } catch (Throwable t) {
            return false;
        }
    }
    /**
     * Deterministic 8-hex build fingerprint from the installed APK's central
     * directory CRCs so same-version rebuilds still trigger Mac auto-update.
     */
    String computeApkBuildTag() {
        try {
            String sourceDir = context.getApplicationInfo().sourceDir;
            if (sourceDir == null) return null;
            TreeMap<String, Long> entries = new TreeMap<>();
            try (ZipFile zf = new ZipFile(sourceDir)) {
                java.util.Enumeration<? extends ZipEntry> e = zf.entries();
                while (e.hasMoreElements()) {
                    ZipEntry ze = e.nextElement();
                    String name = ze.getName();
                    if ("AndroidManifest.xml".equals(name)
                            || "resources.arsc".equals(name)
                            || (name.startsWith("classes") && name.endsWith(".dex"))) {
                        entries.put(name, ze.getCrc());
                    }
                }
            }
            if (entries.isEmpty()) return null;
            StringBuilder sb = new StringBuilder();
            for (Map.Entry<String, Long> entry : entries.entrySet()) {
                if (sb.length() > 0) sb.append(';');
                sb.append(entry.getKey()).append(':').append(entry.getValue());
            }
            byte[] hash = MessageDigest.getInstance("SHA-256")
                    .digest(sb.toString().getBytes(StandardCharsets.UTF_8));
            StringBuilder hex = new StringBuilder(8);
            for (int i = 0; i < 4; i++) {
                hex.append(String.format("%02x", hash[i] & 0xFF));
            }
            return hex.toString();
        } catch (Throwable t) {
            return null;
        }
    }
    boolean shizukuGranted() {
        try {
            return Shizuku.pingBinder()
                    && Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED;
        } catch (Throwable t) {
            return false;
        }
    }
    boolean notificationListenerEnabled() {
        try {
            String enabled = Settings.Secure.getString(
                    context.getContentResolver(), "enabled_notification_listeners");
            if (enabled == null || enabled.isEmpty()) return false;
            String component = new android.content.ComponentName(
                    context, NotificationForwarder.class).flattenToString();
            return enabled.contains(component) || enabled.contains(context.getPackageName());
        } catch (Throwable t) {
            return false;
        }
    }
    synchronized void refreshNotificationCountValue() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        notificationCount = nf != null ? nf.countVisibleNotifications() : 0;
    }
    synchronized String usedSignature() {
        return cachedUsedSignature;
    }
}
