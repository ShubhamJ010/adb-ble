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
abstract class AdbBleServiceClipRequest extends AdbBleServiceImageTransfer {
    boolean launchClipPull(long pullId) {
        Intent intent = new Intent(this, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_MAC_PULL)
                .putExtra(ClipboardSyncActivity.EXTRA_PULL_ID, pullId);
        return startClipSyncActivity(intent, "Clipboard pull skipped");
    }
    /**
     * Tier routing for a Mac pull (a CB01 read), invoked off the BLE binder
     * thread. Tier 1 synchronously refreshes Shizuku; if unhooked or its binder
     * just died, Tier 2 parks the read for the focus reader.
     */
    void requestFreshClip(Runnable onCacheRefreshed) {
        String pending = pendingOfflineClip;
        if (pending != null) {
            pendingOfflineClip = null;
            pendingOfflineClipItem = null;
            offlineClipGuardUntilMs = 0L;
            onCacheRefreshed.run();
            return;
        }
        long guardUntil = offlineClipGuardUntilMs;
        if (guardUntil > 0L) {
            if (SystemClock.elapsedRealtime() <= guardUntil) {
                onCacheRefreshed.run();
                return;
            }
            offlineClipGuardUntilMs = 0L;
        }
        if (clipboardMonitor != null && clipboardMonitor.refreshNowSync()) {
            onCacheRefreshed.run();
            return;
        }
        long pullId = pullSeq.incrementAndGet();
        activePullId = pullId;
        pendingPullAnswer = onCacheRefreshed;
        if (!launchClipPull(pullId)) {
            if (activePullId == pullId) {
                activePullId = 0L;
                pendingPullAnswer = null;
            }
            onCacheRefreshed.run();
        }
    }
    void applyForwarderConfig(java.util.Map<String, Object> map) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (map.get("forwarding") instanceof Boolean) {
            // Explicit Mac intent: stop/start forwarding here, in addition to
            // the CB06 subscription gate.
            notifForwardingRequested = (Boolean) map.get("forwarding");
            applyForwardingGate(true);
        }
        if (nf != null) {
            if (map.get("screenGate") instanceof Boolean) {
                nf.setScreenGateEnabled((Boolean) map.get("screenGate"));
            }
            if (map.get("dndSync") instanceof Boolean) {
                nf.setDndSyncEnabled((Boolean) map.get("dndSync"));
            }
        }
        if (map.get("maxApps") instanceof Number && usageTracker != null) {
            int maxApps = ((Number) map.get("maxApps")).intValue();
            if (usageTracker.setMaxTopApps(maxApps)) {
                broadcastNotifConfig();
            }
        }
        if (map.get("clipRetentionHours") instanceof Number) {
            clipboardHistory.setRetentionHours(((Number) map.get("clipRetentionHours")).intValue());
            getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE).edit()
                    .putInt(KEY_CLIP_RETENTION_HOURS, clipboardHistory.getRetentionHours())
                    .apply();
        }
        BleAdbSettings.applyMacConfig(this, map, bleServer);
        if (Boolean.TRUE.equals(map.get("clearClipHistory")) && clipboardHistory != null) {
            handoverExecutor.execute(() -> clipboardHistory.clearAll());
        }
    }
    void setMacDeviceName(String name) {
        if (name == null) return;
        String trimmed = name.trim();
        if (trimmed.isEmpty()) return;
        if (trimmed.length() > 32) trimmed = trimmed.substring(0, 32);
        if (trimmed.equals(macDeviceName)) return;
        macDeviceName = trimmed;
        Log.i(TAG, "Mac identified as " + macDeviceName);
        refreshSilentNotification();
        requestTileUpdateIfChanged();
    }
    void openSettings(Intent intent) {
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            startActivity(intent);
        } catch (RuntimeException e) {
            Log.w(TAG, "settings launch failed", e);
        }
    }
    void grantNotifAndUsagePermissions() {
        handoverExecutor.execute(() -> {
            boolean grantedViaShizuku = false;
            if (Shizuku.pingBinder()) {
                String pkg = getPackageName();
                String comp = pkg + "/" + NotificationForwarder.class.getName();
                grantedViaShizuku = adbWifi.grantNotifAndUsagePermissions(pkg, comp);
            }
            if (!grantedViaShizuku && usageTracker != null) {
                if (!usageTracker.isNotificationAccessEnabled()) {
                    openSettings(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS));
                } else if (!usageTracker.hasUsagePermission()) {
                    openSettings(new Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS));
                } else if (!Settings.canDrawOverlays(this)) {
                    openSettings(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            Uri.parse("package:" + getPackageName())));
                }
            }
            if (usageTracker != null) usageTracker.refreshNow();
            // The Mac asked for these grants; report the new access right away
            // so the Device tab stops listing it as missing.
            if (telemetryMonitor != null) telemetryMonitor.refreshAccess();
            broadcastNotifConfig();
        });
    }
    void pausePhoneMedia() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null && nf.pauseMedia()) return;
        AudioManager am = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
        if (am != null && am.isMusicActive()) {
            am.dispatchMediaKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_MEDIA_PAUSE));
            am.dispatchMediaKeyEvent(new KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_MEDIA_PAUSE));
        }
    }
    /** Only the Mac that wrote the pair token over ADB can access GATT. */
    boolean isMacAuthorized() {
        return macPaired;
    }
}
