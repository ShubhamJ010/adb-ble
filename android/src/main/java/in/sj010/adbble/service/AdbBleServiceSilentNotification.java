package in.sj010.adbble.service;

import in.sj010.adbble.FileOps;

import in.sj010.adbble.IdlePool;
import in.sj010.adbble.R;
import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.adb.ShizukuShell;
import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.ble.BleAdbSettings;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardEchoGuard;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.clipboard.ClipboardMonitor;
import in.sj010.adbble.clipboard.ClipboardSyncActivity;
import in.sj010.adbble.notify.AdbPortNotifications;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.MacMediaNotifier;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.AssetStore;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.FsServer;
import in.sj010.adbble.transfer.HttpAuth;
import in.sj010.adbble.transfer.L2capAssetServer;
import in.sj010.adbble.transfer.ShareStore;
import in.sj010.adbble.transfer.TransferRoutes;
import in.sj010.adbble.usage.UsageTracker;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.media.AudioManager;
import android.view.KeyEvent;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.database.ContentObserver;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.Uri;
import android.os.Binder;
import android.os.Build;
import android.os.Environment;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;
import android.widget.Toast;

import java.io.File;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicLong;

import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;
import rikka.shizuku.Shizuku;

/**
 * Background foreground service managing ADB wireless port detection,
 * BLE beacon bursts, and bidirectional BLE clipboard synchronization.
 *
 * Runs silently with MIN priority notification (hidden from shade on modern Android).
 * Observes Global Settings (`adb_wifi_enabled`) and queries open TCP sockets via Shizuku
 * to extract the active ADB pairing/connection port.
 */
abstract class AdbBleServiceSilentNotification extends AdbBleServiceHostState {
    /** True when wireless ADB is active with a valid port and Mac is connected to it. */
    public boolean isAdbConnected() {
        return isMacAdbConnected && isAdbWifiActive && currentPort > 0;
    }
    /**
     * Ongoing link card: one line of status, no port, no wake action.
     * UI surfaces deliberately do not drive the BLE backend.
     */
    private static final class NotificationStatus {
        String title;
        String statusText;
        int priority = Notification.PRIORITY_MIN;
        boolean adbConnected;
        Integer shareProgress;
        Integer incomingProgress;
        String waitingShare;
    }
    Notification buildSilentNotification() {
        Notification.Builder builder = new Notification.Builder(this, CHANNEL_ID);
        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        boolean btEnabled = bt != null && bt.isEnabled();
        String macName = macDeviceName != null ? macDeviceName : "Mac";
        NotificationStatus status = baseNotificationStatus(macName, btEnabled);
        applyShareStatus(status, macName);
        applyIncomingStatus(status, macName);
        Intent infoIntent = new Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.parse("package:" + getPackageName()));
        infoIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent infoPi = PendingIntent.getActivity(
                this, 104, infoIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        builder.setSmallIcon(status.adbConnected ? R.drawable.ic_adb : R.drawable.ic_ble_only)
                .setContentTitle(status.title)
                .setContentText(status.statusText)
                .setContentIntent(infoPi)
                .setOngoing(true)
                .setVisibility(Notification.VISIBILITY_SECRET)
                .setOnlyAlertOnce(true)
                .setPriority(status.priority);
        Integer progress = status.shareProgress != null ? status.shareProgress : status.incomingProgress;
        if (progress != null) builder.setProgress(100, progress, false);
        addSilentNotificationActions(builder, status.waitingShare != null, btEnabled);
        return builder.build();
    }
    private NotificationStatus baseNotificationStatus(String macName, boolean btEnabled) {
        NotificationStatus status = new NotificationStatus();
        status.title = macName;
        status.adbConnected = btEnabled && isAdbConnected();
        if (!btEnabled) {
            status.statusText = "Bluetooth off";
            status.priority = Notification.PRIORITY_LOW;
        } else if (status.adbConnected) {
            status.statusText = "Connected · ADB";
        } else if (isMacConnected) {
            status.statusText = "Connected";
        } else {
            status.statusText = "Not connected";
        }
        if (isMacConnected && clipSyncHint != null) {
            status.statusText += " · " + clipSyncHint;
            status.priority = Notification.PRIORITY_LOW;
        }
        return status;
    }
    private void applyShareStatus(NotificationStatus status, String macName) {
        status.waitingShare = shareStore != null ? shareStore.batchName() : null;
        if (status.waitingShare == null) return;
        boolean folder = shareStore.isFolderBatch();
        int count = shareStore.count();
        boolean sending = shareStore.isTransferActive() && shareStore.totalBytes() > 0;
        if (sending) {
            int pct = Math.round(shareStore.fraction() * 100);
            status.shareProgress = pct;
            // SystemUI hides the text line behind a progress bar, so the
            // state has to live in the title to stay readable.
            status.title = (folder ? "Sending folder · " : "Sending · ") + pct + "%";
            status.statusText = macName;
        } else {
            status.statusText = folder
                    ? "Waiting for " + macName + " · " + count + " files"
                    : "Waiting for " + macName + ": " + status.waitingShare;
        }
        status.priority = Notification.PRIORITY_LOW;
    }
    private void applyIncomingStatus(NotificationStatus status, String macName) {
        if (!incomingActive || incomingTotal <= 0) return;
        int pct = (int) Math.max(0, Math.min(100,
                Math.round(incomingReceived * 100.0 / incomingTotal)));
        status.incomingProgress = pct;
        status.title = "Receiving · " + pct + "%";
        status.statusText = macName;
        status.priority = Notification.PRIORITY_LOW;
    }
    private void addSilentNotificationActions(Notification.Builder builder,
                                              boolean hasWaitingShare, boolean btEnabled) {
        if (hasWaitingShare) {
            // One slot, one way out: cancelling frees the Android cache immediately.
            Intent cancelIntent = new Intent(this, AdbBleService.class);
            cancelIntent.setAction(ACTION_CANCEL_SHARE);
            PendingIntent cancelPi = PendingIntent.getService(
                    this, 106, cancelIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            builder.addAction(new Notification.Action.Builder(null, "Cancel", cancelPi).build());
        }
        if (incomingActive) {
            // Aborts the PUT on this side; the Mac's pill turns into Retry.
            Intent cancelIncoming = new Intent(this, AdbBleService.class);
            cancelIncoming.setAction(ACTION_CANCEL_INCOMING);
            PendingIntent cancelPi = PendingIntent.getService(
                    this, 107, cancelIncoming,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            builder.addAction(new Notification.Action.Builder(null, "Cancel", cancelPi).build());
        }
        // Only recovery action left: Bluetooth is off, so offer the system toggle.
        if (!btEnabled) {
            Intent btIntent = new Intent(Settings.ACTION_BLUETOOTH_SETTINGS);
            btIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            PendingIntent btPi = PendingIntent.getActivity(
                    this, 103, btIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            builder.addAction(new Notification.Action.Builder(null, "Bluetooth", btPi).build());
        }
    }
    /** Reposts the ongoing status notification on the main looper. */
    void refreshSilentNotification() {
        if (notificationManager == null) return;
        if (Looper.myLooper() == Looper.getMainLooper()) {
            notificationManager.notify(NOTIF_ID, buildSilentNotification());
        } else {
            handler.post(() -> {
                if (notificationManager != null) {
                    notificationManager.notify(NOTIF_ID, buildSilentNotification());
                }
            });
        }
    }
    void requestTileUpdateIfChanged() {
        String name = macDeviceName != null ? macDeviceName : "";
        String key = isMacConnected + "|" + isAdbConnected() + "|" + name;
        if (!key.equals(lastTileStateKey)) {
            lastTileStateKey = key;
            AdbTileService.requestListeningState(this);
        }
    }
    /** Current image HTTP port without starting anything. 0 when stopped. */
    int imagePortIfRunning() {
        return clipImageServer != null && clipImageServer.isRunning() ? clipImageServer.getPort() : 0;
    }
}
