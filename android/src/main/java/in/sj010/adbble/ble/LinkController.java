package in.sj010.adbble.ble;

import in.sj010.adbble.notify.HandoverNotifications;
import in.sj010.adbble.notify.MacMediaNotifier;
import in.sj010.adbble.notify.NotificationForwarder;
import in.sj010.adbble.service.AdbBleService;
import in.sj010.adbble.transfer.FsServer;
import in.sj010.adbble.transfer.L2capAssetServer;
import in.sj010.adbble.usage.DeviceTelemetryMonitor;
import in.sj010.adbble.usage.UsageTracker;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.content.Context;
import android.os.Build;
import android.os.Handler;
import android.util.Log;

import java.util.concurrent.ExecutorService;

/** Owns link, pairing, handover staging, forwarding gate and media state. */
public final class LinkController {
    /** Narrow dependency surface required by BLE link lifecycle handling. */
    public interface Host {
        BleClipboardServer ble();

        BleAdbServer bleServer();

        MacMediaNotifier macMediaNotifier();

        HandoverNotifications handoverNotifications();

        FsServer fsServer();

        L2capAssetServer l2capServer();

        void syncImageServerState();

        void onLinkDropped();

        void refreshEndpointAsync(boolean force);

        void clearOfflineClip();

        void clearOfflineGuard();

        void applyMacClipText(String text);

        void setClipboardMacConnected(boolean connected);

        void rehookClipboardMonitorIfNeeded();

        DeviceTelemetryMonitor telemetryMonitor();

        UsageTracker usageTracker();
    }

    final Context context;
    final Handler handler;
    final ExecutorService handoverExecutor;
    private final LinkNotificationPresenter notifications;
    final Host host;

    volatile boolean isMacConnected = false;
    volatile String macDeviceName = null;
    volatile boolean notifForwardingRequested = false;

    public final LinkPairing pairing = new LinkPairing();
    public final LinkFrames frames = new LinkFrames(this);
    public final LinkHandover handover = new LinkHandover(this);

    public LinkController(Context context, Handler handler, ExecutorService handoverExecutor,
                          LinkNotificationPresenter notifications, Host host) {
        this.context = context;
        this.handler = handler;
        this.handoverExecutor = handoverExecutor;
        this.notifications = notifications;
        this.host = host;
    }

    /** Loads the persisted pairing token into {@link #pairing}. */
    public void loadPairToken() {
        pairing.loadPairToken(context.getSharedPreferences(
                AdbBleService.SERVICE_PREFS, Context.MODE_PRIVATE));
    }

    public boolean isMacConnected() {
        return isMacConnected;
    }

    public String macDeviceName() {
        return macDeviceName;
    }

    public void setNotifForwardingRequested(boolean requested) {
        notifForwardingRequested = requested;
    }

    public void installConnectionListener() {
        BleClipboardServer ble = host.ble();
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

    public void setMacDeviceName(String name) {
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

    public void applyForwardingGate(boolean listenerConnected) {
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(notifForwardingRequested && isMacConnected && listenerConnected);
        }
    }

    public void handleNotifSubscription(boolean hasSubs) {
        if (!hasSubs) {
            notifForwardingRequested = false;
        }
        applyForwardingGate(true);
        host.syncImageServerState();
        if (hasSubs && isMacConnected) {
            UsageTracker usage = host.usageTracker();
            if (usage != null) usage.refreshIfStale();
        }
    }

    void restartPassiveBeaconIfEnabled() {
        BleAdbServer ble = host.bleServer();
        if (ble == null) return;
        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt != null && bt.isEnabled()) {
            ble.startPassiveBeacon();
        }
    }

    void handleMacDisconnected() {
        isMacConnected = false;
        pairing.reset();
        host.onLinkDropped();
        handover.setScrcpyLive(false);
        MacMediaNotifier media = host.macMediaNotifier();
        if (media != null) media.cancel();
        HandoverNotifications handoverNotifs = host.handoverNotifications();
        if (handoverNotifs != null) handoverNotifs.cancelStream();
        notifForwardingRequested = false;
        // Crash guard: a dropped Mac never leaves a file port open.
        FsServer fs = host.fsServer();
        if (fs != null) fs.stop();
        host.clearOfflineGuard();
        DeviceTelemetryMonitor monitor = host.telemetryMonitor();
        if (monitor != null) {
            monitor.stop();
        }
        host.setClipboardMacConnected(false);
        L2capAssetServer l2cap = host.l2capServer();
        if (l2cap != null) {
            l2cap.stop();
        }
        host.syncImageServerState();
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
        BleAdbServer ble = host.bleServer();
        if (ble != null) {
            // GATT link is active: stop 0xADB0 beacon advertising to save BLE radio power.
            ble.stopAdvertising();
        }
        DeviceTelemetryMonitor monitor = host.telemetryMonitor();
        if (monitor != null) {
            monitor.start();
        }
        host.setClipboardMacConnected(true);
        host.rehookClipboardMonitorIfNeeded();
        host.syncImageServerState();
        host.refreshEndpointAsync(true);
        // Mac awake & connected: clear any pending handover banners.
        HandoverNotifications handoverNotifs = host.handoverNotifications();
        if (handoverNotifs != null) {
            handoverNotifs.cancel();
        }
        Log.i(AdbBleService.TAG, "Mac connected, cleared handover notification");
        notifications.refreshSilentNotification();
        notifications.requestTileUpdateIfChanged();
    }

    public void resetLinkOnBluetoothOff() {
        isMacConnected = false;
        pairing.reset();
        host.onLinkDropped();
        handover.setScrcpyLive(false);
        notifForwardingRequested = false;
        NotificationForwarder nf = NotificationForwarder.getInstance();
        if (nf != null) {
            nf.setForwardingEnabled(false);
        }
    }
}
