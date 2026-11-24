package in.sj010.adbble;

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
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.content.pm.ServiceInfo;
import android.database.ContentObserver;
import android.net.Uri;
import android.os.Binder;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;

import java.io.BufferedReader;
import java.io.FileInputStream;
import java.io.InputStreamReader;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.util.Enumeration;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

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
public class AdbPortService extends Service {
    private static final String TAG = "AdbPortService";
    private static final String CHANNEL_ID = "adb_silent_channel_v2";
    private static final String HANDOVER_CHANNEL_ID = "handover_channel";
    private static final int NOTIF_ID = 1001;
    private static final int HANDOVER_NOTIF_ID = 2001;
    private static final int LINK_NOTIF_ID = 2002;

    public static final String ACTION_FORCE_STOP_RESTART = "in.sj010.adbble.FORCE_STOP_RESTART";
    public static final String ACTION_RESTART = "in.sj010.adbble.RESTART";

    private static AdbPortService sInstance;

    private NotificationManager notificationManager;
    private final Handler handler = new Handler(Looper.getMainLooper());
    /** Handover work runs off the BLE binder thread: a Shizuku grant can block. */
    private final ExecutorService handoverExecutor = Executors.newSingleThreadExecutor();
    /** The `pm grant` bridge is attempted once per service run, not per notification. */
    private boolean notificationGrantAttempted;
    private ContentObserver settingsObserver;
    private BleAdbServer bleServer;

    private BroadcastReceiver bluetoothReceiver;
    private final Runnable reinitBleRunnable = new Runnable() {
        @Override
        public void run() {
            Log.i(TAG, "Re-initializing BLE stack after Bluetooth turned ON");
            if (bleClipboardServer != null) {
                bleClipboardServer.start();
            }
            if (bleServer != null) {
                bleServer.startListeningForProbes();
            }
            refreshEndpointAsync(false);
        }
    };

    private final ClipboardHistory clipboardHistory = new ClipboardHistory();
    private ClipboardMonitor clipboardMonitor;
    private BleClipboardServer bleClipboardServer;
    private volatile String stagedMacHandoverClip = null;
    private volatile boolean stagedMacClipNotified = false;
    private volatile long lastMacClipReceivedAt = 0;
    private volatile boolean isMacConnected = false;
    private volatile boolean hasMacConnectedOnce = false;
    private volatile long lastMacDisconnectTime = 0;

    private volatile int currentPort = 0;
    private volatile String currentIp = "0.0.0.0";
    private volatile boolean isAdbWifiActive = false;
    private final java.util.concurrent.atomic.AtomicBoolean isHandlingProbe = new java.util.concurrent.atomic.AtomicBoolean(false);

    /** Listener notified when the resolved IP or port changes. */
    public interface StateListener {
        void onEndpointChanged(String ip, int port);
    }
    private StateListener stateListener;

    /** Local binder for in-process binding from Activities. */
    public class LocalBinder extends Binder {
        public AdbPortService getService() {
            return AdbPortService.this;
        }
    }

    /** Returns active service instance if running. */
    public static AdbPortService getInstance() {
        return sInstance;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        sInstance = this;

        // Auto-restart on any unhandled crash
        Thread.setDefaultUncaughtExceptionHandler((thread, throwable) -> {
            Log.e(TAG, "Fatal crash on thread: " + thread.getName(), throwable);
            forceStopAndRestart(getApplicationContext());
        });

        notificationManager = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        createSilentNotificationChannel();
        createHandoverChannel();

        Notification silentNotif = buildSilentNotification();
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIF_ID, silentNotif, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIF_ID, silentNotif, ServiceInfo.FOREGROUND_SERVICE_TYPE_MANIFEST);
        } else {
            startForeground(NOTIF_ID, silentNotif);
        }

        bleServer = new BleAdbServer(this);
        bleServer.setProbeListener(() -> {
            Log.i(TAG, "Mac probe received. Handling wake & endpoint verification...");
            handleMacProbe();
        });

        bleServer.startListeningForProbes();
        registerSettingsObserver();
        registerBluetoothReceiver();
        refreshEndpointAsync(false);

        // Start BLE Clipboard GATT Server and Monitor
        bleClipboardServer = new BleClipboardServer(this, clipboardHistory);
        bleClipboardServer.setClipReceivedListener(text -> {
            stagedMacHandoverClip = text;
            stagedMacClipNotified = false;
            lastMacClipReceivedAt = System.currentTimeMillis();
            clipboardHistory.push(text);
            if (clipboardMonitor != null) {
                clipboardMonitor.setClipboardText(text);
            }
            Log.i(TAG, "Staged Mac handover clip (" + text.length() + " chars)");
            // If it is a link shared live, post rich replacing link notification
            String trimmed = text != null ? text.trim() : "";
            if (trimmed.startsWith("http://") || trimmed.startsWith("https://")) {
                stagedMacClipNotified = true;
                handoverExecutor.execute(() -> postHandoverNotification("link", trimmed));
            }
        });
        bleClipboardServer.setConnectionStateListener(new BleClipboardServer.OnConnectionStateListener() {
            @Override
            public void onConnected(BluetoothDevice device) {
                isMacConnected = true;
                hasMacConnectedOnce = true;
                stagedMacHandoverClip = null;
                // Mac awake & connected: clear active phone handover banner if any
                notificationManager.cancel(HANDOVER_NOTIF_ID);
                Log.i(TAG, "Mac connected, cleared handover notification");
                if (notificationManager != null) {
                    notificationManager.notify(NOTIF_ID, buildSilentNotification());
                }
                AdbTileService.requestListeningState(AdbPortService.this);
            }

            @Override
            public void onDisconnected(BluetoothDevice device) {
                isMacConnected = false;
                lastMacDisconnectTime = System.currentTimeMillis();
                // Mac sleep / disconnected: post the staged clip as handover notification if fresh (< 15 min)!
                long clipAge = System.currentTimeMillis() - lastMacClipReceivedAt;
                if (stagedMacHandoverClip != null && !stagedMacClipNotified && clipAge < 15 * 60 * 1000) {
                    stagedMacClipNotified = true;
                    String text = stagedMacHandoverClip;
                    boolean isLink = text.startsWith("http://") || text.startsWith("https://");
                    handoverExecutor.execute(() -> postHandoverNotification(isLink ? "link" : "text", text));
                    Log.i(TAG, "Mac disconnected on sleep -> fired handover notification");
                }
                if (notificationManager != null) {
                    notificationManager.notify(NOTIF_ID, buildSilentNotification());
                }
                AdbTileService.requestListeningState(AdbPortService.this);
            }
        });
        bleClipboardServer.start();

        clipboardMonitor = new ClipboardMonitor(this, clipboardHistory);
        clipboardMonitor.setListener(item -> {
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyNewClip(item);
            }
        });
        clipboardMonitor.start();

        cleanupLegacyBondedDevices();
    }

    /**
     * Unpairs/unbonds legacy hardcoded "ADB_PROBE" pairings or stale Mac addresses
     * to prevent Bluetooth paired device clutter on the phone.
     */
    private void cleanupLegacyBondedDevices() {
        try {
            BluetoothAdapter adapter = BluetoothAdapter.getDefaultAdapter();
            if (adapter == null || !adapter.isEnabled()) return;
            Set<BluetoothDevice> bondedDevices = adapter.getBondedDevices();
            if (bondedDevices != null) {
                for (BluetoothDevice device : bondedDevices) {
                    String name = null;
                    String addr = device.getAddress();
                    try {
                        name = device.getName();
                    } catch (SecurityException ignored) {}

                    if ((name != null && name.contains("ADB_PROBE")) || "A0:9A:8E:57:36:DA".equalsIgnoreCase(addr)) {
                        Log.i(TAG, "Unbonding legacy probe device: " + name + " [" + addr + "]");
                        try {
                            java.lang.reflect.Method m = device.getClass().getMethod("removeBond");
                            Object res = m.invoke(device);
                            Log.i(TAG, "removeBond result for " + addr + ": " + res);
                        } catch (Throwable t) {
                            Log.w(TAG, "Failed reflection removeBond on " + addr, t);
                        }
                    }
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "Error cleaning up legacy bonded devices", t);
        }
    }

    private void createSilentNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            // Delete old channel to clear stale cached system settings
            notificationManager.deleteNotificationChannel("adb_silent_channel");

            NotificationChannel channel = new NotificationChannel(
                    CHANNEL_ID,
                    "Mac Link",
                    NotificationManager.IMPORTANCE_MIN
            );
            channel.setDescription("Background Mac link & clipboard bridge");
            channel.setShowBadge(false);
            channel.enableLights(false);
            channel.enableVibration(false);
            channel.setSound(null, null);
            channel.setLockscreenVisibility(Notification.VISIBILITY_SECRET);
            notificationManager.createNotificationChannel(channel);
        }
    }

    /**
     * Visible, quiet channel for the Mac handover notification. The old
     * `adb_silent_channel` stays MIN (its notifications are effectively hidden),
     * so handover gets its own renamed channel instead of being swallowed.
     */
    private void createHandoverChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            NotificationChannel channel = new NotificationChannel(
                    HANDOVER_CHANNEL_ID,
                    "Shared Links & Clipboard",
                    NotificationManager.IMPORTANCE_DEFAULT
            );
            channel.setDescription("Links and clipboard shared from Mac");
            channel.setShowBadge(true);
            channel.enableLights(false);
            channel.enableVibration(false);
            channel.setSound(null, null);
            notificationManager.createNotificationChannel(channel);
        }
    }

    /**
     * Posts the Mac -> phone handover notification. `kind` is `link` or `text`;
     * links become tappable and open in the browser.
     */
    public void postHandoverNotification(String kind, String body) {
        if (body == null || body.trim().isEmpty()) return;
        String text = body.trim();
        boolean isLink = "link".equalsIgnoreCase(kind)
                || text.startsWith("http://") || text.startsWith("https://");

        // Ensure text is immediately in phone clipboard and history
        clipboardHistory.push(text);
        if (clipboardMonitor != null) {
            clipboardMonitor.setClipboardText(text);
        }

        if (!hasNotificationPermission() && !notificationGrantAttempted) {
            notificationGrantAttempted = true;
            grantNotificationPermissionViaShizuku();
        }

        Notification.Builder builder;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder = new Notification.Builder(this, HANDOVER_CHANNEL_ID);
        } else {
            builder = new Notification.Builder(this);
        }

        String host = null;
        if (isLink) {
            try {
                Uri uri = Uri.parse(text);
                host = uri.getHost();
            } catch (Exception ignored) {}
        }
        String title = isLink
                ? ((host != null && !host.isEmpty()) ? host + " · From Mac" : "Link from Mac")
                : "From your Mac";

        builder.setSmallIcon(R.drawable.ic_adb)
                .setContentTitle(title)
                .setContentText(text.length() > 300 ? text.substring(0, 300) + "…" : text)
                .setStyle(new Notification.BigTextStyle().bigText(text))
                .setAutoCancel(true)
                .setShowWhen(true);

        int notifId = isLink ? LINK_NOTIF_ID : HANDOVER_NOTIF_ID;

        if (isLink) {
            Intent open = new Intent(Intent.ACTION_VIEW, Uri.parse(text));
            open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            PendingIntent pi = PendingIntent.getActivity(
                    this, 0, open,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            builder.setContentIntent(pi);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT_WATCH) {
                builder.addAction(new Notification.Action.Builder(
                        R.drawable.ic_adb, "Open Link", pi).build());
            }
        } else {
            Intent share = new Intent(Intent.ACTION_SEND);
            share.setType("text/plain");
            share.putExtra(Intent.EXTRA_TEXT, text);
            Intent chooser = Intent.createChooser(share, "From your Mac");
            chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            builder.setContentIntent(PendingIntent.getActivity(
                    this, 0, chooser,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE));
        }

        try {
            notificationManager.notify(notifId, builder.build());
            Log.i(TAG, "Notification posted (" + (isLink ? "link" : "text") + ", id=" + notifId + ")");
        } catch (SecurityException e) {
            Log.w(TAG, "Notification blocked by POST_NOTIFICATIONS", e);
        }
    }

    private boolean hasNotificationPermission() {
        return Build.VERSION.SDK_INT < 33
                || checkSelfPermission("android.permission.POST_NOTIFICATIONS") == PackageManager.PERMISSION_GRANTED;
    }

    /**
     * Shell has no POST_NOTIFICATIONS grant of its own; run `pm grant` through
     * Shizuku so handover notifications can surface on Android 13+. Uses a
     * throwaway thread because `waitFor` on a remote process can block forever,
     * and this must never stall the single handover thread.
     */
    private void grantNotificationPermissionViaShizuku() {
        new Thread(() -> {
            if (!Shizuku.pingBinder()) {
                Log.w(TAG, "Shizuku not running, cannot grant POST_NOTIFICATIONS");
                return;
            }
            try {
                IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
                if (service == null) return;
                IRemoteProcess process = service.newProcess(
                        new String[]{"sh", "-c", "pm grant " + getPackageName() + " android.permission.POST_NOTIFICATIONS"},
                        null, null
                );
                process.waitFor();
                Log.i(TAG, "Granted POST_NOTIFICATIONS via Shizuku");
            } catch (Throwable t) {
                Log.w(TAG, "Failed to grant POST_NOTIFICATIONS via Shizuku", t);
            }
        }, "post-notifications-grant").start();
    }

    private Notification buildSilentNotification() {
        Notification.Builder builder;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder = new Notification.Builder(this, CHANNEL_ID);
        } else {
            builder = new Notification.Builder(this);
        }

        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        boolean btEnabled = bt != null && bt.isEnabled();

        String title;
        String statusText;
        int priority = Notification.PRIORITY_MIN;

        if (!btEnabled) {
            title = "⚠️ Bluetooth Off";
            statusText = "Turn on Bluetooth to sync with Mac";
            priority = Notification.PRIORITY_LOW;
        } else if (isMacConnected) {
            title = "Mac Link · Connected";
            statusText = "Mac active · Live sync" + (currentPort > 0 ? " (:" + currentPort + ")" : "");
        } else if (isAdbWifiActive && currentPort > 0) {
            title = "Mac Link · Standby";
            statusText = "Waiting for Mac · Ready on :" + currentPort;
        } else {
            title = "Mac Link · Waiting";
            statusText = "Starting ADB Wireless…";
        }

        builder.setSmallIcon(R.drawable.ic_adb)
                .setContentTitle(title)
                .setContentText(statusText)
                .setOngoing(true)
                .setVisibility(Notification.VISIBILITY_SECRET)
                .setPriority(priority);

        // Action 1: If BT is OFF, provide one-tap shortcut to open Bluetooth settings
        if (!btEnabled) {
            Intent btIntent = new Intent(Settings.ACTION_BLUETOOTH_SETTINGS);
            btIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            PendingIntent btPi = PendingIntent.getActivity(
                    this, 103, btIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ? PendingIntent.FLAG_IMMUTABLE : 0)
            );
            builder.addAction(new Notification.Action.Builder(null, "Turn on BT", btPi).build());
        } else if (!isMacConnected && isAdbWifiActive && currentPort > 0) {
            // Action 1: If BT is ON but Mac is disconnected, provide "Wake Mac" burst beacon
            Intent burstIntent = new Intent(this, AdbPortService.class);
            burstIntent.setAction("BURST");
            PendingIntent burstPi = PendingIntent.getService(
                    this, 102, burstIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ? PendingIntent.FLAG_IMMUTABLE : 0)
            );
            builder.addAction(new Notification.Action.Builder(null, "Wake Mac", burstPi).build());
        }

        // Action 2: Always have Restart action
        Intent restartIntent = new Intent(this, AdbPortService.class);
        restartIntent.setAction(ACTION_FORCE_STOP_RESTART);
        PendingIntent restartPi = PendingIntent.getService(
                this, 101, restartIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ? PendingIntent.FLAG_IMMUTABLE : 0)
        );
        builder.addAction(new Notification.Action.Builder(null, "Restart", restartPi).build());

        return builder.build();
    }

    private void registerSettingsObserver() {
        Uri adbWifiUri = Settings.Global.getUriFor("adb_wifi_enabled");
        settingsObserver = new ContentObserver(handler) {
            @Override
            public void onChange(boolean selfChange, Uri uri) {
                super.onChange(selfChange, uri);
                Log.i(TAG, "adb_wifi_enabled changed! Triggering check...");
                refreshEndpointAsync(false);
            }
        };

        if (adbWifiUri != null) {
            getContentResolver().registerContentObserver(adbWifiUri, false, settingsObserver);
        }
    }

    private void handleMacProbe() {
        if (!isHandlingProbe.compareAndSet(false, true)) {
            // Drop redundant probe packets while already resolving endpoint
            return;
        }

        new Thread(() -> {
            try {
                int isAdbWifiOn = Settings.Global.getInt(getContentResolver(), "adb_wifi_enabled", 0);
                Log.i(TAG, "Mac probe check: adb_wifi_enabled=" + isAdbWifiOn + ", currentPort=" + currentPort);
                if (isAdbWifiOn == 0 || currentPort <= 0) {
                    Log.i(TAG, "WADB disabled or port inactive. Running: settings put global adb_wifi_enabled 1 via Shizuku");
                    enableAdbWifiViaShizuku();
                }

                // Wait/poll for active port
                String ip = getLocalWifiIp();
                int port = 0;
                for (int i = 0; i < 15; i++) {
                    port = queryAdbPortViaShizuku();
                    if (port > 0) break;
                    try {
                        Thread.sleep(300);
                    } catch (InterruptedException ignored) {}
                }

                final int finalPort = port;
                final String finalIp = ip;
                final boolean finalAdbWifiActive = (finalPort > 0);

                handler.post(() -> {
                    currentIp = finalIp;
                    currentPort = finalPort;
                    isAdbWifiActive = finalAdbWifiActive;

                    if (bleServer != null) {
                        bleServer.setEndpoint(currentIp, currentPort);
                        if (currentPort > 0) {
                            Log.i(TAG, "Broadcasting active WADB endpoint: " + currentIp + ":" + currentPort);
                            bleServer.burstAdvertise(5000);
                        } else {
                            Log.w(TAG, "ADB port still inactive after wake attempt");
                        }
                    }

                    if (stateListener != null) {
                        stateListener.onEndpointChanged(currentIp, currentPort);
                    }
                    if (notificationManager != null) {
                        notificationManager.notify(NOTIF_ID, buildSilentNotification());
                    }
                    if (notificationManager != null) {
                    notificationManager.notify(NOTIF_ID, buildSilentNotification());
                }
                AdbTileService.requestListeningState(AdbPortService.this);
                });
            } finally {
                // Cooldown: throttle probe bursts to at most once per 2 seconds
                handler.postDelayed(() -> isHandlingProbe.set(false), 2000);
            }
        }).start();
    }

    private void enableAdbWifiViaShizuku() {
        if (!Shizuku.pingBinder()) {
            Log.e(TAG, "Shizuku not running, cannot enable adb_wifi");
            return;
        }
        try {
            IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
            if (service == null) {
                Log.e(TAG, "IShizukuService binder is null");
                return;
            }
            IRemoteProcess process = service.newProcess(
                    new String[]{"sh", "-c", "settings put global adb_wifi_enabled 1"},
                    null, null
            );
            int exitCode = process.waitFor();
            Log.i(TAG, "Executed settings put global adb_wifi_enabled 1 (exit code: " + exitCode + ")");
        } catch (Throwable t) {
            Log.e(TAG, "Error enabling adb_wifi via Shizuku", t);
        }
    }

    public void enableAdbWifiAsync(Runnable onComplete) {
        new Thread(() -> {
            enableAdbWifiViaShizuku();
            refreshEndpointAsync(true);
            if (onComplete != null) {
                handler.post(onComplete);
            }
        }).start();
    }

    /**
     * Refreshes the local WiFi IP and checks wireless ADB port asynchronously.
     *
     * @param triggerBurst True to trigger an immediate 5-second BLE advertisement burst if port > 0
     */
    public void refreshEndpointAsync(boolean triggerBurst) {
        new Thread(() -> {
            int isAdbWifiOn = Settings.Global.getInt(getContentResolver(), "adb_wifi_enabled", 0);
            String ip = getLocalWifiIp();
            int port = 0;

            if (isAdbWifiOn == 1) {
                for (int i = 0; i < 10; i++) {
                    port = queryAdbPortViaShizuku();
                    if (port > 0) break;
                    try {
                        Thread.sleep(400);
                    } catch (InterruptedException ignored) {}
                }
            }

            final int finalPort = port;
            final String finalIp = ip;
            final boolean finalAdbWifiActive = (isAdbWifiOn == 1 && finalPort > 0);

            handler.post(() -> {
                currentIp = finalIp;
                currentPort = finalPort;
                isAdbWifiActive = finalAdbWifiActive;

                if (bleServer != null) {
                    bleServer.setEndpoint(currentIp, currentPort);
                    if (triggerBurst && currentPort > 0) {
                        bleServer.burstAdvertise(5000);
                    }
                }

                if (stateListener != null) {
                    stateListener.onEndpointChanged(currentIp, currentPort);
                }

                if (notificationManager != null) {
                    notificationManager.notify(NOTIF_ID, buildSilentNotification());
                }
                AdbTileService.requestListeningState(AdbPortService.this);
            });
        }).start();
    }

    /**
     * Broadcasts an immediate 5-second BLE response beacon with the current endpoint.
     */
    public void burstBeaconNow() {
        if (bleServer != null) {
            bleServer.setEndpoint(currentIp, currentPort);
            bleServer.burstAdvertise(5000);
        }
    }

    public void setStateListener(StateListener listener) {
        this.stateListener = listener;
        if (listener != null) {
            listener.onEndpointChanged(currentIp, currentPort);
        }
    }

    public int getCurrentPort() {
        return currentPort;
    }

    public String getCurrentIp() {
        return currentIp;
    }

    public boolean isAdbWifiActive() {
        return isAdbWifiActive;
    }

    public boolean isMacConnected() {
        return isMacConnected;
    }

    public boolean hasMacConnectedOnce() {
        return hasMacConnectedOnce;
    }

    public long getLastMacDisconnectTime() {
        return lastMacDisconnectTime;
    }

    public boolean isBeaconBursting() {
        return bleServer != null && bleServer.isAdvertising();
    }

    public boolean hasStagedHandoverClip() {
        return stagedMacHandoverClip != null;
    }

    public ClipboardHistory getClipboardHistory() {
        return clipboardHistory;
    }

    public ClipboardMonitor getClipboardMonitor() {
        return clipboardMonitor;
    }

    private String getLocalWifiIp() {
        try {
            Enumeration<NetworkInterface> en = NetworkInterface.getNetworkInterfaces();
            if (en != null) {
                while (en.hasMoreElements()) {
                    NetworkInterface intf = en.nextElement();
                    if (intf.getName().startsWith("wlan") || intf.getName().startsWith("swlan")) {
                        Enumeration<InetAddress> enumIpAddr = intf.getInetAddresses();
                        if (enumIpAddr != null) {
                            while (enumIpAddr.hasMoreElements()) {
                                InetAddress inetAddress = enumIpAddr.nextElement();
                                if (!inetAddress.isLoopbackAddress() && inetAddress instanceof Inet4Address) {
                                    return inetAddress.getHostAddress();
                                }
                            }
                        }
                    }
                }
            }
        } catch (Exception e) {
            Log.w(TAG, "Failed to get WiFi IP", e);
        }
        return "0.0.0.0";
    }

    private int queryAdbPortViaShizuku() {
        if (!Shizuku.pingBinder()) {
            return 0;
        }

        try {
            IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
            if (service == null) return 0;

            IRemoteProcess process = service.newProcess(
                    new String[]{"sh", "-c", "cat /proc/net/tcp6 | grep ' 0A ' | grep ' 2000 '"},
                    null, null
            );

            BufferedReader reader = new BufferedReader(new InputStreamReader(new FileInputStream(process.getInputStream().getFileDescriptor())));
            String line;
            while ((line = reader.readLine()) != null) {
                line = line.trim();
                String[] parts = line.split("\\s+");
                if (parts.length >= 2) {
                    String localAddr = parts[1];
                    String[] addrParts = localAddr.split(":");
                    if (addrParts.length == 2) {
                        int port = Integer.parseInt(addrParts[1], 16);
                        if (port != 51114 && port > 1024) {
                            reader.close();
                            return port;
                        }
                    }
                }
            }
            reader.close();
        } catch (Throwable t) {
            Log.e(TAG, "Error querying Shizuku", t);
        }
        return 0;
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && (ACTION_FORCE_STOP_RESTART.equals(intent.getAction()) || ACTION_RESTART.equals(intent.getAction()))) {
            Log.i(TAG, "Restart action received, force stopping and restarting...");
            forceStopAndRestart(this);
            return START_NOT_STICKY;
        } else if (intent != null && "BURST".equals(intent.getAction())) {
            refreshEndpointAsync(true);
        } else if (intent != null && "SET_CLIP".equals(intent.getAction())) {
            String text = intent.getStringExtra("text");
            ClipboardManager cm = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
            if (cm != null && text != null) {
                cm.setPrimaryClip(ClipData.newPlainText("text", text));
            }
        } else {
            refreshEndpointAsync(false);
        }
        return START_STICKY;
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
                        clipboardHistory.push(clipText);
                        if (bleClipboardServer != null) {
                            bleClipboardServer.notifyNewClip(clipText);
                        }
                    }
                }
            }
        };
        IntentFilter filter = new IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED);
        filter.addAction("in.sj010.adbble.PUSH_CLIP");
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(bluetoothReceiver, filter, Context.RECEIVER_EXPORTED);
        } else {
            registerReceiver(bluetoothReceiver, filter);
        }
    }

    private void handleBluetoothStateChange(int state) {
        switch (state) {
            case BluetoothAdapter.STATE_TURNING_OFF:
            case BluetoothAdapter.STATE_OFF:
                Log.i(TAG, "Bluetooth disabled: tearing down BLE & GATT servers");
                isMacConnected = false;
                handler.removeCallbacks(reinitBleRunnable);
                if (bleServer != null) {
                    bleServer.stopAll();
                }
                if (bleClipboardServer != null) {
                    bleClipboardServer.stop();
                }
                if (notificationManager != null) {
                    notificationManager.notify(NOTIF_ID, buildSilentNotification());
                }
                AdbTileService.requestListeningState(this);
                break;

            case BluetoothAdapter.STATE_ON:
                Log.i(TAG, "Bluetooth enabled: scheduling BLE & GATT re-init");
                handler.removeCallbacks(reinitBleRunnable);
                handler.postDelayed(reinitBleRunnable, 800);
                break;
        }
    }

    public void reinitBleStack() {
        handler.removeCallbacks(reinitBleRunnable);
        reinitBleRunnable.run();
    }

    public boolean isGattAlive() {
        return bleClipboardServer != null && bleClipboardServer.isAlive();
    }

    public static void forceStopAndRestart(Context context) {
        Log.i(TAG, "Executing force-stop and auto-restart...");
        final String pkg = context.getPackageName();
        final String serviceClass = AdbPortService.class.getName();

        if (Shizuku.pingBinder()) {
            try {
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
            } catch (Throwable t) {
                Log.w(TAG, "Shizuku restart launch failed", t);
            }
        }

        // Fallback without Shizuku: AlarmManager + killProcess
        try {
            Intent restartIntent = new Intent(context, AdbPortService.class);
            PendingIntent pi = PendingIntent.getService(
                    context, 999, restartIntent,
                    PendingIntent.FLAG_CANCEL_CURRENT | (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ? PendingIntent.FLAG_IMMUTABLE : 0)
            );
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

    @Override
    public void onDestroy() {
        sInstance = null;
        if (bluetoothReceiver != null) {
            try {
                unregisterReceiver(bluetoothReceiver);
            } catch (Exception ignored) {}
            bluetoothReceiver = null;
        }
        handler.removeCallbacks(reinitBleRunnable);
        if (settingsObserver != null) {
            getContentResolver().unregisterContentObserver(settingsObserver);
        }
        if (clipboardMonitor != null) {
            clipboardMonitor.stop();
        }
        if (bleClipboardServer != null) {
            bleClipboardServer.stop();
        }
        if (bleServer != null) {
            bleServer.stopAll();
        }
        handoverExecutor.shutdownNow();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return new LocalBinder();
    }
}
