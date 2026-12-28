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
abstract class AdbBleServiceImageTransfer extends AdbBleServiceNotificationDispatch {
    static byte[] hexToBytes(String hex) {
        if (hex == null || hex.length() % 2 != 0) return null;
        byte[] out = new byte[hex.length() / 2];
        for (int i = 0; i < out.length; i++) {
            int hi = Character.digit(hex.charAt(i * 2), 16);
            int lo = Character.digit(hex.charAt(i * 2 + 1), 16);
            if (hi < 0 || lo < 0) return null;
            out[i] = (byte) ((hi << 4) | lo);
        }
        return out;
    }
    void sendImageToMac(File imageFile, long sizeBytes, String sha256,
                                ClipItem item) {
        if (!isMacConnected || clipImageServer == null || bleClipboardServer == null) return;
        if (imageFile == null || !imageFile.exists() || item == null) return;
        int port = clipImageServer.isRunning() ? clipImageServer.getPort() : clipImageServer.start();
        int psm = l2capAssetServer != null
                ? (l2capAssetServer.getPsm() > 0 ? l2capAssetServer.getPsm() : l2capAssetServer.start())
                : 0;
        byte[] shaBytes = ClipImageServer.hexToBytes(sha256);
        bleClipboardServer.notifyImageAvailable(
                port, (int) sizeBytes, shaBytes, psm, item.seq, item.lastCopiedAtMs);
    }
    void flushPendingOfflineImage() {
        PendingImage pending;
        synchronized (offlineImageLock()) {
            pending = pendingOfflineImage;
            if (pending == null || !isMacConnected || bleClipboardServer == null) return;
            if (!bleClipboardServer.hasImageSubscribers()) return;
            if (clipboardMonitor != null && !clipboardMonitor.isSyncClipboardImagesEnabled()) return;
            pendingOfflineImage = null;
        }
        if (pending.file == null || !pending.file.exists() || pending.item == null) return;
        sendImageToMac(pending.file, pending.sizeBytes, pending.sha256, pending.item);
        Log.i(TAG, "Delivered queued offline image on Mac subscribe (" + pending.sizeBytes + " bytes)");
    }
    void applyForwardingGate(boolean listenerConnected) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(notifForwardingRequested && isMacConnected && listenerConnected);
        }
    }
    void flushPendingOfflineClip() {
        String pending = pendingOfflineClip;
        if (pending == null || !isMacConnected || bleClipboardServer == null) return;
        if (!bleClipboardServer.hasClipSubscribers()) return;
        pendingOfflineClip = null;
        ClipItem item = pendingOfflineClipItem;
        pendingOfflineClipItem = null;
        // Briefly guard reconnect CB01 pulls so Tier 2 does not replace a
        // Share/Tile clip with whatever happens to sit on the system clipboard.
        offlineClipGuardUntilMs = SystemClock.elapsedRealtime() + 2_500L;
        if (item == null) item = clipboardHistory.pushText(pending, pendingOfflineClipOrigin, null);
        if (item != null) bleClipboardServer.notifyNewClip(item);
        Log.i(TAG, "Delivered queued offline clip on Mac subscribe (" + pending.length() + " chars)");
    }
    /** At most one hint per 10 minutes, on the card that is already showing. */
    void noteManualClipSyncHint() {
        long now = System.currentTimeMillis();
        if (now - lastClipHintAt < 10 * 60 * 1000L) return;
        lastClipHintAt = now;
        clipSyncHint = "sync needs Shizuku or overlay";
        refreshSilentNotification();
    }
    boolean startClipSyncActivity(Intent intent, String failReason) {
        if (!Settings.canDrawOverlays(this)) {
            Log.i(TAG, failReason + ": no Shizuku and no overlay permission");
            noteManualClipSyncHint();
            return false;
        }
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        try {
            startActivity(intent);
            return true;
        } catch (Throwable t) {
            Log.w(TAG, "Failed launching clipboard activity", t);
            return false;
        }
    }
}
