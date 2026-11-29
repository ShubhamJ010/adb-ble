package in.sj010.adbble.service;

import in.sj010.adbble.R;
import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.clipboard.ClipboardMonitor;
import in.sj010.adbble.notify.AdbPortNotifications;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.AssetStore;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.HttpAuth;
import in.sj010.adbble.transfer.L2capAssetServer;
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
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.provider.Settings;
import android.util.Log;

import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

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
    private static final String CHANNEL_ID = "adb_link_channel_v3";
    private static final String HANDOVER_CHANNEL_ID = "handover_channel";
    private static final int NOTIF_ID = 1001;
    /** Separate id so switching to the hidden channel posts a new FGS card. */
    private static final int NOTIF_ID_HIDDEN = 1002;
    /** CB06 opcode: Mac sends its computer name once per GATT connection. */
    private static final byte NOTIF_OP_MAC_NAME = 0x17;
    /** CB04 opcode: Mac proves it knows the pair token written over ADB at setup. */
    private static final byte ADB_OP_PAIR = 0x07;
    private static final String KEY_PAIR_TOKEN = "pair_token_v1";
    private static final String KEY_HIDE_LINK_NOTIFICATION = "hide_link_notification_v1";
    private static final String EXTRA_PAIR_TOKEN = "pair_token";
    private static final String EXTRA_HIDE_NOTIFICATION = "hide_notification";
    private static final String PAIR_TOKEN_PATTERN = "[0-9a-f]{16}";
    private static final String CHANNEL_HIDDEN_ID = "adb_link_channel_hidden";

    public static final String ACTION_FORCE_STOP_RESTART = "in.sj010.adbble.FORCE_STOP_RESTART";
    public static final String ACTION_RESTART = "in.sj010.adbble.RESTART";
    public static final String ACTION_REQUEST_SHIZUKU_PERM = "in.sj010.adbble.REQUEST_SHIZUKU_PERM";
    private static final int SHIZUKU_PERM_REQUEST_CODE = 1001;

    private static AdbPortService sInstance;

    private NotificationManager notificationManager;
    /** Id of the live ongoing card. Setup can move it to the hidden channel. */
    private int currentNotifId = NOTIF_ID;
    private AdbWifi adbWifi;
    private AdbPortNotifications adbPortNotifications;
    private HandoverNotifications handoverNotifications;
    private final Handler handler = new Handler(Looper.getMainLooper());
    /** Handover work runs off the BLE binder thread: a Shizuku grant can block. */
    private final ExecutorService handoverExecutor = newIdleTimeoutExecutor(1);
    /** Bounded pool for blocking Shizuku/socket work (never one thread per event). */
    private final ExecutorService ioExecutor = newIdleTimeoutExecutor(3);

    private static ExecutorService newIdleTimeoutExecutor(int threads) {
        ThreadPoolExecutor exec = new ThreadPoolExecutor(
                threads, threads, 60L, TimeUnit.SECONDS, new LinkedBlockingQueue<>());
        exec.allowCoreThreadTimeOut(true);
        return exec;
    }
    /** Shared by the HTTP + L2CAP asset transports; created in onCreate. */
    private AssetStore assetStore;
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
            syncL2capServerState();
            if (bleServer != null && !isMacConnected) {
                bleServer.startPassiveBeacon();
            }
            if (isMacConnected) {
                refreshEndpointAsync(false);
            }
        }
    };

    private final ClipboardHistory clipboardHistory = new ClipboardHistory();
    private ClipboardMonitor clipboardMonitor;
    private BleClipboardServer bleClipboardServer;
    private ClipImageServer clipImageServer;
    private UsageTracker usageTracker;
    private L2capAssetServer l2capAssetServer;
    private DeviceTelemetryMonitor telemetryMonitor;
    private ConnectivityManager connectivityManager;
    private ConnectivityManager.NetworkCallback wifiCallback;
    private final Shizuku.OnBinderReceivedListener shizukuBinderListener = () -> {
        if (!this.isMacConnected) return;
        Log.i(TAG, "Shizuku binder received -> refreshing ADB state");
        refreshEndpointAsync(false);
    };
    private final Shizuku.OnBinderDeadListener shizukuDeadListener = () -> {
        if (!this.isMacConnected) return;
        Log.i(TAG, "Shizuku binder dead -> refreshing ADB state");
        refreshEndpointAsync(false);
    };
    private final Shizuku.OnRequestPermissionResultListener shizukuPermListener = (requestCode, grantResult) -> {
        if (requestCode != SHIZUKU_PERM_REQUEST_CODE) return;
        Log.i(TAG, "Shizuku permission result: grant=" + grantResult);
        if (grantResult == PackageManager.PERMISSION_GRANTED) {
            if (adbPortNotifications != null) {
                adbPortNotifications.clearPrompt();
            }
            refreshEndpointAsync(false, true);
        } else if (adbPortNotifications != null) {
            adbPortNotifications.onStatusPrompt(AdbWifi.STATUS_SHIZUKU_NO_PERM);
        }
    };
    private volatile boolean notifForwardingRequested = false;
    private volatile String stagedMacHandoverClip = null;
    private volatile boolean stagedMacClipNotified = false;
    private volatile long lastMacClipReceivedAt = 0;
    private volatile boolean isMacConnected = false;
    /** True once this connection's Mac proved the stored pair token. */
    private volatile boolean macPaired = false;
    private volatile boolean isMacAdbConnected = false;
    /** Computer name the Mac advertises in its BLE probe; null until first seen. */
    private volatile String macDeviceName = null;

    private volatile int currentPort = 0;
    private volatile String currentIp = "0.0.0.0";
    private volatile boolean isAdbWifiActive = false;
    /** Collapses overlapping refresh triggers (boot, Wi-Fi callback, Shizuku binder) into one run. */
    private final java.util.concurrent.atomic.AtomicBoolean refreshInFlight = new java.util.concurrent.atomic.AtomicBoolean(false);
    private final java.util.concurrent.atomic.AtomicBoolean refreshQueued = new java.util.concurrent.atomic.AtomicBoolean(false);
    private final java.util.concurrent.atomic.AtomicBoolean refreshQueuedBurst = new java.util.concurrent.atomic.AtomicBoolean(false);
    private static final String SERVICE_PREFS = "adbble_prefs";
    private static final String KEY_LEGACY_BOND_CLEANUP = "legacy_bond_cleanup_v1";
    private static final String KEY_LEGACY_CHANNEL_CLEANUP = "legacy_channel_cleanup_v1";
    private static final String KEY_LEGACY_LINK_CHANNEL_CLEANUP = "legacy_link_channel_cleanup_v1";
    private static final String KEY_CLIP_HISTORY_LIMIT = "clip_history_limit";

    private volatile byte lastPublishedStatus = -1;
    private volatile String lastPublishedIp = null;
    private volatile int lastPublishedPort = -1;
    private volatile String lastTileStateKey = null;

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
        assetStore = new AssetStore(this);

        // Auto-restart on any unhandled crash
        Thread.setDefaultUncaughtExceptionHandler((thread, throwable) -> {
            Log.e(TAG, "Fatal crash on thread: " + thread.getName(), throwable);
            forceStopAndRestart(getApplicationContext());
        });

        notificationManager = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        adbWifi = new AdbWifi(this);
        adbPortNotifications = new AdbPortNotifications(this, notificationManager);
        handoverNotifications = new HandoverNotifications(this, notificationManager, HANDOVER_CHANNEL_ID, ioExecutor);
        createSilentNotificationChannel();
        createHandoverChannel();
        currentNotifId = getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE)
                .getBoolean(KEY_HIDE_LINK_NOTIFICATION, false) ? NOTIF_ID_HIDDEN : NOTIF_ID;

        Notification silentNotif = buildSilentNotification();
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(currentNotifId, silentNotif, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(currentNotifId, silentNotif, ServiceInfo.FOREGROUND_SERVICE_TYPE_MANIFEST);
        } else {
            startForeground(currentNotifId, silentNotif);
        }
        AdbTileService.requestListeningState(this);

        bleServer = new BleAdbServer(this);
        bleServer.startPassiveBeacon();
        registerSettingsObserver();
        registerBluetoothReceiver();
        registerWifiMonitor();
        registerShizukuListeners();

        // Start BLE Clipboard GATT Server and Monitor
        clipboardHistory.setMaxItems(getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE)
                .getInt(KEY_CLIP_HISTORY_LIMIT, ClipboardHistory.DEFAULT_MAX_ITEMS));
        bleClipboardServer = new BleClipboardServer(this, clipboardHistory);
        bleClipboardServer.setClipReceivedListener(text -> {
            if (text == null || text.trim().isEmpty()) return;
            stagedMacHandoverClip = text;
            stagedMacClipNotified = false;
            lastMacClipReceivedAt = System.currentTimeMillis();
            clipboardHistory.push(text);
            if (clipboardMonitor != null) {
                clipboardMonitor.setClipboardText(text);
            }
            Log.i(TAG, "Staged Mac handover clip (" + text.length() + " chars)");
            // A link shared while the Mac is live gets its rich notification right away.
            String trimmed = text.trim();
            if (HandoverNotifications.isLink(trimmed)) {
                stagedMacClipNotified = true;
                handoverExecutor.execute(() -> postHandoverNotification(trimmed));
            }
        });
        bleClipboardServer.setConnectionStateListener(new BleClipboardServer.OnConnectionStateListener() {
            @Override
            public void onConnected(BluetoothDevice device) {
                isMacConnected = true;
                macPaired = false;
                String deviceName = null;
                try {
                    deviceName = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                            ? device.getAlias() : device.getName();
                } catch (SecurityException ignored) {}
                if (deviceName != null && !deviceName.trim().isEmpty()) {
                    setMacDeviceName(deviceName);
                }
                stagedMacHandoverClip = null;
                if (bleServer != null) {
                    // GATT link is active: stop 0xADB0 beacon advertising to save BLE radio power.
                    bleServer.stopAdvertising();
                }
                if (telemetryMonitor != null) {
                    telemetryMonitor.start();
                }
                if (clipboardMonitor != null) {
                    clipboardMonitor.setMacConnected(true);
                }
                syncImageServerState();
                refreshEndpointAsync(false, true);
                // Mac awake & connected: clear any pending handover banners.
                if (handoverNotifications != null) {
                    handoverNotifications.cancel();
                }
                Log.i(TAG, "Mac connected, cleared handover notification");
                refreshSilentNotification();
                requestTileUpdateIfChanged();
            }

            @Override
            public void onDisconnected(BluetoothDevice device) {
                isMacConnected = false;
                macPaired = false;
                isMacAdbConnected = false;
                notifForwardingRequested = false;
                if (telemetryMonitor != null) {
                    telemetryMonitor.stop();
                }
                if (clipboardMonitor != null) {
                    clipboardMonitor.setMacConnected(false);
                }
                if (l2capAssetServer != null) {
                    l2capAssetServer.stop();
                }
                syncImageServerState();
                if (bleServer != null) {
                    BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
                    if (bt != null && bt.isEnabled()) {
                        bleServer.startPassiveBeacon();
                    }
                }
                // Mac sleep / disconnected: hand the staged clip over if it is fresh (< 15 min).
                String staged = stagedMacHandoverClip;
                long clipAge = System.currentTimeMillis() - lastMacClipReceivedAt;
                if (staged != null && !stagedMacClipNotified && clipAge < 15 * 60 * 1000) {
                    stagedMacClipNotified = true;
                    handoverExecutor.execute(() -> postHandoverNotification(staged));
                    Log.i(TAG, "Mac disconnected on sleep -> fired handover notification");
                }
                refreshSilentNotification();
                requestTileUpdateIfChanged();
            }
        });
        bleClipboardServer.setAdbCommandListener(this::handleAdbCommandFromMac);
        bleClipboardServer.setImageSubscriptionListener(this::sendImageServerReady);
        bleClipboardServer.setImagePushRequestedListener(this::sendImageServerReady);
        bleClipboardServer.setScreenshotSyncToggleListener(enabled -> {
            if (clipboardMonitor != null) {
                clipboardMonitor.setAutoSyncScreenshots(enabled);
                syncImageServerState();
            }
        });
        bleClipboardServer.setClipboardImageSyncToggleListener(enabled -> {
            if (clipboardMonitor != null) {
                clipboardMonitor.setSyncClipboardImages(enabled);
                syncImageServerState();
            }
        });
        usageTracker = new UsageTracker(this);
        clipImageServer = new ClipImageServer(this, assetStore);
        l2capAssetServer = new L2capAssetServer(this, assetStore, clipImageServer, clipboardHistory);
        bleClipboardServer.setL2capReadySupplier(() -> l2capAssetServer != null && l2capAssetServer.getPsm() > 0);
        telemetryMonitor = new DeviceTelemetryMonitor(this);
        telemetryMonitor.setListener(payload -> {
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyTelemetry(payload);
            }
        });

        bleClipboardServer.setTelemetryProvider(() -> telemetryMonitor.toCborBytes());
        bleClipboardServer.setNotifConfigProvider(this::buildNotifConfigCbor);
        bleClipboardServer.setNotifSubscriptionListener(hasSubs -> {
            notifForwardingRequested = hasSubs;
            NotificationForwarder nf = NotificationForwarder.getInstance();
            if (nf != null) {
                nf.setForwardingEnabled(hasSubs && isMacConnected);
            }
            syncImageServerState();
            if (hasSubs && isMacConnected) {
                usageTracker.refreshIfStale();
            }
        });
        bleClipboardServer.setNotifCommandListener((device, opcode, body) -> handleNotifCommand(opcode, body));
        bleClipboardServer.start();

        clipImageServer.setOnImageReceivedListener((imageFile, mimeType, sha256) -> {
            if (clipboardMonitor != null) {
                clipboardMonitor.setLastPushedFromMacSha256(sha256);
                clipboardMonitor.setClipboardImage(imageFile, mimeType);
            }
            postImageNotification(imageFile, mimeType);
        });

        clipboardMonitor = new ClipboardMonitor(this, clipboardHistory);
        clipboardMonitor.setListener(item -> {
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyNewClip(item);
            }
        });
        clipboardMonitor.setImageListener((imageFile, sizeBytes, mimeType, sha256) -> {
            if (isMacConnected && clipImageServer != null && bleClipboardServer != null) {
                int port = clipImageServer.isRunning() ? clipImageServer.getPort() : clipImageServer.start();
                int psm = l2capAssetServer != null
                        ? (l2capAssetServer.getPsm() > 0 ? l2capAssetServer.getPsm() : l2capAssetServer.start())
                        : 0;
                clipImageServer.setLatestImageFile(imageFile, mimeType, sha256);
                byte[] shaBytes = ClipImageServer.hexToBytes(sha256);
                bleClipboardServer.notifyImageAvailable(port, (int) sizeBytes, shaBytes, psm);
            }
        });
        clipboardMonitor.setMacConnected(isMacConnected);
        clipboardMonitor.start();
        syncImageServerState();

        cleanupLegacyBondedDevices();
    }

    /**
     * Unpairs/unbonds legacy hardcoded "ADB_PROBE" pairings or stale Mac addresses
     * to prevent Bluetooth paired device clutter on the phone.
     */
    private void cleanupLegacyBondedDevices() {
        android.content.SharedPreferences prefs = getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE);
        if (prefs.getBoolean(KEY_LEGACY_BOND_CLEANUP, false)) return;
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
            prefs.edit().putBoolean(KEY_LEGACY_BOND_CLEANUP, true).apply();
        } catch (Throwable t) {
            Log.w(TAG, "Error cleaning up legacy bonded devices", t);
        }
    }

    private void createSilentNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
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

            // Setup can move the ongoing card to a MIN channel, which drops the
            // status bar icon and the shade entry. Importance cannot be lowered
            // on an existing channel, so hidden mode owns its own channel.
            NotificationChannel hidden = new NotificationChannel(
                    CHANNEL_HIDDEN_ID,
                    "Mac connection (hidden)",
                    NotificationManager.IMPORTANCE_MIN
            );
            hidden.setDescription("Keeps the bridge alive without a visible notification");
            hidden.setShowBadge(false);
            hidden.enableLights(false);
            hidden.enableVibration(false);
            hidden.setSound(null, null);
            hidden.setLockscreenVisibility(Notification.VISIBILITY_SECRET);
            notificationManager.createNotificationChannel(hidden);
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
    }

    public void postHandoverNotification(String body) {
        if (handoverNotifications != null) {
            handoverNotifications.postText(body, macDeviceName);
        }
    }

    public void postImageNotification(java.io.File imageFile, String mimeType) {
        if (handoverNotifications != null) {
            handoverNotifications.postImage(imageFile, mimeType, macDeviceName);
        }
    }

    /**
     * Ongoing link card: one line of status, no port, no wake action.
     * UI surfaces deliberately do not drive the BLE backend.
     */
    private Notification buildSilentNotification() {
        boolean hideLinkNotification = getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE)
                .getBoolean(KEY_HIDE_LINK_NOTIFICATION, false);
        Notification.Builder builder;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            builder = new Notification.Builder(this, hideLinkNotification ? CHANNEL_HIDDEN_ID : CHANNEL_ID);
        } else {
            builder = new Notification.Builder(this);
        }

        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        boolean btEnabled = bt != null && bt.isEnabled();

        String macName = macDeviceName != null ? macDeviceName : "Mac";
        String title = macName;
        String statusText;
        int priority = Notification.PRIORITY_MIN;

        boolean adbConnected = btEnabled && isAdbConnected();
        int smallIcon = adbConnected ? R.drawable.ic_adb : R.drawable.ic_ble_only;

        if (!btEnabled) {
            statusText = "Bluetooth off";
            priority = Notification.PRIORITY_LOW;
        } else if (adbConnected) {
            statusText = "Connected · ADB";
        } else if (isMacConnected) {
            statusText = "Connected";
        } else {
            statusText = "Not connected";
        }

        Intent infoIntent = new Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.parse("package:" + getPackageName()));
        infoIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent infoPi = PendingIntent.getActivity(
                this, 104, infoIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ? PendingIntent.FLAG_IMMUTABLE : 0));

        builder.setSmallIcon(smallIcon)
                .setContentTitle(title)
                .setContentText(statusText)
                .setContentIntent(infoPi)
                .setOngoing(true)
                .setVisibility(Notification.VISIBILITY_SECRET)
                .setPriority(priority);

        // Only recovery action left: Bluetooth is off, so offer the system toggle.
        if (!btEnabled) {
            Intent btIntent = new Intent(Settings.ACTION_BLUETOOTH_SETTINGS);
            btIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            PendingIntent btPi = PendingIntent.getActivity(
                    this, 103, btIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT | (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M ? PendingIntent.FLAG_IMMUTABLE : 0)
            );
            builder.addAction(new Notification.Action.Builder(null, "Bluetooth", btPi).build());
        }

        return builder.build();
    }

    private void registerSettingsObserver() {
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

    private void registerWifiMonitor() {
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

    private void registerShizukuListeners() {
        try {
            Shizuku.addBinderReceivedListenerSticky(shizukuBinderListener);
            Shizuku.addBinderDeadListener(shizukuDeadListener);
            Shizuku.addRequestPermissionResultListener(shizukuPermListener);
        } catch (Throwable t) {
            Log.w(TAG, "Failed registering Shizuku binder listeners", t);
        }
    }

    /**
     * Triggered when the Mac writes an ADB command to GATT CB04:
     * 0x01 = enable/connect, 0x02 = refresh capability/port, 0x03 = disable,
     * 0x04 = Mac ADB connected feedback, 0x05 = Mac ADB disconnected feedback,
     * 0x06 = keepalive, 0x07 = pair token proof.
     */
    public void handleAdbCommandFromMac(byte[] payload) {
        if (payload == null || payload.length == 0) return;
        byte opcode = payload[0];
        if (opcode == 0x06) {
            // Keepalive ping: the GATT server already acked it. No work, no thread hop.
            Log.d(TAG, "BLE keepalive ping from Mac");
            return;
        }
        if (opcode == ADB_OP_PAIR) {
            verifyPairToken(payload);
            return;
        }
        if (!isMacAuthorized()) {
            Log.w(TAG, "Ignoring CB04 0x" + String.format("%02x", opcode)
                    + ": this phone is paired to another Mac");
            return;
        }
        if (opcode == 0x04 || opcode == 0x05) {
            boolean connected = opcode == 0x04;
            handler.post(() -> {
                if (isMacAdbConnected != connected) {
                    isMacAdbConnected = connected;
                    refreshSilentNotification();
                }
                requestTileUpdateIfChanged();
            });
            return;
        }
        ioExecutor.execute(() -> {
            if (opcode == 0x02) {
                AdbWifi.Snapshot snap = adbWifi.resolveSnapshot(true);
                publishSnapshot(snap, false, true);
                return;
            }
            if (opcode == 0x03) {
                adbWifi.disableAdbWifiViaShizuku();
                AdbWifi.Snapshot snap = adbWifi.resolveSnapshot(false);
                publishSnapshot(snap, false, false);
                return;
            }
            if (opcode != 0x01) {
                return;
            }

            AdbWifi.Snapshot initial = adbWifi.resolveSnapshot(false);
            if (initial.status != AdbWifi.STATUS_READY && initial.status != AdbWifi.STATUS_ACTIVE) {
                Log.w(TAG, "ADB requested, unavailable (status=" + initial.status + ")");
                publishSnapshot(initial, false, true);
                return;
            }

            Log.i(TAG, "ADB requested by Mac. Enabling adb_wifi via Shizuku...");
            adbWifi.enableAdbWifiViaShizuku();
            String freshIp = adbWifi.getLocalWifiIp();
            int port = adbWifi.awaitAdbPort(6, 350);
            byte status = port > 0 ? AdbWifi.STATUS_ACTIVE : AdbWifi.STATUS_ERROR;
            // TODO(cleanup): Pass triggerBurst=false; Mac is already GATT-connected when sending 0x01.
            publishSnapshot(new AdbWifi.Snapshot(status, freshIp, port), true, true);
        });
    }

    /**
     * Only the Mac that installed this build knows the pair token. Phones set up
     * manually have no token and keep the old open behaviour.
     */
    private boolean isMacAuthorized() {
        String token = getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE)
                .getString(KEY_PAIR_TOKEN, null);
        return token == null || macPaired;
    }

    private void verifyPairToken(byte[] payload) {
        String stored = getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE)
                .getString(KEY_PAIR_TOKEN, null);
        if (stored == null) {
            Log.w(TAG, "Pair attempt ignored: no token stored on this phone");
            return;
        }
        byte[] expected = hexToBytes(stored);
        byte[] received = new byte[payload.length - 1];
        System.arraycopy(payload, 1, received, 0, received.length);
        macPaired = expected != null && java.security.MessageDigest.isEqual(expected, received);
        Log.i(TAG, macPaired ? "Mac paired" : "Pair token rejected");
    }

    private static byte[] hexToBytes(String hex) {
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

    private void requestShizukuPermissionFlow() {
        ioExecutor.execute(() -> {
            if (!Shizuku.pingBinder()) {
                byte status = adbWifi.isShizukuInstalled()
                        ? AdbWifi.STATUS_SHIZUKU_STOPPED
                        : AdbWifi.STATUS_NO_SHIZUKU_APP;
                if (adbPortNotifications != null) {
                    handler.post(() -> adbPortNotifications.onStatusPrompt(status));
                }
                return;
            }
            try {
                if (Shizuku.checkSelfPermission() == PackageManager.PERMISSION_GRANTED) {
                    refreshEndpointAsync(false, true);
                    return;
                }
                if (adbPortNotifications != null) {
                    handler.post(() -> adbPortNotifications.dismiss());
                }
                Shizuku.requestPermission(SHIZUKU_PERM_REQUEST_CODE);
            } catch (Throwable t) {
                Log.w(TAG, "Shizuku.requestPermission failed", t);
            }
        });
    }

    /**
     * @deprecated TODO(cleanup): Remove soon; unused (0 callers).
     */
    @Deprecated
    public void enableAdbWifiAsync(Runnable onComplete) {
        ioExecutor.execute(() -> {
            adbWifi.enableAdbWifiViaShizuku();
            AdbWifi.Snapshot snap = adbWifi.resolveSnapshot(true);
            if (snap.status == AdbWifi.STATUS_READY) {
                int port = adbWifi.awaitAdbPort(6, 350);
                if (port > 0) {
                    snap = new AdbWifi.Snapshot(AdbWifi.STATUS_ACTIVE, snap.ip, port);
                }
            }
            publishSnapshot(snap, true);
            if (onComplete != null) {
                handler.post(onComplete);
            }
        });
    }

    public void refreshEndpointAsync(boolean triggerBurst) {
        refreshEndpointAsync(triggerBurst, false);
    }

    /**
     * Single-flight refresh of ADB capability, Wi-Fi IP, and port without
     * blocking on multi-second polling loops. Skips background probing while
     * the Mac is disconnected unless forced (e.g. burst or tile tap).
     */
    public void refreshEndpointAsync(boolean triggerBurst, boolean force) {
        if (!force && !triggerBurst && !isMacConnected) {
            return;
        }
        if (triggerBurst) {
            refreshQueuedBurst.set(true);
        }
        if (!refreshInFlight.compareAndSet(false, true)) {
            refreshQueued.set(true);
            return;
        }
        ioExecutor.execute(() -> {
            try {
                do {
                    refreshQueued.set(false);
                    boolean burst = refreshQueuedBurst.getAndSet(false) || triggerBurst;
                    AdbWifi.Snapshot snap = adbWifi.resolveSnapshot(true);
                    publishSnapshot(snap, burst);
                } while (refreshQueued.get());
            } finally {
                refreshInFlight.set(false);
                if (refreshQueued.getAndSet(false)) {
                    refreshEndpointAsync(refreshQueuedBurst.getAndSet(false), true);
                }
            }
        });
    }

    /**
     * Publishes ADB status + endpoint to CB04, BLE beacon, service state,
     * tile and notifications only when state changed or burst was requested.
     */
    private void publishSnapshot(AdbWifi.Snapshot snap, boolean triggerBurst) {
        publishSnapshot(snap, triggerBurst, false);
    }

    private void publishSnapshot(AdbWifi.Snapshot snap, boolean triggerBurst, boolean showStatusPrompt) {

        boolean endpointChanged = snap.status != lastPublishedStatus
                || snap.port != lastPublishedPort
                || !java.util.Objects.equals(snap.ip, lastPublishedIp);
        lastPublishedStatus = snap.status;
        lastPublishedPort = snap.port;
        lastPublishedIp = snap.ip;

        if ((endpointChanged || showStatusPrompt) && bleClipboardServer != null) {
            bleClipboardServer.notifyAdbResult(snap.status, snap.port, snap.ip);
        }

        handler.post(() -> {
            boolean wasAdbConnected = isMacAdbConnected;
            currentIp = snap.ip;
            currentPort = snap.port;
            isAdbWifiActive = snap.isActive();
            if (!isAdbWifiActive) {
                isMacAdbConnected = false;
            }

            if (bleServer != null) {
                bleServer.setEndpoint(currentIp, currentPort);
                if (triggerBurst) {
                    bleServer.burstAdvertise(5000);
                }
            }
            if (endpointChanged && stateListener != null) {
                stateListener.onEndpointChanged(currentIp, currentPort);
            }
            // Port display was removed from the UI: only the rare Shizuku prompt remains.
            if (adbPortNotifications != null) {
                if (showStatusPrompt) {
                    adbPortNotifications.onStatusPrompt(snap.status);
                } else if (snap.status == AdbWifi.STATUS_READY || snap.status == AdbWifi.STATUS_ACTIVE) {
                    adbPortNotifications.clearPrompt();
                }
            }
            if (wasAdbConnected != isMacAdbConnected) {
                refreshSilentNotification();
            }
            requestTileUpdateIfChanged();
        });
    }

    private void requestTileUpdateIfChanged() {
        String name = macDeviceName != null ? macDeviceName : "";
        String key = isMacConnected + "|" + isAdbConnected() + "|" + name;
        if (!key.equals(lastTileStateKey)) {
            lastTileStateKey = key;
            AdbTileService.requestListeningState(this);
        }
    }

    /** Reposts the ongoing status notification; the one place that refreshes it. */
    private void refreshSilentNotification() {
        if (notificationManager != null) {
            notificationManager.notify(currentNotifId, buildSilentNotification());
        }
    }

    public void setStateListener(StateListener listener) {
        this.stateListener = listener;
        if (listener != null) {
            listener.onEndpointChanged(currentIp, currentPort);
        }
    }

    public boolean isMacConnected() {
        return isMacConnected;
    }

    /** Mac computer name, learned from the GATT name handshake or cached device alias. */
    public String getMacDeviceName() {
        return macDeviceName;
    }

    private void setMacDeviceName(String name) {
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

    /** True when wireless ADB is active with a valid port and Mac is connected to it. */
    public boolean isAdbConnected() {
        return isMacAdbConnected && isAdbWifiActive && currentPort > 0;
    }

    public ClipboardHistory getClipboardHistory() {
        return clipboardHistory;
    }

    public ClipboardMonitor getClipboardMonitor() {
        return clipboardMonitor;
    }

    public UsageTracker getUsageTracker() {
        return usageTracker;
    }

    public void onDeviceNotificationsChanged() {
        if (isMacConnected && telemetryMonitor != null) {
            telemetryMonitor.notifyNotificationsChanged();
        }
    }

    public void sendNotifFrameToMac(byte[] frame) {
        if (bleClipboardServer != null) {
            bleClipboardServer.sendNotifFrame(frame);
        }
    }

    public void onNotifListenerStateChanged(boolean connected) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(isMacConnected && notifForwardingRequested && connected);
        }
        broadcastNotifConfigIfSubscribed();
    }

    public void broadcastNotifConfigIfSubscribed() {
        if (bleClipboardServer != null && bleClipboardServer.hasNotifSubscribers()) {
            broadcastNotifConfig();
        }
    }

    /** Pushes the current top-app/permission config to every subscribed Mac. */
    public void broadcastNotifConfig() {
        if (bleClipboardServer != null) {
            bleClipboardServer.sendNotifFrame(CborCodec.encodeFrame((byte) 0x20, buildNotifConfigMap()));
        }
    }

    private java.util.Map<String, Object> buildNotifConfigMap() {
        java.util.Map<String, Object> root = new java.util.LinkedHashMap<>();
        java.util.List<java.util.Map<String, Object>> appMaps = new java.util.ArrayList<>();
        if (usageTracker != null) {
            usageTracker.refreshIfStale();
            for (UsageTracker.AppEntry e : usageTracker.getTopApps()) {
                appMaps.add(e.toCborMap());
            }
            root.put("usagePerm", usageTracker.hasUsagePermission());
            root.put("notifPerm", usageTracker.isNotificationAccessEnabled());
        } else {
            root.put("usagePerm", false);
            root.put("notifPerm", false);
        }
        root.put("apps", appMaps);
        int httpPort = (clipImageServer != null && clipImageServer.isRunning()) ? clipImageServer.getPort() : 0;
        if (httpPort != 0 && clipImageServer != null && !clipImageServer.isBoundToCurrentWifi()) {
            // The phone changed Wi-Fi address: rebind so the Mac's new endpoint works.
            clipImageServer.stop();
            httpPort = clipImageServer.start();
        }
        if (httpPort == 0 && clipImageServer != null && isMacConnected && notifForwardingRequested) {
            httpPort = clipImageServer.start();
        }
        root.put("httpPort", httpPort);
        root.put("httpToken", HttpAuth.token(this));
        int psm = l2capAssetServer != null ? l2capAssetServer.getPsm() : 0;
        root.put("psm", psm);
        NotificationForwarder nf = NotificationForwarder.getInstance();
        root.put("dnd", nf != null ? nf.getCurrentDndFilter() : 1);
        root.put("maxApps", usageTracker != null ? usageTracker.getMaxTopApps() : UsageTracker.DEFAULT_MAX_TOP_APPS);
        return root;
    }

    private byte[] buildNotifConfigCbor() {
        return CborCodec.encode(buildNotifConfigMap());
    }

    private void handleNotifCommand(byte opcode, byte[] cborBody) {
        java.util.Map<String, Object> map = cborBody != null && cborBody.length > 0 ? CborCodec.decodeMap(cborBody) : null;
        if (opcode == 0x03) { // Refresh top-5 apps & broadcast updated config
            if (usageTracker != null) {
                usageTracker.refreshNow();
            }
            broadcastNotifConfig();
            return;
        } else if (opcode == 0x04 && map != null) { // Toggle app on/off
            Object hObj = map.get("h");
            Object onObj = map.get("on");
            if (hObj instanceof Number && onObj instanceof Boolean && usageTracker != null) {
                usageTracker.setAppEnabled(((Number) hObj).intValue(), (Boolean) onObj);
                broadcastNotifConfig();
            }
            return;
        } else if (opcode == 0x05 && map != null) { // Pin/unpin app
            Object hObj = map.get("h");
            Object pinObj = map.get("pin");
            if (hObj instanceof Number && pinObj instanceof Boolean && usageTracker != null) {
                usageTracker.setAppPinned(((Number) hObj).intValue(), (Boolean) pinObj);
                broadcastNotifConfig();
            }
            return;
        } else if (opcode == 0x06 && map != null) { // Update config flags
            applyForwarderConfig(map);
            return;
        } else if (opcode == 0x14) { // Grant permissions via Shizuku or open settings
            grantNotifAndUsagePermissions();
            return;
        } else if (opcode == 0x15) { // Clear active notifications via NotificationListenerService
            NotificationForwarder nf = NotificationForwarder.getInstance();
            if (nf == null || !nf.cancelAllActiveNotifications()) {
                Log.w(TAG, "Clear notifications request could not be completed");
            }
            return;
        } else if (opcode == 0x16) { // Report current phone screen state
            NotificationForwarder nf = NotificationForwarder.getInstance();
            if (nf != null) {
                nf.emitCurrentScreenState();
            }
            return;
        } else if (opcode == NOTIF_OP_MAC_NAME && map != null) {
            Object name = map.get("name");
            if (name != null) setMacDeviceName(String.valueOf(name));
            return;
        }

        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.handleCommandFromMac(opcode, map);
        }
    }

    private void applyForwarderConfig(java.util.Map<String, Object> map) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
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
        if (map.get("clipLimit") instanceof Number) {
            clipboardHistory.setMaxItems(((Number) map.get("clipLimit")).intValue());
            getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE).edit()
                    .putInt(KEY_CLIP_HISTORY_LIMIT, clipboardHistory.getMaxItems())
                    .apply();
        }
    }

    private void grantNotifAndUsagePermissions() {
        handoverExecutor.execute(() -> {
            boolean grantedViaShizuku = false;
            if (Shizuku.pingBinder()) {
                try {
                    IShizukuService service = IShizukuService.Stub.asInterface(Shizuku.getBinder());
                    if (service != null) {
                        String pkg = getPackageName();
                        String comp = pkg + "/" + NotificationForwarder.class.getName();
                        String cmd = "appops set " + pkg + " GET_USAGE_STATS allow; "
                                + "cmd notification allow_listener " + comp + "; "
                                + "pm grant " + pkg + " android.permission.READ_CONTACTS; "
                                + "pm grant " + pkg + " android.permission.READ_PHONE_STATE; "
                                + "pm grant " + pkg + " android.permission.ANSWER_PHONE_CALLS";
                        IRemoteProcess p = service.newProcess(new String[]{"sh", "-c", cmd}, null, null);
                        p.waitFor();
                        grantedViaShizuku = true;
                        Log.i(TAG, "Granted notification & usage permissions via Shizuku");
                    }
                } catch (Throwable t) {
                    Log.w(TAG, "Shizuku permission grant failed", t);
                }
            }
            if (!grantedViaShizuku && usageTracker != null) {
                if (!usageTracker.isNotificationAccessEnabled()) {
                    Intent i = new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS);
                    i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    try { startActivity(i); } catch (Exception ignored) {}
                } else if (!usageTracker.hasUsagePermission()) {
                    Intent i = new Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS);
                    i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    try { startActivity(i); } catch (Exception ignored) {}
                }
            }
            if (usageTracker != null) usageTracker.refreshNow();
            broadcastNotifConfig();
        });
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && intent.hasExtra(EXTRA_PAIR_TOKEN)) {
            String token = intent.getStringExtra(EXTRA_PAIR_TOKEN);
            if (token != null && token.matches(PAIR_TOKEN_PATTERN)) {
                getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE).edit()
                        .putString(KEY_PAIR_TOKEN, token).apply();
                macPaired = false;
                Log.i(TAG, "Pair token stored, waiting for the Mac to prove it over CB04");
            } else {
                Log.w(TAG, "Ignoring malformed pair token from ADB");
            }
        }
        if (intent != null && intent.hasExtra(EXTRA_HIDE_NOTIFICATION)) {
            boolean hide = intent.getBooleanExtra(EXTRA_HIDE_NOTIFICATION, false);
            getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE).edit()
                    .putBoolean(KEY_HIDE_LINK_NOTIFICATION, hide).apply();
            createSilentNotificationChannel();
            Notification notif = buildSilentNotification();
            // Dropping the old card keeps one visible entry after the switch.
            notificationManager.cancel(hide ? NOTIF_ID : NOTIF_ID_HIDDEN);
            currentNotifId = hide ? NOTIF_ID_HIDDEN : NOTIF_ID;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(currentNotifId, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
            } else {
                startForeground(currentNotifId, notif);
            }
            Log.i(TAG, "Ongoing link notification " + (hide ? "hidden" : "visible"));
        }
        if (intent != null && (ACTION_FORCE_STOP_RESTART.equals(intent.getAction()) || ACTION_RESTART.equals(intent.getAction()))) {
            Log.i(TAG, "Restart action received, force stopping and restarting...");
            forceStopAndRestart(this);
            return START_NOT_STICKY;
        } else if (intent != null && ACTION_REQUEST_SHIZUKU_PERM.equals(intent.getAction())) {
            requestShizukuPermissionFlow();
        } else if (intent != null && "SET_CLIP".equals(intent.getAction())) {
            String text = intent.getStringExtra("text");
            ClipboardManager cm = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
            if (cm != null && text != null) {
                cm.setPrimaryClip(ClipData.newPlainText("text", text));
            }
        } else if (intent != null && intent.getAction() != null && intent.getAction().endsWith("SET_CLIP_IMAGE")) {
            Log.i(TAG, "SET_CLIP_IMAGE action received");
            String uriStr = intent.getStringExtra("uri");
            String pathStr = intent.getStringExtra("path");
            String mime = intent.getStringExtra("mime");
            if (mime == null) mime = "image/jpeg";
            if (uriStr != null && clipboardMonitor != null) {
                clipboardMonitor.setClipboardUri(Uri.parse(uriStr), mime);
            } else if (pathStr != null && clipboardMonitor != null) {
                java.io.File f = new java.io.File(pathStr);
                clipboardMonitor.setClipboardFileOrUri(f, mime);
            }
        } else if (intent != null && intent.getAction() != null && intent.getAction().endsWith("SET_AUTO_SYNC_SCREENSHOTS")) {
            boolean enabled = intent.getBooleanExtra("enabled", false);
            if (clipboardMonitor != null) {
                clipboardMonitor.setAutoSyncScreenshots(enabled);
                syncImageServerState();
            }
        } else if (isMacConnected) {
            refreshEndpointAsync(false);
        }
        return START_STICKY;
    }

    private void sendImageServerReady(BluetoothDevice device) {
        if (bleClipboardServer == null || clipImageServer == null) return;
        int port = clipImageServer.isRunning() ? clipImageServer.getPort() : clipImageServer.start();
        int psm = l2capAssetServer != null
                ? (l2capAssetServer.getPsm() > 0 ? l2capAssetServer.getPsm() : l2capAssetServer.start())
                : 0;
        bleClipboardServer.notifyImageServerReady(device, port, psm);
    }

    private void syncImageServerState() {
        if (clipImageServer == null || clipboardMonitor == null) return;
        boolean needImageServer = isMacConnected && (clipboardMonitor.isSyncClipboardImagesEnabled()
                || clipboardMonitor.isAutoSyncScreenshotsEnabled()
                || notifForwardingRequested);
        int portBefore = clipImageServer.isRunning() ? clipImageServer.getPort() : 0;
        if (needImageServer && !clipImageServer.isRunning()) {
            clipImageServer.start();
        } else if (!needImageServer && clipImageServer.isRunning()) {
            clipImageServer.stop();
        }
        int portAfter = clipImageServer.isRunning() ? clipImageServer.getPort() : 0;
        boolean l2capChanged = syncL2capServerState();
        // The listener binds an ephemeral port/PSM; tell the Mac when either changes.
        if (portAfter != portBefore || l2capChanged) {
            broadcastNotifConfigIfSubscribed();
        }
    }

    private boolean syncL2capServerState() {
        if (l2capAssetServer == null) return false;
        boolean needL2cap = isMacConnected;
        int psmBefore = l2capAssetServer.getPsm();
        if (needL2cap && psmBefore == 0) {
            l2capAssetServer.start();
        } else if (!needL2cap && psmBefore != 0) {
            l2capAssetServer.stop();
        }
        return l2capAssetServer.getPsm() != psmBefore;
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
            // Only the system Bluetooth broadcast and in-app PUSH_CLIP sends need
            // this receiver; NOT_EXPORTED still delivers system broadcasts.
            registerReceiver(bluetoothReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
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
                macPaired = false;
                isMacAdbConnected = false;
                notifForwardingRequested = false;
                NotificationForwarder nf = NotificationForwarder.getInstance();
                if (nf != null) {
                    nf.setForwardingEnabled(false);
                }
                if (telemetryMonitor != null) {
                    telemetryMonitor.stop();
                }
                if (clipboardMonitor != null) {
                    clipboardMonitor.setMacConnected(false);
                }
                if (l2capAssetServer != null) {
                    l2capAssetServer.stop();
                }
                syncImageServerState();
                handler.removeCallbacks(reinitBleRunnable);
                if (bleServer != null) {
                    bleServer.stopAll();
                }
                if (bleClipboardServer != null) {
                    bleClipboardServer.stop();
                }
                refreshSilentNotification();
                AdbTileService.requestListeningState(this);
                break;

            case BluetoothAdapter.STATE_ON:
                Log.i(TAG, "Bluetooth enabled: scheduling BLE & GATT re-init");
                handler.removeCallbacks(reinitBleRunnable);
                handler.postDelayed(reinitBleRunnable, 800);
                break;
        }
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
        try {
            Shizuku.removeBinderReceivedListener(shizukuBinderListener);
            Shizuku.removeBinderDeadListener(shizukuDeadListener);
            Shizuku.removeRequestPermissionResultListener(shizukuPermListener);
        } catch (Throwable ignored) {}
        if (connectivityManager != null && wifiCallback != null) {
            try {
                connectivityManager.unregisterNetworkCallback(wifiCallback);
            } catch (Throwable ignored) {}
            wifiCallback = null;
        }
        if (telemetryMonitor != null) {
            telemetryMonitor.stop();
        }
        if (usageTracker != null) {
            usageTracker.flushStatsIfDirty();
        }
        if (settingsObserver != null) {
            getContentResolver().unregisterContentObserver(settingsObserver);
        }
        if (clipboardMonitor != null) {
            clipboardMonitor.stop();
        }
        if (bleClipboardServer != null) {
            bleClipboardServer.stop();
        }
        if (clipImageServer != null) {
            clipImageServer.stop();
        }
        if (l2capAssetServer != null) {
            l2capAssetServer.stop();
        }
        if (bleServer != null) {
            bleServer.stopAll();
        }
        handoverExecutor.shutdownNow();
        ioExecutor.shutdownNow();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return new LocalBinder();
    }
}
