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
abstract class BleClipboardServerGattCallbacks extends BleClipboardServerReads {
    void handleCharacteristicWrite(BluetoothDevice device, int requestId,
                                           BluetoothGattCharacteristic characteristic,
                                           boolean preparedWrite, boolean responseNeeded,
                                           int offset, byte[] value) {
        noteMacContact(device);
        UUID uuid = characteristic.getUuid();
        boolean isPreAuthControl = CHAR_CONTROL_UUID.equals(uuid)
                && value != null && value.length > 0
                && (value[0] == 0x06 || value[0] == 0x07);
        if (!isPreAuthControl && !isAuthorized()) {
            if (responseNeeded) {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, offset, null);
            }
            return;
        }
        Log.i(TAG, "onCharacteristicWriteRequest called: uuid=" + uuid + " preparedWrite=" + preparedWrite
                + " responseNeeded=" + responseNeeded + " offset=" + offset);
        boolean handled = dispatchCharacteristicWrite(device, uuid, preparedWrite, value);
        if (!responseNeeded) return;
        if (handled) {
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
        } else {
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
        }
    }
    final BluetoothGattServerCallback gattServerCallback = new BluetoothGattServerCallback() {
        @Override
        public void onConnectionStateChange(BluetoothDevice device, int status, int newState) {
            handleConnectionStateChange(device, status, newState);
        }

        @Override
        public void onCharacteristicReadRequest(BluetoothDevice device, int requestId, int offset,
                                                BluetoothGattCharacteristic characteristic) {
            handleCharacteristicRead(device, requestId, offset, characteristic);
        }

        @Override
        public void onCharacteristicWriteRequest(BluetoothDevice device, int requestId,
                                                 BluetoothGattCharacteristic characteristic,
                                                 boolean preparedWrite, boolean responseNeeded,
                                                 int offset, byte[] value) {
            handleCharacteristicWrite(device, requestId, characteristic, preparedWrite, responseNeeded, offset, value);
        }

        @Override
        public void onExecuteWrite(BluetoothDevice device, int requestId, boolean execute) {
            handleExecuteWrite(device, requestId, execute);
        }

        @Override
        public void onDescriptorReadRequest(BluetoothDevice device, int requestId, int offset,
                                            BluetoothGattDescriptor descriptor) {
            handleDescriptorRead(device, requestId, offset, descriptor);
        }

        @Override
        public void onDescriptorWriteRequest(BluetoothDevice device, int requestId,
                                             BluetoothGattDescriptor descriptor, boolean preparedWrite,
                                             boolean responseNeeded, int offset, byte[] value) {
            handleDescriptorWrite(device, requestId, descriptor, responseNeeded, offset, value);
        }

        @Override
        public void onMtuChanged(BluetoothDevice device, int mtu) {
            handleMtuChanged(device, mtu);
        }
    };
    public synchronized void start() {
        if (bluetoothManager == null) return;

        BluetoothAdapter adapter = bluetoothManager.getAdapter();
        if (adapter == null || !adapter.isEnabled()) {
            Log.w(TAG, "Bluetooth not ready, cannot start GATT server");
            return;
        }

        // Clean up any stale or orphaned GATT server before creating new one
        closeServer();

        try {
            gattServer = bluetoothManager.openGattServer(context, gattServerCallback);
            if (gattServer == null) {
                Log.e(TAG, "Failed to open GATT server");
                if (startRetryCount < 3 && adapter.isEnabled()) {
                    startRetryCount++;
                    Log.i(TAG, "Scheduling GATT server retry #" + startRetryCount);
                    handler.postDelayed(this::start, 1000);
                }
                return;
            }
            startRetryCount = 0;

            gattServer.addService(buildService());
            Log.i(TAG, "BLE Clipboard GATT server active with CB00 service");
        } catch (Throwable t) {
            Log.e(TAG, "Error starting GATT server", t);
        }
    }
    public synchronized boolean hasClipSubscribers() {
        return !subscribedClipDevices.isEmpty();
    }
    public synchronized boolean hasImageSubscribers() {
        return !subscribedImageDevices.isEmpty();
    }
    /**
     * Single place for the API-33 notify signature split and error handling, so
     * every characteristic notification follows the same path.
     */
    boolean notifyCharacteristic(BluetoothDevice device, BluetoothGattCharacteristic characteristic,
                                         byte[] payload) {
        if (device == null || characteristic == null || payload == null) return false;
        try {
            characteristic.setValue(payload);
            if (Build.VERSION.SDK_INT >= 33) {
                int status = gattServer.notifyCharacteristicChanged(device, characteristic, false, payload);
                if (status != BluetoothStatusCodes.SUCCESS) {
                    Log.w(TAG, "Notify failed (" + status + ") " + characteristic.getUuid()
                            + " to " + device.getAddress());
                    return false;
                }
                return true;
            }
            if (!gattServer.notifyCharacteristicChanged(device, characteristic, false)) {
                Log.w(TAG, "Notify failed " + characteristic.getUuid() + " to " + device.getAddress());
                return false;
            }
            return true;
        } catch (Exception e) {
            Log.w(TAG, "Failed notify " + characteristic.getUuid() + " to " + device.getAddress(), e);
            return false;
        }
    }
    void sendSingleNotifPacket(BluetoothDevice device, byte[] packet) {
        notifyCharacteristic(device, charNotif, packet);
    }
    int maxAttPayloadBytes(BluetoothDevice device) {
        Integer mtu = deviceMtus.get(device);
        return Math.max(20, (mtu != null ? mtu : 185) - 3);
    }
    void notifySubscribers(Set<BluetoothDevice> targets, BluetoothGattCharacteristic characteristic,
                                   byte[] payload) {
        if (characteristic == null || payload == null) return;
        for (BluetoothDevice device : targets) {
            notifyCharacteristic(device, characteristic, payload);
        }
    }
}
