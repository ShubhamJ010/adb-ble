package in.sj010.adbble.usage;

import in.sj010.adbble.notify.NotificationForwarder;

import android.app.AppOpsManager;
import android.content.Context;
import android.content.pm.PackageManager;
import android.os.Build;
import android.os.PowerManager;
import android.provider.Settings;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Map;
import java.util.concurrent.Executor;
import java.util.TreeMap;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

import rikka.shizuku.Shizuku;

final class DeviceTelemetryMonitorAccess {
    private final DeviceTelemetryMonitorState state;

    DeviceTelemetryMonitorAccess(DeviceTelemetryMonitorState state) {
        this.state = state;
    }

    void setListener(DeviceTelemetryMonitor.Listener listener) {
        synchronized (state) {
            state.listener = listener;
        }
    }
    void setHeavyExecutor(Executor executor) {
        state.heavyExecutor = executor;
    }
    boolean hasPermission(String permission) {
        return state.context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED;
    }
    boolean batteryUnrestricted() {
        try {
            PowerManager pm = (PowerManager) state.context.getSystemService(Context.POWER_SERVICE);
            return pm != null && pm.isIgnoringBatteryOptimizations(state.context.getPackageName());
        } catch (Throwable t) {
            return false;
        }
    }
    boolean usageAccessGranted() {
        try {
            AppOpsManager ops = (AppOpsManager) state.context.getSystemService(Context.APP_OPS_SERVICE);
            if (ops == null) return false;
            int mode = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                    ? ops.unsafeCheckOpNoThrow(
                            AppOpsManager.OPSTR_GET_USAGE_STATS,
                            android.os.Process.myUid(),
                            state.context.getPackageName())
                    : ops.checkOpNoThrow(
                            AppOpsManager.OPSTR_GET_USAGE_STATS,
                            android.os.Process.myUid(),
                            state.context.getPackageName());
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
            String sourceDir = state.context.getApplicationInfo().sourceDir;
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
                    state.context.getContentResolver(), "enabled_notification_listeners");
            if (enabled == null || enabled.isEmpty()) return false;
            String component = new android.content.ComponentName(
                    state.context, NotificationForwarder.class).flattenToString();
            return enabled.contains(component) || enabled.contains(state.context.getPackageName());
        } catch (Throwable t) {
            return false;
        }
    }
    void refreshNotificationCountValue() {
        synchronized (state) {
            NotificationForwarder nf = NotificationForwarder.getInstance();
            state.notificationCount = nf != null ? nf.countVisibleNotifications() : 0;
        }
    }
    String usedSignature() {
        synchronized (state) {
            return state.cachedUsedSignature;
        }
    }
}
