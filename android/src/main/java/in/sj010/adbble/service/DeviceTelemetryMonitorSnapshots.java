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
abstract class DeviceTelemetryMonitorSnapshots extends DeviceTelemetryMonitorAccess {
    /**
     * Caches the package version and the access flags the Mac shows next to it.
     * Runs once from `start()` and again from `refreshAccess()`.
     */
    synchronized void refreshAppInfo() {
        try {
            PackageManager pm = context.getPackageManager();
            android.content.pm.PackageInfo info = pm.getPackageInfo(context.getPackageName(), 0);
            appVersionCode = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
                    ? (int) info.getLongVersionCode()
                    : info.versionCode;
            appVersionName = info.versionName;
        } catch (Throwable t) {
            appVersionCode = -1;
            appVersionName = null;
        }
        if (appBuild == null) {
            appBuild = computeApkBuildTag();
        }

        Map<String, Boolean> perms = new LinkedHashMap<>();
        perms.put("bt", hasPermission(Manifest.permission.BLUETOOTH_CONNECT)
                && hasPermission(Manifest.permission.BLUETOOTH_SCAN)
                && hasPermission(Manifest.permission.BLUETOOTH_ADVERTISE));
        perms.put("notif", Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU
                || hasPermission(Manifest.permission.POST_NOTIFICATIONS));
        perms.put("media", Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU
                || hasPermission(Manifest.permission.READ_MEDIA_IMAGES));
        perms.put("shizuku", shizukuGranted());
        perms.put("overlay", Settings.canDrawOverlays(context));
        perms.put("listener", notificationListenerEnabled());
        perms.put("usage", usageAccessGranted());
        perms.put("battery", batteryUnrestricted());
        permissionState = perms;
    }
    synchronized String permissionSignature() {
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<String, Boolean> e : permissionState.entrySet()) {
            sb.append(e.getKey()).append('=').append(e.getValue()).append(';');
        }
        return sb.toString();
    }
    synchronized String themeSignature() {
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<String, Integer> e : themeColors.entrySet()) {
            sb.append(e.getKey()).append('=').append(e.getValue()).append(';');
        }
        return sb.toString();
    }
    synchronized void snapshotLastEmittedLocked() {
        lastEmittedBattery = batteryPct;
        lastEmittedCharging = isCharging;
        lastEmittedRinger = ringerMode;
        lastEmittedDndFilter = dndFilter;
        lastEmittedNotifCount = notificationCount;
        lastEmittedName = deviceName;
        lastEmittedScreen = screenOn;
        lastEmittedLocked = deviceLocked;
        lastEmittedForegroundApp = foregroundApp;
        lastEmittedPreviousApp = previousApp;
        lastEmittedUsedSignature = usedSignature();
        lastEmittedVersion = appVersionCode;
        lastEmittedBuild = appBuild;
        lastEmittedPermissionSignature = permissionSignature();
        lastEmittedThemeSignature = themeSignature();
    }
    public synchronized byte[] toCborBytes() {
        Map<String, Object> m = new LinkedHashMap<>();
        if (batteryPct >= 0) {
            m.put("bat", batteryPct);
        }
        m.put("chg", isCharging);
        m.put("rng", ringerMode);
        m.put("dnd", dndFilter);
        m.put("nc", notificationCount);
        m.put("name", deviceName);
        m.put("scr", screenOn);
        m.put("lck", deviceLocked);
        if (foregroundApp != null) {
            m.put("fg", foregroundApp);
        }
        if (previousApp != null) {
            m.put("prev", previousApp);
        }
        if (!topUsedApps.isEmpty()) {
            m.put("used", new ArrayList<>(topUsedApps));
        }
        if (appVersionCode > 0) {
            m.put("vc", appVersionCode);
        }
        if (appVersionName != null) {
            m.put("ver", appVersionName);
        }
        if (appBuild != null) {
            m.put("bld", appBuild);
        }
        if (!permissionState.isEmpty()) {
            m.put("perm", new LinkedHashMap<>(permissionState));
        }
        if (!themeColors.isEmpty()) {
            m.put("thm", new LinkedHashMap<>(themeColors));
        }
        return CborCodec.encode(m);
    }
    synchronized boolean sameAppState() {
        return Objects.equals(foregroundApp, lastEmittedForegroundApp)
                && Objects.equals(previousApp, lastEmittedPreviousApp)
                && Objects.equals(usedSignature(), lastEmittedUsedSignature)
                && appVersionCode == lastEmittedVersion
                && Objects.equals(appBuild, lastEmittedBuild);
    }
    synchronized boolean sameThemeState() {
        return Objects.equals(permissionSignature(), lastEmittedPermissionSignature)
                && Objects.equals(themeSignature(), lastEmittedThemeSignature);
    }
}
