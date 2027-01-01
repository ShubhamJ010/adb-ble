package in.sj010.adbble.service;

import in.sj010.adbble.IdlePool;
import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.adb.EndpointController;
import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.ble.LinkController;
import in.sj010.adbble.ble.LinkNotificationPresenter;
import in.sj010.adbble.ble.LinkPairing;
import in.sj010.adbble.clipboard.ClipboardController;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.clipboard.ClipboardImageTransfer;
import in.sj010.adbble.clipboard.ClipboardManual;
import in.sj010.adbble.clipboard.ClipboardMonitor;
import in.sj010.adbble.notify.AdbPortNotifications;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.MacMediaNotifier;
import in.sj010.adbble.notify.NotificationCommandRouter;
import in.sj010.adbble.transfer.ApkInstallHandler;
import in.sj010.adbble.transfer.AssetStore;
import in.sj010.adbble.transfer.ClipImageServer;
import in.sj010.adbble.transfer.FsServer;
import in.sj010.adbble.transfer.L2capAssetServer;
import in.sj010.adbble.transfer.ShareStore;
import in.sj010.adbble.transfer.TransferController;
import in.sj010.adbble.transfer.TransferRoutes;
import in.sj010.adbble.usage.DeviceTelemetryMonitor;
import in.sj010.adbble.usage.TelemetryController;
import in.sj010.adbble.usage.UsageTracker;

import android.app.NotificationManager;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Binder;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;

import java.io.File;
import java.io.InputStream;
import java.util.List;
import java.util.concurrent.ExecutorService;

/**
 * Background foreground service managing ADB wireless port detection,
 * BLE beacon bursts, and bidirectional BLE clipboard synchronization.
 *
 * Thin lifecycle/composition root. Business logic lives in feature-package
 * collaborators wired with narrow Host interfaces in {@link #onCreate()}.
 */
public class AdbBleService extends Service {
    public static final String TAG = "AdbBleService";
    public static final String CHANNEL_ID = "adb_link_channel_v3";
    static final String HANDOVER_CHANNEL_ID = "handover_channel";
    public static final int NOTIF_ID = 1001;
    /** Below this a Mac -> phone PUT is metadata; no progress card. */
    public static final long INCOMING_CARD_MIN_BYTES = 256 * 1024;
    /** CB06 opcode: Mac sends its computer name once per GATT connection. */
    public static final byte NOTIF_OP_MAC_NAME = 0x17;
    /** CB06: Mac offers a LAN HTTP stream of a local video (url/title/pos/mime). */
    public static final byte NOTIF_OP_STREAM_OFFER = 0x18;
    /** CB06: Mac withdraws a stream offer. */
    public static final byte NOTIF_OP_STREAM_CANCEL = 0x19;
    /** CB06: Mac Now Playing state mirror (track/artist/playing/pos/dur/ts or clear). */
    public static final byte NOTIF_OP_MAC_MEDIA = 0x1A;
    /** CB06 opcode: Mac sends its phone->Mac WebDAV endpoint (ip/port/user/pass). */
    public static final byte NOTIF_OP_MAC_SHARE = 0x1B;
    public static final String ACTION_MAC_MEDIA_CMD = "in.sj010.adbble.MAC_MEDIA_CMD";
    public static final String ACTION_COPY_LINK = "in.sj010.adbble.COPY_LINK";
    public static final String EXTRA_COPY_LINK = "url";
    public static final String EXTRA_MAC_MEDIA_CMD = "cmd";
    /** CB06 frame: Mac media transport command (phone -> Mac). */
    public static final byte MSG_MAC_MEDIA_CMD = 0x0E;
    /** CB06 frame: stream offer opened on the phone (phone -> Mac). */
    public static final byte MSG_STREAM_OPENED = 0x0F;
    public static final byte MSG_EVENT_EMIT = 0x10;
    public static final String ACTION_STREAM_OPEN = "in.sj010.adbble.STREAM_OPEN";
    public static final String EXTRA_STREAM_URL = "url";
    public static final String EXTRA_STREAM_MIME = "mime";
    public static final String EXTRA_STREAM_POS = "pos";
    public static final String EXTRA_STREAM_TITLE = "stream_title";
    /** CB04 opcode: Mac proves it knows the pair token written over ADB at setup. */
    public static final byte ADB_OP_PAIR = 0x07;
    /** CB04 opcodes: Mac opens (or wakes) and closes the storage file server (ADR-007). */
    public static final byte FS_OP_START = 0x08;
    public static final byte FS_OP_STOP = 0x09;
    /** CB04 opcode: Mac asks whether a share batch is waiting (ADR-008). */
    public static final byte SHARE_OP_MANIFEST = 0x0A;
    /** CB04 opcode: Mac asks to install an APK the transfer layer just PUT. */
    public static final byte INSTALL_OP_APK = 0x0B;
    /** CB04 opcode: Mac reports whether scrcpy mirror stream is live (0x01) or off (0x00). */
    public static final byte MIRROR_OP_STATE = 0x0C;
    /** Cancel action on the ongoing card, only while a share is waiting. */
    public static final String ACTION_CANCEL_SHARE = "in.sj010.adbble.CANCEL_SHARE";
    /** Cancel action while the Mac is pushing: aborts the PUT body here. */
    public static final String ACTION_CANCEL_INCOMING = "in.sj010.adbble.CANCEL_INCOMING";
    /** Starts the service when a Share Sheet batch lands while it is stopped. */
    public static final String ACTION_STAGE_SHARE = "in.sj010.adbble.STAGE_SHARE";
    public static final int FS_NOTIF_ID = 1002;
    public static final String KEY_PAIR_TOKEN = "pair_token_v1";
    static final String EXTRA_PAIR_TOKEN = "pair_token";
    /** Setup asks the Android app to surface Shizuku's Allow dialog over ADB. */
    static final String EXTRA_REQUEST_SHIZUKU = "request_shizuku";
    /** Triggers a short balanced beacon burst right after install/update. */
    public static final String EXTRA_FAST_ADVERTISE = "fast_advertise";
    public static final String PAIR_TOKEN_PATTERN = "[0-9a-f]{16}";
    public static final String ACTION_FORCE_STOP_RESTART = "in.sj010.adbble.FORCE_STOP_RESTART";
    public static final String ACTION_RESTART = "in.sj010.adbble.RESTART";
    public static final String ACTION_REQUEST_SHIZUKU_PERM = "in.sj010.adbble.REQUEST_SHIZUKU_PERM";
    static final int SHIZUKU_PERM_REQUEST_CODE = 1001;
    public static final String SERVICE_PREFS = "adbble_prefs";
    static final String KEY_LEGACY_CHANNEL_CLEANUP = "legacy_channel_cleanup_v1";
    static final String KEY_LEGACY_LINK_CHANNEL_CLEANUP = "legacy_link_channel_cleanup_v1";
    static final String KEY_LEGACY_HIDDEN_CHANNEL_CLEANUP = "legacy_hidden_channel_cleanup_v1";
    public static final String KEY_CLIP_RETENTION_HOURS = "clip_retention_hours";
    static final String KEY_AUTO_COPY_SHARED_IMAGE = "auto_copy_shared_image";

    private static volatile AdbBleService sInstance;
    private final Handler handler = new Handler(Looper.getMainLooper());
    /** Handover work runs off the BLE binder thread: a Shizuku grant can block. */
    private final ExecutorService handoverExecutor = IdlePool.fixed(1);
    /** Bounded pool for blocking Shizuku/socket work (never one thread per event). */
    private final ExecutorService ioExecutor = IdlePool.fixed(3);

    private LinkNotificationPresenter linkNotifications;
    private StreamIntentHandler streamIntents;
    private SystemController system;
    private LinkController link;
    private ClipboardController clipboard;
    private TransferController transfer;
    private EndpointController endpoint;
    private TelemetryController telemetry;
    private NotificationCommandRouter notificationCommands;
    private ApkInstallHandler apkInstall;
    private ServiceStartRouter startRouter;

    public static AdbBleService getInstance() {
        return sInstance;
    }

    public Handler mainHandler() {
        return handler;
    }

    public ClipboardController clipboardController() { return clipboard; }
    public TransferController transferController() { return transfer; }

    @Override
    public void onCreate() {
        super.onCreate();
        sInstance = this;
        ServiceWiring wiring = new ServiceWiring();
        linkNotifications = wiring.linkNotifications();
        system = wiring.system();
        link = wiring.link();
        link.loadPairToken();
        clipboard = wiring.clipboard();
        transfer = wiring.transfer();
        apkInstall = new ApkInstallHandler(ioExecutor, clipboard);
        endpoint = wiring.endpoint();
        telemetry = wiring.telemetry();
        notificationCommands = wiring.notificationCommands();
        if (!system.initCore()) return;
        system.initBeaconsAndReceivers();
        clipboard.initClipboardServer();
        transfer.initTransferServers();
        transfer.installFsTransferListener();
        telemetry.init();
        clipboard.startBle();
        clipboard.initClipboardMonitor();
        streamIntents = wiring.streamIntents();
        startRouter = new ServiceStartRouter(this, ioExecutor, streamIntents, system,
                link, clipboard, transfer, endpoint);
    }

    /** Builds each collaborator with its narrow Host view over the service root. */
    private final class ServiceWiring {
        LinkNotificationPresenter linkNotifications() {
            return new LinkNotificationPresenter(AdbBleService.this, new LinkNotificationPresenter.Host() {
                @Override public Handler handler() { return AdbBleService.this.handler; }
                @Override public NotificationManager notificationManager() { return system != null ? system.notificationManager() : null; }
                @Override public boolean isMacConnected() { return link != null && link.isMacConnected(); }
                @Override public boolean isMacAdbConnected() { return endpoint != null && endpoint.isMacAdbConnected(); }
                @Override public boolean isAdbWifiActive() { return endpoint != null && endpoint.isAdbWifiActive(); }
                @Override public int currentPort() { return endpoint != null ? endpoint.currentPort() : 0; }
                @Override public String macDeviceName() { return link != null ? link.macDeviceName() : null; }
                @Override public String clipSyncHint() { return clipboard != null ? clipboard.clipSyncHint() : null; }
                @Override public ShareStore shareStore() { return transfer != null ? transfer.shareStore() : null; }
                @Override public boolean incomingActive() { return transfer != null && transfer.uploads.isIncomingActive(); }
                @Override public long incomingReceived() { return transfer != null ? transfer.uploads.incomingReceived() : 0L; }
                @Override public long incomingTotal() { return transfer != null ? transfer.uploads.incomingTotal() : 0L; }
                @Override public HandoverNotifications handoverNotifications() { return system != null ? system.handoverNotifications() : null; }
                @Override public void requestTileUpdate() { AdbTileService.requestListeningState(AdbBleService.this); }
            });
        }

        SystemController system() {
            return new SystemController(AdbBleService.this, handler, ioExecutor, new SystemController.Host() {
                @Override public boolean isMacConnected() { return link != null && link.isMacConnected(); }
                @Override public String macDeviceName() { return link != null ? link.macDeviceName() : null; }
                @Override public void resetLinkOnBluetoothOff() { link.resetLinkOnBluetoothOff(); }
                @Override public void applyForwardingGate(boolean listenerConnected) { link.applyForwardingGate(listenerConnected); }
                @Override public ClipboardHistory history() { return clipboard.history(); }
                @Override public BleClipboardServer ble() { return clipboard != null ? clipboard.ble() : null; }
                @Override public void clearOfflineGuard() { clipboard.clearOfflineGuard(); }
                @Override public void setClipboardMacConnected(boolean connected) { clipboard.setMacConnected(connected); }
                @Override public void rehookClipboardMonitorIfNeeded() { clipboard.rehookClipboardMonitorIfNeeded(); }
                @Override public void resetPrivilegedHook() { clipboard.resetPrivilegedHook(); }
                @Override public void ensureAppOpsPermissionAsync() { clipboard.ensureAppOpsPermissionAsync(); }
                @Override public void initShareStore() { transfer.initShareStore(); }
                @Override public AssetStore assetStore() { return transfer != null ? transfer.assetStore() : null; }
                @Override public L2capAssetServer l2capServer() { return transfer != null ? transfer.servers.l2capServer() : null; }
                @Override public void syncImageServerState() { transfer.servers.syncImageServerState(); }
                @Override public void refreshEndpointAsync(boolean force) { endpoint.refreshEndpointAsync(force); }
                @Override public void broadcastNotifConfig() { endpoint.broadcastNotifConfig(); }
                @Override public void broadcastNotifConfigIfSubscribed() { endpoint.broadcastNotifConfigIfSubscribed(); }
                @Override public DeviceTelemetryMonitor telemetryMonitor() { return telemetry != null ? telemetry.monitor() : null; }
                @Override public UsageTracker usageTracker() { return telemetry != null ? telemetry.usageTracker() : null; }
                @Override public void stopTelemetry() { if (telemetry != null) telemetry.stop(); }
                @Override public LinkNotificationPresenter notifications() { return linkNotifications; }
            });
        }

        LinkController link() {
            return new LinkController(AdbBleService.this, handler, handoverExecutor, linkNotifications, new LinkController.Host() {
                @Override public BleClipboardServer ble() { return clipboard != null ? clipboard.ble() : null; }
                @Override public BleAdbServer bleServer() { return system.bleServer(); }
                @Override public MacMediaNotifier macMediaNotifier() { return system.macMediaNotifier(); }
                @Override public HandoverNotifications handoverNotifications() { return system.handoverNotifications(); }
                @Override public FsServer fsServer() { return transfer.servers.fsServer(); }
                @Override public L2capAssetServer l2capServer() { return transfer.servers.l2capServer(); }
                @Override public void syncImageServerState() { transfer.servers.syncImageServerState(); }
                @Override public void onLinkDropped() { endpoint.onLinkDropped(); }
                @Override public void refreshEndpointAsync(boolean force) { endpoint.refreshEndpointAsync(force); }
                @Override public void clearOfflineClip() { clipboard.clearOfflineClip(); }
                @Override public void clearOfflineGuard() { clipboard.clearOfflineGuard(); }
                @Override public void applyMacClipText(String text) { if (clipboard.monitor() != null) clipboard.pull.applyMacClipText(text); }
                @Override public void setClipboardMacConnected(boolean connected) { if (clipboard.monitor() != null) clipboard.setMacConnected(connected); }
                @Override public void rehookClipboardMonitorIfNeeded() { clipboard.rehookClipboardMonitorIfNeeded(); }
                @Override public DeviceTelemetryMonitor telemetryMonitor() { return telemetry != null ? telemetry.monitor() : null; }
                @Override public UsageTracker usageTracker() { return telemetry != null ? telemetry.usageTracker() : null; }
            });
        }

        ClipboardController clipboard() {
            return new ClipboardController(AdbBleService.this, ioExecutor, handoverExecutor, linkNotifications, new ClipboardController.Host() {
                @Override public boolean isMacConnected() { return link.isMacConnected(); }
                @Override public boolean isMacAuthorized() { return link.pairing.isMacAuthorized(); }
                @Override public void handleClipReceived(String text) { link.handover.handleClipReceived(text); }
                @Override public void installConnectionListener() { link.installConnectionListener(); }
                @Override public void handleAdbCommand(byte[] payload) { endpoint.commands.handle(payload); }
                @Override public void registerShizukuHooks() { system.shizuku.register(); }
                @Override public void showToast(String message) { system.showToast(message); }
                @Override public void postImageNotification(File imageFile, String mimeType) { system.postImageNotification(imageFile, mimeType); }
                @Override public ClipImageServer clipImageServer() { return transfer.servers.clipImageServer(); }
                @Override public int assetPsmOrStart() { return transfer.servers.assetPsmOrStart(); }
                @Override public void sendImageServerReady(android.bluetooth.BluetoothDevice device) { transfer.servers.sendImageServerReady(device); }
                @Override public void syncImageServerState() { transfer.servers.syncImageServerState(); }
                @Override public UsageTracker usageTracker() { return telemetry != null ? telemetry.usageTracker() : null; }
            });
        }

        TransferController transfer() {
            return new TransferController(AdbBleService.this, handler, ioExecutor, linkNotifications, new TransferController.Host() {
                @Override public boolean isMacConnected() { return link.isMacConnected(); }
                @Override public BleClipboardServer ble() { return clipboard.ble(); }
                @Override public ClipboardMonitor monitor() { return clipboard.monitor(); }
                @Override public void registerClipboardRoutes(TransferRoutes routes) { clipboard.registerClipboardRoutes(routes); }
                @Override public NotificationManager notificationManager() { return system.notificationManager(); }
                @Override public void broadcastNotifConfigIfSubscribed() { endpoint.broadcastNotifConfigIfSubscribed(); }
                @Override public void showToast(String message) { system.showToast(message); }
            });
        }

        EndpointController endpoint() {
            return new EndpointController(handler, ioExecutor, linkNotifications, new EndpointController.Host() {
                @Override public Context context() { return AdbBleService.this; }
                @Override public boolean isMacConnected() { return link.isMacConnected(); }
                @Override public BleClipboardServer ble() { return clipboard.ble(); }
                @Override public ClipboardHistory history() { return clipboard.history(); }
                @Override public BleAdbServer bleServer() { return system.bleServer(); }
                @Override public AdbWifi adbWifi() { return system.adbWifi(); }
                @Override public AdbPortNotifications adbPortNotifications() { return system.adbPortNotifications(); }
                @Override public UsageTracker usageTracker() { return telemetry != null ? telemetry.usageTracker() : null; }
                @Override public LinkPairing pairing() { return link.pairing; }
                @Override public int ensureHttpPort() { return transfer.servers.ensureHttpPort(); }
                @Override public int l2capPsm() { return transfer.servers.l2capPsm(); }
                @Override public void handleStorageCommand(byte opcode) { transfer.servers.handleStorageCommand(opcode); }
                @Override public void notifyShareManifest() { transfer.notifyShareManifest(); }
                @Override public void installApkFromTransfer(byte[] payload) { apkInstall.installApkFromTransfer(payload); }
                @Override public void setScrcpyLive(boolean live) { link.handover.setScrcpyLive(live); }
            });
        }

        TelemetryController telemetry() {
            return new TelemetryController(AdbBleService.this, ioExecutor, new TelemetryController.Host() {
                @Override public boolean isMacConnected() { return link.isMacConnected(); }
                @Override public BleClipboardServer ble() { return clipboard.ble(); }
                @Override public byte[] buildNotifConfigCbor() { return endpoint.buildNotifConfigCbor(); }
                @Override public void handleNotifSubscription(boolean hasSubscribers) { link.handleNotifSubscription(hasSubscribers); }
                @Override public void handleNotifCommand(byte opcode, byte[] cborBody) { notificationCommands.handleNotifCommand(opcode, cborBody); }
            });
        }

        NotificationCommandRouter notificationCommands() {
            return new NotificationCommandRouter(AdbBleService.this, ioExecutor, handoverExecutor, new NotificationCommandRouter.Host() {
                @Override public UsageTracker usageTracker() { return telemetry.usageTracker(); }
                @Override public DeviceTelemetryMonitor telemetryMonitor() { return telemetry.monitor(); }
                @Override public ClipboardHistory history() { return clipboard.history(); }
                @Override public void clearHistoryAsync() { clipboard.clearHistoryAsync(); }
                @Override public void broadcastNotifConfig() { endpoint.broadcastNotifConfig(); }
                @Override public void grantNotifAndUsagePermissions() { system.shizuku.grantNotifAndUsagePermissions(); }
                @Override public void setNotifForwardingRequested(boolean requested) { link.setNotifForwardingRequested(requested); }
                @Override public void applyForwardingGate(boolean listenerConnected) { link.applyForwardingGate(listenerConnected); }
                @Override public String macDeviceName() { return link.macDeviceName(); }
                @Override public void setMacDeviceName(String name) { link.setMacDeviceName(name); }
                @Override public HandoverNotifications handoverNotifications() { return system.handoverNotifications(); }
                @Override public MacMediaNotifier macMediaNotifier() { return system.macMediaNotifier(); }
                @Override public BleAdbServer bleServer() { return system.bleServer(); }
            });
        }

        StreamIntentHandler streamIntents() {
            return new StreamIntentHandler(AdbBleService.this, new StreamIntentHandler.Host() {
                @Override public boolean isMacConnected() { return link.isMacConnected(); }
                @Override public void sendStreamOpened() { link.frames.sendStreamOpened(); }
                @Override public void sendStreamDismissed() { link.frames.sendStreamDismissed(); }
                @Override public void requestShizukuPermissionFlow() { system.shizuku.requestPermissionFlow(); }
                @Override public void burstAdvertise() { if (system.bleServer() != null) system.bleServer().burstAdvertise(5_000L); }
                @Override public void cancelHandoverStream() { if (system.handoverNotifications() != null) system.handoverNotifications().cancelStream(); }
                @Override public String storedPairToken() { return link.pairing.storedPairToken(); }
                @Override public byte[] pendingPairProof() { return link.pairing.pendingPairProof(); }
                @Override public void storePairToken(String token, byte[] tokenBytes) { link.pairing.storePairToken(token, tokenBytes); }
                @Override public void setMacPaired(boolean paired) { link.pairing.setMacPaired(paired); }
            });
        }
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (startRouter == null) return START_NOT_STICKY;
        return startRouter.handle(intent);
    }

    @Override
    public void onDestroy() {
        sInstance = null;
        system.unregisterAll();
        clipboard.stop();
        transfer.servers.stopServers();
        system.stop();
        clipboard.images.clearPendingOnDestroy();
        transfer.clearPending();
        handoverExecutor.shutdownNow();
        ioExecutor.shutdownNow();
        super.onDestroy();
    }

    public class LocalBinder extends Binder {
        public AdbBleService getService() {
            return AdbBleService.this;
        }
    }

    @Override
    public IBinder onBind(Intent intent) {
        return new LocalBinder();
    }

    public boolean isMacConnected() { return link != null && link.isMacConnected(); }
    public boolean isAdbConnected() { return endpoint != null && endpoint.isAdbConnected(); }
    public String getMacDeviceName() { return link != null ? link.macDeviceName() : null; }
    public void sendMacMediaCommand(String cmd) { if (link != null) link.frames.sendMacMediaCommand(cmd); }
    public void onDeviceNotificationsChanged() { if (telemetry != null) telemetry.onDeviceNotificationsChanged(); }
    public void onNotifListenerStateChanged(boolean connected) { if (system != null) system.onNotifListenerStateChanged(connected); }
    public void sendNotifFrameToMac(byte[] frame) { if (link != null) link.frames.sendFrameToMac(frame); }
    public UsageTracker getUsageTracker() { return telemetry != null ? telemetry.usageTracker() : null; }
    public void broadcastNotifConfigIfSubscribed() { if (endpoint != null) endpoint.broadcastNotifConfigIfSubscribed(); }
    public boolean pushClipToMac(String text, int origin) { return clipboard != null && clipboard.manual.pushClipToMac(text, origin); }
    public void completeFreshClip(long pullId, String text) { if (clipboard != null) clipboard.pull.completeFreshClip(pullId, text); }

    public static void forceStopAndRestart(Context context) { SystemController.forceStopAndRestart(context); }
    public static boolean isAutoCopySharedImageEnabled(Context context) { return SystemController.isAutoCopySharedImageEnabled(context); }
    public static void relaunchClipSyncActivity(Context context, Intent intent) { ClipboardManual.relaunchClipSyncActivity(context, intent); }
    public static void pushManualShare(Context context, List<ShareStore.Input> inputs) { TransferController.pushManualShare(context, inputs); }
    public static void pushManualImage(Context context, InputStream openedStream, Uri uri, String mimeType, boolean isShare) {
        ClipboardImageTransfer.pushManualImage(context, openedStream, uri, mimeType, isShare);
    }
    public static void queueOfflineClip(Context context, String text, int origin) { ClipboardManual.queueOfflineClip(context, text, origin); }
}
