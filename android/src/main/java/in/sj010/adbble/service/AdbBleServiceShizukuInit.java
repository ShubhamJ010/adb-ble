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
abstract class AdbBleServiceShizukuInit extends AdbBleServiceConnectionInit {
    public void postImageNotification(java.io.File imageFile, String mimeType) {
        if (handoverNotifications != null) {
            handoverNotifications.postImage(imageFile, mimeType, macDeviceName);
        }
    }
    void registerShizukuListeners() {
        try {
            Shizuku.addBinderReceivedListenerSticky(shizukuBinderListener);
            Shizuku.addBinderDeadListener(shizukuDeadListener);
            Shizuku.addRequestPermissionResultListener(shizukuPermListener);
        } catch (Throwable t) {
            Log.w(TAG, "Failed registering Shizuku binder listeners", t);
        }
    }
    void initClipboardMonitor() {
        clipImageServer.setOnImageReceivedListener((imageFile, mimeType, sha256) -> {
            if (clipboardMonitor != null) {
                clipboardMonitor.setLastPushedFromMacSha256(sha256);
                clipboardMonitor.setClipboardImage(imageFile, mimeType,
                        () -> openImageWriteReader(imageFile, mimeType));
            }
            postImageNotification(imageFile, mimeType);
        });

        clipboardMonitor = new ClipboardMonitor(this, clipboardHistory);
        clipboardMonitor.setListener(item -> {
            // A fresh Shizuku copy supersedes any earlier offline manual queue.
            pendingOfflineClip = null;
            pendingOfflineClipItem = null;
            offlineClipGuardUntilMs = 0L;
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyNewClip(maybeStampYouTubeLink(item));
            }
        });
        clipboardMonitor.setImageListener((imageFile, sizeBytes, mimeType, sha256, origin, displayName) -> {
            ClipItem item = clipboardHistory.recordImage(
                    imageFile, mimeType, sha256, origin, displayName, null);
            if (item == null) return;
            File canonical = ClipImageServer.contentAddressedFile(this, sha256, mimeType);
            sendImageToMac(canonical, canonical.length(), sha256, item);
        });
        clipboardMonitor.setMacConnected(isMacConnected);
        clipboardMonitor.start();
        registerShizukuListeners();
        syncImageServerState();
        PendingRawImage bootImage = takePendingImageRequest();
        if (bootImage != null) {
            processManualImage(bootImage.openedStream, bootImage.uri, bootImage.mimeType, bootImage.isShare);
        }
    }
    /** Stages off the BLE thread: a large share copy must never block a callback. */
    void stageShare(List<ShareStore.Input> inputs) {
        try {
            ioExecutor.execute(() -> {
                if (shareStore == null) return;
                shareStore.replace(inputs, isMacConnected);
                if (isMacConnected) showToast("Waiting for Mac");
                Log.i(TAG, "share batch ready (" + shareStore.count() + " file(s))");
            });
        } catch (Throwable t) {
            // Service is tearing down: drop the opened streams instead of leaking them.
            for (ShareStore.Input input : inputs) {
                if (input.stream != null) {
                    try {
                        input.stream.close();
                    } catch (Throwable ignored) {
                    }
                }
            }
            Log.w(TAG, "share stage rejected: " + t.getMessage());
        }
    }
    public static void forceStopAndRestart(Context context) {
        Log.i(TAG, "Executing force-stop and auto-restart...");
        final String pkg = context.getPackageName();
        final String serviceClass = AdbBleService.class.getName();

        try {
            if (Shizuku.pingBinder()) {
                IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
                if (service != null) {
                    String cmd = "nohup sh -c 'sleep 1; am force-stop " + pkg +
                            "; sleep 1; am start-foreground-service -n " + pkg + "/" + serviceClass +
                            "' >/dev/null 2>&1 &";
                    service.newProcess(new String[]{"sh", "-c", cmd}, null, null);
                    Log.i(TAG, "Detached force-stop & restart launched via Shizuku");
                    android.os.Process.killProcess(android.os.Process.myPid());
                    System.exit(0);
                    return;
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "Shizuku restart launch failed", t);
        }

        // Fallback without Shizuku: AlarmManager + killProcess
        try {
            Intent restartIntent = new Intent(context, AdbBleService.class);
            int flags = PendingIntent.FLAG_CANCEL_CURRENT | PendingIntent.FLAG_IMMUTABLE;
            PendingIntent pi = PendingIntent.getForegroundService(context, 999, restartIntent, flags);
            AlarmManager am = (AlarmManager) context.getSystemService(Context.ALARM_SERVICE);
            if (am != null) {
                am.set(AlarmManager.ELAPSED_REALTIME, SystemClock.elapsedRealtime() + 1000, pi);
            }
        } catch (Throwable t) {
            Log.w(TAG, "AlarmManager restart fallback failed", t);
        }
        android.os.Process.killProcess(android.os.Process.myPid());
        System.exit(0);
    }
    void createSilentNotificationChannel() {
        android.content.SharedPreferences prefs = getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE);
        if (!prefs.getBoolean(KEY_LEGACY_CHANNEL_CLEANUP, false)) {
            // Delete old channel once to clear stale cached system settings
            notificationManager.deleteNotificationChannel("adb_silent_channel");
            prefs.edit().putBoolean(KEY_LEGACY_CHANNEL_CLEANUP, true).apply();
        }
        if (!prefs.getBoolean(KEY_LEGACY_LINK_CHANNEL_CLEANUP, false)) {
            // Old lowest-importance link channel is replaced by the low-importance one below.
            notificationManager.deleteNotificationChannel("adb_silent_channel_v2");
            prefs.edit().putBoolean(KEY_LEGACY_LINK_CHANNEL_CLEANUP, true).apply();
        }

        NotificationChannel channel = new NotificationChannel(
                CHANNEL_ID,
                "Mac connection",
                NotificationManager.IMPORTANCE_LOW
        );
        channel.setDescription("Mac connection status while the bridge is running");
        channel.setShowBadge(false);
        channel.enableLights(false);
        channel.enableVibration(false);
        channel.setSound(null, null);
        channel.setLockscreenVisibility(Notification.VISIBILITY_SECRET);
        notificationManager.createNotificationChannel(channel);

        if (!prefs.getBoolean(KEY_LEGACY_HIDDEN_CHANNEL_CLEANUP, false)) {
            // Old builds moved the foreground card to a blocked channel,
            // which let some OEMs kill the service. Remove it once.
            notificationManager.deleteNotificationChannel("adb_link_channel_hidden");
            prefs.edit().putBoolean(KEY_LEGACY_HIDDEN_CHANNEL_CLEANUP, true).apply();
        }
    }
    /**
     * Visible, quiet channel for the Mac handover notification. The old
     * `adb_silent_channel` stays MIN (its notifications are effectively hidden),
     * so handover gets its own renamed channel instead of being swallowed.
     */
    void createHandoverChannel() {
        NotificationChannel channel = new NotificationChannel(
                HANDOVER_CHANNEL_ID,
                "From Mac",
                NotificationManager.IMPORTANCE_DEFAULT
        );
        channel.setDescription("Links and clips sent from your Mac");
        channel.setShowBadge(true);
        channel.enableLights(false);
        channel.enableVibration(false);
        channel.setSound(null, null);
        notificationManager.createNotificationChannel(channel);
    }
    /** Core wiring + foreground start. False = startForeground failed, caller stops. */
    boolean initCore() {
        sInstance = self();
        assetStore = new AssetStore(this);

        // Auto-restart on any unhandled crash
        Thread.setDefaultUncaughtExceptionHandler((thread, throwable) -> {
            Log.e(TAG, "Fatal crash on thread: " + thread.getName(), throwable);
            forceStopAndRestart(getApplicationContext());
        });

        notificationManager = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        adbWifi = new AdbWifi(this);
        adbPortNotifications = new AdbPortNotifications(this, notificationManager);
        handoverNotifications = new HandoverNotifications(this, notificationManager, HANDOVER_CHANNEL_ID, ioExecutor, adbWifi);
        macMediaNotifier = new MacMediaNotifier(this, notificationManager, HANDOVER_CHANNEL_ID);
        shareStore = new ShareStore(this);
        shareStore.setListener(this::onShareChanged);
        shareStore.setProgressListener(this::onShareProgress);
        List<ShareStore.Input> bootShare = takePendingShareInputs();
        if (bootShare != null) stageShare(bootShare);
        createSilentNotificationChannel();
        createHandoverChannel();

        // The foreground notification is what keeps this process alive. Hiding
        // the Mac card only makes its content minimal; it never removes the
        // notification or moves it to a blocked channel.
        Notification silentNotif = buildSilentNotification();
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(NOTIF_ID, silentNotif, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIF_ID, silentNotif, ServiceInfo.FOREGROUND_SERVICE_TYPE_MANIFEST);
            } else {
                startForeground(NOTIF_ID, silentNotif);
            }
        } catch (Throwable t) {
            // Fresh install without BT runtime grants: connectedDevice FGS throws
            // SecurityException here. Bail instead of crash-restart loop; the
            // tile/setup grant flow re-starts us once permissions exist.
            Log.e(TAG, "startForeground failed, stopping (missing permissions?)", t);
            stopSelf();
            return false;
        }
        AdbTileService.requestListeningState(this);
        return true;
    }
    void registerSettingsObserver() {
        Uri adbWifiUri = Settings.Global.getUriFor("adb_wifi_enabled");
        settingsObserver = new ContentObserver(handler) {
            @Override
            public void onChange(boolean selfChange, Uri uri) {
                super.onChange(selfChange, uri);
                if (!isMacConnected) return;
                Log.i(TAG, "adb_wifi_enabled changed! Triggering check...");
                refreshEndpointAsync(false);
            }
        };

        if (adbWifiUri != null) {
            getContentResolver().registerContentObserver(adbWifiUri, false, settingsObserver);
        }
    }
    /** Android 13+ needs an export flag; in-app and system broadcasts stay private. */
    void registerNotExported(BroadcastReceiver receiver, IntentFilter filter) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(receiver, filter);
        }
    }
    void registerWifiMonitor() {
        try {
            connectivityManager = (ConnectivityManager) getSystemService(CONNECTIVITY_SERVICE);
            if (connectivityManager == null) return;
            wifiCallback = new ConnectivityManager.NetworkCallback() {
                @Override
                public void onAvailable(Network network) {
                    if (isMacConnected) refreshEndpointAsync(false);
                }

                @Override
                public void onLost(Network network) {
                    if (isMacConnected) refreshEndpointAsync(false);
                }
            };
            NetworkRequest req = new NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .build();
            connectivityManager.registerNetworkCallback(req, wifiCallback);
        } catch (Throwable t) {
            Log.w(TAG, "Failed registering Wi-Fi network callback", t);
        }
    }
}
