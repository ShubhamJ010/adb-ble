package in.sj010.adbble.adb;

import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.ble.LinkNotificationPresenter;
import in.sj010.adbble.ble.LinkPairing;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.notify.AdbPortNotifications;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.protocol.CborCodec;
import in.sj010.adbble.transfer.HttpAuth;
import in.sj010.adbble.usage.UsageTracker;

import android.content.Context;
import android.os.Handler;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.atomic.AtomicBoolean;

/** Owns ADB endpoint state, snapshot publishing, notif config and CB04 routes. */
public final class EndpointController {
    /** Narrow dependency surface required by ADB endpoint/command handling. */
    public interface Host {
        Context context();

        boolean isMacConnected();

        BleClipboardServer ble();

        ClipboardHistory history();

        BleAdbServer bleServer();

        AdbWifi adbWifi();

        AdbPortNotifications adbPortNotifications();

        UsageTracker usageTracker();

        LinkPairing pairing();

        int ensureHttpPort();

        int l2capPsm();

        void handleStorageCommand(byte opcode);

        void notifyShareManifest();

        void installApkFromTransfer(byte[] payload);

        void setScrcpyLive(boolean live);
    }

    private final Handler handler;
    private final ExecutorService ioExecutor;
    private final LinkNotificationPresenter notifications;
    private final Host host;
    public final AdbCommandHandler commands;

    private final AtomicBoolean refreshInFlight = new AtomicBoolean(false);
    private final AtomicBoolean refreshQueued = new AtomicBoolean(false);
    private volatile byte lastPublishedStatus = -1;
    private volatile String lastPublishedIp = null;
    private volatile int lastPublishedPort = -1;
    private volatile int currentPort = 0;
    private volatile String currentIp = "0.0.0.0";
    private volatile boolean isAdbWifiActive = false;
    private volatile boolean isMacAdbConnected = false;

    public EndpointController(Handler handler, ExecutorService ioExecutor,
                              LinkNotificationPresenter notifications, Host host) {
        this.handler = handler;
        this.ioExecutor = ioExecutor;
        this.notifications = notifications;
        this.host = host;
        this.commands = new AdbCommandHandler(this, handler, ioExecutor, notifications, host);
    }

    /** True when wireless ADB is active with a valid port and Mac is connected to it. */
    public boolean isAdbConnected() {
        return isMacAdbConnected && isAdbWifiActive && currentPort > 0;
    }

    public boolean isMacAdbConnected() {
        return isMacAdbConnected;
    }

    public boolean isAdbWifiActive() {
        return isAdbWifiActive;
    }

    public int currentPort() {
        return currentPort;
    }

    public void onLinkDropped() {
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

        BleClipboardServer ble = host.ble();
        if ((endpointChanged || showStatusPrompt) && ble != null) {
            ble.notifyAdbResult(snap.status, snap.port, snap.ip);
        }

        handler.post(() -> {
            boolean wasAdbConnected = isMacAdbConnected;
            currentIp = snap.ip;
            currentPort = snap.port;
            isAdbWifiActive = snap.isActive();
            if (!isAdbWifiActive) {
                isMacAdbConnected = false;
            }

            BleAdbServer bleServer = host.bleServer();
            if (bleServer != null) {
                bleServer.setEndpoint(currentIp, currentPort);
            }
            // Port display was removed from the UI: only the rare Shizuku prompt remains.
            AdbPortNotifications portNotifications = host.adbPortNotifications();
            if (portNotifications != null) {
                if (showStatusPrompt) {
                    portNotifications.onStatusPrompt(snap.status);
                } else if (snap.status == AdbWifi.STATUS_READY || snap.status == AdbWifi.STATUS_ACTIVE) {
                    portNotifications.clearPrompt();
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
    public void refreshEndpointAsync(boolean force) {
        if (!force && !host.isMacConnected()) {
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
                    AdbWifi.Snapshot snap = host.adbWifi().resolveSnapshot(true);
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
        root.put("httpPort", host.ensureHttpPort());
        root.put("httpToken", HttpAuth.token(host.context()));
        root.put("psm", host.l2capPsm());
        NotificationForwarder nf = NotificationForwarder.getInstance();
        root.put("dnd", nf != null ? nf.getCurrentDndFilter() : 1);
        UsageTracker usage = host.usageTracker();
        root.put("maxApps", usage != null ? usage.getMaxTopApps() : UsageTracker.DEFAULT_MAX_TOP_APPS);
        ClipboardHistory history = host.history();
        root.put("clipRetentionHours", history != null
                ? history.getRetentionHours() : ClipboardHistory.DEFAULT_RETENTION_HOURS);
        return root;
    }

    private java.util.List<Map<String, Object>> collectAppMaps(Map<String, Object> root) {
        java.util.List<Map<String, Object>> appMaps = new java.util.ArrayList<>();
        UsageTracker usage = host.usageTracker();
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
    public void broadcastNotifConfig() {
        BleClipboardServer ble = host.ble();
        if (ble != null) {
            ble.sendNotifFrame(CborCodec.encodeFrame((byte) 0x20, buildNotifConfigMap()));
        }
    }

    public void broadcastNotifConfigIfSubscribed() {
        BleClipboardServer ble = host.ble();
        if (ble != null && ble.hasNotifSubscribers()) {
            broadcastNotifConfig();
        }
    }

    public byte[] buildNotifConfigCbor() {
        return CborCodec.encode(buildNotifConfigMap());
    }
}
