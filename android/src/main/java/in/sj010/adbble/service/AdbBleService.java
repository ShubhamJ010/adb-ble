package in.sj010.adbble.service;

import in.sj010.adbble.FileOps;

import android.content.BroadcastReceiver;
import android.content.Intent;
import android.provider.Settings;
import android.util.Log;

import rikka.shizuku.Shizuku;

/**
 * Background foreground service managing ADB wireless port detection,
 * BLE beacon bursts, and bidirectional BLE clipboard synchronization.
 *
 * Runs silently with MIN priority notification (hidden from shade on modern Android).
 * Observes Global Settings (`adb_wifi_enabled`) and queries open TCP sockets via Shizuku
 * to extract the active ADB pairing/connection port.
 */
public class AdbBleService extends AdbBleServiceStreamIntents {
    @Override
    AdbBleService self() {
        return this;
    }
    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STREAM_OPEN.equals(intent.getAction())) {
            openStreamFromNotification(intent);
            return START_STICKY;
        }
        if (intent != null && ACTION_COPY_LINK.equals(intent.getAction())) {
            copyStreamLink(intent);
            return START_STICKY;
        }
        if (intent != null && ACTION_MAC_MEDIA_CMD.equals(intent.getAction())) {
            sendMacMediaCommand(intent.getStringExtra(EXTRA_MAC_MEDIA_CMD));
            return START_STICKY;
        }
        boolean handledSetupExtra = intent != null && applySetupExtras(intent);
        if (intent != null && (ACTION_FORCE_STOP_RESTART.equals(intent.getAction())
                || ACTION_RESTART.equals(intent.getAction()))) {
            Log.i(TAG, "Restart action received, force stopping and restarting...");
            forceStopAndRestart(this);
            return START_NOT_STICKY;
        }
        boolean handledAction = intent != null && applyStateAction(intent);
        if (!handledAction && !handledSetupExtra && isMacConnected) {
            refreshEndpointAsync(false);
        }
        return START_STICKY;
    }
    @Override
    public void onDestroy() {
        sInstance = null;
        unregisterReceivers();
        handler.removeCallbacks(reinitBleRunnable);
        unregisterCallbacks();
        stopComponents();
        clearPendingState();
        handoverExecutor.shutdownNow();
        ioExecutor.shutdownNow();
        super.onDestroy();
    }
    private void unregisterReceivers() {
        if (bluetoothReceiver != null) {
            unregisterQuietly(bluetoothReceiver, "bluetoothReceiver");
            bluetoothReceiver = null;
        }
        if (packageInstallReceiver != null) {
            unregisterQuietly(packageInstallReceiver, "packageInstallReceiver");
            packageInstallReceiver = null;
        }
    }
    private void unregisterQuietly(android.content.BroadcastReceiver receiver, String label) {
        try {
            unregisterReceiver(receiver);
        } catch (IllegalArgumentException e) {
            Log.w(TAG, label + " unregister failed", e);
        }
    }
    private void unregisterCallbacks() {
        try {
            Shizuku.removeBinderReceivedListener(shizukuBinderListener);
            Shizuku.removeBinderDeadListener(shizukuDeadListener);
            Shizuku.removeRequestPermissionResultListener(shizukuPermListener);
        } catch (RuntimeException e) {
            Log.w(TAG, "Shizuku listener removal failed", e);
        }
        if (connectivityManager != null && wifiCallback != null) {
            try {
                connectivityManager.unregisterNetworkCallback(wifiCallback);
            } catch (RuntimeException e) {
                Log.w(TAG, "wifi callback unregister failed", e);
            }
            wifiCallback = null;
        }
    }
    private void stopComponents() {
        if (telemetryMonitor != null) telemetryMonitor.stop();
        if (usageTracker != null) usageTracker.flushStatsIfDirty();
        if (settingsObserver != null) getContentResolver().unregisterContentObserver(settingsObserver);
        if (clipboardMonitor != null) clipboardMonitor.stop();
        if (bleClipboardServer != null) bleClipboardServer.stop();
        if (clipImageServer != null) clipImageServer.stop();
        if (l2capAssetServer != null) l2capAssetServer.stop();
        if (bleServer != null) bleServer.stopAll();
    }
    private void clearPendingState() {
        clearPendingImageRequest();
        synchronized (offlineImageLock()) {
            if (pendingOfflineImage != null && pendingOfflineImage.file != null) {
                //noinspection ResultOfMethodCallIgnored
                FileOps.delete(pendingOfflineImage.file);
            }
            pendingOfflineImage = null;
        }
        if (shareStore != null) shareStore.clear();
        clearPendingShareInputs();
    }
}
