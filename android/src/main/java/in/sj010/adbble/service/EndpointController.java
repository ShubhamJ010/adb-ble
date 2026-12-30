package in.sj010.adbble.service;

import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.HttpAuth;
import in.sj010.adbble.usage.UsageTracker;

import android.os.Handler;
import android.util.Log;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicBoolean;

/** Owns ADB endpoint state, snapshot publishing, notif config and CB04 routes. */
final class EndpointController {
    private final Handler handler;
    private final ExecutorService ioExecutor;
    private final LinkNotificationPresenter notifications;

    private LinkController link;
    private ClipboardController clipboard;
    private TransferController transfer;
    private TelemetryController telemetry;
    private SystemController system;
    private ApkInstallHandler apkInstall;

    private final AtomicBoolean refreshInFlight = new AtomicBoolean(false);
    private final AtomicBoolean refreshQueued = new AtomicBoolean(false);
    private volatile byte lastPublishedStatus = -1;
    private volatile String lastPublishedIp = null;
    private volatile int lastPublishedPort = -1;
    private volatile int currentPort = 0;
    private volatile String currentIp = "0.0.0.0";
    private volatile boolean isAdbWifiActive = false;
    private volatile boolean isMacAdbConnected = false;

    EndpointController(Handler handler, ExecutorService ioExecutor,
                       LinkNotificationPresenter notifications) {
        this.handler = handler;
        this.ioExecutor = ioExecutor;
        this.notifications = notifications;
    }

    void bind(LinkController link, ClipboardController clipboard, TransferController transfer,
              TelemetryController telemetry, SystemController system, ApkInstallHandler apkInstall) {
        this.link = link;
        this.clipboard = clipboard;
        this.transfer = transfer;
        this.telemetry = telemetry;
        this.system = system;
        this.apkInstall = apkInstall;
    }

    /** True when wireless ADB is active with a valid port and Mac is connected to it. */
    boolean isAdbConnected() {
        return isMacAdbConnected && isAdbWifiActive && currentPort > 0;
    }

    boolean isMacAdbConnected() {
        return isMacAdbConnected;
    }

    boolean isAdbWifiActive() {
        return isAdbWifiActive;
    }

    int currentPort() {
        return currentPort;
    }

    void onLinkDropped() {
        isMacAdbConnected = false;
    }

    /**
     * Publishes ADB status + endpoint to CB04, BLE beacon, service state,
     * tile and notifications only when state changed.
     */
    void publishSnapshot(AdbWifi.Snapshot snap, boolean showStatusPrompt) {
        boolean endpointChanged = snap.status != lastPublishedStatus
                || snap.port != lastPublishedPort
                || !java.util.Objects.equals(snap.ip, lastPublishedIp);
        lastPublishedStatus = snap.status;
        lastPublishedPort = snap.port;
        lastPublishedIp = snap.ip;

        if ((endpointChanged || showStatusPrompt) && clipboard.ble() != null) {
            clipboard.ble().notifyAdbResult(snap.status, snap.port, snap.ip);
        }

        handler.post(() -> {
            boolean wasAdbConnected = isMacAdbConnected;
            currentIp = snap.ip;
            currentPort = snap.port;
            isAdbWifiActive = snap.isActive();
            if (!isAdbWifiActive) {
                isMacAdbConnected = false;
            }

            if (system.bleServer() != null) {
                system.bleServer().setEndpoint(currentIp, currentPort);
            }
            // Port display was removed from the UI: only the rare Shizuku prompt remains.
            if (system.adbPortNotifications() != null) {
                if (showStatusPrompt) {
                    system.adbPortNotifications().onStatusPrompt(snap.status);
                } else if (snap.status == AdbWifi.STATUS_READY || snap.status == AdbWifi.STATUS_ACTIVE) {
                    system.adbPortNotifications().clearPrompt();
                }
            }
            if (wasAdbConnected != isMacAdbConnected) {
                notifications.refreshSilentNotification();
            }
            notifications.requestTileUpdateIfChanged();
        });
    }

    /**
     * Single-flight refresh of ADB capability, Wi-Fi IP, and port without
     * blocking on multi-second polling loops. Skips background probing while
     * the Mac is disconnected unless forced. Never bursts — beacon bursts are
     * owned by explicit service triggers (fast_advertise, Bluetooth-on).
     */
    void refreshEndpointAsync(boolean force) {
        if (!force && !link.isMacConnected()) {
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
                    AdbWifi.Snapshot snap = system.adbWifi().resolveSnapshot(true);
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

    Map<String, Object> buildNotifConfigMap() {
        Map<String, Object> root = new LinkedHashMap<>();
        root.put("apps", collectAppMaps(root));
        root.put("httpPort", transfer.servers.ensureHttpPort());
        root.put("httpToken", HttpAuth.token(system.service()));
        root.put("psm", transfer.servers.l2capPsm());
        NotificationForwarder nf = NotificationForwarder.getInstance();
        root.put("dnd", nf != null ? nf.getCurrentDndFilter() : 1);
        UsageTracker usage = telemetry.usageTracker();
        root.put("maxApps", usage != null ? usage.getMaxTopApps() : UsageTracker.DEFAULT_MAX_TOP_APPS);
        ClipboardHistory history = clipboard.history();
        root.put("clipRetentionHours", history != null
                ? history.getRetentionHours() : ClipboardHistory.DEFAULT_RETENTION_HOURS);
        return root;
    }

    private java.util.List<Map<String, Object>> collectAppMaps(Map<String, Object> root) {
        java.util.List<Map<String, Object>> appMaps = new java.util.ArrayList<>();
        UsageTracker usage = telemetry.usageTracker();
        if (usage != null) {
            usage.refreshIfStale();
            for (UsageTracker.AppEntry e : usage.getTopApps()) {
                appMaps.add(e.toCborMap());
            }
            root.put("usagePerm", usage.hasUsagePermission());
            root.put("notifPerm", usage.isNotificationAccessEnabled());
        } else {
            root.put("usagePerm", false);
            root.put("notifPerm", false);
        }
        return appMaps;
    }

    /** Pushes the current top-app/permission config to every subscribed Mac. */
    void broadcastNotifConfig() {
        if (clipboard.ble() != null) {
            clipboard.ble().sendNotifFrame(CborCodec.encodeFrame((byte) 0x20, buildNotifConfigMap()));
        }
    }

    void broadcastNotifConfigIfSubscribed() {
        if (clipboard.ble() != null && clipboard.ble().hasNotifSubscribers()) {
            broadcastNotifConfig();
        }
    }

    byte[] buildNotifConfigCbor() {
        return CborCodec.encode(buildNotifConfigMap());
    }

    /**
     * Triggered when the Mac writes an ADB command to GATT CB04:
     * 0x01 = enable/connect, 0x02 = refresh capability/port, 0x03 = disable,
     * 0x04 = Mac ADB connected feedback, 0x05 = Mac ADB disconnected feedback,
     * 0x06 = keepalive, 0x07 = pair token proof.
     */
    void handleAdbCommandFromMac(byte[] payload) {
        if (payload == null || payload.length == 0) return;
        byte opcode = payload[0];
        if (handleSimpleAdbCommand(opcode, payload)) return;
        if (!link.pairing.isMacAuthorized()) {
            Log.w(AdbBleService.TAG, "Ignoring CB04 0x" + String.format("%02x", opcode)
                    + ": this Android is paired to another Mac");
            return;
        }
        if (handlePostAuthAdbCommand(opcode, payload)) return;
        submitAdbOnDemandCommand(opcode);
    }

    private boolean handleSimpleAdbCommand(byte opcode, byte[] payload) {
        if (opcode == 0x06) {
            // Keepalive ping: the GATT server already acked it. No work, no thread hop.
            Log.d(AdbBleService.TAG, "BLE keepalive ping from Mac");
            return true;
        }
        if (opcode == AdbBleService.ADB_OP_PAIR) {
            link.pairing.verifyPairToken(payload);
            return true;
        }
        return false;
    }

    private boolean handlePostAuthAdbCommand(byte opcode, byte[] payload) {
        if (opcode == AdbBleService.FS_OP_START || opcode == AdbBleService.FS_OP_STOP) {
            transfer.servers.handleStorageCommand(opcode);
            return true;
        }
        if (opcode == AdbBleService.SHARE_OP_MANIFEST) {
            handler.post(transfer::notifyShareManifest);
            return true;
        }
        if (opcode == AdbBleService.INSTALL_OP_APK) {
            apkInstall.installApkFromTransfer(payload);
            return true;
        }
        if (opcode == AdbBleService.MIRROR_OP_STATE) {
            boolean live = payload.length >= 2 && payload[1] == 0x01;
            link.handover.setScrcpyLive(live);
            return true;
        }
        if (opcode == 0x04 || opcode == 0x05) {
            postAdbConnected(opcode == 0x04);
            return true;
        }
        return false;
    }

    private void postAdbConnected(boolean connected) {
        handler.post(() -> {
            if (isMacAdbConnected != connected) {
                isMacAdbConnected = connected;
                notifications.refreshSilentNotification();
            }
            notifications.requestTileUpdateIfChanged();
        });
    }

    private void submitAdbOnDemandCommand(byte opcode) {
        ioExecutor.execute(() -> {
            if (opcode == 0x02) {
                publishSnapshot(system.adbWifi().resolveSnapshot(true), true);
            } else if (opcode == 0x03) {
                disableAdbFromMac();
            } else if (opcode == 0x01) {
                enableAdbFromMac();
            }
        });
    }

    private void disableAdbFromMac() {
        // Explicit off: Mac disconnect and the end of an on-demand task.
        Log.i(AdbBleService.TAG, "ADB off requested by Mac; disabling adb_wifi");
        system.adbWifi().disableAdbWifiViaShizuku();
        publishSnapshot(system.adbWifi().resolveSnapshot(false), false);
    }

    private void enableAdbFromMac() {
        AdbWifi adbWifi = system.adbWifi();
        AdbWifi.Snapshot initial = adbWifi.resolveSnapshot(false);
        Log.i(AdbBleService.TAG, "ADB on-demand request: status=" + initial.status + " ip=" + initial.ip);
        if (initial.status != AdbWifi.STATUS_READY && initial.status != AdbWifi.STATUS_ACTIVE) {
            Log.w(AdbBleService.TAG, "ADB on-demand unavailable (status=" + initial.status + ")");
            publishSnapshot(initial, true);
            return;
        }
        Log.i(AdbBleService.TAG, "ADB on-demand: enabling adb_wifi via Shizuku");
        adbWifi.enableAdbWifiViaShizuku();
        String freshIp = adbWifi.getLocalWifiIp();
        if ("0.0.0.0".equals(freshIp) || !adbWifi.hasActiveWifiTransport()) {
            // adb_wifi was enabled above but Wi-Fi dropped; turn it back off so it never stays exposed.
            Log.w(AdbBleService.TAG, "ADB on-demand: no Wi-Fi address, disabling adb_wifi");
            adbWifi.disableAdbWifiViaShizuku();
            publishSnapshot(new AdbWifi.Snapshot(AdbWifi.STATUS_NO_WIFI, "0.0.0.0", 0), true);
            return;
        }
        int port = adbWifi.awaitAdbPort(6, 350);
        byte status = port > 0 ? AdbWifi.STATUS_ACTIVE : AdbWifi.STATUS_ERROR;
        Log.i(AdbBleService.TAG, "ADB on-demand endpoint " + freshIp + ":" + port + " (status=" + status + ")");
        // The Mac sent this over GATT, so it is already connected. No burst needed.
        publishSnapshot(new AdbWifi.Snapshot(status, freshIp, port), true);
    }
}
