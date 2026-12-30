package in.sj010.adbble.service;

import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.ble.BleAdbSettings;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.ble.LinkNotificationPresenter;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.notify.AdbPortNotifications;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.MacMediaNotifier;
import in.sj010.adbble.transfer.AssetStore;
import in.sj010.adbble.transfer.L2capAssetServer;
import in.sj010.adbble.usage.DeviceTelemetryMonitor;
import in.sj010.adbble.usage.UsageTracker;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.bluetooth.BluetoothAdapter;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.pm.ServiceInfo;
import android.database.ContentObserver;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.Uri;
import android.os.Build;
import android.os.Handler;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;
import android.widget.Toast;

import java.io.File;
import java.util.List;
import java.util.concurrent.ExecutorService;

import moe.shizuku.server.IShizukuService;
import rikka.shizuku.Shizuku;

/** Owns foreground setup, notification channels, system observers/receivers and Shizuku hooks. */
final class SystemController {
    interface Host {
        boolean isMacConnected();

        String macDeviceName();

        void resetLinkOnBluetoothOff();

        void applyForwardingGate(boolean listenerConnected);

        ClipboardHistory history();

        BleClipboardServer ble();

        void clearOfflineGuard();

        void setClipboardMacConnected(boolean connected);

        void rehookClipboardMonitorIfNeeded();

        void resetPrivilegedHook();

        void ensureAppOpsPermissionAsync();

        void initShareStore();

        AssetStore assetStore();

        L2capAssetServer l2capServer();

        void syncImageServerState();

        void refreshEndpointAsync(boolean force);

        void broadcastNotifConfig();

        void broadcastNotifConfigIfSubscribed();

        DeviceTelemetryMonitor telemetryMonitor();

        UsageTracker usageTracker();

        void stopTelemetry();

        LinkNotificationPresenter notifications();
    }

    private final Service service;
    private final Handler handler;
    private final ExecutorService ioExecutor;
    private final Host host;
    final ShizukuHooks shizuku;

    private NotificationManager notificationManager;
    private AdbWifi adbWifi;
    private AdbPortNotifications adbPortNotifications;
    private HandoverNotifications handoverNotifications;
    private MacMediaNotifier macMediaNotifier;
    private BleAdbServer bleServer;
    private ContentObserver settingsObserver;
    private BroadcastReceiver bluetoothReceiver;
    private PackageInstallReceiver packageInstallReceiver;
    private ConnectivityManager connectivityManager;
    private ConnectivityManager.NetworkCallback wifiCallback;

    private final Runnable reinitBleRunnable = this::reinitBle;

    SystemController(Service service, Handler handler, ExecutorService ioExecutor, Host host) {
        this.service = service;
        this.handler = handler;
        this.ioExecutor = ioExecutor;
        this.host = host;
        this.shizuku = new ShizukuHooks(service, handler, ioExecutor, new ShizukuHooks.Host() {
            @Override public boolean isMacConnected() { return host.isMacConnected(); }
            @Override public void rehookClipboardMonitorIfNeeded() { host.rehookClipboardMonitorIfNeeded(); }
            @Override public void resetPrivilegedHook() { host.resetPrivilegedHook(); }
            @Override public void ensureAppOpsPermissionAsync() { host.ensureAppOpsPermissionAsync(); }
            @Override public DeviceTelemetryMonitor telemetryMonitor() { return host.telemetryMonitor(); }
            @Override public UsageTracker usageTracker() { return host.usageTracker(); }
            @Override public void refreshEndpointAsync(boolean force) { host.refreshEndpointAsync(force); }
            @Override public void broadcastNotifConfig() { host.broadcastNotifConfig(); }
        });
    }

    Service service() { return service; }
    NotificationManager notificationManager() { return notificationManager; }
    AdbWifi adbWifi() { return adbWifi; }
    AdbPortNotifications adbPortNotifications() { return adbPortNotifications; }
    HandoverNotifications handoverNotifications() { return handoverNotifications; }
    MacMediaNotifier macMediaNotifier() { return macMediaNotifier; }
    BleAdbServer bleServer() { return bleServer; }

    /** Core wiring + foreground start. False = startForeground failed, caller stops. */
    boolean initCore() {
        // Auto-restart on any unhandled crash
        Thread.setDefaultUncaughtExceptionHandler((thread, throwable) -> {
            Log.e(AdbBleService.TAG, "Fatal crash on thread: " + thread.getName(), throwable);
            AdbBleService.forceStopAndRestart(service.getApplicationContext());
        });
        notificationManager = (NotificationManager) service.getSystemService(Service.NOTIFICATION_SERVICE);
        adbWifi = new AdbWifi(service);
        adbPortNotifications = new AdbPortNotifications(service, notificationManager);
        shizuku.setNotifications(adbWifi, adbPortNotifications);
        handoverNotifications = new HandoverNotifications(service, notificationManager,
                AdbBleService.HANDOVER_CHANNEL_ID, ioExecutor, adbWifi);
        macMediaNotifier = new MacMediaNotifier(service, notificationManager,
                AdbBleService.HANDOVER_CHANNEL_ID);
        host.initShareStore();
        createSilentNotificationChannel();
        createHandoverChannel();

        // The foreground notification is what keeps this process alive. Hiding
        // the Mac card only makes its content minimal; it never removes the
        // notification or moves it to a blocked channel.
        Notification silentNotif = host.notifications().buildSilentNotification();
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                service.startForeground(AdbBleService.NOTIF_ID, silentNotif,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                service.startForeground(AdbBleService.NOTIF_ID, silentNotif,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MANIFEST);
            } else {
                service.startForeground(AdbBleService.NOTIF_ID, silentNotif);
            }
        } catch (Throwable t) {
            // Fresh install without BT runtime grants: connectedDevice FGS throws
            // SecurityException here. Bail instead of crash-restart loop; the
            // tile/setup grant flow re-starts us once permissions exist.
            Log.e(AdbBleService.TAG, "startForeground failed, stopping (missing permissions?)", t);
            service.stopSelf();
            return false;
        }
        AdbTileService.requestListeningState(service);
        return true;
    }

    private void createSilentNotificationChannel() {
        SharedPreferences prefs = service.getSharedPreferences(AdbBleService.SERVICE_PREFS, Context.MODE_PRIVATE);
        if (!prefs.getBoolean(AdbBleService.KEY_LEGACY_CHANNEL_CLEANUP, false)) {
            notificationManager.deleteNotificationChannel("adb_silent_channel");
            prefs.edit().putBoolean(AdbBleService.KEY_LEGACY_CHANNEL_CLEANUP, true).apply();
        }
        if (!prefs.getBoolean(AdbBleService.KEY_LEGACY_LINK_CHANNEL_CLEANUP, false)) {
            notificationManager.deleteNotificationChannel("adb_silent_channel_v2");
            prefs.edit().putBoolean(AdbBleService.KEY_LEGACY_LINK_CHANNEL_CLEANUP, true).apply();
        }
        NotificationChannel channel = new NotificationChannel(
                AdbBleService.CHANNEL_ID,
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
        if (!prefs.getBoolean(AdbBleService.KEY_LEGACY_HIDDEN_CHANNEL_CLEANUP, false)) {
            notificationManager.deleteNotificationChannel("adb_link_channel_hidden");
            prefs.edit().putBoolean(AdbBleService.KEY_LEGACY_HIDDEN_CHANNEL_CLEANUP, true).apply();
        }
    }

    private void createHandoverChannel() {
        NotificationChannel channel = new NotificationChannel(
                AdbBleService.HANDOVER_CHANNEL_ID,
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

    void initBeaconsAndReceivers() {
        bleServer = new BleAdbServer(service);
        bleServer.setHighTxPower(BleAdbSettings.isHighTxPowerEnabled(service));
        bleServer.startPassiveBeacon();
        registerSettingsObserver();
        registerBluetoothReceiver();
        packageInstallReceiver = new PackageInstallReceiver(service, host, this::handoverNotifications);
        packageInstallReceiver.register();
        registerWifiMonitor();
    }

    private void registerSettingsObserver() {
        Uri adbWifiUri = Settings.Global.getUriFor("adb_wifi_enabled");
        settingsObserver = new ContentObserver(handler) {
            @Override
            public void onChange(boolean selfChange, Uri uri) {
                super.onChange(selfChange, uri);
                if (!host.isMacConnected()) return;
                Log.i(AdbBleService.TAG, "adb_wifi_enabled changed! Triggering check...");
                host.refreshEndpointAsync(false);
            }
        };
        if (adbWifiUri != null) {
            service.getContentResolver().registerContentObserver(adbWifiUri, false, settingsObserver);
        }
    }

    /** Android 13+ needs an export flag; in-app and system broadcasts stay private. */
    private void registerNotExported(BroadcastReceiver receiver, IntentFilter filter) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            service.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            service.registerReceiver(receiver, filter);
        }
    }

    private void registerWifiMonitor() {
        try {
            connectivityManager = (ConnectivityManager) service.getSystemService(Context.CONNECTIVITY_SERVICE);
            if (connectivityManager == null) return;
            wifiCallback = new ConnectivityManager.NetworkCallback() {
                @Override
                public void onAvailable(Network network) {
                    if (host.isMacConnected()) host.refreshEndpointAsync(false);
                }

                @Override
                public void onLost(Network network) {
                    if (host.isMacConnected()) host.refreshEndpointAsync(false);
                }
            };
            NetworkRequest req = new NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .build();
            connectivityManager.registerNetworkCallback(req, wifiCallback);
        } catch (Throwable t) {
            Log.w(AdbBleService.TAG, "Failed registering Wi-Fi network callback", t);
        }
    }

    void onNotifListenerStateChanged(boolean connected) {
        host.applyForwardingGate(connected);
        DeviceTelemetryMonitor monitor = host.telemetryMonitor();
        if (monitor != null) {
            ServiceIo.runOnIo(ioExecutor, monitor::refreshAccess);
        }
        host.broadcastNotifConfigIfSubscribed();
    }

    private void registerBluetoothReceiver() {
        bluetoothReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (intent == null) return;
                String action = intent.getAction();
                if (BluetoothAdapter.ACTION_STATE_CHANGED.equals(action)) {
                    int state = intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR);
                    handleBluetoothStateChange(state);
                } else if ("in.sj010.adbble.PUSH_CLIP".equals(action)) {
                    String clipText = intent.getStringExtra("text");
                    if (clipText != null && !clipText.isEmpty()) {
                        in.sj010.adbble.clipboard.ClipItem item = host.history().pushText(
                                clipText, in.sj010.adbble.clipboard.ClipItem.ORIGIN_TILE, null);
                        if (item != null && host.ble() != null) {
                            host.ble().notifyNewClip(item);
                        }
                    }
                }
            }
        };
        IntentFilter filter = new IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED);
        filter.addAction("in.sj010.adbble.PUSH_CLIP");
        registerNotExported(bluetoothReceiver, filter);
    }

    private void handleBluetoothStateChange(int state) {
        switch (state) {
            case BluetoothAdapter.STATE_TURNING_OFF:
            case BluetoothAdapter.STATE_OFF:
                Log.i(AdbBleService.TAG, "Bluetooth disabled: tearing down BLE & GATT servers");
                host.resetLinkOnBluetoothOff();
                host.clearOfflineGuard();
                DeviceTelemetryMonitor monitor = host.telemetryMonitor();
                if (monitor != null) {
                    monitor.stop();
                }
                host.setClipboardMacConnected(false);
                if (host.l2capServer() != null) {
                    host.l2capServer().stop();
                }
                host.syncImageServerState();
                handler.removeCallbacks(reinitBleRunnable);
                if (bleServer != null) {
                    bleServer.stopAll();
                }
                if (host.ble() != null) {
                    host.ble().stop();
                }
                host.notifications().refreshSilentNotification();
                AdbTileService.requestListeningState(service);
                break;
            case BluetoothAdapter.STATE_ON:
                Log.i(AdbBleService.TAG, "Bluetooth enabled: scheduling BLE & GATT re-init");
                handler.removeCallbacks(reinitBleRunnable);
                handler.postDelayed(reinitBleRunnable, 800);
                break;
            default:
                break;
        }
    }

    private void reinitBle() {
        Log.i(AdbBleService.TAG, "Re-initializing BLE stack after Bluetooth turned ON");
        BluetoothAdapter btNow = BluetoothAdapter.getDefaultAdapter();
        Log.i(AdbBleService.TAG, "BLE re-init state: btEnabled=" + (btNow != null && btNow.isEnabled())
                + " macConnected=" + host.isMacConnected() + " bleServer=" + (bleServer != null));
        if (host.ble() != null) {
            host.ble().start();
        }
        host.syncImageServerState();
        if (bleServer != null && !host.isMacConnected()) {
            // Fast burst first (same as post-update), then passive fallback
            // built into burstAdvertise — Mac finds us in seconds, not a
            // minute of LOW_POWER beacon vs its 60s sleeping probe.
            bleServer.burstAdvertise(5_000L);
        }
        // Notification + tile still show the old "Bluetooth off" text;
        // rebuild them now that the adapter is back.
        host.notifications().refreshSilentNotification();
        AdbTileService.requestListeningState(service);
        if (host.isMacConnected()) {
            host.refreshEndpointAsync(false);
        }
    }

    void showToast(String message) {
        handler.post(() -> {
            try {
                Toast.makeText(service.getApplicationContext(), message, Toast.LENGTH_SHORT).show();
            } catch (Throwable ignored) {
            }
        });
    }

    void postImageNotification(File imageFile, String mimeType) {
        if (handoverNotifications != null) {
            handoverNotifications.postImage(imageFile, mimeType, host.macDeviceName());
        }
    }

    void unregisterAll() {
        if (bluetoothReceiver != null) {
            unregisterQuietly(bluetoothReceiver, "bluetoothReceiver");
            bluetoothReceiver = null;
        }
        if (packageInstallReceiver != null) {
            packageInstallReceiver.unregister();
            packageInstallReceiver = null;
        }
        handler.removeCallbacks(reinitBleRunnable);
        shizuku.unregister();
        if (connectivityManager != null && wifiCallback != null) {
            try {
                connectivityManager.unregisterNetworkCallback(wifiCallback);
            } catch (RuntimeException e) {
                Log.w(AdbBleService.TAG, "wifi callback unregister failed", e);
            }
            wifiCallback = null;
        }
    }

    private void unregisterQuietly(BroadcastReceiver receiver, String label) {
        try {
            service.unregisterReceiver(receiver);
        } catch (IllegalArgumentException e) {
            Log.w(AdbBleService.TAG, label + " unregister failed", e);
        }
    }

    void stop() {
        host.stopTelemetry();
        if (settingsObserver != null) {
            service.getContentResolver().unregisterContentObserver(settingsObserver);
        }
        if (bleServer != null) bleServer.stopAll();
    }

    public static void forceStopAndRestart(Context context) {
        Log.i(AdbBleService.TAG, "Executing force-stop and auto-restart...");
        final String pkg = context.getPackageName();
        final String serviceClass = AdbBleService.class.getName();
        try {
            if (Shizuku.pingBinder()) {
                IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
                if (service != null) {
                    String cmd = "nohup sh -c 'sleep 1; am force-stop " + pkg
                            + "; sleep 1; am start-foreground-service -n " + pkg + "/" + serviceClass
                            + "' >/dev/null 2>&1 &";
                    service.newProcess(new String[]{"sh", "-c", cmd}, null, null);
                    Log.i(AdbBleService.TAG, "Detached force-stop & restart launched via Shizuku");
                    android.os.Process.killProcess(android.os.Process.myPid());
                    System.exit(0);
                    return;
                }
            }
        } catch (Throwable t) {
            Log.w(AdbBleService.TAG, "Shizuku restart launch failed", t);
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
            Log.w(AdbBleService.TAG, "AlarmManager restart fallback failed", t);
        }
        android.os.Process.killProcess(android.os.Process.myPid());
        System.exit(0);
    }

    public static boolean isAutoCopySharedImageEnabled(Context context) {
        return context.getSharedPreferences(AdbBleService.SERVICE_PREFS, Context.MODE_PRIVATE)
                .getBoolean(AdbBleService.KEY_AUTO_COPY_SHARED_IMAGE, false);
    }
}
