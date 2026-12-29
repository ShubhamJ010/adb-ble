package in.sj010.adbble.service;

import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.protocol.CborCodec;

import rikka.shizuku.Shizuku;

abstract class AdbBleServiceSnapshotPublisher extends AdbBleServiceSilentNotification {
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
    boolean syncL2capServerState() {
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
    /** Image HTTP port, starting the server when needed. 0 when it cannot run. */
    int imagePortOrStart() {
        if (clipImageServer == null) return 0;
        return clipImageServer.isRunning() ? clipImageServer.getPort() : clipImageServer.start();
    }
    /** Returns active service instance if running. */
    public static AdbBleService getInstance() {
        return sInstance;
    }
    // Outbound CB06 frames hop to handoverExecutor: callers run on the main
    // thread (service intents, MediaSession callbacks), and BLE sends must
    // not run there. Single thread keeps opened/dismissed/cmd order.
    void sendNotifFrame(byte opcode, java.util.Map<String, Object> body) {
        byte[] frame = CborCodec.encodeFrame(opcode, body);
        handoverExecutor.execute(() -> {
            if (bleClipboardServer == null || !isMacConnected) return;
            bleClipboardServer.sendNotifFrame(frame);
        });
    }
    /** One banner per finished Mac -> phone share, after the last file lands. */
    void flushReceivedNotification() {
        int count = receivedBurstCount.getAndSet(0);
        String path = receivedBurstName;
        receivedBurstName = null;
        if (count == 0 || path == null || handoverNotifications == null) return;
        handoverNotifications.postReceived(count, path, macDeviceName);
    }
}
