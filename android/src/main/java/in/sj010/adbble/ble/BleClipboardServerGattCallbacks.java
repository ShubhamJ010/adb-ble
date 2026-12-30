package in.sj010.adbble.ble;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothGattServerCallback;
import android.bluetooth.BluetoothStatusCodes;
import android.os.Build;
import android.util.Log;

import java.util.Set;
import java.util.UUID;

final class BleClipboardServerGattCallbacks {
    private final BleClipboardServerGattState state;
    private final BleClipboardServerDispatch dispatch;
    private final BleClipboardServerRequests requests;
    private final BleClipboardServerWrites writes;
    private final BleClipboardServerReads reads;

    BleClipboardServerGattCallbacks(BleClipboardServerGattState state,
                                    BleClipboardServerDispatch dispatch,
                                    BleClipboardServerRequests requests,
                                    BleClipboardServerWrites writes,
                                    BleClipboardServerReads reads) {
        this.state = state;
        this.dispatch = dispatch;
        this.requests = requests;
        this.writes = writes;
        this.reads = reads;
    }

    void handleCharacteristicWrite(BluetoothDevice device, int requestId,
                                   BluetoothGattCharacteristic characteristic,
                                   boolean preparedWrite, boolean responseNeeded,
                                   int offset, byte[] value) {
        dispatch.noteMacContact(device);
        UUID uuid = characteristic.getUuid();
        boolean isPreAuthControl = BleClipboardServerGattState.CHAR_CONTROL_UUID.equals(uuid)
                && value != null && value.length > 0
                && (value[0] == 0x06 || value[0] == 0x07);
        if (!isPreAuthControl && !state.isAuthorized()) {
            if (responseNeeded) {
                state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INSUFFICIENT_AUTHENTICATION, offset, null);
            }
            return;
        }
        Log.i(BleClipboardServerGattState.TAG, "onCharacteristicWriteRequest called: uuid=" + uuid + " preparedWrite=" + preparedWrite
                + " responseNeeded=" + responseNeeded + " offset=" + offset);
        boolean handled = writes.dispatchCharacteristicWrite(device, uuid, preparedWrite, value);
        if (!responseNeeded) return;
        if (handled) {
            state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
        } else {
            state.gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
        }
    }
    final BluetoothGattServerCallback gattServerCallback = new BluetoothGattServerCallback() {
        @Override
        public void onConnectionStateChange(BluetoothDevice device, int status, int newState) {
            reads.handleConnectionStateChange(device, status, newState);
        }

        @Override
        public void onCharacteristicReadRequest(BluetoothDevice device, int requestId, int offset,
                                                BluetoothGattCharacteristic characteristic) {
            reads.handleCharacteristicRead(device, requestId, offset, characteristic);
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
            reads.handleExecuteWrite(device, requestId, execute);
        }

        @Override
        public void onDescriptorReadRequest(BluetoothDevice device, int requestId, int offset,
                                            BluetoothGattDescriptor descriptor) {
            writes.handleDescriptorRead(device, requestId, offset, descriptor);
        }

        @Override
        public void onDescriptorWriteRequest(BluetoothDevice device, int requestId,
                                             BluetoothGattDescriptor descriptor, boolean preparedWrite,
                                             boolean responseNeeded, int offset, byte[] value) {
            reads.handleDescriptorWrite(device, requestId, descriptor, responseNeeded, offset, value);
        }

        @Override
        public void onMtuChanged(BluetoothDevice device, int mtu) {
            reads.handleMtuChanged(device, mtu);
        }
    };
    void start() {
        synchronized (state) {
            if (state.bluetoothManager == null) return;

            BluetoothAdapter adapter = state.bluetoothManager.getAdapter();
            if (adapter == null || !adapter.isEnabled()) {
                Log.w(BleClipboardServerGattState.TAG, "Bluetooth not ready, cannot start GATT server");
                return;
            }

            // Clean up any stale or orphaned GATT server before creating new one
            requests.closeServer();

            try {
                state.gattServer = state.bluetoothManager.openGattServer(state.context, gattServerCallback);
                if (state.gattServer == null) {
                    Log.e(BleClipboardServerGattState.TAG, "Failed to open GATT server");
                    if (state.startRetryCount < 3 && adapter.isEnabled()) {
                        state.startRetryCount++;
                        Log.i(BleClipboardServerGattState.TAG, "Scheduling GATT server retry #" + state.startRetryCount);
                        state.handler.postDelayed(this::start, 1000);
                    }
                    return;
                }
                state.startRetryCount = 0;

                state.gattServer.addService(writes.buildService());
                Log.i(BleClipboardServerGattState.TAG, "BLE Clipboard GATT server active with CB00 service");
            } catch (Throwable t) {
                Log.e(BleClipboardServerGattState.TAG, "Error starting GATT server", t);
            }
        }
    }
    boolean hasClipSubscribers() {
        synchronized (state) {
            return !state.subscribedClipDevices.isEmpty();
        }
    }
    boolean hasImageSubscribers() {
        synchronized (state) {
            return !state.subscribedImageDevices.isEmpty();
        }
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
                int status = state.gattServer.notifyCharacteristicChanged(device, characteristic, false, payload);
                if (status != BluetoothStatusCodes.SUCCESS) {
                    Log.w(BleClipboardServerGattState.TAG, "Notify failed (" + status + ") " + characteristic.getUuid()
                            + " to " + device.getAddress());
                    return false;
                }
                return true;
            }
            if (!state.gattServer.notifyCharacteristicChanged(device, characteristic, false)) {
                Log.w(BleClipboardServerGattState.TAG, "Notify failed " + characteristic.getUuid() + " to " + device.getAddress());
                return false;
            }
            return true;
        } catch (Exception e) {
            Log.w(BleClipboardServerGattState.TAG, "Failed notify " + characteristic.getUuid() + " to " + device.getAddress(), e);
            return false;
        }
    }
    void sendSingleNotifPacket(BluetoothDevice device, byte[] packet) {
        notifyCharacteristic(device, state.charNotif, packet);
    }
    int maxAttPayloadBytes(BluetoothDevice device) {
        Integer mtu = state.deviceMtus.get(device);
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
