package in.sj010.adbble.usage;

import in.sj010.adbble.protocol.CborCodec;

import android.Manifest;
import android.content.pm.PackageManager;
import android.os.Build;
import android.provider.Settings;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

final class DeviceTelemetryMonitorSnapshots {
    private final DeviceTelemetryMonitorState state;
    private final DeviceTelemetryMonitorAccess access;

    DeviceTelemetryMonitorSnapshots(DeviceTelemetryMonitorState state,
                                    DeviceTelemetryMonitorAccess access) {
        this.state = state;
        this.access = access;
    }

    /**
     * Caches the package version and the access flags the Mac shows next to it.
     * Runs once from `start()` and again from `refreshAccess()`.
     */
    void refreshAppInfo() {
        synchronized (state) {
            try {
                PackageManager pm = state.context.getPackageManager();
                android.content.pm.PackageInfo info = pm.getPackageInfo(state.context.getPackageName(), 0);
                state.appVersionCode = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
                        ? (int) info.getLongVersionCode()
                        : info.versionCode;
                state.appVersionName = info.versionName;
            } catch (Throwable t) {
                state.appVersionCode = -1;
                state.appVersionName = null;
            }
            if (state.appBuild == null) {
                state.appBuild = access.computeApkBuildTag();
            }

            Map<String, Boolean> perms = new LinkedHashMap<>();
            perms.put("bt", access.hasPermission(Manifest.permission.BLUETOOTH_CONNECT)
                    && access.hasPermission(Manifest.permission.BLUETOOTH_SCAN)
                    && access.hasPermission(Manifest.permission.BLUETOOTH_ADVERTISE));
            perms.put("notif", Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU
                    || access.hasPermission(Manifest.permission.POST_NOTIFICATIONS));
            perms.put("media", Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU
                    || access.hasPermission(Manifest.permission.READ_MEDIA_IMAGES));
            perms.put("shizuku", access.shizukuGranted());
            perms.put("overlay", Settings.canDrawOverlays(state.context));
            perms.put("listener", access.notificationListenerEnabled());
            perms.put("usage", access.usageAccessGranted());
            perms.put("battery", access.batteryUnrestricted());
            state.permissionState = perms;
        }
    }
    String permissionSignature() {
        synchronized (state) {
            StringBuilder sb = new StringBuilder();
            for (Map.Entry<String, Boolean> e : state.permissionState.entrySet()) {
                sb.append(e.getKey()).append('=').append(e.getValue()).append(';');
            }
            return sb.toString();
        }
    }
    String themeSignature() {
        synchronized (state) {
            StringBuilder sb = new StringBuilder();
            for (Map.Entry<String, Integer> e : state.themeColors.entrySet()) {
                sb.append(e.getKey()).append('=').append(e.getValue()).append(';');
            }
            return sb.toString();
        }
    }
    void snapshotLastEmittedLocked() {
        state.lastEmittedBattery = state.batteryPct;
        state.lastEmittedCharging = state.isCharging;
        state.lastEmittedRinger = state.ringerMode;
        state.lastEmittedDndFilter = state.dndFilter;
        state.lastEmittedNotifCount = state.notificationCount;
        state.lastEmittedName = state.deviceName;
        state.lastEmittedScreen = state.screenOn;
        state.lastEmittedLocked = state.deviceLocked;
        state.lastEmittedForegroundApp = state.foregroundApp;
        state.lastEmittedPreviousApp = state.previousApp;
        state.lastEmittedUsedSignature = access.usedSignature();
        state.lastEmittedVersion = state.appVersionCode;
        state.lastEmittedBuild = state.appBuild;
        state.lastEmittedPermissionSignature = permissionSignature();
        state.lastEmittedThemeSignature = themeSignature();
    }
    byte[] toCborBytes() {
        synchronized (state) {
            Map<String, Object> m = new LinkedHashMap<>();
            if (state.batteryPct >= 0) {
                m.put("bat", state.batteryPct);
            }
            m.put("chg", state.isCharging);
            m.put("rng", state.ringerMode);
            m.put("dnd", state.dndFilter);
            m.put("nc", state.notificationCount);
            m.put("name", state.deviceName);
            m.put("scr", state.screenOn);
            m.put("lck", state.deviceLocked);
            if (state.foregroundApp != null) {
                m.put("fg", state.foregroundApp);
            }
            if (state.previousApp != null) {
                m.put("prev", state.previousApp);
            }
            if (!state.topUsedApps.isEmpty()) {
                m.put("used", new ArrayList<>(state.topUsedApps));
            }
            if (state.appVersionCode > 0) {
                m.put("vc", state.appVersionCode);
            }
            if (state.appVersionName != null) {
                m.put("ver", state.appVersionName);
            }
            if (state.appBuild != null) {
                m.put("bld", state.appBuild);
            }
            if (!state.permissionState.isEmpty()) {
                m.put("perm", new LinkedHashMap<>(state.permissionState));
            }
            if (!state.themeColors.isEmpty()) {
                m.put("thm", new LinkedHashMap<>(state.themeColors));
            }
            return CborCodec.encode(m);
        }
    }
    boolean sameAppState() {
        synchronized (state) {
            return Objects.equals(state.foregroundApp, state.lastEmittedForegroundApp)
                    && Objects.equals(state.previousApp, state.lastEmittedPreviousApp)
                    && Objects.equals(access.usedSignature(), state.lastEmittedUsedSignature)
                    && state.appVersionCode == state.lastEmittedVersion
                    && Objects.equals(state.appBuild, state.lastEmittedBuild);
        }
    }
    boolean sameThemeState() {
        synchronized (state) {
            return Objects.equals(permissionSignature(), state.lastEmittedPermissionSignature)
                    && Objects.equals(themeSignature(), state.lastEmittedThemeSignature);
        }
    }
}
