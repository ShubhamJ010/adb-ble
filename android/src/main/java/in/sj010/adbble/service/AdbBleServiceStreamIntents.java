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
abstract class AdbBleServiceStreamIntents extends AdbBleServiceImagePush {
    /** A Mac stream offer was tapped: the Mac learns first, then a player opens. */
    void openStreamFromNotification(Intent intent) {
        sendStreamOpened();
        String link = intent.getStringExtra(EXTRA_STREAM_URL);
        if (link == null || link.isEmpty()) return;
        String mime = intent.getStringExtra(EXTRA_STREAM_MIME);
        String streamTitle = intent.getStringExtra(EXTRA_STREAM_TITLE);
        long posSec = intent.getLongExtra(EXTRA_STREAM_POS, 0);
        Intent open = new Intent(Intent.ACTION_VIEW);
        if (mime == null || mime.isEmpty() || "text/html".equals(mime)) {
            open.setData(android.net.Uri.parse(link));
        } else {
            // Standard external-player intent (MX Player API, adopted
            // verbatim by mpv-android): "position" Int ms + "title".
            // #t= media fragment additionally covers browser/HTML5
            // players. Non-conforming players may ignore all three.
            String data = posSec > 0 ? link + "#t=" + posSec : link;
            open.setDataAndType(android.net.Uri.parse(data), mime);
            if (posSec > 0) {
                open.putExtra("position", (int) (posSec * 1000L));
            }
            if (streamTitle != null && !streamTitle.isEmpty()) {
                open.putExtra("title", streamTitle);
            }
        }
        open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            startActivity(open);
        } catch (RuntimeException e) {
            // No handler for this type: the Mac already got 0x0F, nothing to undo.
            Log.w(TAG, "No activity for stream offer", e);
        }
    }
    /** Pair token and one-shot setup flags that ride on the start intent. */
    boolean applySetupExtras(Intent intent) {
        boolean handled = intent.hasExtra(EXTRA_PAIR_TOKEN);
        if (handled) {
            String token = intent.getStringExtra(EXTRA_PAIR_TOKEN);
            if (token != null && token.matches(PAIR_TOKEN_PATTERN)) {
                byte[] tokenBytes = hexToBytes(token);
                boolean unchanged = token.equals(storedPairToken);
                getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE).edit()
                        .putString(KEY_PAIR_TOKEN, token).apply();
                storedPairToken = token;
                storedPairTokenBytes = tokenBytes;
                byte[] staged = pendingPairProof;
                if (staged != null && tokenBytes != null && java.security.MessageDigest.isEqual(tokenBytes, staged)) {
                    macPaired = true;
                    Log.i(TAG, "Pair token stored and matched staged CB04 proof");
                } else if (!unchanged) {
                    macPaired = false;
                    Log.i(TAG, "Pair token stored, waiting for the Mac to prove it over CB04");
                }
            } else {
                Log.w(TAG, "Ignoring malformed pair token from ADB");
            }
        }
        if (intent.getBooleanExtra(EXTRA_REQUEST_SHIZUKU, false)) {
            requestShizukuPermissionFlow();
            handled = true;
        }
        if (intent.getBooleanExtra(EXTRA_FAST_ADVERTISE, false)) {
            if (!isMacConnected && bleServer != null) {
                bleServer.burstAdvertise(5_000L);
            }
            handled = true;
        }
        return handled;
    }
    /** Copy action on a stream offer: stage the link, then close the offer. */
    void copyStreamLink(Intent intent) {
        String link = intent.getStringExtra(EXTRA_COPY_LINK);
        if (link == null || link.isEmpty()) return;
        android.content.ClipboardManager cm =
                (android.content.ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
        if (cm != null) cm.setPrimaryClip(android.content.ClipData.newPlainText("link", link));
        sendStreamDismissed();
        if (handoverNotifications != null) handoverNotifications.cancelStream();
    }
}
