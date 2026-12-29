package in.sj010.adbble.service;

import in.sj010.adbble.R;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.os.Build;
import android.util.Log;

abstract class AdbBleServiceForwardingInit extends AdbBleServiceClipRoutes {
    void loadPairToken(android.content.SharedPreferences prefs) {
        String savedToken = prefs.getString(KEY_PAIR_TOKEN, null);
        if (savedToken != null && savedToken.matches(PAIR_TOKEN_PATTERN)) {
            storedPairToken = savedToken;
            storedPairTokenBytes = hexToBytes(savedToken);
        }
    }
    void handleNotifSubscription(boolean hasSubs) {
        if (!hasSubs) {
            notifForwardingRequested = false;
        }
        applyForwardingGate(true);
        syncImageServerState();
        if (hasSubs && isMacConnected) {
            usageTracker.refreshIfStale();
        }
    }
    void installTelemetryAndNotifListeners() {
        telemetryMonitor = new DeviceTelemetryMonitor(this);
        telemetryMonitor.setHeavyExecutor(ioExecutor);
        telemetryMonitor.setListener(payload -> {
            if (bleClipboardServer != null) {
                bleClipboardServer.notifyTelemetry(payload);
            }
        });
        bleClipboardServer.setTelemetryProvider(() -> telemetryMonitor.toCborBytes());
        bleClipboardServer.setTelemetrySubscriptionListener(device -> runOnIo(() -> {
            if (telemetryMonitor != null) {
                telemetryMonitor.emitForSubscriber();
            }
        }));
        bleClipboardServer.setNotifConfigProvider(this::buildNotifConfigCbor);
        bleClipboardServer.setNotifSubscriptionListener(this::handleNotifSubscription);
        bleClipboardServer.setNotifCommandListener((device, opcode, body) -> handleNotifCommand(opcode, body));
    }
    void restartPassiveBeaconIfEnabled() {
        if (bleServer == null) return;
        BluetoothAdapter bt = BluetoothAdapter.getDefaultAdapter();
        if (bt != null && bt.isEnabled()) {
            bleServer.startPassiveBeacon();
        }
    }
    void fireStagedHandoverIfFresh() {
        // Mac sleep / disconnected: hand the staged clip over if it is fresh (< 15 min).
        String staged = stagedMacHandoverClip;
        long clipAge = System.currentTimeMillis() - lastMacClipReceivedAt;
        if (staged != null && !stagedMacClipNotified && clipAge < 15 * 60 * 1000) {
            stagedMacClipNotified = true;
            handoverExecutor.execute(() -> postHandoverNotification(staged));
            Log.i(TAG, "Mac disconnected on sleep -> fired handover notification");
        }
    }
    void handleMacDisconnected() {
        isMacConnected = false;
        macPaired = false;
        pendingPairProof = null;
        isMacAdbConnected = false;
        setScrcpyLive(false);
        if (macMediaNotifier != null) macMediaNotifier.cancel();
        if (handoverNotifications != null) handoverNotifications.cancelStream();
        notifForwardingRequested = false;
        // Crash guard: a dropped Mac never leaves a file port open.
        if (fsServer != null) fsServer.stop();
        offlineClipGuardUntilMs = 0L;
        if (telemetryMonitor != null) {
            telemetryMonitor.stop();
        }
        if (clipboardMonitor != null) {
            clipboardMonitor.setMacConnected(false);
        }
        if (l2capAssetServer != null) {
            l2capAssetServer.stop();
        }
        syncImageServerState();
        restartPassiveBeaconIfEnabled();
        fireStagedHandoverIfFresh();
        refreshSilentNotification();
        requestTileUpdateIfChanged();
    }
    void handleMacConnected(BluetoothDevice device) {
        isMacConnected = true;
        macPaired = false;
        pendingPairProof = null;
        String deviceName = null;
        try {
            deviceName = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
                    ? device.getAlias() : device.getName();
        } catch (SecurityException ignored) {}
        if (deviceName != null && !deviceName.trim().isEmpty()) {
            setMacDeviceName(deviceName);
        }
        stagedMacHandoverClip = null;
        if (bleServer != null) {
            // GATT link is active: stop 0xADB0 beacon advertising to save BLE radio power.
            bleServer.stopAdvertising();
        }
        if (telemetryMonitor != null) {
            telemetryMonitor.start();
        }
        if (clipboardMonitor != null) {
            clipboardMonitor.setMacConnected(true);
        }
        rehookClipboardMonitorIfNeeded();
        syncImageServerState();
        refreshEndpointAsync(true);
        // Mac awake & connected: clear any pending handover banners.
        if (handoverNotifications != null) {
            handoverNotifications.cancel();
        }
        Log.i(TAG, "Mac connected, cleared handover notification");
        refreshSilentNotification();
        requestTileUpdateIfChanged();
    }
}
