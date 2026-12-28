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
abstract class AdbBleServiceAdbCommands extends AdbBleServiceScrcpySetup {
    /**
     * Triggered when the Mac writes an ADB command to GATT CB04:
     * 0x01 = enable/connect, 0x02 = refresh capability/port, 0x03 = disable,
     * 0x04 = Mac ADB connected feedback, 0x05 = Mac ADB disconnected feedback,
     * 0x06 = keepalive, 0x07 = pair token proof.
     */
    public void handleAdbCommandFromMac(byte[] payload) {
        if (payload == null || payload.length == 0) return;
        byte opcode = payload[0];
        if (handleSimpleAdbCommand(opcode, payload)) return;
        if (!isMacAuthorized()) {
            Log.w(TAG, "Ignoring CB04 0x" + String.format("%02x", opcode)
                    + ": this Android is paired to another Mac");
            return;
        }
        if (handlePostAuthAdbCommand(opcode, payload)) return;
        submitAdbOnDemandCommand(opcode);
    }
    private boolean handleSimpleAdbCommand(byte opcode, byte[] payload) {
        if (opcode == 0x06) {
            // Keepalive ping: the GATT server already acked it. No work, no thread hop.
            Log.d(TAG, "BLE keepalive ping from Mac");
            return true;
        }
        if (opcode == ADB_OP_PAIR) {
            verifyPairToken(payload);
            return true;
        }
        return false;
    }
    private boolean handlePostAuthAdbCommand(byte opcode, byte[] payload) {
        if (opcode == FS_OP_START || opcode == FS_OP_STOP) {
            handleStorageCommand(opcode);
            return true;
        }
        if (opcode == SHARE_OP_MANIFEST) {
            handler.post(this::notifyShareManifest);
            return true;
        }
        if (opcode == INSTALL_OP_APK) {
            installApkFromTransfer(payload);
            return true;
        }
        if (opcode == MIRROR_OP_STATE) {
            boolean live = payload.length >= 2 && payload[1] == 0x01;
            setScrcpyLive(live);
            return true;
        }
        if (opcode == 0x04 || opcode == 0x05) {
            postAdbConnected(opcode == 0x04);
            return true;
        }
        return false;
    }
    private void postAdbConnected(boolean connected) {
        handler.post(() -> {
            if (isMacAdbConnected != connected) {
                isMacAdbConnected = connected;
                refreshSilentNotification();
            }
            requestTileUpdateIfChanged();
        });
    }
    private void submitAdbOnDemandCommand(byte opcode) {
        ioExecutor.execute(() -> {
            if (opcode == 0x02) {
                publishSnapshot(adbWifi.resolveSnapshot(true), true);
            } else if (opcode == 0x03) {
                disableAdbFromMac();
            } else if (opcode == 0x01) {
                enableAdbFromMac();
            }
        });
    }
    private void disableAdbFromMac() {
        // Explicit off: Mac disconnect and the end of an on-demand task.
        Log.i(TAG, "ADB off requested by Mac; disabling adb_wifi");
        adbWifi.disableAdbWifiViaShizuku();
        publishSnapshot(adbWifi.resolveSnapshot(false), false);
    }
    private void enableAdbFromMac() {
        AdbWifi.Snapshot initial = adbWifi.resolveSnapshot(false);
        Log.i(TAG, "ADB on-demand request: status=" + initial.status + " ip=" + initial.ip);
        if (initial.status != AdbWifi.STATUS_READY && initial.status != AdbWifi.STATUS_ACTIVE) {
            Log.w(TAG, "ADB on-demand unavailable (status=" + initial.status + ")");
            publishSnapshot(initial, true);
            return;
        }
        Log.i(TAG, "ADB on-demand: enabling adb_wifi via Shizuku");
        adbWifi.enableAdbWifiViaShizuku();
        String freshIp = adbWifi.getLocalWifiIp();
        if ("0.0.0.0".equals(freshIp) || !adbWifi.hasActiveWifiTransport()) {
            // adb_wifi was enabled above but Wi-Fi dropped; turn it back off so it never stays exposed.
            Log.w(TAG, "ADB on-demand: no Wi-Fi address, disabling adb_wifi");
            adbWifi.disableAdbWifiViaShizuku();
            publishSnapshot(new AdbWifi.Snapshot(AdbWifi.STATUS_NO_WIFI, "0.0.0.0", 0), true);
            return;
        }
        int port = adbWifi.awaitAdbPort(6, 350);
        byte status = port > 0 ? AdbWifi.STATUS_ACTIVE : AdbWifi.STATUS_ERROR;
        Log.i(TAG, "ADB on-demand endpoint " + freshIp + ":" + port + " (status=" + status + ")");
        // The Mac sent this over GATT, so it is already connected. No burst needed.
        publishSnapshot(new AdbWifi.Snapshot(status, freshIp, port), true);
    }
    byte[] buildNotifConfigCbor() {
        return CborCodec.encode(buildNotifConfigMap());
    }
    /** L2CAP asset PSM, starting the server when needed. 0 when it cannot run. */
    int assetPsmOrStart() {
        if (l2capAssetServer == null) return 0;
        int psm = l2capAssetServer.getPsm();
        return psm > 0 ? psm : l2capAssetServer.start();
    }
    void sendImageServerReady(BluetoothDevice device) {
        if (bleClipboardServer == null || clipImageServer == null) return;
        bleClipboardServer.notifyImageServerReady(device, imagePortOrStart(), assetPsmOrStart());
    }
    void openClipWriteReader(String text) {
        if (text == null || text.trim().isEmpty()) return;
        Intent intent = new Intent(this, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_PUSH)
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_TEXT, text);
        if (startClipSyncActivity(intent, "Mac clip not applied")) {
            Log.i(TAG, "Mac clip handed to the focus reader");
        }
    }
    /**
     * Mac -> Android: the clip the Mac wrote. Shizuku applies it as shell; with
     * Shizuku down the focus reader writes it while it holds the window.
     */
    void applyMacClipText(String text) {
        clipboardMonitor.setClipboardText(text, () -> openClipWriteReader(text));
    }
    static long parseLongQuery(TransferRoutes.Request req, String name, long fallback) {
        String raw = req.query(name);
        if (raw == null || raw.isEmpty()) return fallback;
        try {
            return Long.parseLong(raw);
        } catch (NumberFormatException e) {
            return fallback;
        }
    }
    void showToast(String message) {
        handler.post(() -> {
            try {
                Toast.makeText(getApplicationContext(), message, Toast.LENGTH_SHORT).show();
            } catch (Throwable ignored) {
            }
        });
    }
    /** Main-thread refresh after the slot changed (staged, downloaded or cancelled). */
    void onShareChanged() {
        handler.post(() -> {
            refreshSilentNotification();
            notifyShareManifest();
        });
    }
}
