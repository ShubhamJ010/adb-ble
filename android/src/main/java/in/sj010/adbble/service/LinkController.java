package in.sj010.adbble.service;

import in.sj010.adbble.ble.BleAdbServer;
import in.sj010.adbble.ble.BleClipboardServer;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.transfer.FsServer;
import in.sj010.adbble.usage.UsageTracker;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.content.Context;
import android.os.Build;
import android.os.Handler;
import android.util.Log;

import java.util.concurrent.ExecutorService;

/** Owns link, pairing, handover staging, forwarding gate and media state. */
final class LinkController {
    final Context context;
    final Handler handler;
    final ExecutorService handoverExecutor;
    private final LinkNotificationPresenter notifications;

    ClipboardController clipboard;
    private TransferController transfer;
    private EndpointController endpoint;
    private TelemetryController telemetry;
    SystemController system;

    volatile boolean isMacConnected = false;
    volatile String macDeviceName = null;
    volatile boolean notifForwardingRequested = false;

    final LinkPairing pairing = new LinkPairing();
    final LinkFrames frames = new LinkFrames(this);
    final LinkHandover handover = new LinkHandover(this);

    LinkController(Context context, Handler handler, ExecutorService handoverExecutor,
                   LinkNotificationPresenter notifications) {
        this.context = context;
        this.handler = handler;
        this.handoverExecutor = handoverExecutor;
        this.notifications = notifications;
    }

    void bind(ClipboardController clipboard, TransferController transfer, EndpointController endpoint,
              TelemetryController telemetry, SystemController system) {
        this.clipboard = clipboard;
        this.transfer = transfer;
        this.endpoint = endpoint;
        this.telemetry = telemetry;
        this.system = system;
    }

    boolean isMacConnected() {
        return isMacConnected;
    }

    String macDeviceName() {
        return macDeviceName;
    }

    void setNotifForwardingRequested(boolean requested) {
        notifForwardingRequested = requested;
    }

    void installConnectionListener() {
        BleClipboardServer ble = clipboard.ble();
        if (ble == null) return;
        ble.setConnectionStateListener(new BleClipboardServer.OnConnectionStateListener() {
            @Override
            public void onConnected(BluetoothDevice device) {
                handleMacConnected(device);
            }

            @Override
            public void onDisconnected(BluetoothDevice device) {
                handleMacDisconnected();
            }
        });
    }

    void setMacDeviceName(String name) {
        if (name == null) return;
        String trimmed = name.trim();
        if (trimmed.isEmpty()) return;
        if (trimmed.length() > 32) trimmed = trimmed.substring(0, 32);
        if (trimmed.equals(macDeviceName)) return;
        macDeviceName = trimmed;
        Log.i(AdbBleService.TAG, "Mac identified as " + macDeviceName);
        notifications.refreshSilentNotification();
        notifications.requestTileUpdateIfChanged();
    }

    void applyForwardingGate(boolean listenerConnected) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(notifForwardingRequested && isMacConnected && listenerConnected);
        }
    }

    void handleNotifSubscription(boolean hasSubs) {
        if (!hasSubs) {
            notifForwardingRequested = false;
        }
        applyForwardingGate(true);
        transfer.servers.syncImageServerState();
        if (hasSubs && isMacConnected) {
            UsageTracker usage = telemetry.usageTracker();
            if (usage != null) usage.refreshIfStale();
        }
    }

    void restartPassiveBeaconIfEnabled() {
        BleAdbServer ble = system.bleServer();
        if (ble == null) return;
        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt != null && bt.isEnabled()) {
            ble.startPassiveBeacon();
        }
    }

    void handleMacDisconnected() {
        isMacConnected = false;
        pairing.reset();
        endpoint.onLinkDropped();
        handover.setScrcpyLive(false);
        if (system.macMediaNotifier() != null) system.macMediaNotifier().cancel();
        if (system.handoverNotifications() != null) system.handoverNotifications().cancelStream();
        notifForwardingRequested = false;
        // Crash guard: a dropped Mac never leaves a file port open.
        FsServer fs = transfer.servers.fsServer();
        if (fs != null) fs.stop();
        clipboard.clearOfflineGuard();
        if (telemetry.monitor() != null) {
            telemetry.monitor().stop();
        }
        if (clipboard.monitor() != null) {
            clipboard.setMacConnected(false);
        }
        if (transfer.servers.l2capServer() != null) {
            transfer.servers.l2capServer().stop();
        }
        transfer.servers.syncImageServerState();
        restartPassiveBeaconIfEnabled();
        handover.fireStagedHandoverIfFresh();
        notifications.refreshSilentNotification();
        notifications.requestTileUpdateIfChanged();
    }

    void handleMacConnected(BluetoothDevice device) {
        isMacConnected = true;
        pairing.reset();
        String deviceName = null;
        try {
            deviceName = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                    ? device.getAlias() : device.getName();
        } catch (SecurityException ignored) {
        }
        if (deviceName != null && !deviceName.trim().isEmpty()) {
            setMacDeviceName(deviceName);
        }
        handover.onMacConnected();
        BleAdbServer ble = system.bleServer();
        if (ble != null) {
            // GATT link is active: stop 0xADB0 beacon advertising to save BLE radio power.
            ble.stopAdvertising();
        }
        if (telemetry.monitor() != null) {
            telemetry.monitor().start();
        }
        if (clipboard.monitor() != null) {
            clipboard.setMacConnected(true);
        }
        clipboard.rehookClipboardMonitorIfNeeded();
        transfer.servers.syncImageServerState();
        endpoint.refreshEndpointAsync(true);
        // Mac awake & connected: clear any pending handover banners.
        if (system.handoverNotifications() != null) {
            system.handoverNotifications().cancel();
        }
        Log.i(AdbBleService.TAG, "Mac connected, cleared handover notification");
        notifications.refreshSilentNotification();
        notifications.requestTileUpdateIfChanged();
    }

    void resetLinkOnBluetoothOff() {
        isMacConnected = false;
        pairing.reset();
        endpoint.onLinkDropped();
        handover.setScrcpyLive(false);
        notifForwardingRequested = false;
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(false);
        }
    }
}
