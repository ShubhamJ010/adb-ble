package in.sj010.adbble.service;

import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.notify.AdbPortNotifications;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.usage.DeviceTelemetryMonitor;
import in.sj010.adbble.usage.UsageTracker;

import android.app.Service;
import android.content.Intent;
import android.net.Uri;
import android.os.Handler;
import android.provider.Settings;
import android.util.Log;

import java.util.concurrent.ExecutorService;

import rikka.shizuku.Shizuku;

/** Owns Shizuku binder listeners, permission flow and notification-access grants. */
final class ShizukuHooks {
    interface Host {
        boolean isMacConnected();

        void rehookClipboardMonitorIfNeeded();

        void resetPrivilegedHook();

        void ensureAppOpsPermissionAsync();

        DeviceTelemetryMonitor telemetryMonitor();

        UsageTracker usageTracker();

        void refreshEndpointAsync(boolean force);

        void broadcastNotifConfig();
    }

    private final Service service;
    private final Handler handler;
    private final ExecutorService ioExecutor;
    private final Host host;

    private AdbWifi adbWifi;
    private AdbPortNotifications adbPortNotifications;

    private final Shizuku.OnBinderReceivedListener binderListener;
    private final Shizuku.OnBinderDeadListener deadListener;
    private final Shizuku.OnRequestPermissionResultListener permListener;

    ShizukuHooks(Service service, Handler handler, ExecutorService ioExecutor, Host host) {
        this.service = service;
        this.handler = handler;
        this.ioExecutor = ioExecutor;
        this.host = host;
        this.binderListener = this::onBinderReceived;
        this.deadListener = this::onBinderDead;
        this.permListener = this::onPermissionResult;
    }

    private void onBinderReceived() {
        Log.i(AdbBleService.TAG, "Shizuku binder received");
        ServiceIo.runOnIo(ioExecutor, () -> {
            host.rehookClipboardMonitorIfNeeded();
            DeviceTelemetryMonitor monitor = host.telemetryMonitor();
            if (monitor != null) {
                monitor.refreshAccess();
            }
            if (!host.isMacConnected()) return;
            Log.i(AdbBleService.TAG, "Shizuku binder received -> refreshing ADB state");
            host.refreshEndpointAsync(false);
        });
    }

    private void onBinderDead() {
        Log.i(AdbBleService.TAG, "Shizuku binder dead");
        host.resetPrivilegedHook();
        ServiceIo.runOnIo(ioExecutor, () -> {
            DeviceTelemetryMonitor monitor = host.telemetryMonitor();
            if (monitor != null) {
                monitor.refreshAccess();
            }
            if (!host.isMacConnected()) return;
            Log.i(AdbBleService.TAG, "Shizuku binder dead -> refreshing ADB state");
            host.refreshEndpointAsync(false);
        });
    }

    private void onPermissionResult(int requestCode, int grantResult) {
        if (requestCode != AdbBleService.SHIZUKU_PERM_REQUEST_CODE) return;
        Log.i(AdbBleService.TAG, "Shizuku permission result: grant=" + grantResult);
        if (grantResult == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            host.rehookClipboardMonitorIfNeeded();
            host.ensureAppOpsPermissionAsync();
            if (adbPortNotifications != null) {
                handler.post(() -> adbPortNotifications.clearPrompt());
            }
            DeviceTelemetryMonitor monitor = host.telemetryMonitor();
            if (monitor != null) {
                ServiceIo.runOnIo(ioExecutor, monitor::refreshAccess);
            }
            host.refreshEndpointAsync(true);
        } else if (adbPortNotifications != null) {
            handler.post(() -> adbPortNotifications.onStatusPrompt(AdbWifi.STATUS_SHIZUKU_NO_PERM));
        }
    }

    void setNotifications(AdbWifi adbWifi, AdbPortNotifications adbPortNotifications) {
        this.adbWifi = adbWifi;
        this.adbPortNotifications = adbPortNotifications;
    }

    void register() {
        try {
            Shizuku.addBinderReceivedListenerSticky(binderListener);
            Shizuku.addBinderDeadListener(deadListener);
            Shizuku.addRequestPermissionResultListener(permListener);
        } catch (Throwable t) {
            Log.w(AdbBleService.TAG, "Failed registering Shizuku binder listeners", t);
        }
    }

    void unregister() {
        try {
            Shizuku.removeBinderReceivedListener(binderListener);
            Shizuku.removeBinderDeadListener(deadListener);
            Shizuku.removeRequestPermissionResultListener(permListener);
        } catch (RuntimeException e) {
            Log.w(AdbBleService.TAG, "Shizuku listener removal failed", e);
        }
    }

    void requestPermissionFlow() {
        ServiceIo.runOnIo(ioExecutor, () -> {
            if (!Shizuku.pingBinder()) {
                byte status = adbWifi.hasRecognizedShizukuManager()
                        ? AdbWifi.STATUS_SHIZUKU_STOPPED
                        : AdbWifi.STATUS_NO_SHIZUKU_APP;
                if (adbPortNotifications != null) {
                    handler.post(() -> adbPortNotifications.onStatusPrompt(status));
                }
                return;
            }
            try {
                if (Shizuku.checkSelfPermission() == android.content.pm.PackageManager.PERMISSION_GRANTED) {
                    host.refreshEndpointAsync(true);
                    return;
                }
                if (adbPortNotifications != null) {
                    handler.post(adbPortNotifications::dismiss);
                }
                Shizuku.requestPermission(AdbBleService.SHIZUKU_PERM_REQUEST_CODE);
            } catch (Throwable t) {
                Log.w(AdbBleService.TAG, "Shizuku.requestPermission failed", t);
            }
        });
    }

    void grantNotifAndUsagePermissions() {
        ServiceIo.runOnIo(ioExecutor, () -> {
            boolean grantedViaShizuku = false;
            if (Shizuku.pingBinder()) {
                String pkg = service.getPackageName();
                String comp = pkg + "/" + NotificationForwarder.class.getName();
                grantedViaShizuku = adbWifi.grantNotifAndUsagePermissions(pkg, comp);
            }
            UsageTracker usage = host.usageTracker();
            if (!grantedViaShizuku && usage != null) {
                if (!usage.isNotificationAccessEnabled()) {
                    openSettings(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS));
                } else if (!usage.hasUsagePermission()) {
                    openSettings(new Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS));
                } else if (!Settings.canDrawOverlays(service)) {
                    openSettings(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            Uri.parse("package:" + service.getPackageName())));
                }
            }
            if (usage != null) usage.refreshNow();
            // The Mac asked for these grants; report the new access right away
            // so the Device tab stops listing it as missing.
            DeviceTelemetryMonitor monitor = host.telemetryMonitor();
            if (monitor != null) monitor.refreshAccess();
            host.broadcastNotifConfig();
        });
    }

    private void openSettings(Intent intent) {
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            service.startActivity(intent);
        } catch (RuntimeException e) {
            Log.w(AdbBleService.TAG, "settings launch failed", e);
        }
    }
}
