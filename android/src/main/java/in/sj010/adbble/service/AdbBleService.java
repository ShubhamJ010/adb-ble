package in.sj010.adbble.service;

import in.sj010.adbble.IdlePool;
import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.transfer.ShareStore;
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
import android.util.Log;

import java.io.InputStream;
import java.util.List;
import java.util.concurrent.ExecutorService;

/**
 * Background foreground service managing ADB wireless port detection,
 * BLE beacon bursts, and bidirectional BLE clipboard synchronization.
 *
 * Thin lifecycle/routing shell. Business logic lives in the collaborators
 * wired in {@link #onCreate()}.
 */
public class AdbBleService extends Service {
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
    static final String SERVICE_PREFS = "adbble_prefs";
    static final String KEY_LEGACY_CHANNEL_CLEANUP = "legacy_channel_cleanup_v1";
    static final String KEY_LEGACY_LINK_CHANNEL_CLEANUP = "legacy_link_channel_cleanup_v1";
    static final String KEY_LEGACY_HIDDEN_CHANNEL_CLEANUP = "legacy_hidden_channel_cleanup_v1";
    static final String KEY_CLIP_RETENTION_HOURS = "clip_retention_hours";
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

    public static AdbBleService getInstance() {
        return sInstance;
    }

    Handler mainHandler() {
        return handler;
    }

    LinkController linkController() { return link; }
    ClipboardController clipboardController() { return clipboard; }
    TransferController transferController() { return transfer; }
    EndpointController endpointController() { return endpoint; }

    @Override
    public void onCreate() {
        super.onCreate();
        sInstance = this;
        system = new SystemController(this, handler, ioExecutor);
        linkNotifications = new LinkNotificationPresenter(this, new LinkNotificationPresenter.Host() {
            @Override
            public Handler handler() { return AdbBleService.this.handler; }

            @Override
            public NotificationManager notificationManager() {
                return system.notificationManager();
            }

            @Override
            public boolean isMacConnected() {
                return link.isMacConnected();
            }

            @Override
            public boolean isMacAdbConnected() {
                return endpoint.isMacAdbConnected();
            }

            @Override
            public boolean isAdbWifiActive() {
                return endpoint.isAdbWifiActive();
            }

            @Override
            public int currentPort() {
                return endpoint.currentPort();
            }

            @Override
            public String macDeviceName() {
                return link.macDeviceName();
            }

            @Override
            public String clipSyncHint() {
                return clipboard.clipSyncHint();
            }

            @Override
            public ShareStore shareStore() {
                return transfer.shareStore();
            }

            @Override
            public boolean incomingActive() {
                return transfer.uploads.isIncomingActive();
            }

            @Override
            public long incomingReceived() {
                return transfer.uploads.incomingReceived();
            }

            @Override
            public long incomingTotal() {
                return transfer.uploads.incomingTotal();
            }

            @Override
            public HandoverNotifications handoverNotifications() {
                return system.handoverNotifications();
            }
        });
        link = new LinkController(this, handler, handoverExecutor, linkNotifications);
        clipboard = new ClipboardController(this, ioExecutor, handoverExecutor, linkNotifications);
        transfer = new TransferController(this, handler, ioExecutor, linkNotifications);
        endpoint = new EndpointController(handler, ioExecutor, linkNotifications);
        telemetry = new TelemetryController(this, ioExecutor);
        notificationCommands = new NotificationCommandRouter(this, ioExecutor, handoverExecutor);
        apkInstall = new ApkInstallHandler(ioExecutor, clipboard);

        system.bind(link, clipboard, transfer, endpoint, telemetry, linkNotifications);
        link.bind(clipboard, transfer, endpoint, telemetry, system);
        clipboard.bind(link, transfer, endpoint, telemetry, system);
        transfer.bind(link, clipboard, endpoint, system);
        endpoint.bind(link, clipboard, transfer, telemetry, system, apkInstall);
        telemetry.bind(link, clipboard, endpoint, notificationCommands);
        notificationCommands.bind(link, clipboard, endpoint, telemetry, system);

        if (!system.initCore()) return;
        system.initBeaconsAndReceivers();
        clipboard.initClipboardServer();
        transfer.initTransferServers();
        transfer.installFsTransferListener();
        telemetry.init();
        clipboard.startBle();
        clipboard.initClipboardMonitor();
        streamIntents = new StreamIntentHandler(this, new StreamIntentHandler.Host() {
            @Override
            public boolean isMacConnected() {
                return link.isMacConnected();
            }

            @Override
            public void sendStreamOpened() {
                link.frames.sendStreamOpened();
            }

            @Override
            public void sendStreamDismissed() {
                link.frames.sendStreamDismissed();
            }

            @Override
            public void requestShizukuPermissionFlow() {
                system.requestShizukuPermissionFlow();
            }

            @Override
            public void burstAdvertise() {
                if (system.bleServer() != null) {
                    system.bleServer().burstAdvertise(5_000L);
                }
            }

            @Override
            public void cancelHandoverStream() {
                if (system.handoverNotifications() != null) {
                    system.handoverNotifications().cancelStream();
                }
            }

            @Override
            public String storedPairToken() {
                return link.pairing.storedPairToken();
            }

            @Override
            public byte[] pendingPairProof() {
                return link.pairing.pendingPairProof();
            }

            @Override
            public void storePairToken(String token, byte[] tokenBytes) {
                link.pairing.storePairToken(token, tokenBytes);
            }

            @Override
            public void setMacPaired(boolean paired) {
                link.pairing.setMacPaired(paired);
            }
        });
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && ACTION_STREAM_OPEN.equals(intent.getAction())) {
            streamIntents.openStreamFromNotification(intent);
            return START_STICKY;
        }
        if (intent != null && ACTION_COPY_LINK.equals(intent.getAction())) {
            streamIntents.copyStreamLink(intent);
            return START_STICKY;
        }
        if (intent != null && ACTION_MAC_MEDIA_CMD.equals(intent.getAction())) {
            link.frames.sendMacMediaCommand(intent.getStringExtra(EXTRA_MAC_MEDIA_CMD));
            return START_STICKY;
        }
        boolean handledSetupExtra = intent != null && streamIntents.applySetupExtras(intent);
        if (intent != null && (ACTION_FORCE_STOP_RESTART.equals(intent.getAction())
                || ACTION_RESTART.equals(intent.getAction()))) {
            Log.i(TAG, "Restart action received, force stopping and restarting...");
            SystemController.forceStopAndRestart(this);
            return START_NOT_STICKY;
        }
        boolean handledAction = intent != null && applyStateAction(intent);
        if (!handledAction && !handledSetupExtra && link.isMacConnected()) {
            endpoint.refreshEndpointAsync(false);
        }
        return START_STICKY;
    }

    /** Action-only intents from tiles, share sheets and other apps. */
    private boolean applyStateAction(Intent intent) {
        String action = intent.getAction();
        if (action == null) return false;
        if (ACTION_REQUEST_SHIZUKU_PERM.equals(action)) system.requestShizukuPermissionFlow();
        else if (ACTION_STAGE_SHARE.equals(action)) transfer.stagePendingShare();
        else if (ACTION_CANCEL_SHARE.equals(action)) ServiceIo.runOnIo(ioExecutor, transfer::cancelShare);
        else if (ACTION_CANCEL_INCOMING.equals(action)) transfer.uploads.cancel(transfer.servers);
        else if ("SET_CLIP".equals(action)) clipboard.pull.setClipText(intent.getStringExtra("text"));
        else if (action.endsWith("SET_CLIP_IMAGE")) clipboard.pull.applyClipImage(intent);
        else if (action.endsWith("SET_AUTO_SYNC_SCREENSHOTS")) {
            clipboard.pull.applyAutoSyncScreenshots(intent.getBooleanExtra("enabled", false));
        } else return false;
        return true;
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

    public boolean isMacConnected() {
        return link != null && link.isMacConnected();
    }

    /** True when wireless ADB is active with a valid port and Mac is connected to it. */
    public boolean isAdbConnected() {
        return endpoint != null && endpoint.isAdbConnected();
    }

    /** Mac computer name, learned from the GATT name handshake or cached device alias. */
    public String getMacDeviceName() {
        return link != null ? link.macDeviceName() : null;
    }

    public void sendMacMediaCommand(String cmd) {
        if (link != null) link.frames.sendMacMediaCommand(cmd);
    }

    public void onDeviceNotificationsChanged() {
        if (telemetry != null) telemetry.onDeviceNotificationsChanged();
    }

    public void onNotifListenerStateChanged(boolean connected) {
        if (system != null) system.onNotifListenerStateChanged(connected);
    }

    public void sendNotifFrameToMac(byte[] frame) {
        if (link != null) link.frames.sendFrameToMac(frame);
    }

    public UsageTracker getUsageTracker() {
        return telemetry != null ? telemetry.usageTracker() : null;
    }

    public void broadcastNotifConfigIfSubscribed() {
        if (endpoint != null) endpoint.broadcastNotifConfigIfSubscribed();
    }

    public boolean pushClipToMac(String text, int origin) {
        return clipboard != null && clipboard.manual.pushClipToMac(text, origin);
    }

    /** Called by the reader once it holds the clip, or with null when it failed. */
    public void completeFreshClip(long pullId, String text) {
        if (clipboard != null) clipboard.pull.completeFreshClip(pullId, text);
    }

    public static void forceStopAndRestart(Context context) {
        SystemController.forceStopAndRestart(context);
    }

    public static boolean isAutoCopySharedImageEnabled(Context context) {
        return SystemController.isAutoCopySharedImageEnabled(context);
    }

    public static void relaunchClipSyncActivity(Context context, Intent intent) {
        ClipboardManual.relaunchClipSyncActivity(context, intent);
    }

    public static void pushManualShare(Context context, List<ShareStore.Input> inputs) {
        TransferController.pushManualShare(context, inputs);
    }

    public static void pushManualImage(Context context, InputStream openedStream, Uri uri,
                                       String mimeType, boolean isShare) {
        ClipboardImageTransfer.pushManualImage(context, openedStream, uri, mimeType, isShare);
    }

    public static void queueOfflineClip(Context context, String text, int origin) {
        ClipboardManual.queueOfflineClip(context, text, origin);
    }
}
