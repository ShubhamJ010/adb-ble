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
abstract class AdbBleServiceImagePush extends AdbBleServiceClipSync {
    /** Pushes or queues a manual (tile/share) image, starting the service if needed. */
    public static void pushManualImage(Context context, InputStream openedStream, Uri uri,
                                       String mimeType, boolean isShare) {
        if (openedStream == null && uri == null) return;
        AdbBleService service = sInstance;
        if (service != null) {
            service.processManualImage(openedStream, uri, mimeType, isShare);
            return;
        }
        queuePendingImageRequest(new PendingRawImage(openedStream, uri, mimeType, isShare));
        Intent intent = new Intent(context, AdbBleService.class);
        context.startForegroundService(intent);
    }
    /** Called by the reader once it holds the clip, or with null when it failed. */
    public void completeFreshClip(long pullId, String text) {
        if (text != null) recordClipInHistory(text, ClipItem.ORIGIN_PHONE_COPY);
        if (pullId != activePullId) return;
        activePullId = 0L;
        Runnable answer = pendingPullAnswer;
        pendingPullAnswer = null;
        if (answer != null) {
            try {
                ioExecutor.execute(answer);
            } catch (Throwable ignored) {}
        }
    }
    public void sendNotifFrameToMac(byte[] frame) {
        if (bleClipboardServer != null) {
            bleClipboardServer.sendNotifFrame(frame);
        }
    }
    public void onNotifListenerStateChanged(boolean connected) {
        applyForwardingGate(connected);
        if (telemetryMonitor != null) {
            ioExecutor.execute(telemetryMonitor::refreshAccess);
        }
        broadcastNotifConfigIfSubscribed();
    }
    /** Phone media-button tap -> Mac transport command (CB06 frame 0x0E). */
    public void sendMacMediaCommand(String cmd) {
        if (cmd == null) return;
        java.util.Map<String, Object> m = new java.util.LinkedHashMap<>();
        m.put("cmd", cmd);
        sendNotifFrame(MSG_MAC_MEDIA_CMD, m);
    }
    /** Stream offer opened on the phone -> Mac stops resume-cancel (frame 0x0F). */
    public void sendStreamOpened() {
        sendNotifFrame(MSG_STREAM_OPENED, new java.util.LinkedHashMap<>());
    }
    /** Stream offer dismissed via Copy -> Mac cancels offer + stops server (frame 0x0F). */
    public void sendStreamDismissed() {
        java.util.Map<String, Object> m = new java.util.LinkedHashMap<>();
        m.put("dismissed", true);
        sendNotifFrame(MSG_STREAM_OPENED, m);
    }
    /** Action-only intents from tiles, share sheets and other apps. */
    boolean applyStateAction(Intent intent) {
        String action = intent.getAction();
        if (action == null) return false;
        if (ACTION_REQUEST_SHIZUKU_PERM.equals(action)) requestShizukuPermissionFlow();
        else if (ACTION_STAGE_SHARE.equals(action)) stagePendingShare();
        else if (ACTION_CANCEL_SHARE.equals(action)) cancelShareAsync();
        else if (ACTION_CANCEL_INCOMING.equals(action)) cancelIncomingTransfer();
        else if ("SET_CLIP".equals(action)) setClipText(intent.getStringExtra("text"));
        else if (action.endsWith("SET_CLIP_IMAGE")) applyClipImage(intent);
        else if (action.endsWith("SET_AUTO_SYNC_SCREENSHOTS")) applyAutoSyncScreenshots(intent.getBooleanExtra("enabled", false));
        else return false;
        return true;
    }
    private void stagePendingShare() {
        List<ShareStore.Input> queued = takePendingShareInputs();
        if (queued != null) stageShare(queued);
    }
    private void cancelShareAsync() {
        ioExecutor.execute(() -> {
            if (shareStore != null) shareStore.cancel();
        });
    }
    private void cancelIncomingTransfer() {
        handler.removeCallbacks(postReceived);
        receivedBurstCount.set(0);
        receivedBurstName = null;
        if (fsServer != null) fsServer.cancelIncoming();
        refreshSilentNotification();
    }
    private void setClipText(String text) {
        ClipboardManager cm = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
        if (cm != null && text != null) {
            cm.setPrimaryClip(ClipData.newPlainText("text", text));
        }
    }
    private void applyClipImage(Intent intent) {
        Log.i(TAG, "SET_CLIP_IMAGE action received");
        String uriStr = intent.getStringExtra("uri");
        String pathStr = intent.getStringExtra("path");
        String mime = intent.getStringExtra("mime");
        if (mime == null) mime = "image/jpeg";
        if (uriStr != null && clipboardMonitor != null) {
            clipboardMonitor.setClipboardUri(Uri.parse(uriStr), mime);
        } else if (pathStr != null && clipboardMonitor != null) {
            clipboardMonitor.setClipboardFileOrUri(new java.io.File(pathStr), mime);
        }
    }
    private void applyAutoSyncScreenshots(boolean enabled) {
        if (clipboardMonitor != null) {
            clipboardMonitor.setAutoSyncScreenshots(enabled);
            syncImageServerState();
        }
    }
    /** Local binder for in-process binding from Activities. */
    public class LocalBinder extends Binder {
        public AdbBleService getService() {
            return self();
        }
    }
    @Override
    public IBinder onBind(Intent intent) {
        return new LocalBinder();
    }
}
