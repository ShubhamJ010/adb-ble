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
abstract class AdbBleServiceHostState extends Service   {
    static final String TAG = "AdbBleService";
    static final String CHANNEL_ID = "adb_link_channel_v3";
    static final String HANDOVER_CHANNEL_ID = "handover_channel";
    static final int NOTIF_ID = 1001;
    /** Below this a Mac -> phone PUT is metadata; no progress card. */
    static final long INCOMING_CARD_MIN_BYTES = 256 * 1024;
    /** CB06 opcode: Mac sends its computer name once per GATT connection. */
    static final byte NOTIF_OP_MAC_NAME = 0x17;
    /** CB06: Mac offers a LAN HTTP stream of a local video (url/title/pos/mime). */
    static final byte NOTIF_OP_STREAM_OFFER = 0x18;
    /** CB06: Mac withdraws a stream offer. */
    static final byte NOTIF_OP_STREAM_CANCEL = 0x19;
    /** CB06: Mac Now Playing state mirror (track/artist/playing/pos/dur/ts or clear). */
    static final byte NOTIF_OP_MAC_MEDIA = 0x1A;
    /** CB06 opcode: Mac sends its phone->Mac WebDAV endpoint (ip/port/user/pass). */
    static final byte NOTIF_OP_MAC_SHARE = 0x1B;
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
    static final byte ADB_OP_PAIR = 0x07;
    /** CB04 opcodes: Mac opens (or wakes) and closes the storage file server (ADR-007). */
    static final byte FS_OP_START = 0x08;
    static final byte FS_OP_STOP = 0x09;
    /** CB04 opcode: Mac asks whether a share batch is waiting (ADR-008). */
    static final byte SHARE_OP_MANIFEST = 0x0A;
    /** CB04 opcode: Mac asks to install an APK the transfer layer just PUT. */
    static final byte INSTALL_OP_APK = 0x0B;
    /** CB04 opcode: Mac reports whether scrcpy mirror stream is live (0x01) or off (0x00). */
    static final byte MIRROR_OP_STATE = 0x0C;
    /** Cancel action on the ongoing card, only while a share is waiting. */
    public static final String ACTION_CANCEL_SHARE = "in.sj010.adbble.CANCEL_SHARE";
    /** Cancel action while the Mac is pushing: aborts the PUT body here. */
    public static final String ACTION_CANCEL_INCOMING = "in.sj010.adbble.CANCEL_INCOMING";
    /** Starts the service when a Share Sheet batch lands while it is stopped. */
    static final String ACTION_STAGE_SHARE = "in.sj010.adbble.STAGE_SHARE";
    static final int FS_NOTIF_ID = 1002;
    static final String KEY_PAIR_TOKEN = "pair_token_v1";
    static final String EXTRA_PAIR_TOKEN = "pair_token";
    /** Setup asks the Android app to surface Shizuku's Allow dialog over ADB. */
    static final String EXTRA_REQUEST_SHIZUKU = "request_shizuku";
    /** Triggers a short balanced beacon burst right after install/update. */
    public static final String EXTRA_FAST_ADVERTISE = "fast_advertise";
    static final String PAIR_TOKEN_PATTERN = "[0-9a-f]{16}";
    public static final String ACTION_FORCE_STOP_RESTART = "in.sj010.adbble.FORCE_STOP_RESTART";
    public static final String ACTION_RESTART = "in.sj010.adbble.RESTART";
    public static final String ACTION_REQUEST_SHIZUKU_PERM = "in.sj010.adbble.REQUEST_SHIZUKU_PERM";
    static final int SHIZUKU_PERM_REQUEST_CODE = 1001;
    static AdbBleService sInstance;
    abstract AdbBleService self();
    NotificationManager notificationManager;
    AdbWifi adbWifi;
    AdbPortNotifications adbPortNotifications;
    HandoverNotifications handoverNotifications;
    MacMediaNotifier macMediaNotifier;
    final Handler handler = new Handler(Looper.getMainLooper());
    /** Handover work runs off the BLE binder thread: a Shizuku grant can block. */
    final ExecutorService handoverExecutor = IdlePool.fixed(1);
    /** Bounded pool for blocking Shizuku/socket work (never one thread per event). */
    final ExecutorService ioExecutor = IdlePool.fixed(3);
    /** Shared by the HTTP + L2CAP asset transports; created in onCreate. */
    AssetStore assetStore;
    ContentObserver settingsObserver;
    BleAdbServer bleServer;
    BroadcastReceiver bluetoothReceiver;
    BroadcastReceiver packageInstallReceiver;
    static volatile String sPendingOfflineClip = null;
    static volatile int sPendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
    private static final Object sPendingImageLock = new Object();
    static PendingRawImage sPendingImageRequest = null;
    static PendingRawImage takePendingImageRequest() {
        synchronized (sPendingImageLock) {
            PendingRawImage req = sPendingImageRequest;
            sPendingImageRequest = null;
            return req;
        }
    }
    static void queuePendingImageRequest(PendingRawImage request) {
        synchronized (sPendingImageLock) {
            if (sPendingImageRequest != null) {
                closeQuietly(sPendingImageRequest.openedStream);
            }
            sPendingImageRequest = request;
        }
    }
    static void clearPendingImageRequest() {
        synchronized (sPendingImageLock) {
            if (sPendingImageRequest != null) {
                closeQuietly(sPendingImageRequest.openedStream);
                sPendingImageRequest = null;
            }
        }
    }
    static void closeQuietly(InputStream is) {
        if (is == null) return;
        try {
            is.close();
        } catch (Throwable ignored) {
        }
    }
    ClipboardHistory clipboardHistory;
    ClipboardMonitor clipboardMonitor;
    BleClipboardServer bleClipboardServer;
    /** Explicit manual (tile/share) clip waiting for the Mac to come online. */
    volatile String pendingOfflineClip = null;
    volatile ClipItem pendingOfflineClipItem = null;
    volatile int pendingOfflineClipOrigin = ClipItem.ORIGIN_TILE;
    volatile long offlineClipGuardUntilMs = 0L;
    private final Object offlineImageLock = new Object();
    Object offlineImageLock() { return offlineImageLock; }
    PendingImage pendingOfflineImage = null;
    final AtomicLong pullSeq = new AtomicLong();
    volatile long activePullId = 0L;
    /** Answer for a parked CB01 read; null when no Tier 2 read is in flight. */
    volatile Runnable pendingPullAnswer;
    /** One-line hint on the ongoing card when a pull had no read path. */
    volatile String clipSyncHint;
    volatile long lastClipHintAt = 0L;
    ClipImageServer clipImageServer;
    FsServer fsServer;
    ShareStore shareStore;
    /** Mac -> phone PUT progress mirrored onto the ongoing card (no queue, no thread). */
    volatile boolean incomingActive;
    volatile long incomingReceived;
    volatile long incomingTotal;
    volatile boolean incomingAppShare;
    /** Files of one Mac share land as separate PUTs; one banner follows the quiet gap. */
    final java.util.concurrent.atomic.AtomicInteger receivedBurstCount =
            new java.util.concurrent.atomic.AtomicInteger();
    volatile String receivedBurstName;
    /** Share Sheet inputs queued before the service process existed. */
    private static final Object sPendingShareLock = new Object();
    static List<ShareStore.Input> sPendingShareInputs = null;
    static List<ShareStore.Input> takePendingShareInputs() {
        synchronized (sPendingShareLock) {
            List<ShareStore.Input> queued = sPendingShareInputs;
            sPendingShareInputs = null;
            return queued;
        }
    }
    static void queuePendingShareInputs(List<ShareStore.Input> inputs) {
        synchronized (sPendingShareLock) {
            sPendingShareInputs = new ArrayList<>(inputs);
        }
    }
    static void clearPendingShareInputs() {
        synchronized (sPendingShareLock) {
            sPendingShareInputs = null;
        }
    }
    final TransferRoutes transferRoutes = new TransferRoutes();
    UsageTracker usageTracker;
    L2capAssetServer l2capAssetServer;
    DeviceTelemetryMonitor telemetryMonitor;
    ConnectivityManager connectivityManager;
    ConnectivityManager.NetworkCallback wifiCallback;
;
;
;
    volatile boolean notifForwardingRequested = false;
    volatile String stagedMacHandoverClip = null;
    volatile boolean stagedMacClipNotified = false;
    volatile long lastMacClipReceivedAt = 0;
    volatile boolean isMacConnected = false;
    /** True once this connection's Mac proved the stored pair token. */
    volatile boolean macPaired = false;
    volatile String storedPairToken = null;
    volatile byte[] storedPairTokenBytes = null;
    volatile byte[] pendingPairProof = null;
    volatile boolean isMacAdbConnected = false;
    volatile boolean isScrcpyLive = false;
    /** Computer name the Mac advertises in its BLE probe; null until first seen. */
    volatile String macDeviceName = null;
    volatile int currentPort = 0;
    volatile String currentIp = "0.0.0.0";
    volatile boolean isAdbWifiActive = false;
    /** Collapses overlapping refresh triggers (boot, Wi-Fi callback, Shizuku binder) into one run. */
    final java.util.concurrent.atomic.AtomicBoolean refreshInFlight = new java.util.concurrent.atomic.AtomicBoolean(false);
    final java.util.concurrent.atomic.AtomicBoolean refreshQueued = new java.util.concurrent.atomic.AtomicBoolean(false);
    static final String SERVICE_PREFS = "adbble_prefs";
    static final String KEY_LEGACY_CHANNEL_CLEANUP = "legacy_channel_cleanup_v1";
    static final String KEY_LEGACY_LINK_CHANNEL_CLEANUP = "legacy_link_channel_cleanup_v1";
    static final String KEY_LEGACY_HIDDEN_CHANNEL_CLEANUP = "legacy_hidden_channel_cleanup_v1";
    static final String KEY_CLIP_RETENTION_HOURS = "clip_retention_hours";
    static final String KEY_AUTO_COPY_SHARED_IMAGE = "auto_copy_shared_image";
    volatile byte lastPublishedStatus = -1;
    volatile String lastPublishedIp = null;
    volatile int lastPublishedPort = -1;
    volatile String lastTileStateKey = null;
    static final class PendingImage {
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
    static final class PendingRawImage {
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
}
