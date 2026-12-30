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
    final AdbCommandHandler commands;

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
        this.commands = new AdbCommandHandler(this, handler, ioExecutor, notifications);
    }

    void bind(LinkController link, ClipboardController clipboard, TransferController transfer,
              TelemetryController telemetry, SystemController system, ApkInstallHandler apkInstall) {
        this.link = link;
        this.clipboard = clipboard;
        this.transfer = transfer;
        this.telemetry = telemetry;
        this.system = system;
        commands.bind(link, transfer, system, apkInstall);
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

    /** Updates Mac ADB connection state; returns true when it changed. */
    boolean setMacAdbConnected(boolean connected) {
        if (isMacAdbConnected == connected) return false;
        isMacAdbConnected = connected;
        return true;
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

}
