package in.sj010.adbble.service;

import in.sj010.adbble.R;
import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.adb.ShizukuShell;
import in.sj010.adbble.ble.BleAdbServer;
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
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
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
public class AdbBleService extends Service {
    private static final String TAG = "AdbBleService";
    private static final String CHANNEL_ID = "adb_link_channel_v3";
    private static final String HANDOVER_CHANNEL_ID = "handover_channel";
    private static final int NOTIF_ID = 1001;
    /** Below this a Mac -> phone PUT is metadata; no progress card. */
    private static final long INCOMING_CARD_MIN_BYTES = 256 * 1024;
    /** CB06 opcode: Mac sends its computer name once per GATT connection. */
    private static final byte NOTIF_OP_MAC_NAME = 0x17;
    /** CB06: Mac offers a LAN HTTP stream of a local video (url/title/pos/mime). */
    private static final byte NOTIF_OP_STREAM_OFFER = 0x18;
    /** CB06: Mac withdraws a stream offer. */
    private static final byte NOTIF_OP_STREAM_CANCEL = 0x19;
    /** CB06: Mac Now Playing state mirror (track/artist/playing/pos/dur/ts or clear). */
    private static final byte NOTIF_OP_MAC_MEDIA = 0x1A;
    /** CB06 opcode: Mac sends its phone->Mac WebDAV endpoint (ip/port/user/pass). */
    private static final byte NOTIF_OP_MAC_SHARE = 0x1B;
    public static final String ACTION_MAC_MEDIA_CMD = "in.sj010.adbble.MAC_MEDIA_CMD";
    public static final String ACTION_COPY_LINK = "in.sj010.adbble.COPY_LINK";
    public static final String EXTRA_COPY_LINK = "url";
    public static final String EXTRA_MAC_MEDIA_CMD = "cmd";
    /** CB06 frame: Mac media transport command (phone -> Mac). */
    public static final byte MSG_MAC_MEDIA_CMD = 0x0E;
    /** CB06 frame: stream offer opened on the phone (phone -> Mac). */
    public static final byte MSG_STREAM_OPENED = 0x0F;
    public static final String ACTION_STREAM_OPEN = "in.sj010.adbble.STREAM_OPEN";
    public static final String EXTRA_STREAM_URL = "url";
    public static final String EXTRA_STREAM_MIME = "mime";
    public static final String EXTRA_STREAM_POS = "pos";
    public static final String EXTRA_STREAM_TITLE = "stream_title";
    /** CB04 opcode: Mac proves it knows the pair token written over ADB at setup. */
    private static final byte ADB_OP_PAIR = 0x07;
    /** CB04 opcodes: Mac opens (or wakes) and closes the storage file server (ADR-007). */
    private static final byte FS_OP_START = 0x08;
    private static final byte FS_OP_STOP = 0x09;
    /** CB04 opcode: Mac asks whether a share batch is waiting (ADR-008). */
    private static final byte SHARE_OP_MANIFEST = 0x0A;
    /** CB04 opcode: Mac asks to install an APK the transfer layer just PUT. */
    private static final byte INSTALL_OP_APK = 0x0B;
    /** CB04 opcode: Mac reports whether scrcpy mirror stream is live (0x01) or off (0x00). */
    private static final byte MIRROR_OP_STATE = 0x0C;
    /** Cancel action on the ongoing card, only while a share is waiting. */
    public static final String ACTION_CANCEL_SHARE = "in.sj010.adbble.CANCEL_SHARE";
    /** Cancel action while the Mac is pushing: aborts the PUT body here. */
    public static final String ACTION_CANCEL_INCOMING = "in.sj010.adbble.CANCEL_INCOMING";
    /** Starts the service when a Share Sheet batch lands while it is stopped. */
    private static final String ACTION_STAGE_SHARE = "in.sj010.adbble.STAGE_SHARE";
    private static final int FS_NOTIF_ID = 1002;
    private static final String KEY_PAIR_TOKEN = "pair_token_v1";
    private static final String EXTRA_PAIR_TOKEN = "pair_token";
    /** Setup asks the Android app to surface Shizuku's Allow dialog over ADB. */
    private static final String EXTRA_REQUEST_SHIZUKU = "request_shizuku";
    /** Triggers a short balanced beacon burst right after install/update. */
    public static final String EXTRA_FAST_ADVERTISE = "fast_advertise";
    private static final String PAIR_TOKEN_PATTERN = "[0-9a-f]{16}";

    public static final String ACTION_FORCE_STOP_RESTART = "in.sj010.adbble.FORCE_STOP_RESTART";
    public static final String ACTION_RESTART = "in.sj010.adbble.RESTART";
    public static final String ACTION_REQUEST_SHIZUKU_PERM = "in.sj010.adbble.REQUEST_SHIZUKU_PERM";
    private static final int SHIZUKU_PERM_REQUEST_CODE = 1001;

    private static AdbBleService sInstance;

    private NotificationManager notificationManager;
    private AdbWifi adbWifi;
    private AdbPortNotifications adbPortNotifications;
    private HandoverNotifications handoverNotifications;
    private MacMediaNotifier macMediaNotifier;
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
    private BroadcastReceiver packageInstallReceiver;
    private final Runnable reinitBleRunnable = new Runnable() {
        @Override
        public void run() {
            Log.i(TAG, "Re-initializing BLE stack after Bluetooth turned ON");
            BluetoothAdapter btNow = BluetoothAdapter.getDefaultAdapter();
            Log.i(TAG, "BLE re-init state: btEnabled=" + (btNow != null && btNow.isEnabled())
                    + " macConnected=" + isMacConnected + " bleServer=" + (bleServer != null));
            if (bleClipboardServer != null) {
                bleClipboardServer.start();
            }
            syncImageServerState();
            if (bleServer != null && !isMacConnected) {
                // Fast burst first (same as post-update), then passive fallback
                // built into burstAdvertise — Mac finds us in seconds, not a
                // minute of LOW_POWER beacon vs its 60s sleeping probe.
                bleServer.burstAdvertise(5_000L);
            }
            // Notification + tile still show the old "Bluetooth off" text;
            // rebuild them now that the adapter is back.
            refreshSilentNotification();
            AdbTileService.requestListeningState(AdbBleService.this);
            if (isMacConnected) {
                refreshEndpointAsync(false);
            }
        }
    };

    private static final class PendingRawImage {
        final InputStream openedStream;
        final Uri uri;
        final String mimeType;
        final boolean isShare;

        PendingRawImage(InputStream openedStream, Uri uri, String mimeType, boolean isShare) {
            this.openedStream = openedStream;
            this.uri = uri;
            this.mimeType = mimeType;
            this.isShare = isShare;
        }
    }

    private static final class PendingImage {
        final File file;
        final long sizeBytes;
        final String mimeType;
        final String sha256;
        final ClipItem item;

        PendingImage(File file, long sizeBytes, String mimeType, String sha256, ClipItem item) {
            this.file = file;
            this.sizeBytes = sizeBytes;
            this.mimeType = mimeType;
            this.sha256 = sha256;
            this.item = item;
        }
    }

    private static volatile String sPendingOfflineClip = null;
    private static volatile int sPendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
    private static final Object sPendingImageLock = new Object();
    private static PendingRawImage sPendingImageRequest = null;
    private ClipboardHistory clipboardHistory;
    private ClipboardMonitor clipboardMonitor;
    private BleClipboardServer bleClipboardServer;
    /** Explicit manual (tile/share) clip waiting for the Mac to come online. */
    private volatile String pendingOfflineClip = null;
    private volatile ClipItem pendingOfflineClipItem = null;
    private volatile int pendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
    private volatile long offlineClipGuardUntilMs = 0L;
    private final Object offlineImageLock = new Object();
    private PendingImage pendingOfflineImage = null;
    private final AtomicLong pullSeq = new AtomicLong();
    private volatile long activePullId = 0L;
    /** Answer for a parked CB01 read; null when no Tier 2 read is in flight. */
    private volatile Runnable pendingPullAnswer;
    /** One-line hint on the ongoing card when a pull had no read path. */
    private volatile String clipSyncHint;
    private volatile long lastClipHintAt = 0L;
    private ClipImageServer clipImageServer;
    private FsServer fsServer;
    private ShareStore shareStore;
    /** Mac -> phone PUT progress mirrored onto the ongoing card (no queue, no thread). */
    private volatile boolean incomingActive;
    private volatile long incomingReceived;
    private volatile long incomingTotal;
    private volatile boolean incomingAppShare;
    /** Files of one Mac share land as separate PUTs; one banner follows the quiet gap. */
    private int receivedBurstCount;
    private String receivedBurstName;
    private final Runnable postReceived = this::flushReceivedNotification;
    /** Share Sheet inputs queued before the service process existed. */
    private static final Object sPendingShareLock = new Object();
    private static List<ShareStore.Input> sPendingShareInputs = null;
    private final TransferRoutes transferRoutes = new TransferRoutes();
    private UsageTracker usageTracker;
    private L2capAssetServer l2capAssetServer;
    private DeviceTelemetryMonitor telemetryMonitor;
    private ConnectivityManager connectivityManager;
    private ConnectivityManager.NetworkCallback wifiCallback;
    private final Shizuku.OnBinderReceivedListener shizukuBinderListener = () -> {
        Log.i(TAG, "Shizuku binder received");
        runOnIo(() -> {
            rehookClipboardMonitorIfNeeded();
            if (telemetryMonitor != null) {
                telemetryMonitor.refreshAccess();
            }
            if (!this.isMacConnected) return;
            Log.i(TAG, "Shizuku binder received -> refreshing ADB state");
            refreshEndpointAsync(false);
        });
    };
    private final Shizuku.OnBinderDeadListener shizukuDeadListener = () -> {
        Log.i(TAG, "Shizuku binder dead");
        if (clipboardMonitor != null) {
            clipboardMonitor.resetPrivilegedHook();
        }
        runOnIo(() -> {
            if (telemetryMonitor != null) {
                telemetryMonitor.refreshAccess();
            }
            if (!this.isMacConnected) return;
            Log.i(TAG, "Shizuku binder dead -> refreshing ADB state");
            refreshEndpointAsync(false);
        });
    };
    private final Shizuku.OnRequestPermissionResultListener shizukuPermListener = (requestCode, grantResult) -> {
        if (requestCode != SHIZUKU_PERM_REQUEST_CODE) return;
        Log.i(TAG, "Shizuku permission result: grant=" + grantResult);
        if (grantResult == PackageManager.PERMISSION_GRANTED) {
            rehookClipboardMonitorIfNeeded();
            if (clipboardMonitor != null) {
                clipboardMonitor.ensureAppOpsPermissionAsync();
            }
            if (adbPortNotifications != null) {
                handler.post(() -> adbPortNotifications.clearPrompt());
            }
            if (telemetryMonitor != null) {
                runOnIo(telemetryMonitor::refreshAccess);
            }
            refreshEndpointAsync(true);
        } else if (adbPortNotifications != null) {
            handler.post(() -> adbPortNotifications.onStatusPrompt(AdbWifi.STATUS_SHIZUKU_NO_PERM));
        }
    };

    private void runOnIo(Runnable task) {
        if (ioExecutor.isShutdown()) return;
        try {
            ioExecutor.execute(task);
        } catch (java.util.concurrent.RejectedExecutionException ignored) {
        }
    }
    private volatile boolean notifForwardingRequested = false;
    private volatile String stagedMacHandoverClip = null;
    private volatile boolean stagedMacClipNotified = false;
    private volatile long lastMacClipReceivedAt = 0;
    private volatile boolean isMacConnected = false;
    /** True once this connection's Mac proved the stored pair token. */
    private volatile boolean macPaired = false;
    private volatile String storedPairToken = null;
    private volatile byte[] storedPairTokenBytes = null;
    private volatile byte[] pendingPairProof = null;
    private volatile boolean isMacAdbConnected = false;
    private volatile boolean isScrcpyLive = false;
    /** Computer name the Mac advertises in its BLE probe; null until first seen. */
    private volatile String macDeviceName = null;

    private volatile int currentPort = 0;
    private volatile String currentIp = "0.0.0.0";
    private volatile boolean isAdbWifiActive = false;
    /** Collapses overlapping refresh triggers (boot, Wi-Fi callback, Shizuku binder) into one run. */
    private final java.util.concurrent.atomic.AtomicBoolean refreshInFlight = new java.util.concurrent.atomic.AtomicBoolean(false);
    private final java.util.concurrent.atomic.AtomicBoolean refreshQueued = new java.util.concurrent.atomic.AtomicBoolean(false);
    private static final String SERVICE_PREFS = "adbble_prefs";
    private static final String KEY_LEGACY_CHANNEL_CLEANUP = "legacy_channel_cleanup_v1";
    private static final String KEY_LEGACY_LINK_CHANNEL_CLEANUP = "legacy_link_channel_cleanup_v1";
    private static final String KEY_LEGACY_HIDDEN_CHANNEL_CLEANUP = "legacy_hidden_channel_cleanup_v1";
    private static final String KEY_CLIP_RETENTION_HOURS = "clip_retention_hours";
    private static final String KEY_AUTO_COPY_SHARED_IMAGE = "auto_copy_shared_image";

    public static boolean isAutoCopySharedImageEnabled(Context context) {
        return context.getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE)
                .getBoolean(KEY_AUTO_COPY_SHARED_IMAGE, false);
    }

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
        public AdbBleService getService() {
            return AdbBleService.this;
        }
    }

    /** Returns active service instance if running. */
    public static AdbBleService getInstance() {
        return sInstance;
    }

    @Override
    public void onCreate() {
        super.onCreate();
        if (!initCore()) return;
        initBeaconsAndReceivers();
        initClipboardServer();
        initClipboardMonitor();
    }

    /** Core wiring + foreground start. False = startForeground failed, caller stops. */
    private boolean initCore() {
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
        handoverNotifications = new HandoverNotifications(this, notificationManager, HANDOVER_CHANNEL_ID, ioExecutor, adbWifi);
        macMediaNotifier = new MacMediaNotifier(this, notificationManager, HANDOVER_CHANNEL_ID);
        shareStore = new ShareStore(this);
        shareStore.setListener(this::onShareChanged);
        shareStore.setProgressListener(this::onShareProgress);
        List<ShareStore.Input> bootShare;
        synchronized (sPendingShareLock) {
            bootShare = sPendingShareInputs;
            sPendingShareInputs = null;
        }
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

    private void initBeaconsAndReceivers() {
        bleServer = new BleAdbServer(this);
        bleServer.startPassiveBeacon();
        registerSettingsObserver();
        registerBluetoothReceiver();
        registerPackageInstallReceiver();
        registerWifiMonitor();
    }

    private void initClipboardServer() {
        // Start BLE Clipboard GATT Server and Monitor
        android.content.SharedPreferences prefs = getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE);
        String savedToken = prefs.getString(KEY_PAIR_TOKEN, null);
        if (savedToken != null && savedToken.matches(PAIR_TOKEN_PATTERN)) {
            storedPairToken = savedToken;
            storedPairTokenBytes = hexToBytes(savedToken);
        }
        clipboardHistory = new ClipboardHistory(this);
        clipboardHistory.setRetentionHours(prefs.getInt(
                KEY_CLIP_RETENTION_HOURS, ClipboardHistory.DEFAULT_RETENTION_HOURS));
        String bootOfflineClip = sPendingOfflineClip;
        int bootOfflineOrigin = sPendingOfflineClipOrigin;
        sPendingOfflineClip = null;
        sPendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
        if (bootOfflineClip != null && !bootOfflineClip.isEmpty()) {
            pendingOfflineClipItem = clipboardHistory.pushText(
                    bootOfflineClip, bootOfflineOrigin, null);
            pendingOfflineClip = bootOfflineClip;
            pendingOfflineClipOrigin = bootOfflineOrigin;
        }
        bleClipboardServer = new BleClipboardServer(this, clipboardHistory);
        bleClipboardServer.setClipReceivedListener(text -> {
            if (text == null || text.trim().isEmpty()) return;
            pendingOfflineClip = null;
            pendingOfflineClipItem = null;
            offlineClipGuardUntilMs = 0L;
            stagedMacHandoverClip = text;
            stagedMacClipNotified = false;
            lastMacClipReceivedAt = System.currentTimeMillis();
            if (clipboardMonitor != null) {
                applyMacClipText(text);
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
                pendingPairProof = null;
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
                rehookClipboardMonitorIfNeeded();
                syncImageServerState();
                refreshEndpointAsync(true);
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
                pendingPairProof = null;
                isMacAdbConnected = false;
                setScrcpyLive(false);
                if (macMediaNotifier != null) macMediaNotifier.cancel();
                if (handoverNotifications != null) handoverNotifications.cancelStream();
                notifForwardingRequested = false;
                // Crash guard: a dropped Mac never leaves a file port open.
                if (fsServer != null) fsServer.stop();
                offlineClipGuardUntilMs = 0L;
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
        bleClipboardServer.setAuthCheck(this::isMacAuthorized);
        bleClipboardServer.setResponseExecutor(ioExecutor);
        bleClipboardServer.setFreshClipRequestListener(this::requestFreshClip);
        bleClipboardServer.setFreshClipTimeoutListener(() -> {
            activePullId = 0L;
            pendingPullAnswer = null;
        });
        bleClipboardServer.setClipSubscriptionListener(device -> flushPendingOfflineClip());
        bleClipboardServer.setImageSubscriptionListener(device -> runOnIo(() -> {
            sendImageServerReady(device);
            flushPendingOfflineImage();
        }));
        bleClipboardServer.setImagePushRequestedListener(device -> runOnIo(() -> sendImageServerReady(device)));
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
                if (enabled) {
                    runOnIo(this::flushPendingOfflineImage);
                }
            }
        });
        usageTracker = new UsageTracker(this);
        assetStore.registerRoutes(transferRoutes);
        registerClipboardRoutes();
        clipImageServer = new ClipImageServer(this, transferRoutes);
        fsServer = new FsServer(this, transferRoutes, shareStore);
        fsServer.setListener(() -> {
            // Idle sleep closed the port: tell the Mac it must wake us again.
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyFsResult(0, "0.0.0.0");
            }
        });
        fsServer.setTransferListener(new FsServer.TransferListener() {
            // Mac -> phone PUT bytes. The phone mirrors progress, may abort the
            // body, and reports the finished share; the Mac still owns Retry.
            @Override
            public void onUploadStart(String label, long total, boolean appShare) {
                // The next file of the same batch: keep the count, hold the banner.
                handler.removeCallbacks(postReceived);
                incomingTotal = total;
                incomingReceived = 0;
                incomingAppShare = appShare;
                // A tiny file lands before the card could even be read.
                incomingActive = total >= INCOMING_CARD_MIN_BYTES;
                refreshSilentNotification();
            }

            @Override
            public void onUploadProgress(long received, long total) {
                incomingReceived = received;
                incomingTotal = total;
                refreshSilentNotification();
            }

            @Override
            public void onUploadEnd(boolean stored, String path) {
                incomingActive = false;
                incomingReceived = 0;
                incomingTotal = 0;
                boolean share = incomingAppShare;
                incomingAppShare = false;
                if (share && stored && path != null) {
                    if (receivedBurstCount == 0) receivedBurstName = path;
                    receivedBurstCount++;
                    handler.removeCallbacks(postReceived);
                    // A folder send is one PUT per file; wait for the quiet gap.
                    handler.postDelayed(postReceived, 1200);
                }
                refreshSilentNotification();
            }
        });
        l2capAssetServer = new L2capAssetServer(this, transferRoutes);
        bleClipboardServer.setL2capReadySupplier(() -> l2capAssetServer != null && l2capAssetServer.getPsm() > 0);
        telemetryMonitor = new DeviceTelemetryMonitor(this);
        telemetryMonitor.setHeavyExecutor(ioExecutor);
        telemetryMonitor.setListener(payload -> {
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyTelemetry(payload);
            }
        });

        bleClipboardServer.setTelemetryProvider(() -> telemetryMonitor.toCborBytes());
        bleClipboardServer.setTelemetrySubscriptionListener(device -> runOnIo(() -> {
            if (telemetryMonitor != null) {
                telemetryMonitor.emitForSubscriber();
            }
        }));
        bleClipboardServer.setNotifConfigProvider(this::buildNotifConfigCbor);
        bleClipboardServer.setNotifSubscriptionListener(hasSubs -> {
            if (!hasSubs) {
                notifForwardingRequested = false;
            }
            applyForwardingGate(true);
            syncImageServerState();
            if (hasSubs && isMacConnected) {
                usageTracker.refreshIfStale();
            }
        });
        bleClipboardServer.setNotifCommandListener((device, opcode, body) -> handleNotifCommand(opcode, body));
        bleClipboardServer.start();
    }

    private void initClipboardMonitor() {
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
            sendImageToMac(canonical, canonical.length(), mimeType, sha256, item);
        });
        clipboardMonitor.setMacConnected(isMacConnected);
        clipboardMonitor.start();
        registerShizukuListeners();
        syncImageServerState();
        PendingRawImage bootImage;
        synchronized (sPendingImageLock) {
            bootImage = sPendingImageRequest;
            sPendingImageRequest = null;
        }
        if (bootImage != null) {
            processManualImage(bootImage.openedStream, bootImage.uri, bootImage.mimeType, bootImage.isShare);
        }
    }

    private void createSilentNotificationChannel() {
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
    private void createHandoverChannel() {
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

    public void postHandoverNotification(String body) {
        if (handoverNotifications != null) {
            handoverNotifications.postText(body, macDeviceName);
        }
    }

    /**
     * Same-app fallback for Android -> Mac: when the user copies a YouTube
     * watch/youtu.be URL while a YouTube app session is active, attach `?t=Ns`
     * to the outgoing copy only (phone clipboard stays untouched).
     */
    private ClipItem maybeStampYouTubeLink(ClipItem item) {
        if (item == null || item.textBody == null) return item;
        String text = item.textBody.trim();
        if (!HandoverNotifications.isLink(text)) return item;
        NotificationForwarder nf = NotificationForwarder.getInstance();
        long posSec = nf != null ? nf.getYouTubePlaybackPosSec() : 0;
        if (posSec <= 5) return item;
        try {
            android.net.Uri uri = android.net.Uri.parse(text);
            String host = uri.getHost() != null ? uri.getHost().toLowerCase(java.util.Locale.US) : "";
            String path = uri.getPath() != null ? uri.getPath() : "";
            boolean isYt = "youtu.be".equals(host) || (host.contains("youtube.com") && path.startsWith("/watch"));
            if (!isYt) return item;
            android.net.Uri.Builder b = uri.buildUpon().clearQuery();
            for (String key : uri.getQueryParameterNames()) {
                if ("t".equals(key)) continue;
                for (String val : uri.getQueryParameters(key)) {
                    b.appendQueryParameter(key, val);
                }
            }
            b.appendQueryParameter("t", posSec + "s");
            String stamped = b.build().toString();
            return new ClipItem(
                    item.seq, item.dedupeKey, item.kind, item.contentSubtype, item.origin,
                    item.firstCopiedAtMs, item.lastCopiedAtMs, item.copyCount, stamped,
                    item.previewText, item.mimeType, item.byteSize, item.fileName,
                    item.displayName, item.width, item.height, item.sourceApp,
                    item.isSensitive, item.isPinned);
        } catch (RuntimeException e) {
            return item;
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
        Notification.Builder builder = new Notification.Builder(this, CHANNEL_ID);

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
        if (isMacConnected && clipSyncHint != null) {
            statusText += " · " + clipSyncHint;
            priority = Notification.PRIORITY_LOW;
        }
        String waitingShare = shareStore != null ? shareStore.batchName() : null;
        Integer shareProgress = null;
        Integer incomingProgress = null;
        if (waitingShare != null) {
            boolean folder = shareStore.isFolderBatch();
            int count = shareStore.count();
            boolean sending = shareStore.isTransferActive() && shareStore.totalBytes() > 0;
            if (sending) {
                int pct = Math.round(shareStore.fraction() * 100);
                shareProgress = pct;
                // SystemUI hides the text line behind a progress bar, so the
                // state has to live in the title to stay readable.
                title = (folder ? "Sending folder · " : "Sending · ") + pct + "%";
                statusText = macName;
            } else {
                statusText = folder
                        ? "Waiting for " + macName + " · " + count + " files"
                        : "Waiting for " + macName + ": " + waitingShare;
            }
            priority = Notification.PRIORITY_LOW;
        }
        if (incomingActive && incomingTotal > 0) {
            int pct = (int) Math.max(0, Math.min(100,
                    Math.round(incomingReceived * 100.0 / incomingTotal)));
            incomingProgress = pct;
            title = "Receiving · " + pct + "%";
            statusText = macName;
            priority = Notification.PRIORITY_LOW;
        }

        Intent infoIntent = new Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.parse("package:" + getPackageName()));
        infoIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent infoPi = PendingIntent.getActivity(
                this, 104, infoIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        builder.setSmallIcon(smallIcon)
                .setContentTitle(title)
                .setContentText(statusText)
                .setContentIntent(infoPi)
                .setOngoing(true)
                .setVisibility(Notification.VISIBILITY_SECRET)
                .setOnlyAlertOnce(true)
                .setPriority(priority);

        Integer progress = shareProgress != null ? shareProgress : incomingProgress;
        if (progress != null) {
            builder.setProgress(100, progress, false);
        }

        if (waitingShare != null) {
            // One slot, one way out: cancelling frees the Android cache immediately.
            Intent cancelIntent = new Intent(this, AdbBleService.class);
            cancelIntent.setAction(ACTION_CANCEL_SHARE);
            PendingIntent cancelPi = PendingIntent.getService(
                    this, 106, cancelIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT
                            | PendingIntent.FLAG_IMMUTABLE);
            builder.addAction(new Notification.Action.Builder(null, "Cancel", cancelPi).build());
        }

        if (incomingActive) {
            // Aborts the PUT on this side; the Mac's pill turns into Retry.
            Intent cancelIncoming = new Intent(this, AdbBleService.class);
            cancelIncoming.setAction(ACTION_CANCEL_INCOMING);
            PendingIntent cancelPi = PendingIntent.getService(
                    this, 107, cancelIncoming,
                    PendingIntent.FLAG_UPDATE_CURRENT
                            | PendingIntent.FLAG_IMMUTABLE);
            builder.addAction(new Notification.Action.Builder(null, "Cancel", cancelPi).build());
        }

        // Only recovery action left: Bluetooth is off, so offer the system toggle.
        if (!btEnabled) {
            Intent btIntent = new Intent(Settings.ACTION_BLUETOOTH_SETTINGS);
            btIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            PendingIntent btPi = PendingIntent.getActivity(
                    this, 103, btIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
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

    /** Shizuku may appear or be granted after the clipboard monitor started. */
    private void rehookClipboardMonitorIfNeeded() {
        if (clipboardMonitor != null && !clipboardMonitor.isPrivilegedReadReady()) {
            clipboardMonitor.hookPrivileged();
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
                    + ": this Android is paired to another Mac");
            return;
        }
        if (opcode == FS_OP_START || opcode == FS_OP_STOP) {
            handleStorageCommand(opcode);
            return;
        }
        if (opcode == SHARE_OP_MANIFEST) {
            handler.post(this::notifyShareManifest);
            return;
        }
        if (opcode == INSTALL_OP_APK) {
            installApkFromTransfer(payload);
            return;
        }
        if (opcode == MIRROR_OP_STATE) {
            boolean live = payload.length >= 2 && payload[1] == 0x01;
            setScrcpyLive(live);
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
                publishSnapshot(snap, true);
                return;
            }
            if (opcode == 0x03) {
                // Explicit off: Mac disconnect and the end of an on-demand task.
                Log.i(TAG, "ADB off requested by Mac; disabling adb_wifi");
                adbWifi.disableAdbWifiViaShizuku();
                AdbWifi.Snapshot snap = adbWifi.resolveSnapshot(false);
                publishSnapshot(snap, false);
                return;
            }
            if (opcode != 0x01) {
                return;
            }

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
        });
    }

    /**
     * CB04 0x0B: install an APK the transfer layer just PUT under /Download,
     * with Shizuku `pm install` — no adb transport involved, so this also
     * works while the phone dozes (the FsServer wake already proved the
     * radio path). Runs on ioExecutor, never the BLE thread; a Mac-staged
     * temp copy is deleted either way, a shared APK stays put, and the
     * Mac gets one reply frame.
     */
    private void installApkFromTransfer(byte[] payload) {
        ioExecutor.execute(() -> {
            boolean ok = false;
            String error = null;
            java.io.File apkFile = null;
            try {
                String rel = new String(payload, 1, payload.length - 1,
                        java.nio.charset.StandardCharsets.UTF_8);
                if (!rel.startsWith("Download/") || !rel.endsWith(".apk")
                        || rel.contains("..") || !rel.matches("[A-Za-z0-9._/-]+")) {
                    throw new IllegalArgumentException("bad install path");
                }
                apkFile = new java.io.File(Environment.getExternalStorageDirectory(), rel);
                String root = Environment.getExternalStorageDirectory().getCanonicalPath();
                if (!apkFile.getCanonicalPath().startsWith(root + java.io.File.separator)
                        || !apkFile.isFile()) {
                    throw new IllegalArgumentException("install file not found");
                }
                if (!Shizuku.pingBinder()) {
                    error = "Shizuku not running";
                } else {
                    // system_server cannot read /sdcard (FUSE) files, so
                    // stage the APK under /data/local/tmp where pm can.
                    // Output goes to a file, not the process pipes:
                    // Shizuku pipe reads proved lossy (SIGPIPE deaths).
                    String tmp = "/data/local/tmp/adbble-install.apk";
                    String outFile = "/data/local/tmp/adbble-pm.out";
                    String cmd = "cp '" + apkFile.getAbsolutePath() + "' " + tmp
                            + " && pm install -r -g " + tmp
                            + " > " + outFile + " 2>&1"
                            + "; ec=$?; rm -f " + tmp + "; exit $ec";
                    Integer code = ShizukuShell.exec(cmd, 120);
                    String combined = readProcessFile(outFile).trim();
                    ok = combined.contains("Success");
                    if (!ok) {
                        String last = "";
                        for (String line : combined.split("\n")) {
                            String trimmed = line.trim();
                            if (!trimmed.isEmpty()) last = trimmed;
                        }
                        error = last.isEmpty() ? "pm install failed (" + code + ")" : last;
                    }
                }
            } catch (Throwable t) {
                Log.w(TAG, "transfer install failed", t);
                error = t.getMessage() != null ? t.getMessage() : "install failed";
            } finally {
                // Only Mac-staged temp copies are consumed; an APK the
                // user shared into Download stays where they put it.
                if (apkFile != null && apkFile.getName().startsWith("adbble-install-")) {
                    apkFile.delete();
                }
            }
            Log.i(TAG, "transfer install · ok=" + ok + (error != null ? " · " + error : ""));
            if (bleClipboardServer != null) bleClipboardServer.notifyInstallResult(ok, error);
        });
    }

    private static String readProcessFile(String path) {
        try {
            byte[] bytes = java.nio.file.Files.readAllBytes(java.nio.file.Paths.get(path));
            return new String(bytes, java.nio.charset.StandardCharsets.UTF_8);
        } catch (Throwable ignored) {
            return "";
        } finally {
            try {
                java.nio.file.Files.deleteIfExists(java.nio.file.Paths.get(path));
            } catch (Throwable ignored) {
            }
        }
    }

    /**
     * Opens or closes the storage file server off the BLE thread. Started only
     * on a Mac mount request, so an unmounted Android has no extra port or thread.
     */
    private void handleStorageCommand(byte opcode) {
        ioExecutor.execute(() -> {
            if (opcode == FS_OP_STOP) {
                if (fsServer != null) fsServer.stop();
                if (bleClipboardServer != null) bleClipboardServer.notifyFsResult(0, "0.0.0.0");
                return;
            }
            if (!Environment.isExternalStorageManager()) {
                Log.w(TAG, "storage mount requested without All files access");
                promptFilesAccess();
                if (bleClipboardServer != null) bleClipboardServer.notifyFsResult(0, "0.0.0.0");
                return;
            }
            if (fsServer == null) return;
            int port = fsServer.start();
            Log.i(TAG, "storage mount request: port=" + port + " ip=" + fsServer.getIp());
            if (bleClipboardServer != null) bleClipboardServer.notifyFsResult(port, fsServer.getIp());
        });
    }

    /** One tap to the system's All files access screen. No polling, no receiver. */
    private void promptFilesAccess() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return;
        Intent intent = new Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                Uri.parse("package:" + getPackageName()));
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent pi = PendingIntent.getActivity(this, 105, intent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        Notification notif = new Notification.Builder(this, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_ble_only)
                .setContentTitle("Android storage")
                .setContentText("Allow all files access so your Mac can mount storage")
                .setContentIntent(pi)
                .setAutoCancel(true)
                .setPriority(Notification.PRIORITY_LOW)
                .build();
        notificationManager.notify(FS_NOTIF_ID, notif);
    }

    /** Only the Mac that wrote the pair token over ADB can access GATT. */
    private boolean isMacAuthorized() {
        return macPaired;
    }

    private void verifyPairToken(byte[] payload) {
        byte[] received = new byte[payload.length - 1];
        System.arraycopy(payload, 1, received, 0, received.length);
        // Remember the proof for this connection so an in-flight ADB write
        // that lands right after 0x07 still pairs without requiring a reconnect.
        pendingPairProof = received;
        byte[] expected = storedPairTokenBytes;
        if (expected == null) {
            Log.w(TAG, "Pair proof staged: no token stored on this Android yet");
            return;
        }
        macPaired = java.security.MessageDigest.isEqual(expected, received);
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
                    refreshEndpointAsync(true);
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
     * Single-flight refresh of ADB capability, Wi-Fi IP, and port without
     * blocking on multi-second polling loops. Skips background probing while
     * the Mac is disconnected unless forced. Never bursts — beacon bursts are
     * owned by explicit service triggers (fast_advertise, Bluetooth-on).
     */
    public void refreshEndpointAsync(boolean force) {
        if (!force && !isMacConnected) {
            return;
        }
        if (!refreshInFlight.compareAndSet(false, true)) {
            refreshQueued.set(true);
            return;
        }
        ioExecutor.execute(() -> {
            try {
                do {
                    refreshQueued.set(false);
                    AdbWifi.Snapshot snap = adbWifi.resolveSnapshot(true);
                    publishSnapshot(snap, false);
                } while (refreshQueued.get());
            } finally {
                refreshInFlight.set(false);
                if (refreshQueued.getAndSet(false)) {
                    refreshEndpointAsync(true);
                }
            }
        });
    }

    /**
     * Publishes ADB status + endpoint to CB04, BLE beacon, service state,
     * tile and notifications only when state changed.
     */
    private void publishSnapshot(AdbWifi.Snapshot snap, boolean showStatusPrompt) {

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

    private void setScrcpyLive(boolean live) {
        boolean wasLive = isScrcpyLive;
        isScrcpyLive = live;
        if (wasLive && !live) {
            handler.post(this::pausePhoneMedia);
        }
    }

    private void pausePhoneMedia() {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null && nf.pauseMedia()) return;
        AudioManager am = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
        if (am != null && am.isMusicActive()) {
            am.dispatchMediaKeyEvent(new KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_MEDIA_PAUSE));
            am.dispatchMediaKeyEvent(new KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_MEDIA_PAUSE));
        }
    }

    private void requestTileUpdateIfChanged() {
        String name = macDeviceName != null ? macDeviceName : "";
        String key = isMacConnected + "|" + isAdbConnected() + "|" + name;
        if (!key.equals(lastTileStateKey)) {
            lastTileStateKey = key;
            AdbTileService.requestListeningState(this);
        }
    }

    /** Reposts the ongoing status notification on the main looper. */
    private void refreshSilentNotification() {
        if (notificationManager == null) return;
        if (Looper.myLooper() == Looper.getMainLooper()) {
            notificationManager.notify(NOTIF_ID, buildSilentNotification());
        } else {
            handler.post(() -> {
                if (notificationManager != null) {
                    notificationManager.notify(NOTIF_ID, buildSilentNotification());
                }
            });
        }
    }

    /** One banner per finished Mac -> phone share, after the last file lands. */
    private void flushReceivedNotification() {
        int count = receivedBurstCount;
        String path = receivedBurstName;
        receivedBurstCount = 0;
        receivedBurstName = null;
        if (count == 0 || path == null || handoverNotifications == null) return;
        handoverNotifications.postReceived(count, path, macDeviceName);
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

    /**
     * Tier routing for a Mac pull (a CB01 read), invoked off the BLE binder
     * thread. Tier 1 synchronously refreshes Shizuku; if unhooked or its binder
     * just died, Tier 2 parks the read for the focus reader.
     */
    private void requestFreshClip(Runnable onCacheRefreshed) {
        String pending = pendingOfflineClip;
        if (pending != null) {
            pendingOfflineClip = null;
            pendingOfflineClipItem = null;
            offlineClipGuardUntilMs = 0L;
            onCacheRefreshed.run();
            return;
        }
        long guardUntil = offlineClipGuardUntilMs;
        if (guardUntil > 0L) {
            if (SystemClock.elapsedRealtime() <= guardUntil) {
                onCacheRefreshed.run();
                return;
            }
            offlineClipGuardUntilMs = 0L;
        }
        if (clipboardMonitor != null && clipboardMonitor.refreshNowSync()) {
            onCacheRefreshed.run();
            return;
        }
        long pullId = pullSeq.incrementAndGet();
        activePullId = pullId;
        pendingPullAnswer = onCacheRefreshed;
        if (!launchClipPull(pullId)) {
            if (activePullId == pullId) {
                activePullId = 0L;
                pendingPullAnswer = null;
            }
            onCacheRefreshed.run();
        }
    }

    /** Re-launches a clipboard activity intent if it arrived while a singleInstance was finishing. */
    public static void relaunchClipSyncActivity(Context context, Intent intent) {
        if (context == null || intent == null) return;
        Intent retry = new Intent(intent)
                .setClass(context, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_RELAUNCHED, true)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        AdbBleService service = sInstance;
        if (service != null) {
            service.handler.postDelayed(() -> {
                try {
                    service.startActivity(retry);
                } catch (Throwable t) {
                    Log.w(TAG, "Failed relaunching clipboard activity", t);
                }
            }, 50L);
        } else {
            try {
                context.startActivity(retry);
            } catch (Throwable ignored) {}
        }
    }

    /** Queues a manual (tile/share) clip while offline, starting the service if needed. */
    public static void queueOfflineClip(Context context, String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return;
        AdbBleService service = sInstance;
        if (service != null) {
            service.queueOfflineClip(clean, origin);
            return;
        }
        sPendingOfflineClip = clean;
        sPendingOfflineClipOrigin = origin;
        Intent intent = new Intent(context, AdbBleService.class);
        context.startForegroundService(intent);
    }

    /** Records an offline manual clip as history top so the Mac receives it on reconnect. */
    public void queueOfflineClip(String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return;
        if (isMacConnected) {
            pushClipToMac(clean, origin);
            return;
        }
        ClipItem item = clipboardHistory.pushText(clean, origin, null);
        pendingOfflineClip = clean;
        pendingOfflineClipItem = item;
        pendingOfflineClipOrigin = origin;
        offlineClipGuardUntilMs = 0L;
        clearManualClipSyncHint();
        Log.i(TAG, "Queued offline clip for Mac (" + clean.length() + " chars)");
    }

    private void flushPendingOfflineClip() {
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

    // MARK: - Share Sheet batch (ADR-008)

    /**
     * Hands a Share Sheet batch to the service. Streams are already open, so
     * the activity can finish without losing its temporary URI grant.
     */
    public static void pushManualShare(Context context, List<ShareStore.Input> inputs) {
        if (inputs == null || inputs.isEmpty()) return;
        AdbBleService service = sInstance;
        if (service != null) {
            service.stageShare(inputs);
            return;
        }
        synchronized (sPendingShareLock) {
            sPendingShareInputs = inputs;
        }
        Intent intent = new Intent(context, AdbBleService.class);
        intent.setAction(ACTION_STAGE_SHARE);
        context.startForegroundService(intent);
    }

    /** Stages off the BLE thread: a large share copy must never block a callback. */
    private void stageShare(List<ShareStore.Input> inputs) {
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

    /** Main-thread refresh after the slot changed (staged, downloaded or cancelled). */
    private void onShareChanged() {
        handler.post(() -> {
            refreshSilentNotification();
            notifyShareManifest();
        });
    }

    /** Throttled by {@link ShareStore}; just repaints the ongoing card. */
    private void onShareProgress() {
        handler.post(this::refreshSilentNotification);
    }

    /** Tells the Mac how many shares wait; 0 clears its ghost rows. */
    private void notifyShareManifest() {
        if (bleClipboardServer == null) return;
        bleClipboardServer.notifyShareAvailable(shareStore != null ? shareStore.count() : 0);
    }

    /** Pushes or queues a manual (tile/share) image, starting the service if needed. */
    public static void pushManualImage(Context context, InputStream openedStream, Uri uri,
                                       String mimeType, boolean isShare) {
        if (openedStream == null && uri == null) return;
        AdbBleService service = sInstance;
        if (service != null) {
            service.processManualImage(openedStream, uri, mimeType, isShare);
            return;
        }
        synchronized (sPendingImageLock) {
            if (sPendingImageRequest != null) {
                closeQuietly(sPendingImageRequest.openedStream);
            }
            sPendingImageRequest = new PendingRawImage(openedStream, uri, mimeType, isShare);
        }
        Intent intent = new Intent(context, AdbBleService.class);
        context.startForegroundService(intent);
    }

    private void processManualImage(InputStream openedStream, Uri uri, String mimeType, boolean isShare) {
        try {
            ioExecutor.execute(() -> {
                if (clipboardMonitor == null) {
                    closeQuietly(openedStream);
                    return;
                }
                String effectiveMime = (mimeType != null && mimeType.startsWith("image/")) ? mimeType : "image/png";
                ClipboardMonitor.StagedImage staged = clipboardMonitor.stageImageInput(openedStream, uri, effectiveMime);
                if (staged == null) {
                    showToast("Could not read image");
                    return;
                }
                if (!isShare && ClipboardEchoGuard.get().consumeShaEcho(staged.sha256)) {
                    //noinspection ResultOfMethodCallIgnored
                    staged.file.delete();
                    return;
                }
                if (!isShare && isMacConnected && !clipboardMonitor.isSyncClipboardImagesEnabled()) {
                    //noinspection ResultOfMethodCallIgnored
                    staged.file.delete();
                    showToast("Enable image sync on Mac");
                    return;
                }
                int origin = isShare ? ClipItem.ORIGIN_SHARE : ClipItem.ORIGIN_TILE;
                ClipItem item = clipboardHistory.recordImage(
                        staged.file, effectiveMime, staged.sha256, origin, null, null);
                if (item == null) return;
                File canonical = ClipImageServer.contentAddressedFile(
                        this, staged.sha256, effectiveMime);
                if (isMacConnected) {
                    sendImageToMac(canonical, canonical.length(), effectiveMime, staged.sha256, item);
                    if (isShare) {
                        showToast("Sent to Mac");
                    }
                    return;
                }
                synchronized (offlineImageLock) {
                    pendingOfflineImage = new PendingImage(
                            canonical, canonical.length(), effectiveMime, staged.sha256, item);
                }
                showToast("Saved for Mac");
                Log.i(TAG, "Queued offline image for Mac (" + staged.sizeBytes + " bytes)");
            });
        } catch (Throwable t) {
            closeQuietly(openedStream);
        }
    }

    private void flushPendingOfflineImage() {
        PendingImage pending;
        synchronized (offlineImageLock) {
            pending = pendingOfflineImage;
            if (pending == null || !isMacConnected || bleClipboardServer == null) return;
            if (!bleClipboardServer.hasImageSubscribers()) return;
            if (clipboardMonitor != null && !clipboardMonitor.isSyncClipboardImagesEnabled()) return;
            pendingOfflineImage = null;
        }
        if (pending.file == null || !pending.file.exists() || pending.item == null) return;
        sendImageToMac(pending.file, pending.sizeBytes, pending.mimeType, pending.sha256, pending.item);
        Log.i(TAG, "Delivered queued offline image on Mac subscribe (" + pending.sizeBytes + " bytes)");
    }

    private void sendImageToMac(File imageFile, long sizeBytes, String mimeType, String sha256,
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

    private void showToast(String message) {
        handler.post(() -> {
            try {
                Toast.makeText(getApplicationContext(), message, Toast.LENGTH_SHORT).show();
            } catch (Throwable ignored) {
            }
        });
    }

    private static void closeQuietly(InputStream is) {
        if (is == null) return;
        try {
            is.close();
        } catch (Throwable ignored) {
        }
    }

    /**
     * Mac -> Android: the clip the Mac wrote. Shizuku applies it as shell; with
     * Shizuku down the focus reader writes it while it holds the window.
     */
    private void applyMacClipText(String text) {
        clipboardMonitor.setClipboardText(text, () -> openClipWriteReader(text));
    }

    private void openClipWriteReader(String text) {
        if (text == null || text.trim().isEmpty()) return;
        Intent intent = new Intent(this, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_PUSH)
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_TEXT, text);
        if (startClipSyncActivity(intent, "Mac clip not applied")) {
            Log.i(TAG, "Mac clip handed to the focus reader");
        }
    }

    private void openImageWriteReader(File imageFile, String mimeType) {
        if (imageFile == null || !imageFile.exists()) return;
        Intent intent = new Intent(this, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_PUSH_IMAGE)
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_IMAGE_NAME, imageFile.getName())
                .putExtra(ClipboardSyncActivity.EXTRA_PUSH_IMAGE_MIME, mimeType);
        if (startClipSyncActivity(intent, "Mac image clip not applied")) {
            Log.i(TAG, "Mac image handed to the focus reader");
        }
    }

    private boolean launchClipPull(long pullId) {
        Intent intent = new Intent(this, ClipboardSyncActivity.class)
                .putExtra(ClipboardSyncActivity.EXTRA_SOURCE, ClipboardSyncActivity.SOURCE_MAC_PULL)
                .putExtra(ClipboardSyncActivity.EXTRA_PULL_ID, pullId);
        return startClipSyncActivity(intent, "Clipboard pull skipped");
    }

    private boolean startClipSyncActivity(Intent intent, String failReason) {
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

    /** Manual door (tile or share sheet): push this text over the existing CB01 notify. */
    public boolean pushClipToMac(String text, int origin) {
        if (!isMacConnected) return false;
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return false;
        ClipItem item = recordClipInHistory(clean, origin);
        if (item == null) {
            ClipItem latest = clipboardHistory.getLatest();
            if (latest != null && clean.equals(latest.textBody)) item = latest;
        }
        if (item == null) return false;
        if (bleClipboardServer == null || !bleClipboardServer.hasClipSubscribers()) return false;
        pendingOfflineClip = null;
        pendingOfflineClipItem = null;
        offlineClipGuardUntilMs = 0L;
        bleClipboardServer.notifyNewClip(item);
        return true;
    }

    private ClipItem recordClipInHistory(String text, int origin) {
        String clean = text != null ? text.trim() : "";
        if (clean.isEmpty()) return null;
        ClipItem item = clipboardHistory.pushText(clean, origin, null);
        clearManualClipSyncHint();
        return item;
    }

    /** At most one hint per 10 minutes, on the card that is already showing. */
    private void noteManualClipSyncHint() {
        long now = System.currentTimeMillis();
        if (now - lastClipHintAt < 10 * 60 * 1000L) return;
        lastClipHintAt = now;
        clipSyncHint = "sync needs Shizuku or overlay";
        refreshSilentNotification();
    }

    private void clearManualClipSyncHint() {
        if (clipSyncHint == null) return;
        clipSyncHint = null;
        refreshSilentNotification();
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
        applyForwardingGate(connected);
        if (telemetryMonitor != null) {
            ioExecutor.execute(telemetryMonitor::refreshAccess);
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
            // The Android changed Wi-Fi address: rebind so the Mac's new endpoint works.
            clipImageServer.stop();
            httpPort = clipImageServer.start();
        }
        if (httpPort == 0 && clipImageServer != null && isMacConnected) {
            httpPort = clipImageServer.start();
        }
        root.put("httpPort", httpPort);
        root.put("httpToken", HttpAuth.token(this));
        int psm = l2capAssetServer != null ? l2capAssetServer.getPsm() : 0;
        root.put("psm", psm);
        NotificationForwarder nf = NotificationForwarder.getInstance();
        root.put("dnd", nf != null ? nf.getCurrentDndFilter() : 1);
        root.put("maxApps", usageTracker != null ? usageTracker.getMaxTopApps() : UsageTracker.DEFAULT_MAX_TOP_APPS);
        root.put("clipRetentionHours", clipboardHistory != null
                ? clipboardHistory.getRetentionHours() : ClipboardHistory.DEFAULT_RETENTION_HOURS);
        return root;
    }

    private byte[] buildNotifConfigCbor() {
        return CborCodec.encode(buildNotifConfigMap());
    }

    // Outbound CB06 frames hop to handoverExecutor: callers run on the main
    // thread (service intents, MediaSession callbacks), and BLE sends must
    // not run there. Single thread keeps opened/dismissed/cmd order.
    private void sendNotifFrame(byte opcode, java.util.Map<String, Object> body) {
        byte[] frame = CborCodec.encodeFrame(opcode, body);
        handoverExecutor.execute(() -> {
            if (bleClipboardServer == null || !isMacConnected) return;
            bleClipboardServer.sendNotifFrame(frame);
        });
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

    private void handleNotifCommand(byte opcode, byte[] cborBody) {
        java.util.Map<String, Object> map = cborBody != null && cborBody.length > 0 ? CborCodec.decodeMap(cborBody) : null;
        if (opcode == 0x03) { // Refresh top-5 apps, foreground app & broadcast updated config
            if (usageTracker != null) {
                usageTracker.refreshNow();
            }
            if (telemetryMonitor != null) {
                ioExecutor.execute(telemetryMonitor::forceRefreshForegroundApp);
            }
            broadcastNotifConfig();
            return;
        } else if (opcode == 0x04 && map != null) { // Reset stats for one app
            Object hObj = map.get("h");
            if (hObj instanceof Number && usageTracker != null) {
                usageTracker.resetAppStats(((Number) hObj).intValue());
                broadcastNotifConfig();
            }
            return;
        } else if (opcode == 0x05 && map != null) { // Pin/unpin app (pkg allows non-top-N apps)
            Object pkgObj = map.get("pkg");
            Object hObj = map.get("h");
            Object pinObj = map.get("pin");
            if (pinObj instanceof Boolean && usageTracker != null) {
                boolean pin = (Boolean) pinObj;
                if (pkgObj instanceof String && !((String) pkgObj).isEmpty()) {
                    usageTracker.setPackagePinned((String) pkgObj, pin);
                    broadcastNotifConfig();
                } else if (hObj instanceof Number) {
                    usageTracker.setAppPinned(((Number) hObj).intValue(), pin);
                    broadcastNotifConfig();
                }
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
        } else if (opcode == 0x16) { // Report current Android screen state
            NotificationForwarder nf = NotificationForwarder.getInstance();
            if (nf != null) {
                nf.emitCurrentScreenState();
            }
            return;
        } else if (opcode == NOTIF_OP_STREAM_OFFER && map != null) {
            Object url = map.get("url");
            if (url != null && handoverNotifications != null) {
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
            return;
        } else if (opcode == NOTIF_OP_STREAM_CANCEL) {
            if (handoverNotifications != null) {
                handoverExecutor.execute(() -> handoverNotifications.cancelStream());
            }
            return;
        } else if (opcode == NOTIF_OP_MAC_MEDIA) {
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
                handoverExecutor.execute(() -> macMediaNotifier.post(title, artist, playing, pos, dur, macDeviceName));
            }
            return;
        } else if (opcode == NOTIF_OP_MAC_NAME && map != null) {
            Object name = map.get("name");
            if (name != null) setMacDeviceName(String.valueOf(name));
            return;
        } else if (opcode == NOTIF_OP_MAC_SHARE && map != null) {
            Object ip = map.get("ip");
            Object port = map.get("port");
            Object user = map.get("user");
            Object pass = map.get("pass");
            if (handoverNotifications != null && ip != null && port instanceof Number) {
                String ipStr = String.valueOf(ip);
                int portNum = ((Number) port).intValue();
                String userStr = user != null ? String.valueOf(user) : "adbble";
                String passStr = pass != null ? String.valueOf(pass) : "";
                handoverExecutor.execute(() -> handoverNotifications.postMacShare(
                        ipStr, portNum, userStr, passStr));
            }
            return;
        }

        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.handleCommandFromMac(opcode, map);
        }
    }

    private void applyForwardingGate(boolean listenerConnected) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(notifForwardingRequested && isMacConnected && listenerConnected);
        }
    }

    private void applyForwarderConfig(java.util.Map<String, Object> map) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (map.get("forwarding") instanceof Boolean) {
            // Explicit Mac intent: stop/start forwarding here, in addition to
            // the CB06 subscription gate.
            notifForwardingRequested = (Boolean) map.get("forwarding");
            applyForwardingGate(true);
        }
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
        if (map.get("clipRetentionHours") instanceof Number) {
            clipboardHistory.setRetentionHours(((Number) map.get("clipRetentionHours")).intValue());
            getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE).edit()
                    .putInt(KEY_CLIP_RETENTION_HOURS, clipboardHistory.getRetentionHours())
                    .apply();
        }
        if (map.get("autoCopySharedImage") instanceof Boolean) {
            getSharedPreferences(SERVICE_PREFS, MODE_PRIVATE).edit()
                    .putBoolean(KEY_AUTO_COPY_SHARED_IMAGE, (Boolean) map.get("autoCopySharedImage"))
                    .apply();
        }
        if (Boolean.TRUE.equals(map.get("clearClipHistory")) && clipboardHistory != null) {
            handoverExecutor.execute(() -> clipboardHistory.clearAll());
        }
    }

    private void grantNotifAndUsagePermissions() {
        handoverExecutor.execute(() -> {
            boolean grantedViaShizuku = false;
            if (Shizuku.pingBinder()) {
                String pkg = getPackageName();
                String comp = pkg + "/" + NotificationForwarder.class.getName();
                grantedViaShizuku = adbWifi.grantNotifAndUsagePermissions(pkg, comp);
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
                } else if (!Settings.canDrawOverlays(this)) {
                    Intent i = new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            Uri.parse("package:" + getPackageName()));
                    i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    try { startActivity(i); } catch (Exception ignored) {}
                }
            }
            if (usageTracker != null) usageTracker.refreshNow();
            // The Mac asked for these grants; report the new access right away
            // so the Device tab stops listing it as missing.
            if (telemetryMonitor != null) telemetryMonitor.refreshAccess();
            broadcastNotifConfig();
        });
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STREAM_OPEN.equals(intent.getAction())) {
            openStreamFromNotification(intent);
            return START_STICKY;
        }
        if (intent != null && ACTION_COPY_LINK.equals(intent.getAction())) {
            copyStreamLink(intent);
            return START_STICKY;
        }
        if (intent != null && ACTION_MAC_MEDIA_CMD.equals(intent.getAction())) {
            sendMacMediaCommand(intent.getStringExtra(EXTRA_MAC_MEDIA_CMD));
            return START_STICKY;
        }
        boolean handledSetupExtra = intent != null && applySetupExtras(intent);
        if (intent != null && (ACTION_FORCE_STOP_RESTART.equals(intent.getAction())
                || ACTION_RESTART.equals(intent.getAction()))) {
            Log.i(TAG, "Restart action received, force stopping and restarting...");
            forceStopAndRestart(this);
            return START_NOT_STICKY;
        }
        boolean handledAction = intent != null && applyStateAction(intent);
        if (!handledAction && !handledSetupExtra && isMacConnected) {
            refreshEndpointAsync(false);
        }
        return START_STICKY;
    }

    /** Pair token and one-shot setup flags that ride on the start intent. */
    private boolean applySetupExtras(Intent intent) {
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

    /** Action-only intents from tiles, share sheets and other apps. */
    private boolean applyStateAction(Intent intent) {
        String action = intent.getAction();
        if (action == null) return false;
        if (ACTION_REQUEST_SHIZUKU_PERM.equals(action)) {
            requestShizukuPermissionFlow();
        } else if (ACTION_STAGE_SHARE.equals(action)) {
            List<ShareStore.Input> queued;
            synchronized (sPendingShareLock) {
                queued = sPendingShareInputs;
                sPendingShareInputs = null;
            }
            if (queued != null) stageShare(queued);
        } else if (ACTION_CANCEL_SHARE.equals(action)) {
            ioExecutor.execute(() -> {
                if (shareStore != null) shareStore.cancel();
            });
        } else if (ACTION_CANCEL_INCOMING.equals(action)) {
            handler.removeCallbacks(postReceived);
            receivedBurstCount = 0;
            receivedBurstName = null;
            if (fsServer != null) fsServer.cancelIncoming();
            refreshSilentNotification();
        } else if ("SET_CLIP".equals(action)) {
            String text = intent.getStringExtra("text");
            ClipboardManager cm = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
            if (cm != null && text != null) {
                cm.setPrimaryClip(ClipData.newPlainText("text", text));
            }
        } else if (action.endsWith("SET_CLIP_IMAGE")) {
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
        } else if (action.endsWith("SET_AUTO_SYNC_SCREENSHOTS")) {
            boolean enabled = intent.getBooleanExtra("enabled", false);
            if (clipboardMonitor != null) {
                clipboardMonitor.setAutoSyncScreenshots(enabled);
                syncImageServerState();
            }
        } else {
            return false;
        }
        return true;
    }

    /** A Mac stream offer was tapped: the Mac learns first, then a player opens. */
    private void openStreamFromNotification(Intent intent) {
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

    /** Copy action on a stream offer: stage the link, then close the offer. */
    private void copyStreamLink(Intent intent) {
        String link = intent.getStringExtra(EXTRA_COPY_LINK);
        if (link == null || link.isEmpty()) return;
        android.content.ClipboardManager cm =
                (android.content.ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
        if (cm != null) cm.setPrimaryClip(android.content.ClipData.newPlainText("link", link));
        sendStreamDismissed();
        if (handoverNotifications != null) handoverNotifications.cancelStream();
    }

    private void sendImageServerReady(BluetoothDevice device) {
        if (bleClipboardServer == null || clipImageServer == null) return;
        bleClipboardServer.notifyImageServerReady(device, imagePortOrStart(), assetPsmOrStart());
    }

    /** Image HTTP port, starting the server when needed. 0 when it cannot run. */
    private int imagePortOrStart() {
        if (clipImageServer == null) return 0;
        return clipImageServer.isRunning() ? clipImageServer.getPort() : clipImageServer.start();
    }

    /** Current image HTTP port without starting anything. 0 when stopped. */
    private int imagePortIfRunning() {
        return clipImageServer != null && clipImageServer.isRunning() ? clipImageServer.getPort() : 0;
    }

    /** L2CAP asset PSM, starting the server when needed. 0 when it cannot run. */
    private int assetPsmOrStart() {
        if (l2capAssetServer == null) return 0;
        int psm = l2capAssetServer.getPsm();
        return psm > 0 ? psm : l2capAssetServer.start();
    }

    /** Clipboard text/history paths, shared so HTTP and L2CAP answer identically. */
    private void registerClipboardRoutes() {
        transferRoutes.route("GET", "/clip/history", (req, res) -> {
            if (clipboardHistory == null) {
                res.send(404, "Not Found", "text/plain",
                        "Not Found\n".getBytes(java.nio.charset.StandardCharsets.UTF_8));
                return;
            }
            long sinceSeq = parseLongQuery(req, "sinceSeq", 0L);
            long sinceTs = parseLongQuery(req, "sinceTs", 0L);
            long limitRaw = parseLongQuery(req, "limit", 100L);
            int limit = (int) Math.max(0L, Math.min(200L, limitRaw));
            long beforeTs = parseLongQuery(req, "beforeTs", Long.MAX_VALUE);
            long beforeSeq = parseLongQuery(req, "beforeSeq", Long.MAX_VALUE);
            byte[] body = clipboardHistory.getPageCbor(
                    sinceSeq, sinceTs, limit, beforeTs, beforeSeq);
            res.send(200, "OK", "application/cbor", body);
        });
        transferRoutes.route("GET", "/clip/latest", (req, res) -> {
            byte[] body = clipboardHistory != null
                    ? clipboardHistory.getLatestEnvelope() : new byte[16];
            res.send(200, "OK", "application/octet-stream", body);
        });
        transferRoutes.route("GET", "/notif/active", (req, res) -> {
            NotificationForwarder nf = NotificationForwarder.getInstance();
            byte[] body = nf != null
                    ? nf.snapshotNonAllowedActiveCbor(usageTracker)
                    : CborCodec.encode(java.util.Collections.emptyList());
            res.send(200, "OK", "application/cbor", body);
        });
    }

    private static long parseLongQuery(TransferRoutes.Request req, String name, long fallback) {
        String raw = req.query(name);
        if (raw == null || raw.isEmpty()) return fallback;
        try {
            return Long.parseLong(raw);
        } catch (NumberFormatException e) {
            return fallback;
        }
    }

    private void syncImageServerState() {
        if (clipImageServer == null || clipboardMonitor == null) return;
        // Both transports share one lifetime (the GATT link). Otherwise the Mac
        // sees a PSM but no HTTP port and stays on the slow BLE path with Wi-Fi up.
        int portBefore = imagePortIfRunning();
        if (isMacConnected) {
            imagePortOrStart();
        } else if (clipImageServer.isRunning()) {
            clipImageServer.stop();
        }
        boolean l2capChanged = syncL2capServerState();
        // The listener binds an ephemeral port/PSM; tell the Mac when either changes.
        if (imagePortIfRunning() != portBefore || l2capChanged) {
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
                        ClipItem item = clipboardHistory.pushText(
                                clipText, ClipItem.ORIGIN_TILE, null);
                        if (item != null && bleClipboardServer != null) {
                            bleClipboardServer.notifyNewClip(item);
                        }
                    }
                }
            }
        };
        IntentFilter filter = new IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED);
        filter.addAction("in.sj010.adbble.PUSH_CLIP");
        registerNotExported(bluetoothReceiver, filter);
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
                if (intent == null || intent.getData() == null) return;
                String pkg = intent.getData().getSchemeSpecificPart();
                if (pkg == null || pkg.isEmpty() || pkg.equals(getPackageName())) return;
                boolean isRemove = Intent.ACTION_PACKAGE_REMOVED.equals(intent.getAction());
                boolean isReplacing = intent.getBooleanExtra(Intent.EXTRA_REPLACING, false);
                if (assetStore != null && !(isRemove && isReplacing)) {
                    assetStore.invalidateAppList();
                }
                if (isRemove) return;
                String installer = null;
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        installer = getPackageManager().getInstallSourceInfo(pkg)
                                .getInstallingPackageName();
                    } else {
                        installer = getPackageManager().getInstallerPackageName(pkg);
                    }
                } catch (Throwable ignored) {
                }
                // Shizuku/adb pm installs record a null or shell installer;
                // Play and installer-UI installs name their package.
                if (installer != null && !"com.android.shell".equals(installer)) return;
                boolean replacing = Intent.ACTION_PACKAGE_REPLACED.equals(intent.getAction())
                        || intent.getBooleanExtra(Intent.EXTRA_REPLACING, false);
                String label = pkg;
                try {
                    label = String.valueOf(getPackageManager().getApplicationLabel(
                            getPackageManager().getApplicationInfo(pkg, 0)));
                } catch (Throwable ignored) {
                }
                Log.i(TAG, "install completed · " + pkg);
                if (handoverNotifications != null) {
                    handoverNotifications.postInstalled(label, replacing, pkg, macDeviceName);
                }
            }
        };
        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_PACKAGE_ADDED);
        filter.addAction(Intent.ACTION_PACKAGE_REPLACED);
        filter.addAction(Intent.ACTION_PACKAGE_REMOVED);
        filter.addDataScheme("package");
        registerNotExported(packageInstallReceiver, filter);
    }

    /** Android 13+ needs an export flag; in-app and system broadcasts stay private. */
    private void registerNotExported(BroadcastReceiver receiver, IntentFilter filter) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(receiver, filter);
        }
    }

    private void handleBluetoothStateChange(int state) {
        switch (state) {
            case BluetoothAdapter.STATE_TURNING_OFF:
            case BluetoothAdapter.STATE_OFF:
                Log.i(TAG, "Bluetooth disabled: tearing down BLE & GATT servers");
                isMacConnected = false;
                macPaired = false;
                pendingPairProof = null;
                isMacAdbConnected = false;
                setScrcpyLive(false);
                notifForwardingRequested = false;
                offlineClipGuardUntilMs = 0L;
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

    @Override
    public void onDestroy() {
        sInstance = null;
        if (bluetoothReceiver != null) {
            try {
                unregisterReceiver(bluetoothReceiver);
            } catch (Exception ignored) {}
            bluetoothReceiver = null;
        }
        if (packageInstallReceiver != null) {
            try {
                unregisterReceiver(packageInstallReceiver);
            } catch (Exception ignored) {}
            packageInstallReceiver = null;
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
        synchronized (sPendingImageLock) {
            if (sPendingImageRequest != null) {
                closeQuietly(sPendingImageRequest.openedStream);
                sPendingImageRequest = null;
            }
        }
        synchronized (offlineImageLock) {
            if (pendingOfflineImage != null && pendingOfflineImage.file != null) {
                //noinspection ResultOfMethodCallIgnored
                pendingOfflineImage.file.delete();
            }
            pendingOfflineImage = null;
        }
        if (shareStore != null) shareStore.clear();
        synchronized (sPendingShareLock) {
            sPendingShareInputs = null;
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
