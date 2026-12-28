package in.sj010.adbble.ble;

import in.sj010.adbble.adb.AdbWifi;
import in.sj010.adbble.clipboard.ClipItem;
import in.sj010.adbble.clipboard.ClipboardHistory;
import in.sj010.adbble.transfer.HttpAuth;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothGattServer;
import android.bluetooth.BluetoothGattServerCallback;
import android.bluetooth.BluetoothStatusCodes;
import android.bluetooth.BluetoothGattService;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothProfile;
import android.content.Context;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.Executor;
import java.util.function.BooleanSupplier;

/**
 * Hosts a BLE GATT server for Clipboard synchronization.
 * Service UUID: ADBB0000-CB00-4400-8000-ADB0CB000001
 * Char Latest:  ADBB0000-CB01-4400-8000-ADB0CB000001 (Read, Notify)
 * Char History: ADBB0000-CB02-4400-8000-ADB0CB000001 (Read)
 * Char Write:   ADBB0000-CB03-4400-8000-ADB0CB000001 (Write)
 */
abstract class BleClipboardServerReads extends BleClipboardServerWrites {
    void dispatchSubscriptionChange(BluetoothDevice device, SubscriptionChange change) {
        if (change.notifyNotifSub && notifSubscriptionListener != null) {
            final boolean finalSubs = change.hasNotifSubsNow;
            handler.post(() -> notifSubscriptionListener.onNotifSubscriptionChanged(finalSubs));
        }
        if (change.notifyImageSub && imageSubscriptionListener != null) {
            handler.post(() -> imageSubscriptionListener.onImageSubscribed(device));
        }
        if (change.notifyClipSub && clipSubscriptionListener != null) {
            handler.post(() -> clipSubscriptionListener.onClipSubscribed(device));
        }
        if (change.notifyTelemetrySub && telemetrySubscriptionListener != null) {
            handler.post(() -> telemetrySubscriptionListener.onTelemetrySubscribed(device));
        }
    }
    synchronized void handleMtuChanged(BluetoothDevice device, int mtu) {
        Log.i(TAG, "MTU changed for " + (device != null ? device.getAddress() : "null") + " -> " + mtu);
        if (device != null) deviceMtus.put(device, mtu);
    }
    void handleCharacteristicRead(BluetoothDevice device, int requestId, int offset,
                                          BluetoothGattCharacteristic characteristic) {
        noteMacContact(device);
        if (!isAuthorized()) {
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, offset, null);
            return;
        }
        UUID uuid = characteristic.getUuid();
        if (CHAR_LATEST_UUID.equals(uuid)) {
            handleClipRead(device, requestId, offset);
            return;
        }
        byte[] fullData = readCharacteristicPayload(uuid);
        if (offset > fullData.length) {
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null);
            return;
        }
        byte[] slice = Arrays.copyOfRange(fullData, offset, fullData.length);
        gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, slice);
    }
    void handleDescriptorWrite(BluetoothDevice device, int requestId,
                                       BluetoothGattDescriptor descriptor, boolean responseNeeded,
                                       int offset, byte[] value) {
        noteMacContact(device);
        if (!isAuthorized()) {
            if (responseNeeded) {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, offset, null);
            }
            return;
        }
        if (!CLIENT_CONFIG_DESC_UUID.equals(descriptor.getUuid())) {
            if (responseNeeded) {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            }
            return;
        }
        Set<BluetoothDevice> targetSet = subscriptionSetFor(descriptor);
        boolean enable = Arrays.equals(value, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE);
        UUID parentUuid = descriptor.getCharacteristic() != null
                ? descriptor.getCharacteristic().getUuid() : null;
        SubscriptionChange change = applySubscriptionChange(device, targetSet, enable, parentUuid);
        dispatchSubscriptionChange(device, change);
        if (responseNeeded) {
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
        }
    }
    void handleExecuteWrite(BluetoothDevice device, int requestId, boolean execute) {
        Log.i(TAG, "onExecuteWrite called: execute=" + execute
                + " device=" + (device != null ? device.getAddress() : "null"));
        if (!isAuthorized()) {
            takePrepared(device, false, new UUID[1]);
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, 0, null);
            return;
        }
        UUID[] outUuid = new UUID[1];
        byte[] data = takePrepared(device, execute, outUuid);
        if (data != null) {
            if (CHAR_NOTIF_UUID.equals(outUuid[0])) {
                dispatchNotifCommand(device, data);
            } else {
                dispatchClipboardPayload(data);
            }
        }
        gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null);
    }
    void handleConnectionStateChange(BluetoothDevice device, int status, int newState) {
        Log.i(TAG, "onConnectionStateChange: device=" + (device != null ? device.getAddress() : "null")
                + " status=" + status + " newState=" + newState);
        if (newState == BluetoothProfile.STATE_DISCONNECTED) {
            handleDeviceDisconnected(device);
        } else if (newState == BluetoothProfile.STATE_CONNECTED) {
            handleDeviceConnected(device);
        }
    }
    public void setConnectionStateListener(OnConnectionStateListener listener) {
        this.connectionStateListener = listener;
    }
    public synchronized void stop() {
        startRetryCount = 0;
        handler.removeCallbacksAndMessages(null);
        if (closeServer()) {
            Log.i(TAG, "BLE Clipboard GATT server stopped");
        }
    }
    public synchronized boolean hasNotifSubscribers() {
        return !subscribedNotifDevices.isEmpty();
    }
}
