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
abstract class AdbBleServiceClipSync extends AdbBleServicePackageInstall {
    void requestShizukuPermissionFlow() {
        ioExecutor.execute(() -> {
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
                if (Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED) {
                    refreshEndpointAsync(true);
                    return;
                }
                if (adbPortNotifications != null) {
                    handler.post(() -> adbPortNotifications.dismiss());
                }
                Shizuku.requestPermission(SHIZUKU_PERM_REQUEST_CODE);
            } catch (Throwable t) {
                Log.w(TAG, "Shizuku.requestPermission failed", t);
            }
        });
    }
    /** Re-launches a clipboard activity intent if it arrived while a singleInstance was finishing. */
    public static void relaunchClipSyncActivity(Context context, Intent intent) {
        if (context == null || intent == null) return;
        Intent retry = new Intent(intent)
                .setClass(context, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_RELAUNCHED, true)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        AdbBleService service = sInstance;
        if (service != null) {
            service.handler.postDelayed(() -> {
                try {
                    service.startActivity(retry);
                } catch (Throwable t) {
                    Log.w(TAG, "Failed relaunching clipboard activity", t);
                }
            }, 50L);
        } else {
            try {
                context.startActivity(retry);
            } catch (Throwable ignored) {}
        }
    }
    ClipItem recordClipInHistory(String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return null;
        ClipItem item = clipboardHistory.pushText(clean, origin, null);
        clearManualClipSyncHint();
        return item;
    }
    /** Manual door (tile or share sheet): push this text over the existing CB01 notify. */
    public boolean pushClipToMac(String text, int origin) {
        if (!isMacConnected) return false;
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return false;
        ClipItem item = recordClipInHistory(clean, origin);
        if (item == null) {
            ClipItem latest = clipboardHistory.getLatest();
            if (latest != null && clean.equals(latest.textBody)) item = latest;
        }
        if (item == null) return false;
        if (bleClipboardServer == null || !bleClipboardServer.hasClipSubscribers()) return false;
        pendingOfflineClip = null;
        pendingOfflineClipItem = null;
        offlineClipGuardUntilMs = 0L;
        bleClipboardServer.notifyNewClip(item);
        return true;
    }
    /** Records an offline manual clip as history top so the Mac receives it on reconnect. */
    public void queueOfflineClip(String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return;
        if (isMacConnected) {
            pushClipToMac(clean, origin);
            return;
        }
        ClipItem item = clipboardHistory.pushText(clean, origin, null);
        pendingOfflineClip = clean;
        pendingOfflineClipItem = item;
        pendingOfflineClipOrigin = origin;
        offlineClipGuardUntilMs = 0L;
        clearManualClipSyncHint();
        Log.i(TAG, "Queued offline clip for Mac (" + clean.length() + " chars)");
    }
    /** Queues a manual (tile/share) clip while offline, starting the service if needed. */
    public static void queueOfflineClip(Context context, String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return;
        AdbBleService service = sInstance;
        if (service != null) {
            service.queueOfflineClip(clean, origin);
            return;
        }
        sPendingOfflineClip = clean;
        sPendingOfflineClipOrigin = origin;
        Intent intent = new Intent(context, AdbBleService.class);
        context.startForegroundService(intent);
    }
    // MARK: - Share Sheet batch (ADR-008)

    /**
     * Hands a Share Sheet batch to the service. Streams are already open, so
     * the activity can finish without losing its temporary URI grant.
     */
    public static void pushManualShare(Context context, List<ShareStore.Input> inputs) {
        if (inputs == null || inputs.isEmpty()) return;
        AdbBleService service = sInstance;
        if (service != null) {
            service.stageShare(inputs);
            return;
        }
        queuePendingShareInputs(inputs);
        Intent intent = new Intent(context, AdbBleService.class);
        intent.setAction(ACTION_STAGE_SHARE);
        context.startForegroundService(intent);
    }
    public UsageTracker getUsageTracker() {
        return usageTracker;
    }
    public void onDeviceNotificationsChanged() {
        if (isMacConnected && telemetryMonitor != null) {
            telemetryMonitor.notifyNotificationsChanged();
        }
    }
}
