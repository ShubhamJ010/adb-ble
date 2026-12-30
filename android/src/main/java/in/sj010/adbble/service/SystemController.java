package in.sj010.adbble.service;

import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.ble.BleAdbSettings;
import in.sj010.adbble.notify.AdbPortNotifications;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.MacMediaNotifier;
import in.sj010.adbble.notify.NotificationForwarder;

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
import android.content.pm.PackageManager;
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
    private final Service service;
    private Handler handler;
    private ExecutorService ioExecutor;

    private LinkController link;
    private ClipboardController clipboard;
    private TransferController transfer;
    private EndpointController endpoint;
    private TelemetryController telemetry;
    private NotificationCommandRouter router;
    private LinkNotificationPresenter notifications;

    private NotificationManager notificationManager;
    private AdbWifi adbWifi;
    private AdbPortNotifications adbPortNotifications;
    private HandoverNotifications handoverNotifications;
    private MacMediaNotifier macMediaNotifier;
    private BleAdbServer bleServer;
    private ContentObserver settingsObserver;
    private BroadcastReceiver bluetoothReceiver;
    private BroadcastReceiver packageInstallReceiver;
    private ConnectivityManager connectivityManager;
    private ConnectivityManager.NetworkCallback wifiCallback;

    private final Runnable reinitBleRunnable = this::reinitBle;
    private final Shizuku.OnBinderReceivedListener shizukuBinderListener = () -> {
        Log.i(AdbBleService.TAG, "Shizuku binder received");
        ServiceIo.runOnIo(ioExecutor, () -> {
            clipboard.rehookClipboardMonitorIfNeeded();
            if (telemetry.monitor() != null) {
                telemetry.monitor().refreshAccess();
            }
            if (!link.isMacConnected()) return;
            Log.i(AdbBleService.TAG, "Shizuku binder received -> refreshing ADB state");
            endpoint.refreshEndpointAsync(false);
        });
    };
    private final Shizuku.OnBinderDeadListener shizukuDeadListener = () -> {
        Log.i(AdbBleService.TAG, "Shizuku binder dead");
        clipboard.resetPrivilegedHook();
        ServiceIo.runOnIo(ioExecutor, () -> {
            if (telemetry.monitor() != null) {
                telemetry.monitor().refreshAccess();
            }
            if (!link.isMacConnected()) return;
            Log.i(AdbBleService.TAG, "Shizuku binder dead -> refreshing ADB state");
            endpoint.refreshEndpointAsync(false);
        });
    };
    private final Shizuku.OnRequestPermissionResultListener shizukuPermListener = (requestCode, grantResult) -> {
        if (requestCode != AdbBleService.SHIZUKU_PERM_REQUEST_CODE) return;
        Log.i(AdbBleService.TAG, "Shizuku permission result: grant=" + grantResult);
        if (grantResult == PackageManager.PERMISSION_GRANTED) {
            clipboard.rehookClipboardMonitorIfNeeded();
            clipboard.ensureAppOpsPermissionAsync();
            if (adbPortNotifications != null) {
                handler.post(() -> adbPortNotifications.clearPrompt());
            }
            if (telemetry.monitor() != null) {
                ServiceIo.runOnIo(ioExecutor, () -> telemetry.monitor().refreshAccess());
            }
            endpoint.refreshEndpointAsync(true);
        } else if (adbPortNotifications != null) {
            handler.post(() -> adbPortNotifications.onStatusPrompt(AdbWifi.STATUS_SHIZUKU_NO_PERM));
        }
    };

    SystemController(Service service, Handler handler, ExecutorService ioExecutor) {
        this.service = service;
        this.handler = handler;
        this.ioExecutor = ioExecutor;
    }

    void bind(LinkController link, ClipboardController clipboard, TransferController transfer,
              EndpointController endpoint, TelemetryController telemetry,
              NotificationCommandRouter router, LinkNotificationPresenter notifications) {
        this.link = link;
        this.clipboard = clipboard;
        this.transfer = transfer;
        this.endpoint = endpoint;
        this.telemetry = telemetry;
        this.router = router;
        this.notifications = notifications;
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
        handoverNotifications = new HandoverNotifications(service, notificationManager,
                AdbBleService.HANDOVER_CHANNEL_ID, ioExecutor, adbWifi);
        macMediaNotifier = new MacMediaNotifier(service, notificationManager,
                AdbBleService.HANDOVER_CHANNEL_ID);
        transfer.initShareStore();
        createSilentNotificationChannel();
        createHandoverChannel();

        // The foreground notification is what keeps this process alive. Hiding
        // the Mac card only makes its content minimal; it never removes the
        // notification or moves it to a blocked channel.
        Notification silentNotif = notifications.buildSilentNotification();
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
        registerPackageInstallReceiver();
        registerWifiMonitor();
    }

    private void registerSettingsObserver() {
        Uri adbWifiUri = Settings.Global.getUriFor("adb_wifi_enabled");
        settingsObserver = new ContentObserver(handler) {
            @Override
            public void onChange(boolean selfChange, Uri uri) {
                super.onChange(selfChange, uri);
                if (!link.isMacConnected()) return;
                Log.i(AdbBleService.TAG, "adb_wifi_enabled changed! Triggering check...");
                endpoint.refreshEndpointAsync(false);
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
                    if (link.isMacConnected()) endpoint.refreshEndpointAsync(false);
                }

                @Override
                public void onLost(Network network) {
                    if (link.isMacConnected()) endpoint.refreshEndpointAsync(false);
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

    void registerShizukuListeners() {
        try {
            Shizuku.addBinderReceivedListenerSticky(shizukuBinderListener);
            Shizuku.addBinderDeadListener(shizukuDeadListener);
            Shizuku.addRequestPermissionResultListener(shizukuPermListener);
        } catch (Throwable t) {
            Log.w(AdbBleService.TAG, "Failed registering Shizuku binder listeners", t);
        }
    }

    void requestShizukuPermissionFlow() {
        ServiceIo.runOnIo(ioExecutor, () -> {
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
                    endpoint.refreshEndpointAsync(true);
                    return;
                }
                if (adbPortNotifications != null) {
                    handler.post(() -> adbPortNotifications.dismiss());
                }
                Shizuku.requestPermission(AdbBleService.SHIZUKU_PERM_REQUEST_CODE);
            } catch (Throwable t) {
                Log.w(AdbBleService.TAG, "Shizuku.requestPermission failed", t);
            }
        });
    }

    void grantNotifAndUsagePermissions() {
        ServiceIo.runOnIo(ioExecutor, () -> {
            boolean grantedViaShizuku = false;
            if (Shizuku.pingBinder()) {
                String pkg = service.getPackageName();
                String comp = pkg + "/" + NotificationForwarder.class.getName();
                grantedViaShizuku = adbWifi.grantNotifAndUsagePermissions(pkg, comp);
            }
            if (!grantedViaShizuku && telemetry.usageTracker() != null) {
                if (!telemetry.usageTracker().isNotificationAccessEnabled()) {
                    openSettings(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS));
                } else if (!telemetry.usageTracker().hasUsagePermission()) {
                    openSettings(new Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS));
                } else if (!Settings.canDrawOverlays(service)) {
                    openSettings(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            Uri.parse("package:" + service.getPackageName())));
                }
            }
            if (telemetry.usageTracker() != null) telemetry.usageTracker().refreshNow();
            // The Mac asked for these grants; report the new access right away
            // so the Device tab stops listing it as missing.
            if (telemetry.monitor() != null) telemetry.monitor().refreshAccess();
            endpoint.broadcastNotifConfig();
        });
    }

    private void openSettings(Intent intent) {
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        try {
            service.startActivity(intent);
        } catch (RuntimeException e) {
            Log.w(AdbBleService.TAG, "settings launch failed", e);
        }
    }

    void onNotifListenerStateChanged(boolean connected) {
        link.applyForwardingGate(connected);
        if (telemetry.monitor() != null) {
            ServiceIo.runOnIo(ioExecutor, () -> telemetry.monitor().refreshAccess());
        }
        endpoint.broadcastNotifConfigIfSubscribed();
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
                        in.sj010.adbble.clipboard.ClipItem item = clipboard.history().pushText(
                                clipText, in.sj010.adbble.clipboard.ClipItem.ORIGIN_TILE, null);
                        if (item != null && clipboard.ble() != null) {
                            clipboard.ble().notifyNewClip(item);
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
                link.resetLinkOnBluetoothOff();
                clipboard.clearOfflineGuard();
                if (telemetry.monitor() != null) {
                    telemetry.monitor().stop();
                }
                clipboard.setMacConnected(false);
                if (transfer.l2capServer() != null) {
                    transfer.l2capServer().stop();
                }
                transfer.syncImageServerState();
                handler.removeCallbacks(reinitBleRunnable);
                if (bleServer != null) {
                    bleServer.stopAll();
                }
                if (clipboard.ble() != null) {
                    clipboard.ble().stop();
                }
                notifications.refreshSilentNotification();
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
                + " macConnected=" + link.isMacConnected() + " bleServer=" + (bleServer != null));
        if (clipboard.ble() != null) {
            clipboard.ble().start();
        }
        transfer.syncImageServerState();
        if (bleServer != null && !link.isMacConnected()) {
            // Fast burst first (same as post-update), then passive fallback
            // built into burstAdvertise — Mac finds us in seconds, not a
            // minute of LOW_POWER beacon vs its 60s sleeping probe.
            bleServer.burstAdvertise(5_000L);
        }
        // Notification + tile still show the old "Bluetooth off" text;
        // rebuild them now that the adapter is back.
        notifications.refreshSilentNotification();
        AdbTileService.requestListeningState(service);
        if (link.isMacConnected()) {
            endpoint.refreshEndpointAsync(false);
        }
    }

    /**
     * Confirms an install the Mac just pushed: the on-demand ADB session is
     * invisible on the phone, so PACKAGE_ADDED/REPLACED posts the banner.
     * Only shell-installed (adb) packages notify — Play and manual
     * installer-UI installs already confirm themselves. No polling: the
     * system sends this broadcast exactly once per completed install.
     */
    private void registerPackageInstallReceiver() {
        packageInstallReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                handlePackageInstallBroadcast(intent);
            }
        };
        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_PACKAGE_ADDED);
        filter.addAction(Intent.ACTION_PACKAGE_REPLACED);
        filter.addAction(Intent.ACTION_PACKAGE_REMOVED);
        filter.addDataScheme("package");
        registerNotExported(packageInstallReceiver, filter);
    }

    private void handlePackageInstallBroadcast(Intent intent) {
        if (intent == null || intent.getData() == null) return;
        String pkg = intent.getData().getSchemeSpecificPart();
        if (pkg == null || pkg.isEmpty() || pkg.equals(service.getPackageName())) return;
        boolean isRemove = Intent.ACTION_PACKAGE_REMOVED.equals(intent.getAction());
        boolean isReplacing = intent.getBooleanExtra(Intent.EXTRA_REPLACING, false);
        if (transfer.assetStore() != null && !(isRemove && isReplacing)) {
            transfer.assetStore().invalidateAppList();
        }
        if (isRemove) return;
        String installer = resolveInstaller(pkg);
        // Shizuku/adb pm installs record a null or shell installer;
        // Play and installer-UI installs name their package.
        if (installer != null && !"com.android.shell".equals(installer)) return;
        boolean replacing = Intent.ACTION_PACKAGE_REPLACED.equals(intent.getAction()) || isReplacing;
        notifyInstalled(pkg, replacing);
    }

    private String resolveInstaller(String pkg) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                return service.getPackageManager().getInstallSourceInfo(pkg).getInstallingPackageName();
            }
            return service.getPackageManager().getInstallerPackageName(pkg);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private void notifyInstalled(String pkg, boolean replacing) {
        String label = pkg;
        try {
            label = String.valueOf(service.getPackageManager().getApplicationLabel(
                    service.getPackageManager().getApplicationInfo(pkg, 0)));
        } catch (Throwable ignored) {
        }
        Log.i(AdbBleService.TAG, "install completed · " + pkg);
        if (handoverNotifications != null) {
            handoverNotifications.postInstalled(label, replacing, pkg, link.macDeviceName());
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
            handoverNotifications.postImage(imageFile, mimeType, link.macDeviceName());
        }
    }

    void unregisterAll() {
        if (bluetoothReceiver != null) {
            unregisterQuietly(bluetoothReceiver, "bluetoothReceiver");
            bluetoothReceiver = null;
        }
        if (packageInstallReceiver != null) {
            unregisterQuietly(packageInstallReceiver, "packageInstallReceiver");
            packageInstallReceiver = null;
        }
        handler.removeCallbacks(reinitBleRunnable);
        try {
            Shizuku.removeBinderReceivedListener(shizukuBinderListener);
            Shizuku.removeBinderDeadListener(shizukuDeadListener);
            Shizuku.removeRequestPermissionResultListener(shizukuPermListener);
        } catch (RuntimeException e) {
            Log.w(AdbBleService.TAG, "Shizuku listener removal failed", e);
        }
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
        if (telemetry != null) telemetry.stop();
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
