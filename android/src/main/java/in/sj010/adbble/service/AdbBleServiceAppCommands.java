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

abstract class AdbBleServiceAppCommands extends AdbBleServiceClipRequest {
    boolean handleTopAppsCommand(byte opcode, java.util.Map<String, Object> map) {
        switch (opcode) {
            case 0x03:
                refreshTopAppsCommand();
                return true;
            case 0x04:
                if (map == null) return false;
                resetAppStatsCommand(map);
                return true;
            case 0x05:
                if (map == null) return false;
                setAppPinnedCommand(map);
                return true;
            case 0x06:
                if (map == null) return false;
                applyForwarderConfig(map);
                return true;
            case 0x14:
                grantNotifAndUsagePermissions();
                return true;
            case 0x15:
                clearActiveNotificationsCommand();
                return true;
            case 0x16:
                reportScreenStateCommand();
                return true;
            default:
                return false;
        }
    }
    private void refreshTopAppsCommand() {
        if (usageTracker != null) {
            usageTracker.refreshNow();
        }
        if (telemetryMonitor != null) {
            ioExecutor.execute(telemetryMonitor::forceRefreshForegroundApp);
        }
        broadcastNotifConfig();
    }
    private void resetAppStatsCommand(java.util.Map<String, Object> map) {
        Object hObj = map.get("h");
        if (hObj instanceof Number && usageTracker != null) {
            usageTracker.resetAppStats(((Number) hObj).intValue());
            broadcastNotifConfig();
        }
    }
    private void setAppPinnedCommand(java.util.Map<String, Object> map) {
        Object pkgObj = map.get("pkg");
        Object hObj = map.get("h");
        Object pinObj = map.get("pin");
        if (!(pinObj instanceof Boolean) || usageTracker == null) return;
        boolean pin = (Boolean) pinObj;
        if (pkgObj instanceof String && !((String) pkgObj).isEmpty()) {
            usageTracker.setPackagePinned((String) pkgObj, pin);
            broadcastNotifConfig();
        } else if (hObj instanceof Number) {
            usageTracker.setAppPinned(((Number) hObj).intValue(), pin);
            broadcastNotifConfig();
        }
    }
    private void clearActiveNotificationsCommand() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf == null || !nf.cancelAllActiveNotifications()) {
            Log.w(TAG, "Clear notifications request could not be completed");
        }
    }
    private void reportScreenStateCommand() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.emitCurrentScreenState();
        }
    }
    boolean handleHandoverCommand(byte opcode, java.util.Map<String, Object> map) {
        if (opcode == NOTIF_OP_STREAM_OFFER) {
            if (map != null) handleStreamOffer(map);
            return map != null;
        }
        if (opcode == NOTIF_OP_STREAM_CANCEL) {
            if (handoverNotifications != null) {
                handoverExecutor.execute(() -> handoverNotifications.cancelStream());
            }
            return true;
        }
        if (opcode == NOTIF_OP_MAC_MEDIA) {
            handleMacMedia(map);
            return true;
        }
        if (opcode == NOTIF_OP_MAC_NAME) {
            if (map != null) handleMacName(map);
            return map != null;
        }
        if (opcode == NOTIF_OP_MAC_SHARE) {
            if (map != null) handleMacShare(map);
            return map != null;
        }
        return false;
    }
    private void handleStreamOffer(java.util.Map<String, Object> map) {
        Object url = map.get("url");
        if (url == null || handoverNotifications == null) return;
        Object pos = map.get("pos");
        long posSec = pos instanceof Number ? ((Number) pos).longValue() : 0;
        Object mime = map.get("mime");
        String title = map.get("title") != null ? String.valueOf(map.get("title")) : null;
        String mimeStr = mime != null ? String.valueOf(mime) : null;
        String urlStr = String.valueOf(url);
        // Off the BLE binder thread: posting may hit Shizuku/internet checks.
        handoverExecutor.execute(() -> handoverNotifications.postStream(
                urlStr, title, mimeStr, posSec, macDeviceName));
    }
    private void handleMacMedia(java.util.Map<String, Object> map) {
        if (Boolean.TRUE.equals(map == null ? null : map.get("clear"))) {
            if (macMediaNotifier != null) {
                handoverExecutor.execute(() -> macMediaNotifier.cancel());
            }
        } else if (map != null && macMediaNotifier != null) {
            long pos = map.get("pos") instanceof Number ? ((Number) map.get("pos")).longValue() : 0;
            long dur = map.get("dur") instanceof Number ? ((Number) map.get("dur")).longValue() : 0;
            String title = map.get("track") != null ? String.valueOf(map.get("track")) : null;
            String artist = map.get("artist") != null ? String.valueOf(map.get("artist")) : null;
            boolean playing = Boolean.TRUE.equals(map.get("playing"));
            handoverExecutor.execute(() -> macMediaNotifier.post(
                    title, artist, playing, pos, dur, macDeviceName));
        }
    }
    private void handleMacName(java.util.Map<String, Object> map) {
        Object name = map.get("name");
        if (name != null) setMacDeviceName(String.valueOf(name));
    }
    private void handleMacShare(java.util.Map<String, Object> map) {
        Object ip = map.get("ip");
        Object port = map.get("port");
        Object user = map.get("user");
        Object pass = map.get("pass");
        if (handoverNotifications == null || ip == null || !(port instanceof Number)) return;
        String ipStr = String.valueOf(ip);
        int portNum = ((Number) port).intValue();
        String userStr = user != null ? String.valueOf(user) : "adbble";
        String passStr = pass != null ? String.valueOf(pass) : "";
        handoverExecutor.execute(() -> handoverNotifications.postMacShare(
                ipStr, portNum, userStr, passStr));
    }
}
