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
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.ConnectivityManager;
import android.net.LinkAddress;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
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
    /** Bounded pool for blocking Shizuku/socket work (never one thread per event). */
    private final ExecutorService ioExecutor = Executors.newFixedThreadPool(3);
    /** Shared by the HTTP + L2CAP asset transports; created in onCreate. */
    private AssetStore assetStore;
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
            if (l2capAssetServer != null && notifForwardingRequested) {
                l2capAssetServer.start();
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
    private ClipImageServer clipImageServer;
    private UsageTracker usageTracker;
    private L2capAssetServer l2capAssetServer;
    private volatile boolean notifForwardingRequested = false;
    private volatile String stagedMacHandoverClip = null;
    private volatile boolean stagedMacClipNotified = false;
    private volatile long lastMacClipReceivedAt = 0;
    private volatile boolean isMacConnected = false;
    /** Computer name the Mac advertises in its BLE probe; null until first seen. */
    private volatile String macDeviceName = null;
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
        assetStore = new AssetStore(this);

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
        bleServer.setProbeListener(name -> {
            if (name != null && !name.trim().isEmpty() && !name.trim().equals(macDeviceName)) {
                macDeviceName = name.trim();
                Log.i(TAG, "Mac identified as " + macDeviceName);
            }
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
            if (isLink(trimmed)) {
                stagedMacClipNotified = true;
                handoverExecutor.execute(() -> postHandoverNotification(trimmed));
            }
        });
        bleClipboardServer.setConnectionStateListener(new BleClipboardServer.OnConnectionStateListener() {
            @Override
            public void onConnected(BluetoothDevice device) {
                isMacConnected = true;
                hasMacConnectedOnce = true;
                stagedMacHandoverClip = null;
                // Mac awake & connected: clear any pending handover banners.
                if (notificationManager != null) {
                    notificationManager.cancel(HANDOVER_NOTIF_ID);
                    notificationManager.cancel(LINK_NOTIF_ID);
                }
                Log.i(TAG, "Mac connected, cleared handover notification");
                refreshSilentNotification();
                AdbTileService.requestListeningState(AdbPortService.this);
            }

            @Override
            public void onDisconnected(BluetoothDevice device) {
                isMacConnected = false;
                lastMacDisconnectTime = System.currentTimeMillis();
                // Mac sleep / disconnected: hand the staged clip over if it is fresh (< 15 min).
                String staged = stagedMacHandoverClip;
                long clipAge = System.currentTimeMillis() - lastMacClipReceivedAt;
                if (staged != null && !stagedMacClipNotified && clipAge < 15 * 60 * 1000) {
                    stagedMacClipNotified = true;
                    handoverExecutor.execute(() -> postHandoverNotification(staged));
                    Log.i(TAG, "Mac disconnected on sleep -> fired handover notification");
                }
                refreshSilentNotification();
                AdbTileService.requestListeningState(AdbPortService.this);
            }
        });
        bleClipboardServer.setAdbRequestListener(this::handleAdbRequestFromMac);
        bleClipboardServer.setImagePushRequestedListener(device -> {
            if (bleClipboardServer != null && clipImageServer != null) {
                int port = clipImageServer.isRunning() ? clipImageServer.getPort() : clipImageServer.start();
                bleClipboardServer.notifyImageServerReady(device, port);
            }
        });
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
        l2capAssetServer = new L2capAssetServer(this, assetStore);

        bleClipboardServer.setNotifConfigProvider(this::buildNotifConfigCbor);
        bleClipboardServer.setNotifSubscriptionListener(hasSubs -> {
            notifForwardingRequested = hasSubs;
            NotificationForwarder nf = NotificationForwarder.getInstance();
            if (nf != null) {
                nf.setForwardingEnabled(hasSubs);
            }
            syncImageServerState();
            if (hasSubs) {
                usageTracker.refreshIfStale();
                if (l2capAssetServer != null) l2capAssetServer.start();
            } else if (l2capAssetServer != null) {
                l2capAssetServer.stop();
            }
        });
        bleClipboardServer.setNotifCommandListener((device, opcode, body) -> handleNotifCommand(opcode, body));
        bleClipboardServer.start();

        clipImageServer = new ClipImageServer(this, assetStore);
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
            if (clipImageServer != null && bleClipboardServer != null) {
                int port = clipImageServer.isRunning() ? clipImageServer.getPort() : clipImageServer.start();
                clipImageServer.setLatestImageFile(imageFile, mimeType, sha256);
                byte[] shaBytes = ClipImageServer.hexToBytes(sha256);
                bleClipboardServer.notifyImageAvailable(port, (int) sizeBytes, shaBytes);
            }
        });
        clipboardMonitor.start();
        syncImageServerState();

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
                    "Mac",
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

    private static boolean isLink(String text) {
        return text.startsWith("http://") || text.startsWith("https://");
    }

    /**
     * Posts the Mac -> phone handover notification. Links open in the browser.
     * The clip is already staged in the clipboard and history by the receive
     * listener, so this only surfaces the banner.
     */
    public void postHandoverNotification(String body) {
        if (body == null || body.trim().isEmpty()) return;
        String text = body.trim();
        boolean link = isLink(text);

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

        String title = macDeviceName != null ? macDeviceName : "From Mac";
        if (link) {
            String host = null;
            try {
                host = Uri.parse(text).getHost();
            } catch (Exception ignored) {}
            if (host != null && !host.isEmpty()) {
                title = host;
            }
        }

        builder.setSmallIcon(R.drawable.ic_adb)
                .setContentTitle(title)
                .setContentText(link ? "Tap to open" : clipped(text))
                .setStyle(new Notification.BigTextStyle().bigText(text))
                .setAutoCancel(true)
                .setShowWhen(true);

        int notifId = link ? LINK_NOTIF_ID : HANDOVER_NOTIF_ID;

        if (link) {
            Intent open = new Intent(Intent.ACTION_VIEW, Uri.parse(text));
            open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            PendingIntent pi = PendingIntent.getActivity(
                    this, 0, open,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            builder.setContentIntent(pi);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT_WATCH) {
                builder.addAction(new Notification.Action.Builder(
                        R.drawable.ic_adb, "Open", pi).build());
            }
        } else {
            Intent share = new Intent(Intent.ACTION_SEND);
            share.setType("text/plain");
            share.putExtra(Intent.EXTRA_TEXT, text);
            Intent chooser = Intent.createChooser(share, "Share clip");
            chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            builder.setContentIntent(PendingIntent.getActivity(
                    this, 0, chooser,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE));
        }

        try {
            notificationManager.notify(notifId, builder.build());
            Log.i(TAG, "Notification posted (" + (link ? "link" : "text") + ", id=" + notifId + ")");
        } catch (SecurityException e) {
            Log.w(TAG, "Notification blocked by POST_NOTIFICATIONS", e);
        }
    }

    public void postImageNotification(java.io.File imageFile, String mimeType) {
        if (imageFile == null || !imageFile.exists()) return;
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

        String title = macDeviceName != null ? macDeviceName : "Image from Mac";
        builder.setContentTitle(title)
                .setContentText("Image copied to clipboard")
                .setSmallIcon(R.drawable.ic_adb)
                .setAutoCancel(true)
                .setShowWhen(true);

        try {
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeFile(imageFile.getAbsolutePath(), bounds);

            int sample = 1;
            int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
            while (maxDim / (sample * 2) >= 512) {
                sample *= 2;
            }
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            opts.inPreferredConfig = Bitmap.Config.RGB_565;
            Bitmap bitmap = BitmapFactory.decodeFile(imageFile.getAbsolutePath(), opts);
            if (bitmap != null) {
                Notification.BigPictureStyle style = new Notification.BigPictureStyle()
                        .bigPicture(bitmap)
                        .setSummaryText("Tap to open • Copied to clipboard");
                builder.setStyle(style);
            }
        } catch (Throwable t) {
            Log.w(TAG, "Could not decode image for notification", t);
        }

        Uri contentUri = Uri.parse("content://" + ClipFileProvider.AUTHORITY + "/" + imageFile.getName());
        Intent viewIntent = new Intent(Intent.ACTION_VIEW);
        viewIntent.setDataAndType(contentUri, mimeType);
        viewIntent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent viewPending = PendingIntent.getActivity(this, 101, viewIntent, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        builder.setContentIntent(viewPending);

        // Action 1: "Save to Downloads"
        Intent saveIntent = new Intent(this, SaveImageReceiver.class);
        saveIntent.setAction(SaveImageReceiver.ACTION_SAVE_DOWNLOAD);
        saveIntent.putExtra(SaveImageReceiver.EXTRA_FILE_PATH, imageFile.getAbsolutePath());
        saveIntent.putExtra(SaveImageReceiver.EXTRA_MIME_TYPE, mimeType);
        PendingIntent savePending = PendingIntent.getBroadcast(this, 102, saveIntent, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT_WATCH) {
            builder.addAction(new Notification.Action.Builder(
                    R.drawable.ic_adb, "Save to Downloads", savePending).build());
        }

        // Action 2: "Share"
        Intent shareIntent = new Intent(Intent.ACTION_SEND);
        shareIntent.setType(mimeType);
        shareIntent.putExtra(Intent.EXTRA_STREAM, contentUri);
        shareIntent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        Intent chooser = Intent.createChooser(shareIntent, "Share image");
        chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent sharePending = PendingIntent.getActivity(this, 103, chooser, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT_WATCH) {
            builder.addAction(new Notification.Action.Builder(
                    R.drawable.ic_adb, "Share", sharePending).build());
        }

        try {
            notificationManager.notify(HANDOVER_NOTIF_ID, builder.build());
            Log.i(TAG, "Image notification posted: " + imageFile.getName());
        } catch (SecurityException e) {
            Log.w(TAG, "Notification blocked by POST_NOTIFICATIONS", e);
        }
    }

    /** Collapsed-text preview; the BigText style still carries the full clip. */
    private static String clipped(String text) {
        return text.length() > 300 ? text.substring(0, 300) + "…" : text;
    }

    private boolean hasNotificationPermission() {
        return Build.VERSION.SDK_INT < 33
                || checkSelfPermission("android.permission.POST_NOTIFICATIONS") == PackageManager.PERMISSION_GRANTED;
    }

    /**
     * Shell has no POST_NOTIFICATIONS grant of its own; run `pm grant` through
     * Shizuku so handover notifications can surface on Android 13+. Uses the
     * bounded IO pool because `waitFor` on a remote process can block forever,
     * and this must never stall the single handover thread.
     */
    private void grantNotificationPermissionViaShizuku() {
        ioExecutor.execute(() -> {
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
        });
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

        String macName = macDeviceName != null ? macDeviceName : "Mac";
        String title;
        String statusText;
        int priority = Notification.PRIORITY_MIN;

        if (!btEnabled) {
            title = "Bluetooth off";
            statusText = "Turn it on to link";
            priority = Notification.PRIORITY_LOW;
        } else if (isMacConnected) {
            title = macName;
            statusText = currentPort > 0 ? "Connected · :" + currentPort : "Connected (BLE)";
        } else if (isAdbWifiActive && currentPort > 0) {
            title = macName;
            statusText = "Waiting · :" + currentPort;
        } else {
            title = macName;
            statusText = "Starting…";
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
            builder.addAction(new Notification.Action.Builder(null, "Bluetooth", btPi).build());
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

        ioExecutor.execute(() -> {
            try {
                // In Basic BLE mode, reply immediately without forcing Shizuku or wireless ADB on.
                int isAdbWifiOn = Settings.Global.getInt(getContentResolver(), "adb_wifi_enabled", 0);
                String ip = getLocalWifiIp();
                int port = 0;
                if (isAdbWifiOn == 1 && !"0.0.0.0".equals(ip) && Shizuku.pingBinder()) {
                    port = queryAdbPortViaShizuku();
                }
                Log.i(TAG, "Mac probe reply: " + ip + ":" + port + " (active=" + (isAdbWifiOn == 1 && port > 0) + ")");
                applyEndpoint(ip, port, isAdbWifiOn == 1 && port > 0, true);
            } finally {
                // Cooldown: throttle probe bursts to at most once per 2 seconds
                handler.postDelayed(() -> isHandlingProbe.set(false), 2000);
            }
        });
    }

    /**
     * Triggered on-demand when the Mac writes CMD_REQUEST_ADB to GATT CB04.
     * Activates wireless ADB via Shizuku if available, and reports the port back over BLE.
     */
    public void handleAdbRequestFromMac() {
        ioExecutor.execute(() -> {
            if (!Shizuku.pingBinder()) {
                Log.w(TAG, "ADB requested by Mac, but Shizuku is not running");
                if (bleClipboardServer != null) {
                    bleClipboardServer.notifyAdbResult(BleClipboardServer.STATUS_ADB_NO_SHIZUKU, 0);
                }
                return;
            }
            String ip = getLocalWifiIp();
            if ("0.0.0.0".equals(ip) || !hasActiveWifiTransport()) {
                Log.w(TAG, "ADB requested by Mac, but phone Wi-Fi is not connected (ip=" + ip + ")");
                applyEndpoint("0.0.0.0", 0, false, true);
                if (bleClipboardServer != null) {
                    bleClipboardServer.notifyAdbResult(BleClipboardServer.STATUS_ADB_NO_WIFI, 0);
                }
                return;
            }
            Log.i(TAG, "ADB requested by Mac. Enabling adb_wifi via Shizuku...");
            enableAdbWifiViaShizuku();
            String freshIp = getLocalWifiIp();
            int port = awaitAdbPort(15, 300);
            applyEndpoint(freshIp, port, port > 0, true);
            if (bleClipboardServer != null) {
                byte status = (port > 0) ? BleClipboardServer.STATUS_ADB_OK : BleClipboardServer.STATUS_ADB_ERROR;
                bleClipboardServer.notifyAdbResult(status, port, freshIp);
            }
        });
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
            int currentVal = Settings.Global.getInt(getContentResolver(), "adb_wifi_enabled", 0);
            String shellCmd = (currentVal == 1 && queryAdbPortViaShizuku() == 0)
                    ? "settings put global adb_wifi_enabled 0; sleep 0.3; settings put global adb_wifi_enabled 1"
                    : "settings put global adb_wifi_enabled 1";
            IRemoteProcess process = service.newProcess(
                    new String[]{"sh", "-c", shellCmd},
                    null, null
            );
            int exitCode = process.waitFor();
            Log.i(TAG, "Executed '" + shellCmd + "' (exit code: " + exitCode + ")");
        } catch (Throwable t) {
            Log.e(TAG, "Error enabling adb_wifi via Shizuku", t);
        }
    }

    private boolean hasActiveWifiTransport() {
        try {
            ConnectivityManager cm = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
            if (cm == null) return !"0.0.0.0".equals(getLocalWifiIp());
            Network active = cm.getActiveNetwork();
            if (active != null) {
                NetworkCapabilities caps = cm.getNetworkCapabilities(active);
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    return true;
                }
            }
            for (Network net : cm.getAllNetworks()) {
                NetworkCapabilities caps = cm.getNetworkCapabilities(net);
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    return true;
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "Wi-Fi transport check failed", t);
        }
        return false;
    }

    public void enableAdbWifiAsync(Runnable onComplete) {
        ioExecutor.execute(() -> {
            enableAdbWifiViaShizuku();
            refreshEndpointAsync(true);
            if (onComplete != null) {
                handler.post(onComplete);
            }
        });
    }

    /**
     * Refreshes the local WiFi IP and checks wireless ADB port asynchronously.
     *
     * @param triggerBurst True to trigger an immediate 5-second BLE advertisement burst if port > 0
     */
    public void refreshEndpointAsync(boolean triggerBurst) {
        ioExecutor.execute(() -> {
            int isAdbWifiOn = Settings.Global.getInt(getContentResolver(), "adb_wifi_enabled", 0);
            String ip = getLocalWifiIp();
            int port = isAdbWifiOn == 1 ? awaitAdbPort(10, 400) : 0;
            applyEndpoint(ip, port, isAdbWifiOn == 1 && port > 0, triggerBurst);
        });
    }

    /** Polls Shizuku for the wireless ADB port; 0 when it never appears. */
    private int awaitAdbPort(int attempts, long delayMs) {
        for (int i = 0; i < attempts; i++) {
            int port = queryAdbPortViaShizuku();
            if (port > 0 || i == attempts - 1) return port;
            try {
                Thread.sleep(delayMs);
            } catch (InterruptedException ignored) {
            }
        }
        return 0;
    }

    /**
     * Publishes a resolved endpoint to the BLE beacon, the service state, the
     * tile and the ongoing notification. Must be called off the main thread.
     */
    private void applyEndpoint(String ip, int port, boolean adbWifiActive, boolean triggerBurst) {
        handler.post(() -> {
            currentIp = ip;
            currentPort = port;
            isAdbWifiActive = adbWifiActive;

            if (bleServer != null) {
                bleServer.setEndpoint(currentIp, currentPort);
                if (triggerBurst) {
                    bleServer.burstAdvertise(5000);
                }
            }
            if (stateListener != null) {
                stateListener.onEndpointChanged(currentIp, currentPort);
            }
            refreshSilentNotification();
            AdbTileService.requestListeningState(this);
        });
    }

    /** Reposts the ongoing status notification; the one place that refreshes it. */
    private void refreshSilentNotification() {
        if (notificationManager != null) {
            notificationManager.notify(NOTIF_ID, buildSilentNotification());
        }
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

    /** Mac's advertised computer name, or null before the first probe. */
    public String getMacDeviceName() {
        return macDeviceName;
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
        // Once the banner has fired the clip is no longer pending, even though
        // it stays staged until the Mac reconnects or sends another clip.
        return stagedMacHandoverClip != null && !stagedMacClipNotified;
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

    public void sendNotifFrameToMac(byte[] frame) {
        if (bleClipboardServer != null) {
            bleClipboardServer.sendNotifFrame(frame);
        }
    }

    public void onNotifListenerStateChanged(boolean connected) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(notifForwardingRequested && connected);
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
        if (httpPort == 0 && clipImageServer != null && notifForwardingRequested) {
            httpPort = clipImageServer.start();
        }
        root.put("httpPort", httpPort);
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

    private String getLocalWifiIp() {
        try {
            ConnectivityManager cm = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);
            if (cm != null) {
                for (Network net : cm.getAllNetworks()) {
                    NetworkCapabilities caps = cm.getNetworkCapabilities(net);
                    if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                        LinkProperties lp = cm.getLinkProperties(net);
                        if (lp != null) {
                            for (LinkAddress la : lp.getLinkAddresses()) {
                                InetAddress addr = la.getAddress();
                                if (addr instanceof Inet4Address && !addr.isLoopbackAddress()) {
                                    return addr.getHostAddress();
                                }
                            }
                        }
                    }
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "LinkProperties WiFi IP lookup failed", t);
        }
        try {
            String fallbackIp = null;
            Enumeration<NetworkInterface> en = NetworkInterface.getNetworkInterfaces();
            if (en != null) {
                while (en.hasMoreElements()) {
                    NetworkInterface intf = en.nextElement();
                    if (!intf.isUp() || intf.isLoopback()) continue;
                    String name = intf.getName();
                    if (name.startsWith("wlan") || name.startsWith("swlan")) {
                        Enumeration<InetAddress> enumIpAddr = intf.getInetAddresses();
                        if (enumIpAddr != null) {
                            while (enumIpAddr.hasMoreElements()) {
                                InetAddress inetAddress = enumIpAddr.nextElement();
                                if (!inetAddress.isLoopbackAddress() && inetAddress instanceof Inet4Address) {
                                    String host = inetAddress.getHostAddress();
                                    if ("wlan0".equals(name)) return host;
                                    if (fallbackIp == null) fallbackIp = host;
                                }
                            }
                        }
                    }
                }
            }
            if (fallbackIp != null) return fallbackIp;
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
                    new String[]{"sh", "-c", "getprop service.adb.tls.port; cat /proc/net/tcp6 /proc/net/tcp 2>/dev/null | grep ' 0A ' | grep ' 2000 '"},
                    null, null
            );

            BufferedReader reader = new BufferedReader(new InputStreamReader(new FileInputStream(process.getInputStream().getFileDescriptor())));
            String line;
            boolean firstLine = true;
            while ((line = reader.readLine()) != null) {
                line = line.trim();
                if (firstLine) {
                    firstLine = false;
                    if (line.matches("\\d+")) {
                        int propPort = Integer.parseInt(line);
                        if (propPort > 1024 && propPort != 51114) {
                            reader.close();
                            return propPort;
                        }
                    }
                    if (!line.contains(":")) continue;
                }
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
        } else {
            refreshEndpointAsync(false);
        }
        return START_STICKY;
    }

    private void syncImageServerState() {
        if (clipImageServer == null || clipboardMonitor == null) return;
        boolean needImageServer = clipboardMonitor.isSyncClipboardImagesEnabled()
                || clipboardMonitor.isAutoSyncScreenshotsEnabled()
                || notifForwardingRequested;
        int portBefore = clipImageServer.isRunning() ? clipImageServer.getPort() : 0;
        if (needImageServer && !clipImageServer.isRunning()) {
            clipImageServer.start();
        } else if (!needImageServer && clipImageServer.isRunning()) {
            clipImageServer.stop();
        }
        int portAfter = clipImageServer.isRunning() ? clipImageServer.getPort() : 0;
        // The listener binds an ephemeral port; tell the Mac when it changes.
        if (portAfter != portBefore) {
            broadcastNotifConfigIfSubscribed();
        }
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
