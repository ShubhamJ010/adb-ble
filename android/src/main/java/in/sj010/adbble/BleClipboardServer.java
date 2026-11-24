package in.sj010.adbble;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothGattServer;
import android.bluetooth.BluetoothGattServerCallback;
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
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import java.util.UUID;

/**
 * Hosts a BLE GATT server for Clipboard synchronization.
 * Service UUID:    0000CB00-0000-1000-8000-00805F9B34FB
 * Char Latest:     0000CB01-0000-1000-8000-00805F9B34FB (Read, Notify)
 * Char History:    0000CB02-0000-1000-8000-00805F9B34FB (Read)
 * Char Write:      0000CB03-0000-1000-8000-00805F9B34FB (Write)
 * Char Notify:     0000CB04-0000-1000-8000-00805F9B34FB (Write, handover)
 */
public class BleClipboardServer {
    private static final String TAG = "BleClipboardServer";

    public static final UUID SERVICE_UUID = UUID.fromString("adbb0000-cb00-4400-8000-adb0cb000001");
    public static final UUID CHAR_LATEST_UUID = UUID.fromString("adbb0000-cb01-4400-8000-adb0cb000001");
    public static final UUID CHAR_HISTORY_UUID = UUID.fromString("adbb0000-cb02-4400-8000-adb0cb000001");
    public static final UUID CHAR_WRITE_UUID = UUID.fromString("adbb0000-cb03-4400-8000-adb0cb000001");
    public static final UUID CLIENT_CONFIG_DESC_UUID = UUID.fromString("00002902-0000-1000-8000-00805F9B34FB");

    public interface OnClipReceivedListener {
        void onClipReceived(String text);
    }
    private OnClipReceivedListener clipReceivedListener;

    public interface OnConnectionStateListener {
        void onConnected(BluetoothDevice device);
        void onDisconnected(BluetoothDevice device);
    }
    private OnConnectionStateListener connectionStateListener;

    private final Context context;
    private final ClipboardHistory history;
    private final BluetoothManager bluetoothManager;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private int startRetryCount = 0;
    private BluetoothGattServer gattServer;
    private BluetoothGattCharacteristic charLatest;
    private BluetoothGattCharacteristic charHistory;

    private final Set<BluetoothDevice> subscribedDevices = new HashSet<>();
    /** Long (prepared) writes still being assembled, one map per writable characteristic. */
    private final Map<BluetoothDevice, ByteArrayOutputStream> preparedBuffers = new HashMap<>();
    private final Object preparedLock = new Object();

    public BleClipboardServer(Context context, ClipboardHistory history) {
        this.context = context;
        this.history = history;
        this.bluetoothManager = (BluetoothManager) context.getSystemService(Context.BLUETOOTH_SERVICE);
    }

    public synchronized void start() {
        if (bluetoothManager == null) return;

        BluetoothAdapter adapter = bluetoothManager.getAdapter();
        if (adapter == null || !adapter.isEnabled()) {
            Log.w(TAG, "Bluetooth not ready, cannot start GATT server");
            return;
        }

        // Clean up any stale or orphaned GATT server before creating new one
        if (gattServer != null) {
            try {
                gattServer.close();
            } catch (Exception ignored) {}
            gattServer = null;
        }
        subscribedDevices.clear();
        synchronized (preparedLock) {
            preparedBuffers.clear();
        }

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

            BluetoothGattService service = new BluetoothGattService(SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY);

            // 1. Latest Clip (Read + Notify)
            charLatest = new BluetoothGattCharacteristic(
                    CHAR_LATEST_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ | BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                    BluetoothGattCharacteristic.PERMISSION_READ
            );
            BluetoothGattDescriptor cccd = new BluetoothGattDescriptor(
                    CLIENT_CONFIG_DESC_UUID,
                    BluetoothGattDescriptor.PERMISSION_READ | BluetoothGattDescriptor.PERMISSION_WRITE
            );
            charLatest.addDescriptor(cccd);
            service.addCharacteristic(charLatest);

            // 2. History Dump (Read)
            charHistory = new BluetoothGattCharacteristic(
                    CHAR_HISTORY_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ,
                    BluetoothGattCharacteristic.PERMISSION_READ
            );
            service.addCharacteristic(charHistory);

            // 3. Write Clip from Mac (Write)
            BluetoothGattCharacteristic charWrite = new BluetoothGattCharacteristic(
                    CHAR_WRITE_UUID,
                    BluetoothGattCharacteristic.PROPERTY_WRITE | BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
                    BluetoothGattCharacteristic.PERMISSION_WRITE
            );
            service.addCharacteristic(charWrite);

            gattServer.addService(service);
            Log.i(TAG, "BLE Clipboard GATT server active with CB00 service");
        } catch (Throwable t) {
            Log.e(TAG, "Error starting GATT server", t);
        }
    }

    public void setClipReceivedListener(OnClipReceivedListener listener) {
        this.clipReceivedListener = listener;
    }

    public void setConnectionStateListener(OnConnectionStateListener listener) {
        this.connectionStateListener = listener;
    }

    /** Appends one MTU-sized chunk of a prepared write. */
    private void appendPrepared(Map<BluetoothDevice, ByteArrayOutputStream> buffers, BluetoothDevice device, byte[] value) {
        if (device == null || value == null || value.length == 0) return;
        synchronized (preparedLock) {
            ByteArrayOutputStream baos = buffers.get(device);
            if (baos == null) {
                baos = new ByteArrayOutputStream();
                buffers.put(device, baos);
            }
            baos.write(value, 0, value.length);
        }
    }

    /** Removes and returns the assembled payload, or null when empty or aborted. */
    private byte[] takePrepared(Map<BluetoothDevice, ByteArrayOutputStream> buffers, BluetoothDevice device, boolean execute) {
        if (device == null) return null;
        synchronized (preparedLock) {
            ByteArrayOutputStream baos = buffers.remove(device);
            return execute && baos != null && baos.size() > 0 ? baos.toByteArray() : null;
        }
    }

    private void dropPrepared(BluetoothDevice device) {
        synchronized (preparedLock) {
            preparedBuffers.remove(device);
        }
    }

    private void dispatchClipboardPayload(byte[] value) {
        String text = new String(value, StandardCharsets.UTF_8);
        Log.i(TAG, "Received clipboard text from Mac (" + text.length() + " chars): " + preview(text));
        if (clipReceivedListener != null) {
            clipReceivedListener.onClipReceived(text);
        }
    }

    private static String preview(String text) {
        return text.length() > 30 ? text.substring(0, 30) + "..." : text;
    }

    public synchronized void stop() {
        startRetryCount = 0;
        handler.removeCallbacksAndMessages(null);
        if (gattServer != null) {
            try {
                gattServer.close();
            } catch (Exception ignored) {}
            gattServer = null;
            subscribedDevices.clear();
            synchronized (preparedLock) {
                preparedBuffers.clear();
            }
            Log.i(TAG, "BLE Clipboard GATT server stopped");
        }
    }

    public synchronized boolean isAlive() {
        return gattServer != null;
    }

    public synchronized void notifyNewClip(String clip) {
        if (gattServer == null || charLatest == null || subscribedDevices.isEmpty()) {
            return;
        }

        byte[] payload = clip.getBytes(StandardCharsets.UTF_8);
        charLatest.setValue(payload);

        for (BluetoothDevice device : subscribedDevices) {
            try {
                if (Build.VERSION.SDK_INT >= 33) {
                    gattServer.notifyCharacteristicChanged(device, charLatest, false, payload);
                } else {
                    gattServer.notifyCharacteristicChanged(device, charLatest, false);
                }
            } catch (Exception e) {
                Log.w(TAG, "Failed to notify device: " + device.getAddress(), e);
            }
        }
    }

    private final BluetoothGattServerCallback gattServerCallback = new BluetoothGattServerCallback() {
        @Override
        public void onConnectionStateChange(BluetoothDevice device, int status, int newState) {
            Log.i(TAG, "onConnectionStateChange: device=" + (device != null ? device.getAddress() : "null")
                    + " status=" + status + " newState=" + newState);
            if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                synchronized (BleClipboardServer.this) {
                    subscribedDevices.remove(device);
                }
                dropPrepared(device);
                Log.i(TAG, "Device disconnected: " + (device != null ? device.getAddress() : "null"));
                if (connectionStateListener != null) {
                    connectionStateListener.onDisconnected(device);
                }
            } else if (newState == BluetoothProfile.STATE_CONNECTED) {
                Log.i(TAG, "Device connected: " + (device != null ? device.getAddress() : "null"));
                if (connectionStateListener != null) {
                    connectionStateListener.onConnected(device);
                }
            }
        }

        @Override
        public void onCharacteristicReadRequest(BluetoothDevice device, int requestId, int offset, BluetoothGattCharacteristic characteristic) {
            UUID uuid = characteristic.getUuid();
            byte[] fullData = new byte[0];

            if (CHAR_LATEST_UUID.equals(uuid)) {
                fullData = history.getTop().getBytes(StandardCharsets.UTF_8);
            } else if (CHAR_HISTORY_UUID.equals(uuid)) {
                fullData = history.getFormattedHistory().getBytes(StandardCharsets.UTF_8);
            }

            if (offset > fullData.length) {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_INVALID_OFFSET, offset, null);
                return;
            }

            byte[] slice = Arrays.copyOfRange(fullData, offset, fullData.length);
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, slice);
        }

        @Override
        public void onCharacteristicWriteRequest(BluetoothDevice device, int requestId, BluetoothGattCharacteristic characteristic, boolean preparedWrite, boolean responseNeeded, int offset, byte[] value) {
            UUID uuid = characteristic.getUuid();
            Log.i(TAG, "onCharacteristicWriteRequest called: uuid=" + uuid + " preparedWrite=" + preparedWrite + " responseNeeded=" + responseNeeded + " offset=" + offset);
            if (CHAR_WRITE_UUID.equals(uuid)) {
                if (preparedWrite) {
                    appendPrepared(preparedBuffers, device, value);
                } else if (value != null && value.length > 0) {
                    dispatchClipboardPayload(value);
                }
                if (responseNeeded) {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
                }
            } else if (responseNeeded) {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            }
        }

        @Override
        public void onExecuteWrite(BluetoothDevice device, int requestId, boolean execute) {
            Log.i(TAG, "onExecuteWrite called: execute=" + execute + " device=" + (device != null ? device.getAddress() : "null"));
            byte[] clipBytes = takePrepared(preparedBuffers, device, execute);
            if (clipBytes != null) {
                dispatchClipboardPayload(clipBytes);
            }
            gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null);
        }

        @Override
        public void onDescriptorReadRequest(BluetoothDevice device, int requestId, int offset, BluetoothGattDescriptor descriptor) {
            if (CLIENT_CONFIG_DESC_UUID.equals(descriptor.getUuid())) {
                boolean subscribed;
                synchronized (BleClipboardServer.this) {
                    subscribed = subscribedDevices.contains(device);
                }
                byte[] response = subscribed ? BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE : BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE;
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, response);
            } else {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            }
        }

        @Override
        public void onDescriptorWriteRequest(BluetoothDevice device, int requestId, BluetoothGattDescriptor descriptor, boolean preparedWrite, boolean responseNeeded, int offset, byte[] value) {
            if (CLIENT_CONFIG_DESC_UUID.equals(descriptor.getUuid())) {
                boolean enable = Arrays.equals(value, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE);
                synchronized (BleClipboardServer.this) {
                    if (enable) {
                        subscribedDevices.add(device);
                        Log.i(TAG, "Device subscribed to clipboard notifications: " + device.getAddress());
                    } else {
                        subscribedDevices.remove(device);
                        Log.i(TAG, "Device unsubscribed: " + device.getAddress());
                    }
                }
                if (responseNeeded) {
                    gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value);
                }
            } else if (responseNeeded) {
                gattServer.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, offset, null);
            }
        }

        @Override
        public void onMtuChanged(BluetoothDevice device, int mtu) {
            Log.i(TAG, "MTU changed for " + device.getAddress() + " -> " + mtu);
        }
    };
}
