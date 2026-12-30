package in.sj010.adbble.service;

import in.sj010.adbble.adb.AdbWifi;

import android.os.Handler;
import android.util.Log;

import java.util.concurrent.ExecutorService;

/** Handles CB04 ADB commands from the Mac: on-demand ADB, pairing, storage, share, APK install. */
final class AdbCommandHandler {
    private final EndpointController endpoint;
    private final Handler handler;
    private final ExecutorService ioExecutor;
    private final LinkNotificationPresenter notifications;

    private LinkController link;
    private TransferController transfer;
    private SystemController system;
    private ApkInstallHandler apkInstall;

    AdbCommandHandler(EndpointController endpoint, Handler handler, ExecutorService ioExecutor,
                      LinkNotificationPresenter notifications) {
        this.endpoint = endpoint;
        this.handler = handler;
        this.ioExecutor = ioExecutor;
        this.notifications = notifications;
    }

    void bind(LinkController link, TransferController transfer, SystemController system,
              ApkInstallHandler apkInstall) {
        this.link = link;
        this.transfer = transfer;
        this.system = system;
        this.apkInstall = apkInstall;
    }

    /**
     * Triggered when the Mac writes an ADB command to GATT CB04:
     * 0x01 = enable/connect, 0x02 = refresh capability/port, 0x03 = disable,
     * 0x04 = Mac ADB connected feedback, 0x05 = Mac ADB disconnected feedback,
     * 0x06 = keepalive, 0x07 = pair token proof.
     */
    void handle(byte[] payload) {
        if (payload == null || payload.length == 0) return;
        byte opcode = payload[0];
        if (handleSimple(opcode, payload)) return;
        if (!link.pairing.isMacAuthorized()) {
            Log.w(AdbBleService.TAG, "Ignoring CB04 0x" + String.format("%02x", opcode)
                    + ": this Android is paired to another Mac");
            return;
        }
        if (handlePostAuth(opcode, payload)) return;
        submitOnDemand(opcode);
    }

    private boolean handleSimple(byte opcode, byte[] payload) {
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

    private boolean handlePostAuth(byte opcode, byte[] payload) {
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
            if (endpoint.setMacAdbConnected(connected)) {
                notifications.refreshSilentNotification();
            }
            notifications.requestTileUpdateIfChanged();
        });
    }

    private void submitOnDemand(byte opcode) {
        ioExecutor.execute(() -> {
            if (opcode == 0x02) {
                endpoint.publishSnapshot(system.adbWifi().resolveSnapshot(true), true);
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
        endpoint.publishSnapshot(system.adbWifi().resolveSnapshot(false), false);
    }

    private void enableAdbFromMac() {
        AdbWifi adbWifi = system.adbWifi();
        AdbWifi.Snapshot initial = adbWifi.resolveSnapshot(false);
        Log.i(AdbBleService.TAG, "ADB on-demand request: status=" + initial.status + " ip=" + initial.ip);
        if (initial.status != AdbWifi.STATUS_READY && initial.status != AdbWifi.STATUS_ACTIVE) {
            Log.w(AdbBleService.TAG, "ADB on-demand unavailable (status=" + initial.status + ")");
            endpoint.publishSnapshot(initial, true);
            return;
        }
        Log.i(AdbBleService.TAG, "ADB on-demand: enabling adb_wifi via Shizuku");
        adbWifi.enableAdbWifiViaShizuku();
        String freshIp = adbWifi.getLocalWifiIp();
        if ("0.0.0.0".equals(freshIp) || !adbWifi.hasActiveWifiTransport()) {
            // adb_wifi was enabled above but Wi-Fi dropped; turn it back off so it never stays exposed.
            Log.w(AdbBleService.TAG, "ADB on-demand: no Wi-Fi address, disabling adb_wifi");
            adbWifi.disableAdbWifiViaShizuku();
            endpoint.publishSnapshot(new AdbWifi.Snapshot(AdbWifi.STATUS_NO_WIFI, "0.0.0.0", 0), true);
            return;
        }
        int port = adbWifi.awaitAdbPort(6, 350);
        byte status = port > 0 ? AdbWifi.STATUS_ACTIVE : AdbWifi.STATUS_ERROR;
        Log.i(AdbBleService.TAG, "ADB on-demand endpoint " + freshIp + ":" + port + " (status=" + status + ")");
        // The Mac sent this over GATT, so it is already connected. No burst needed.
        endpoint.publishSnapshot(new AdbWifi.Snapshot(status, freshIp, port), true);
    }
}
