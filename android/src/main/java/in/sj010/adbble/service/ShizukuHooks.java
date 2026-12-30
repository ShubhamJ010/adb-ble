package in.sj010.adbble.service;

import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.notify.AdbPortNotifications;
import in.sj010.adbble.notify.NotificationForwarder;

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
    private final Service service;
    private final Handler handler;
    private final ExecutorService ioExecutor;

    private LinkController link;
    private ClipboardController clipboard;
    private EndpointController endpoint;
    private TelemetryController telemetry;
    private AdbWifi adbWifi;
    private AdbPortNotifications adbPortNotifications;

    private final Shizuku.OnBinderReceivedListener binderListener;
    private final Shizuku.OnBinderDeadListener deadListener;
    private final Shizuku.OnRequestPermissionResultListener permListener;

    ShizukuHooks(Service service, Handler handler, ExecutorService ioExecutor) {
        this.service = service;
        this.handler = handler;
        this.ioExecutor = ioExecutor;
        this.binderListener = this::onBinderReceived;
        this.deadListener = this::onBinderDead;
        this.permListener = this::onPermissionResult;
    }

    private void onBinderReceived() {
        Log.i(AdbBleService.TAG, "Shizuku binder received");
        ServiceIo.runOnIo(ioExecutor, () -> {
            clipboard.rehookClipboardMonitorIfNeeded();
            if (telemetry.monitor() != null) {
                telemetry.monitor().refreshAccess();
            }
            if (!link.isMacConnected()) return;
            Log.i(AdbBleService.TAG, "Shizuku binder received -> refreshing ADB state");
            endpoint.refreshEndpointAsync(false);
        });
    }

    private void onBinderDead() {
        Log.i(AdbBleService.TAG, "Shizuku binder dead");
        clipboard.resetPrivilegedHook();
        ServiceIo.runOnIo(ioExecutor, () -> {
            if (telemetry.monitor() != null) {
                telemetry.monitor().refreshAccess();
            }
            if (!link.isMacConnected()) return;
            Log.i(AdbBleService.TAG, "Shizuku binder dead -> refreshing ADB state");
            endpoint.refreshEndpointAsync(false);
        });
    }

    private void onPermissionResult(int requestCode, int grantResult) {
        if (requestCode != AdbBleService.SHIZUKU_PERM_REQUEST_CODE) return;
        Log.i(AdbBleService.TAG, "Shizuku permission result: grant=" + grantResult);
        if (grantResult == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            clipboard.rehookClipboardMonitorIfNeeded();
            clipboard.ensureAppOpsPermissionAsync();
            if (adbPortNotifications != null) {
                handler.post(() -> adbPortNotifications.clearPrompt());
            }
            if (telemetry.monitor() != null) {
                ServiceIo.runOnIo(ioExecutor, () -> telemetry.monitor().refreshAccess());
            }
            endpoint.refreshEndpointAsync(true);
        } else if (adbPortNotifications != null) {
            handler.post(() -> adbPortNotifications.onStatusPrompt(AdbWifi.STATUS_SHIZUKU_NO_PERM));
        }
    }

    void bind(LinkController link, ClipboardController clipboard, EndpointController endpoint,
              TelemetryController telemetry) {
        this.link = link;
        this.clipboard = clipboard;
        this.endpoint = endpoint;
        this.telemetry = telemetry;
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
                    endpoint.refreshEndpointAsync(true);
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
            if (!grantedViaShizuku && telemetry.usageTracker() != null) {
                if (!telemetry.usageTracker().isNotificationAccessEnabled()) {
                    openSettings(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS));
                } else if (!telemetry.usageTracker().hasUsagePermission()) {
                    openSettings(new Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS));
                } else if (!Settings.canDrawOverlays(service)) {
                    openSettings(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            Uri.parse("package:" + service.getPackageName())));
                }
            }
            if (telemetry.usageTracker() != null) telemetry.usageTracker().refreshNow();
            // The Mac asked for these grants; report the new access right away
            // so the Device tab stops listing it as missing.
            if (telemetry.monitor() != null) telemetry.monitor().refreshAccess();
            endpoint.broadcastNotifConfig();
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
