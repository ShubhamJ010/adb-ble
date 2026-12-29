package in.sj010.adbble.service;

import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.HttpAuth;
import in.sj010.adbble.usage.UsageTracker;

import android.app.Notification;
import android.bluetooth.BluetoothAdapter;
import android.content.Context;
import android.content.pm.PackageManager;
import android.util.Log;

import java.util.ArrayList;
import java.util.List;

import rikka.shizuku.Shizuku;

abstract class AdbBleServiceNotifConfig extends AdbBleServiceSnapshotPublisher {
    java.util.Map<String, Object> buildNotifConfigMap() {
        java.util.Map<String, Object> root = new java.util.LinkedHashMap<>();
        root.put("apps", collectAppMaps(root));
        root.put("httpPort", ensureHttpPort());
        root.put("httpToken", HttpAuth.token(this));
        root.put("psm", l2capAssetServer != null ? l2capAssetServer.getPsm() : 0);
        NotificationForwarder nf = NotificationForwarder.getInstance();
        root.put("dnd", nf != null ? nf.getCurrentDndFilter() : 1);
        root.put("maxApps", usageTracker != null ? usageTracker.getMaxTopApps() : UsageTracker.DEFAULT_MAX_TOP_APPS);
        root.put("clipRetentionHours", clipboardHistory != null
                ? clipboardHistory.getRetentionHours() : ClipboardHistory.DEFAULT_RETENTION_HOURS);
        return root;
    }
    private java.util.List<java.util.Map<String, Object>> collectAppMaps(
            java.util.Map<String, Object> root) {
        java.util.List<java.util.Map<String, Object>> appMaps = new java.util.ArrayList<>();
        if (usageTracker != null) {
            usageTracker.refreshIfStale();
            for (UsageTracker.AppEntry e : usageTracker.getTopApps()) {
                appMaps.add(e.toCborMap());
            }
            root.put("usagePerm", usageTracker.hasUsagePermission());
            root.put("notifPerm", usageTracker.isNotificationAccessEnabled());
        } else {
            root.put("usagePerm", false);
            root.put("notifPerm", false);
        }
        return appMaps;
    }
    private int ensureHttpPort() {
        int httpPort = (clipImageServer != null && clipImageServer.isRunning()) ? clipImageServer.getPort() : 0;
        if (httpPort != 0 && clipImageServer != null && !clipImageServer.isBoundToCurrentWifi()) {
            // The Android changed Wi-Fi address: rebind so the Mac's new endpoint works.
            clipImageServer.stop();
            httpPort = clipImageServer.start();
        }
        if (httpPort == 0 && clipImageServer != null && isMacConnected) {
            httpPort = clipImageServer.start();
        }
        return httpPort;
    }
    /** Pushes the current top-app/permission config to every subscribed Mac. */
    public void broadcastNotifConfig() {
        if (bleClipboardServer != null) {
            bleClipboardServer.sendNotifFrame(CborCodec.encodeFrame((byte) 0x20, buildNotifConfigMap()));
        }
    }
    public void broadcastNotifConfigIfSubscribed() {
        if (bleClipboardServer != null && bleClipboardServer.hasNotifSubscribers()) {
            broadcastNotifConfig();
        }
    }
    void syncImageServerState() {
        if (clipImageServer == null || clipboardMonitor == null) return;
        // Both transports share one lifetime (the GATT link). Otherwise the Mac
        // sees a PSM but no HTTP port and stays on the slow BLE path with Wi-Fi up.
        int portBefore = imagePortIfRunning();
        if (isMacConnected) {
            imagePortOrStart();
        } else if (clipImageServer.isRunning()) {
            clipImageServer.stop();
        }
        boolean l2capChanged = syncL2capServerState();
        // The listener binds an ephemeral port/PSM; tell the Mac when either changes.
        if (imagePortIfRunning() != portBefore || l2capChanged) {
            broadcastNotifConfigIfSubscribed();
        }
    }
    final Runnable reinitBleRunnable = new Runnable() {
        @Override
        public void run() {
            Log.i(TAG, "Re-initializing BLE stack after Bluetooth turned ON");
            BluetoothAdapter btNow = BluetoothAdapter.getDefaultAdapter();
            Log.i(TAG, "BLE re-init state: btEnabled=" + (btNow != null && btNow.isEnabled())
                    + " macConnected=" + isMacConnected + " bleServer=" + (bleServer != null));
            if (bleClipboardServer != null) {
                bleClipboardServer.start();
            }
            syncImageServerState();
            if (bleServer != null && !isMacConnected) {
                // Fast burst first (same as post-update), then passive fallback
                // built into burstAdvertise — Mac finds us in seconds, not a
                // minute of LOW_POWER beacon vs its 60s sleeping probe.
                bleServer.burstAdvertise(5_000L);
            }
            // Notification + tile still show the old "Bluetooth off" text;
            // rebuild them now that the adapter is back.
            refreshSilentNotification();
            AdbTileService.requestListeningState(AdbBleServiceNotifConfig.this);
            if (isMacConnected) {
                refreshEndpointAsync(false);
            }
        }
    }
;
    void runOnIo(Runnable task) {
        if (ioExecutor.isShutdown()) return;
        try {
            ioExecutor.execute(task);
        } catch (java.util.concurrent.RejectedExecutionException ignored) {
        }
    }
    public static boolean isAutoCopySharedImageEnabled(Context context) {
        return context.getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE)
                .getBoolean(KEY_AUTO_COPY_SHARED_IMAGE, false);
    }
    /** Shizuku may appear or be granted after the clipboard monitor started. */
    void rehookClipboardMonitorIfNeeded() {
        if (clipboardMonitor != null && !clipboardMonitor.isPrivilegedReadReady()) {
            clipboardMonitor.hookPrivileged();
        }
    }
    final Shizuku.OnBinderReceivedListener shizukuBinderListener = () -> {
        Log.i(TAG, "Shizuku binder received");
        runOnIo(() -> {
            rehookClipboardMonitorIfNeeded();
            if (telemetryMonitor != null) {
                telemetryMonitor.refreshAccess();
            }
            if (!this.isMacConnected) return;
            Log.i(TAG, "Shizuku binder received -> refreshing ADB state");
            refreshEndpointAsync(false);
        });
    };
    final Shizuku.OnBinderDeadListener shizukuDeadListener = () -> {
        Log.i(TAG, "Shizuku binder dead");
        if (clipboardMonitor != null) {
            clipboardMonitor.resetPrivilegedHook();
        }
        runOnIo(() -> {
            if (telemetryMonitor != null) {
                telemetryMonitor.refreshAccess();
            }
            if (!this.isMacConnected) return;
            Log.i(TAG, "Shizuku binder dead -> refreshing ADB state");
            refreshEndpointAsync(false);
        });
    };
    final Shizuku.OnRequestPermissionResultListener shizukuPermListener = (requestCode, grantResult) -> {
        if (requestCode != SHIZUKU_PERM_REQUEST_CODE) return;
        Log.i(TAG, "Shizuku permission result: grant=" + grantResult);
        if (grantResult == PackageManager.PERMISSION_GRANTED) {
            rehookClipboardMonitorIfNeeded();
            if (clipboardMonitor != null) {
                clipboardMonitor.ensureAppOpsPermissionAsync();
            }
            if (adbPortNotifications != null) {
                handler.post(() -> adbPortNotifications.clearPrompt());
            }
            if (telemetryMonitor != null) {
                runOnIo(telemetryMonitor::refreshAccess);
            }
            refreshEndpointAsync(true);
        } else if (adbPortNotifications != null) {
            handler.post(() -> adbPortNotifications.onStatusPrompt(AdbWifi.STATUS_SHIZUKU_NO_PERM));
        }
    };
}
