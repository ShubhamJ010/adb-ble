package in.sj010.adbble.ble;

import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothProfile;
import android.util.Log;

import java.util.Arrays;
import java.util.Set;
import java.util.UUID;

final class BleClipboardServerReads {
    private final BleClipboardServerGattState state;
    private final BleClipboardServerDispatch dispatch;
    private final BleClipboardServerRequests requests;
    private final BleClipboardServerWrites writes;

    BleClipboardServerReads(BleClipboardServerGattState state,
                            BleClipboardServerDispatch dispatch,
                            BleClipboardServerRequests requests,
                            BleClipboardServerWrites writes) {
        this.state = state;
        this.dispatch = dispatch;
        this.requests = requests;
        this.writes = writes;
    }

    void dispatchSubscriptionChange(BluetoothDevice device, BleClipboardServerGattState.SubscriptionChange change) {
        if (change.notifyNotifSub && state.notifSubscriptionListener != null) {
            final boolean finalSubs = change.hasNotifSubsNow;
            state.handler.post(() -> state.notifSubscriptionListener.onNotifSubscriptionChanged(finalSubs));
        }
        if (change.notifyImageSub && state.imageSubscriptionListener != null) {
            state.handler.post(() -> state.imageSubscriptionListener.onImageSubscribed(device));
        }
        if (change.notifyClipSub && state.clipSubscriptionListener != null) {
            state.handler.post(() -> state.clipSubscriptionListener.onClipSubscribed(device));
        }
        if (change.notifyTelemetrySub && state.telemetrySubscriptionListener != null) {
            state.handler.post(() -> state.telemetrySubscriptionListener.onTelemetrySubscribed(device));
        }
    }
    void handleMtuChanged(BluetoothDevice device, int mtu) {
        synchronized (state) {
            Log.i(BleClipboardServerGattState.TAG, "MTU changed for " + (device != null ? device.getAddress() : "null") + " -> " + mtu);
            if (device != null) state.deviceMtus.put(device, mtu);
        }
    }
    void handleCharacteristicRead(BluetoothDevice device, int requestId, int offset,
                                  BluetoothGattCharacteristic characteristic) {
        dispatch.noteMacContact(device);
        if (!state.isAuthorized()) {
            state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, offset, null);
            return;
        }
        UUID uuid = characteristic.getUuid();
        if (BleClipboardServerGattState.CHAR_LATEST_UUID.equals(uuid)) {
            dispatch.handleClipRead(device, requestId, offset);
            return;
        }
        byte[] fullData = requests.readCharacteristicPayload(uuid);
        if (offset > fullData.length) {
            state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null);
            return;
        }
        byte[] slice = Arrays.copyOfRange(fullData, offset, fullData.length);
        state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, slice);
    }
    void handleDescriptorWrite(BluetoothDevice device, int requestId,
                               BluetoothGattDescriptor descriptor, boolean responseNeeded,
                               int offset, byte[] value) {
        dispatch.noteMacContact(device);
        if (!state.isAuthorized()) {
            if (responseNeeded) {
                state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, offset, null);
            }
            return;
        }
        if (!BleClipboardServerGattState.CLIENT_CONFIG_DESC_UUID.equals(descriptor.getUuid())) {
            if (responseNeeded) {
                state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            }
            return;
        }
        Set<BluetoothDevice> targetSet = writes.subscriptionSetFor(descriptor);
        boolean enable = Arrays.equals(value, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE);
        UUID parentUuid = descriptor.getCharacteristic() != null
                ? descriptor.getCharacteristic().getUuid() : null;
        BleClipboardServerGattState.SubscriptionChange change =
                writes.applySubscriptionChange(device, targetSet, enable, parentUuid);
        dispatchSubscriptionChange(device, change);
        if (responseNeeded) {
            state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
        }
    }
    void handleExecuteWrite(BluetoothDevice device, int requestId, boolean execute) {
        Log.i(BleClipboardServerGattState.TAG, "onExecuteWrite called: execute=" + execute
                + " device=" + (device != null ? device.getAddress() : "null"));
        if (!state.isAuthorized()) {
            state.takePrepared(device, false, new UUID[1]);
            state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, 0, null);
            return;
        }
        UUID[] outUuid = new UUID[1];
        byte[] data = state.takePrepared(device, execute, outUuid);
        if (data != null) {
            if (BleClipboardServerGattState.CHAR_NOTIF_UUID.equals(outUuid[0])) {
                dispatch.dispatchNotifCommand(device, data);
            } else {
                dispatch.dispatchClipboardPayload(data);
            }
        }
        state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null);
    }
    void handleConnectionStateChange(BluetoothDevice device, int status, int newState) {
        Log.i(BleClipboardServerGattState.TAG, "onConnectionStateChange: device=" + (device != null ? device.getAddress() : "null")
                + " status=" + status + " newState=" + newState);
        if (newState == BluetoothProfile.STATE_DISCONNECTED) {
            requests.handleDeviceDisconnected(device);
        } else if (newState == BluetoothProfile.STATE_CONNECTED) {
            dispatch.handleDeviceConnected(device);
        }
    }
    void stop() {
        synchronized (state) {
            state.startRetryCount = 0;
            state.handler.removeCallbacksAndMessages(null);
            if (requests.closeServer()) {
                Log.i(BleClipboardServerGattState.TAG, "BLE Clipboard GATT server stopped");
            }
        }
    }
    boolean hasNotifSubscribers() {
        synchronized (state) {
            return !state.subscribedNotifDevices.isEmpty();
        }
    }
}
