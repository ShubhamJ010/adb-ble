package in.sj010.adbble.ble;

import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGattDescriptor;
import android.util.Log;

import java.util.UUID;

final class BleClipboardServerRequests {
    private final BleClipboardServerGattState state;
    private final BleClipboardServerDispatch dispatch;

    BleClipboardServerRequests(BleClipboardServerGattState state,
                               BleClipboardServerDispatch dispatch) {
        this.state = state;
        this.dispatch = dispatch;
    }

    void handleDeviceDisconnected(BluetoothDevice device) {
        if (device != null && device.equals(state.connectedDevice)) state.connectedDevice = null;
        state.handler.removeCallbacks(state.staleLinkWatchdog);
        dispatch.dropPendingReads(device);
        if (dispatch.clearSubscriptionsFor(device) && state.notifSubscriptionListener != null) {
            state.notifSubscriptionListener.onNotifSubscriptionChanged(false);
        }
        state.dropPrepared(device);
        Log.i(BleClipboardServerGattState.TAG, "Device disconnected: " + (device != null ? device.getAddress() : "null"));
        if (state.connectionStateListener != null) {
            state.connectionStateListener.onDisconnected(device);
        }
    }
    byte[] readCharacteristicPayload(UUID uuid) {
        if (BleClipboardServerGattState.CHAR_HISTORY_UUID.equals(uuid)) {
            return state.history.getPageCbor(0L, 0L, 0, Long.MAX_VALUE, Long.MAX_VALUE);
        }
        if (BleClipboardServerGattState.CHAR_CONTROL_UUID.equals(uuid)) {
            return BleClipboardServerDispatch.buildAdbControlPayload(
                    state.lastAdbStatus, state.lastAdbPort, state.lastAdbIp);
        }
        if (BleClipboardServerGattState.CHAR_IMAGE_UUID.equals(uuid)) {
            return state.lastImagePayload != null ? state.lastImagePayload : new byte[]{0x00};
        }
        if (BleClipboardServerGattState.CHAR_NOTIF_UUID.equals(uuid)) {
            return state.notifConfigProvider != null ? state.notifConfigProvider.getNotifConfigCbor() : new byte[0];
        }
        if (BleClipboardServerGattState.CHAR_TELEMETRY_UUID.equals(uuid)) {
            return state.telemetryProvider != null ? state.telemetryProvider.getTelemetryCbor() : new byte[0];
        }
        return new byte[0];
    }
    void handleAdbWrite(BluetoothDevice device, byte[] value) {
        if (value == null || value.length == 0 || state.adbCommandListener == null) return;
        Log.i(BleClipboardServerGattState.TAG, "ADB command 0x" + String.format("%02x", value[0])
                + " received on CB04 from " + (device != null ? device.getAddress() : "unknown"));
        state.adbCommandListener.onAdbCommand(value);
    }
    void handleImageWrite(BluetoothDevice device, byte[] value) {
        if (value == null || value.length == 0) return;
        if (value[0] == 0x02) {
            Log.i(BleClipboardServerGattState.TAG, "Image push port requested by Mac on CB05");
            if (state.imagePushRequestedListener != null) {
                state.imagePushRequestedListener.onImagePushRequested(device);
            }
        } else if (value[0] == 0x04 && value.length >= 2) {
            boolean enabled = value[1] != 0x00;
            Log.i(BleClipboardServerGattState.TAG, "Screenshot auto-sync toggled via CB05 -> " + enabled);
            if (state.screenshotSyncToggleListener != null) {
                state.handler.post(() -> state.screenshotSyncToggleListener.onScreenshotSyncToggled(enabled));
            }
        } else if (value[0] == 0x05 && value.length >= 2) {
            boolean enabled = value[1] != 0x00;
            Log.i(BleClipboardServerGattState.TAG, "Clipboard image sync toggled via CB05 -> " + enabled);
            if (state.clipboardImageSyncToggleListener != null) {
                state.handler.post(() -> state.clipboardImageSyncToggleListener.onClipboardImageSyncToggled(enabled));
            }
        }
    }
    /** Closes the GATT server and drops all per-device state. Returns true if one was open. */
    boolean closeServer() {
        synchronized (state) {
            boolean hadServer = state.gattServer != null;
            if (hadServer) {
                try {
                    state.gattServer.close();
                } catch (RuntimeException e) {
                    Log.w(BleClipboardServerGattState.TAG, "GATT server close failed", e);
                }
                state.gattServer = null;
            }
            state.charLatest = null;
            state.charHistory = null;
            state.charControl = null;
            state.charImage = null;
            state.charNotif = null;
            state.charTelemetry = null;
            state.subscribedClipDevices.clear();
            state.subscribedControlDevices.clear();
            state.subscribedImageDevices.clear();
            state.subscribedNotifDevices.clear();
            state.subscribedTelemetryDevices.clear();
            state.deviceMtus.clear();
            state.clearPrepared();
            state.handler.removeCallbacks(state.staleLinkWatchdog);
            dispatch.dropPendingReads(null);
            state.connectedDevice = null;
            state.lastMacContact = 0;
            return hadServer;
        }
    }
    static BluetoothGattDescriptor cccd() {
        return new BluetoothGattDescriptor(
                BleClipboardServerGattState.CLIENT_CONFIG_DESC_UUID,
                BluetoothGattDescriptor.PERMISSION_READ | BluetoothGattDescriptor.PERMISSION_WRITE
        );
    }
}
